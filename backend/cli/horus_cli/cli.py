import json
import os
import re
import shutil
import subprocess
import sys
import webbrowser
from pathlib import Path
from typing import Annotated

import typer

from horus_library.adapters.logging import console, die, info, success, warn
from horus_library.adapters.java import java_processes, kill_java
from horus_library.adapters.processes import ToolUnavailable
from horus_library.config import Config, venv_scripts_dir, win_to_posix
from horus_library.paths import (
    migrate_backend_resources,
    project_config_dir,
    project_root as get_project_root,
)
from .aws.session import app as aws_app
from .db.tunnel import app as db_app
from .ssm.tunnel import CLUSTER_ALIASES, app as ssm_app
from .kafka.manager import app as kafka_app
from .workflow.debug import app as workflow_app
from .verbs.run import run_app
from .verbs.stop import stop_app
from .verbs.login import login_app
from .verbs.exec import exec_app
from .verbs.logs import logs_app


class _HorusTyper(typer.Typer):
    """The CLI's outermost boundary, and the only place that knows how to exit.

    **Why the exit lives here and not at each command.** ``_aws_cmd()`` raises
    :class:`~horus_library.adapters.processes.ToolUnavailable` instead of
    ``die()`` because the web calls it, and a ``SystemExit`` from a sync endpoint
    kills uvicorn with no traceback. But ``_aws_cmd`` has nine callers spread
    over five modules and most of them are several frames deep
    (``session.pf`` → ``ssm_tunnel`` → ``popen``), so re-``die()``-ing at each
    one is not a fix, it is a second copy of the same mistake waiting to happen.
    ``ToolUnavailable`` means *"this machine cannot run this"*, and only the
    process boundary is entitled to end the process — so the boundary does it,
    once, for every command and every sub-app.

    Placement matters and this is deliberate. It is inside ``__call__``, which is
    the outermost frame Typer itself owns, and ``ToolUnavailable`` is an
    ``Exception``, so it never reaches ``sys.excepthook`` — and that hook is the
    pretty traceback Typer installs by default. An unhandled exception would
    replace one clean line with a stack trace, which is a regression a developer
    would notice immediately.

    The message and the exit code are exactly what ``_aws_cmd`` used to produce
    itself: ``die()`` with the same string, code 1, on stderr.
    """

    def __call__(self, *args, **kwargs):
        try:
            super().__call__(*args, **kwargs)
        except ToolUnavailable as exc:
            die(exc.reason)


app = _HorusTyper(
    name="horus",
    help="AWS CLI Manager - orchestrate AWS, DB, Kafka, and SSM workflows",
    no_args_is_help=True,
)

# Puerto del dev server de Angular en modo `horus web --watch`. Separate del
# 8765 del backend a propósito: es el que ya usa ng serve por defecto y el que
# responde el proxy, así que fijarlo evita que choquen si hay otra cosa en 4200.
DEV_PORT = 4200

# Viejos (deprecated)
app.add_typer(aws_app, name="aws", help="AWS session management [deprecated]")
app.add_typer(db_app, name="db", help="Database tunnel management [deprecated]")
app.add_typer(ssm_app, name="ssm", help="SSM tunnels [deprecated]")
app.add_typer(kafka_app, name="kafka", help="Local Kafka [deprecated]")
app.add_typer(workflow_app, name="workflow", help="Workflows [deprecated]")

# Nuevos (Docker-like)
app.add_typer(run_app, name="run", help="Start a resource")
app.add_typer(stop_app, name="stop", help="Stop a resource")
app.add_typer(login_app, name="login", help="Authenticate with AWS")
app.add_typer(exec_app, name="exec", help="Execute commands in environment context")
app.add_typer(logs_app, name="logs", help="Show logs of managed processes")

make_app = _HorusTyper(name="make", help="Create resources", no_args_is_help=True)
app.add_typer(make_app, name="make")


_FALLBACK_VERSION = "0.11.0"


def _read_version() -> str:
    project_root = get_project_root()
    pyproject = project_root / "pyproject.toml"
    if pyproject.exists():
        for line in pyproject.read_text().splitlines():
            stripped = line.strip()
            if stripped.startswith("version"):
                value = stripped.split("=", 1)[1].strip().strip('"').strip("'")
                if value:
                    return value
    return _FALLBACK_VERSION


@app.command()
def version():
    """Show the installed version."""
    from importlib.metadata import version as _v
    try:
        ver = _v("horus-devtool")
    except Exception:
        ver = _read_version()
    info(f"horus-devtool v{ver}")


@app.command()
def config(env: str = typer.Argument(None, help="Environment to show (dev, qa, ...)")):
    """Show configuration for one or all environments."""
    known = Config.known_environments()
    envs = [env] if env else known

    for e in envs:
        try:
            cfg = Config.with_env(e)
        except ValueError:
            info(f"No config found for '{e}'")
            continue
        if env and len(envs) > 1:
            print()
        info(f"[bold]=== {e.upper()} ===[/bold]")
        info(f"  AWS Profile:  {cfg.profile}")
        info(f"  AWS Region:   {cfg.region}")
        info(f"  AWS Instance: {cfg.instance or '(not set)'}")
        info(f"  AWS Host:     {cfg.host or '(not set)'}")
        info(f"  AWS Cluster:  {cfg.cluster or '(not set)'}")
        info(f"  DB Port:      {cfg.db_port}")

    if not env:
        base = Config()
        print()
        info("[bold]=== BASE ===[/bold]")
        info(f"  AWS User:     {base.aws_user}")
        info(f"  Kafka Path:   {win_to_posix(base.kafka_path)}")
        info(f"  Profile:      {win_to_posix(base.profile_path)}")
        info(f"  Workspace:    {win_to_posix(base.workspace_path)}")


@make_app.command("environment")
def make_environment(
    name: str = typer.Argument(..., help="Environment name (e.g. dev, qa, uat, def)"),
):
    """Create an env.<name> config from the environment template."""
    env_name = name.strip().lower()
    if not env_name or not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", env_name):
        die(f"Invalid environment name: {name!r}")

    config_dir = project_config_dir(get_project_root())
    template = config_dir / "env.environment.example"
    target = config_dir / f"env.{env_name}"

    if target.exists():
        die(f"Environment already exists: {target}")

    if not template.exists():
        die(f"Template not found: {template}")

    # Copia literal del template; el usuario completa los valores.
    content = template.read_text(encoding="utf-8")
    target.write_text(content, encoding="utf-8")
    success(f"Environment created: {target}")
    info(f"  Edit it with: odin open horus  # + tu editor")
    info("  Then review the values (AWS_INSTANCE, AWS_HOST, DB_*, etc.)")


@app.command()
def workspace():
    """Show the project workspace path."""
    cfg = Config()
    print(win_to_posix(cfg.workspace_path))


@app.command()
def web(
    # 8765 y no 8000 a propósito: el 8000 es el default de vLLM, y OpenCode
    # trae un plugin que sondea http://127.0.0.1:8000/health y /v1/models cada
    # 30 segundos para auto-descubrir modelos locales. Con la web en el 8000 esos
    # GET caían en el catch-all de la SPA, contestaban 200 con el index.html y
    # ensuciaban el access log con dos líneas cada medio minuto.
    port: int = typer.Option(8765, "--port", "-p", help="Puerto de la web"),
    no_browser: bool = typer.Option(
        False, "--no-browser", help="No abrir el navegador automáticamente"
    ),
    build: bool | None = typer.Option(
        None,
        "--build/--no-build",
        help="Compilar el frontend Angular. Por defecto se compila "
        "solo si falta dist/browser o el código está desactualizado.",
    ),
    watch: bool = typer.Option(
        False,
        "--watch",
        help="Recompilar el frontend en caliente y servirlo con ng serve. "
        "La web queda en el puerto 4200 y el backend sigue en el que sea. "
        "Cada vez que guardas un archivo de frontend/ se actualiza solo.",
    ),
):
    """Abrir la web de Region Sync (diff de DB y de parámetros/secretos entre ambientes)."""
    if watch:
        _serve_web_with_watch(port=port, open_browser=not no_browser)
        return
    if build or (build is None and _frontend_needs_build()):
        _build_web_frontend()
    from horus_api.run import run

    run(port=port, open_browser=not no_browser)


def _serve_web_with_watch(port: int, open_browser: bool) -> None:
    """Backend en `port` + `ng serve` en DEV_PORT, con recarga en caliente.

    El modo normal sirve `dist/browser` con un `FileResponse`: es el build que
    hace `npm run build` y no vuelve a mirar las fuentes, así que para ver un
    cambio hay que reiniciar el comando. Con `--watch` se levanta el dev server
    de Angular en paralelo y el navegador apunta a él.

    La separación de puertos es la que ya usa el repo: `proxy.conf.json` manda
    `/api/*` al backend (8765) y el resto lo sirve ng serve. Por eso el proxy
    tiene que apuntar al `port` de esta llamada y no a un 8765 fijo — si se
    levanta el backend en otro puerto y el proxy no lo sigue, la SPA carga pero
    cada llamada a la API da error de CORS o connection refused.

    El backend se corre en un hilo aparte con uvicorn en vez de como subproceso:
    así el Ctrl+C lo corta a él y al watcher juntos, en un solo proceso de Python.
    """
    frontend = get_project_root() / "frontend"
    npm = shutil.which("npm")
    if not npm:
        die("npm no está instalado — instalá Node.js (>=24.15) para el modo --watch")
    if not (frontend / "node_modules").exists():
        die(
            "Faltan las dependencias del frontend (frontend/node_modules no existe).\n"
            "  Ejecutá 'cd frontend && npm install' (o corré 'bash install.sh' para bootstrap completo) y volvé a intentar."
        )

    proxy = frontend / "proxy.conf.json"
    target = f"http://127.0.0.1:{port}"
    needs_proxy = not proxy.exists() or target not in proxy.read_text(encoding="utf-8")

    import threading

    import uvicorn

    from horus_api.app import app as api_app

    info(f"Backend en http://127.0.0.1:{port} y frontend en http://localhost:{DEV_PORT}")

    # Mismo calentamiento que el modo normal: son el mismo backend y los mismos
    # clientes, así que el costo no se paga dos veces por andar en watch.
    from horus_api.warmup import warm

    warm()

    config = uvicorn.Config(
        api_app, host="127.0.0.1", port=port, log_level="warning"
    )
    server = uvicorn.Server(config)
    threading.Thread(target=server.run, daemon=True).start()

    # `npm run start` y no `npm run dev`: el script "dev" de package.json es
    # `ng build --watch`, que compila a dist/ sin servir nada ni proxy, así que
    # no levanta la web ni recarga el navegador. "start" es `ng serve`.
    cmd = [
        npm,
        "run",
        "start",
        "--",
        "--port",
        str(DEV_PORT),
        "--host",
        "127.0.0.1",
    ]
    if needs_proxy:
        # El proxy del repo apunta a otro puerto: se genera uno temporal con el
        # puerto real en vez de fallar, porque el watcher es para iterar rápido
        # y tener que editar el proxy a mano en cada prueba lo rompe.
        cmd += ["--proxy-config", str(_write_temp_proxy(frontend, target))]

    try:
        if open_browser:
            threading.Timer(2.5, lambda: webbrowser.open(f"http://localhost:{DEV_PORT}")).start()
        raise SystemExit(subprocess.call(cmd, cwd=str(frontend)))
    except KeyboardInterrupt:
        pass
    finally:
        server.should_exit = True


def _write_temp_proxy(frontend: Path, target: str) -> Path:
    """Proxy temporal para `--watch` apuntando al puerto que se está usando."""
    tmp = frontend / ".proxy.watch.json"
    tmp.write_text(
        json.dumps(
            {
                # "/api/**" y no "/api/*": Angular convierte el glob a regex con
                # picomatch (load-proxy-config.js), donde `*` no cruza la "/" — se
                # traduce a `[^/]*`. Con "/api/*" sólo proxaban los endpoints de
                # un segmento (/api/envs, /api/query) y los anidados
                # (/api/params/read, /api/db/schemas) se caían en el fallback de
                # la SPA, que devuelve el index.html con 200 en vez de la respuesta
                # del backend. La app los leía como error de red o como HTML.
                "/api/**": {
                    "target": target,
                    "secure": False,
                    "changeOrigin": True,
                }
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    return tmp


def _resolve_frontend_source() -> Path | None:
    """Resuelve fuente frontend desacoplada (horus-frontend-devtool)."""
    env = os.environ.get("HORUS_FRONTEND_DIR")
    candidates = [
        Path(env) if env else None,
        get_project_root().parent / "horus-frontend",
        get_project_root().parent / "horus-frontend-devtool",
        get_project_root() / "frontend",  # legacy/dev
    ]
    for c in candidates:
        if c and (c / "package.json").exists():
            return c
    return None


def _frontend_needs_build(frontend: Path | None = None) -> bool:
    """True si el frontend build falta o sus fuentes son más nuevas."""
    frontend = frontend or _resolve_frontend_source()
    if not frontend or not (frontend / "package.json").exists():
        return False
    web_dist = Path.home() / ".horus" / "web" / "index.html"
    repo_dist = frontend / "dist" / "browser" / "index.html"
    index = web_dist if web_dist.exists() else repo_dist
    if not index.exists():
        return True
    if not shutil.which("npm"):
        return False
    source_files: list[Path] = [
        frontend / "package.json",
        frontend / "angular.json",
        frontend / "package-lock.json",
        frontend / "node_modules" / ".package-lock.json",
    ]
    for cfg in frontend.glob("tsconfig*.json"):
        source_files.append(cfg)
    src = frontend / "src"
    if src.exists():
        source_files.append(src)
    newest = 0.0
    for source in source_files:
        if not source.exists():
            continue
        try:
            if source.is_dir():
                newest = max(
                    newest,
                    max((p.stat().st_mtime for p in source.rglob("*") if p.is_file()), default=0.0),
                )
            else:
                newest = max(newest, source.stat().st_mtime)
        except OSError:
            continue
    return newest > index.stat().st_mtime


def _build_web_frontend() -> None:
    """Compile the Angular frontend and publish to ~/.horus/web."""
    frontend = _resolve_frontend_source()
    npm = shutil.which("npm")
    if not npm:
        die("npm no está instalado — instalá Node.js (>=24.15) para compilar el frontend")
    if not frontend or not (frontend / "package.json").exists():
        die("No se encontró fuente frontend. Clona horus-frontend-devtool junto a horus-backend-devtool o define HORUS_FRONTEND_DIR.")
    info(f"Compilando frontend Angular ({frontend})...")
    if not (frontend / "node_modules").exists():
        info("Instalando dependencias frontend (npm install)...")
        install = subprocess.run([npm, "install"], cwd=str(frontend), capture_output=True, text=True, encoding="utf-8", errors="replace")
        if install.returncode != 0:
            die(f"Falló npm install del frontend:\n{install.stdout}\n{install.stderr}")
    result = subprocess.run(
        [npm, "run", "build"],
        cwd=str(frontend),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if result.returncode != 0:
        die(f"Falló el build del frontend:\n{result.stdout}\n{result.stderr}")
    dist = frontend / "dist" / "browser"
    if not (dist / "index.html").exists():
        die(f"Build terminó pero no se encontró {dist / 'index.html'}")
    target = Path.home() / ".horus" / "web"
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True, exist_ok=True)
    shutil.copytree(dist, target, dirs_exist_ok=True)
    success(f"Frontend compilado en {target}.")


def _pip_index_args() -> list[str]:
    """Índice pip por defecto: PyPI público (evita artefactos corruptos en JFrog)."""
    idx = os.environ.get("ODIN_PIP_INDEX_URL") or os.environ.get("PIP_INDEX_URL") or "https://pypi.org/simple"
    args = ["--index-url", idx] if idx else []
    return args


def _pip_run(*args: str, capture_output: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-m", "pip", *args], check=False, capture_output=capture_output, text=True)


def _install_backend_deps(project_root: Path) -> None:
    """Editable-install the package so Python deps stay in sync.

    pyproject.toml declares dependencies as dynamic, read from
    docs/requirements.txt at build time. Re-running this picks up deps added
    there since the last install (that file is a shared stack synced across
    repos). On the very first run it is a no-op: install.sh already did it.
    """
    if not (project_root / "pyproject.toml").exists():
        warn(f"  pyproject.toml not found at {project_root} - skipping backend install")
        return

    info("  Installing backend deps (python -m pip install -e .)...")
    # sys.executable, not bare `pip`: guarantees the same interpreter that runs
    # horus, so deps and the CLI entry point never land in different envs.
    idx = _pip_index_args()
    # Orden: mantiene "-e <root>" justo después de "install" (contrato de tests)
    # y agrega índice público + --no-build-isolation para evitar JFrog corrupto.
    result = _pip_run("install", "-e", str(project_root), *idx, "--no-build-isolation")
    if result.returncode != 0:
        # fallback con build isolation por si el entorno no tenía setuptools utilizable
        result = _pip_run("install", "-e", str(project_root), *idx)
    if result.returncode == 0:
        success("  Backend (horus-devtool) installed in editable mode")
    else:
        warn(
            f"  Backend install failed (exit {result.returncode}) - see the pip output above"
        )


def _install_frontend_deps(frontend: Path) -> None:
    """Install frontend/node_modules with `npm install`.

    Always runs: npm install is idempotent, resolves from package.json, and
    self-heals drift between package.json, package-lock.json and node_modules.
    """
    if not (frontend / "package.json").exists():
        warn(f"  frontend/package.json not found at {frontend} - skipping")
        return

    npm = shutil.which("npm")
    if not npm:
        warn("  npm not found - install Node.js (>=24.15) to build the frontend")
        return

    info("  Installing frontend deps (npm install) - this may take a few minutes...")
    result = subprocess.run([npm, "install"], cwd=str(frontend), check=False)
    if result.returncode == 0:
        success("  Frontend deps installed (npm install)")
    else:
        warn(f"  Frontend install failed (npm install, exit {result.returncode})")


def _cli_alias() -> str:
    alias = os.environ.get("HORUS_CLI_ALIAS", "horus").strip()
    # nombre de funcion shell seguro
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", alias):
        return "horus"
    return alias


@app.command()
def init(
    shell: str = typer.Argument("bash", help="Shell type: bash, zsh, powershell"),
    alias: str = typer.Option(None, "--alias", help="Nombre del comando en tu shell (default: horus o $HORUS_CLI_ALIAS)"),
):
    """Genera la integración de shell. Agrega a .bashrc: eval \"$(horus init bash)\"."""
    name = alias if isinstance(alias, str) and alias else _cli_alias()
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", name):
        die(f"Alias inválido: {name!r} (usa letras/números/guion bajo)")

    if shell == "powershell":
        print(rf"""function {name} {{
  $script:HorusExe = (Get-Command horus -CommandType Application).Source
  if ($args[0] -eq "workspace") {{ Set-Location (& $script:HorusExe workspace) }}
  elseif ($args[0] -eq "reload") {{ & $script:HorusExe reload; . $PROFILE }}
  else {{ & $script:HorusExe @args }}
}}""")
        return

    print(rf"""# horus shell integration (alias: {name})
{name}() {{
  if [ "$1" = "workspace" ]; then
    cd "$(command horus workspace)"
  elif [ "$1" = "home" ]; then
    odin open horus
  elif [ "$1" = "reload" ]; then
    command horus reload && source ~/.bashrc
  else
    command horus "$@"
  fi
}}

# {name} bash completions
_{name}_completions() {{
  local cur prev words cword
  _init_completion 2>/dev/null || {{ cur="${{COMP_WORDS[COMP_CWORD]}}"; prev="${{COMP_WORDS[COMP_CWORD-1]}}"; }}

  local top_cmds="aws db ssm kafka workflow run stop login exec logs version config workspace init reload setup update ps py-purge uninstall"

  case "${{COMP_WORDS[1]}}" in
    aws)      COMPREPLY=($(compgen -W "session mfa" -- "$cur")) ;;
    db)       COMPREPLY=($(compgen -W "up refresh" -- "$cur")) ;;
    ssm)      COMPREPLY=($(compgen -W "connect producer kafdrop databricks kill" -- "$cur")) ;;
    kafka)    COMPREPLY=($(compgen -W "up down" -- "$cur")) ;;
    workflow)  COMPREPLY=($(compgen -W "debug-local executor" -- "$cur")) ;;
    run)      COMPREPLY=($(compgen -W "db tunnel kafka workflow" -- "$cur")) ;;
    stop)     COMPREPLY=($(compgen -W "kafka tunnel" -- "$cur")) ;;
    login)    COMPREPLY=($(compgen -W "aws mfa" -- "$cur")) ;;
    exec)     COMPREPLY=($(compgen -W "aws" -- "$cur")) ;;
    logs)     COMPREPLY=($(compgen -W "db kafka tunnel" -- "$cur")) ;;
    config)   COMPREPLY=($(compgen -W "$(command horus config 2>/dev/null | grep -oP '(?<===\s)\w+' | tr '[:upper:]' '[:lower:]')" -- "$cur")) ;;
    *)        COMPREPLY=($(compgen -W "$top_cmds" -- "$cur")) ;;
  esac
}}
complete -F _{name}_completions {name}""")


@app.command()
def reload():
    """Reinstall the package in editable mode (pip install -e .)."""
    project_root = get_project_root()
    # El mismo reader que usa `horus version`: dos readers del mismo archivo
    # son dos respuestas y, con el tiempo, dos versiones.
    version_str = _read_version()
    info(f"Reinstalling Horus DevTool v{version_str} from {project_root}...")
    result = subprocess.run(
        [sys.executable, "-m", "pip", "install", "-e", str(project_root)],
        capture_output=True, text=True,
    )
    if result.returncode == 0:
        success(f"Horus DevTool v{version_str} reinstalled successfully")
    else:
        die(f"Reinstall failed: {result.stderr.strip()}")


def _parse_ssm_info(cmdline: str) -> tuple[str, str]:
    env = os.environ.get("AWS_ENVIRONMENT") or ""
    if not env:
        prof_m = re.search(r'--profile\s+(\S+)', cmdline)
        env = prof_m.group(1).split("-")[-1] if prof_m else "?"

    if "AWS-StartPortForwardingSessionToRemoteHost" not in cmdline:
        return "Bastion", env

    host_m = re.search(r'"host":\["([^"]+)"\]', cmdline)
    if not host_m:
        return "Port Forward", env
    host = host_m.group(1)

    host_parts = host.split(".")
    if len(host_parts) >= 3:
        env = host_parts[1]

    for alias, prefix in sorted(CLUSTER_ALIASES.items(), key=lambda x: -len(x[1])):
        if host.startswith(prefix + "."):
            return f"SSM Tunnel - {alias}", env

    if "rds" in host:
        return "DB Tunnel", env

    return f"SSM Tunnel - {host_parts[0]}", env


@app.command()
def ps():
    """List active processes started by Horus DevTool."""
    from rich.table import Table
    from rich import box

    rows = []
    known_pids = set()
    port_map: dict[str, list[str]] = {}

    if sys.platform == "win32":
        try:
            netstat = subprocess.run(
                ["netstat", "-ano"], capture_output=True, text=True, timeout=10,
            )
            for line in netstat.stdout.splitlines():
                parts = line.strip().split()
                if len(parts) >= 5 and parts[0] == "TCP" and "127.0.0.1:" in parts[1]:
                    port = parts[1].split(":")[1]
                    pid = parts[-1]
                    port_map.setdefault(pid, []).append(port)
        except Exception:
            pass

        # AWS CLI processes running SSM sessions (has full command line with target info)
        try:
            ps_cmd = [
                "powershell", "-Command",
                "Get-CimInstance Win32_Process -Filter \"Name='aws.exe' AND CommandLine LIKE '%ssm start-session%'\""
                " | ForEach-Object { $_.ProcessId.ToString() + '|' + $_.CommandLine }",
            ]
            result = subprocess.run(ps_cmd, capture_output=True, text=True, timeout=10)
            for line in result.stdout.strip().splitlines():
                if "|" not in line:
                    continue
                pid, cmdline = line.split("|", 1)
                pid = pid.strip()
                if not pid.isdigit() or pid in known_pids:
                    continue
                known_pids.add(pid)
                label, env = _parse_ssm_info(cmdline)
                for p in (port_map.get(pid, ["?"])):
                    rows.append((pid, env, label, p))
        except Exception:
            pass

        # session-manager-plugin.exe (orphan tunnels where CLI already exited)
        try:
            result = subprocess.run(
                ["tasklist", "/FI", "IMAGENAME eq session-manager-plugin.exe", "/FO", "CSV", "/NH"],
                capture_output=True, text=True, timeout=10,
            )
            for line in result.stdout.strip().splitlines():
                if not line:
                    continue
                parts = line.strip('"').split('","')
                if len(parts) < 2:
                    continue
                pid = parts[1].strip()
                if pid in known_pids:
                    continue
                known_pids.add(pid)
                for p in (port_map.get(pid, ["?"])):
                    rows.append((pid, "?", "SSM Plugin", p))
        except Exception:
            pass
    else:
        # Linux/mac: best-effort con ss/lsof + ps.
        try:
            ss = subprocess.run(["ss", "-ltnp"], capture_output=True, text=True, timeout=10)
            for line in ss.stdout.splitlines():
                # ... 127.0.0.1:8100 ... users:(("python",pid=123,...))
                m = re.search(r"127\.0\.0\.1:(\d+)\b.*pid=(\d+)", line)
                if m:
                    port_map.setdefault(m.group(2), []).append(m.group(1))
        except Exception:
            pass
        if not port_map:
            try:
                lsof = subprocess.run(["lsof", "-nP", "-iTCP", "-sTCP:LISTEN"], capture_output=True, text=True, timeout=10)
                for line in lsof.stdout.splitlines()[1:]:
                    parts = line.split()
                    if len(parts) >= 9:
                        pid = parts[1]
                        m = re.search(r"127\.0\.0\.1:(\d+)", parts[8])
                        if m:
                            port_map.setdefault(pid, []).append(m.group(1))
            except Exception:
                pass
        try:
            proc = subprocess.run(["ps", "-eo", "pid,args"], capture_output=True, text=True, timeout=10)
            for line in proc.stdout.splitlines()[1:]:
                line = line.strip()
                if not line:
                    continue
                m = re.match(r"(\d+)\s+(.*)", line)
                if not m:
                    continue
                pid, cmdline = m.group(1), m.group(2)
                if "ssm start-session" in cmdline and "aws" in cmdline:
                    if pid in known_pids:
                        continue
                    known_pids.add(pid)
                    label, env = _parse_ssm_info(cmdline)
                    for p in (port_map.get(pid, ["?"])):
                        rows.append((pid, env, label, p))
                elif "session-manager-plugin" in cmdline:
                    if pid in known_pids:
                        continue
                    known_pids.add(pid)
                    for p in (port_map.get(pid, ["?"])):
                        rows.append((pid, "?", "SSM Plugin", p))
        except Exception:
            pass

    # Java processes: Kafka server + Kafdrop UI
    try:
        for pid, name in java_processes():
            if pid in known_pids:
                continue
            known_pids.add(pid)
            if "kafka.Kafka" in name:
                rows.append((pid, "-", "Kafka Server", "9092"))
            elif "main.jar" in name:
                rows.append((pid, "-", "Kafdrop UI", "8080"))
    except FileNotFoundError:
        pass
    except Exception:
        pass

    if not rows:
        info("No active Horus DevTool processes found.")
        return

    table = Table(box=box.SIMPLE)
    table.add_column("PID", style="cyan")
    table.add_column("Env")
    table.add_column("Type")
    table.add_column("Port", style="yellow")

    for pid, env, kind, port in rows:
        table.add_row(pid, env, kind, port)

    console.print(table)


@app.command(name="py-purge")
def py_purge():
    """Clear pip cache."""
    info("Clearing pip cache...")
    result = subprocess.run(
        [sys.executable, "-m", "pip", "cache", "purge"],
        capture_output=True, text=True,
    )
    if result.returncode == 0:
        success("Pip cache purged")
    else:
        die(f"Failed to purge pip cache: {result.stderr.strip()}")


def _replace_wrapper_with_eval(bashrc: Path):
    content = bashrc.read_text()
    lines = content.splitlines()
    cleaned = []
    skip = False
    for line in lines:
        if line.strip() == "horus() {":
            skip = True
        if not skip:
            cleaned.append(line)
        if skip and line.strip() == "}":
            skip = False
    cleaned.append('')
    cleaned.append('eval "$(horus init bash)"')
    bashrc.write_text("\n".join(cleaned) + "\n")


def _setup_shell_and_config():
    """Shell integration. Solo aplica al lado backend.

    Los archivos `env.*` NO se solicitan ni se crean acá: los genera el
    usuario a mano desde los `.example`, o explícitamente con
    `horus make environment <nombre>` cuando los necesite.
    """
    # 1. Ensure Python Scripts directory is on PATH
    bashrc = Path.home() / ".bashrc"
    scripts_dir = venv_scripts_dir()
    scripts_posix = win_to_posix(str(scripts_dir))
    path_export = f'export PATH="$PATH:{scripts_posix}"'

    bashrc_content = bashrc.read_text() if bashrc.exists() else ""
    if scripts_posix in bashrc_content:
        success(f"Python Scripts PATH already in .bashrc")
    elif scripts_dir.exists():
        with open(bashrc, "a") as f:
            f.write(f"\n# horus: Python Scripts on PATH\n{path_export}\n")
        success(f"Added Python Scripts to PATH in .bashrc")
        bashrc_content = bashrc.read_text()
    else:
        warn(f"Scripts dir not found: {scripts_dir}")

    # 2. Shell integration
    eval_marker = 'eval "$(horus init bash)"'
    has_eval = eval_marker in bashrc_content
    has_wrapper = "horus() {" in bashrc_content

    if has_eval:
        success("Shell integration already in .bashrc")
    elif has_wrapper:
        info("Found manual horus() wrapper — replace with eval line?")
        if sys.stdin.isatty():
            yn = input("  Auto-replace? (Y/n): ")
        else:
            yn = ""
            info("  Non-interactive: auto-replace")
        if yn.lower() != "n":
            _replace_wrapper_with_eval(bashrc)
            success("Replaced wrapper with eval integration")
        else:
            info("  Skipped")
    elif bashrc.exists():
        with open(bashrc, "a") as f:
            f.write(f"\n{eval_marker}\n")
        success(f"Added shell integration to {bashrc}")
    else:
        warn(f"No .bashrc found at {bashrc}")
        info(f"  Add manually:\n  {eval_marker}")

    # Sin paso de config files: `horus setup` ya no solicita ni crea env.*.


def _setup_backend_dependencies(project_root: Path):
    """pip upgrade + editable install + chequeo de herramientas externas."""
    # pip upgrade
    pip_upgrade = subprocess.run(
        [sys.executable, "-m", "pip", "install", "--upgrade", "pip", *_pip_index_args()],
        capture_output=True,
    )
    if pip_upgrade.returncode == 0:
        success("  pip upgraded")
    else:
        warn("  pip upgrade failed — continuing with the current pip")

    # Backend: editable install resolves deps from docs/requirements.txt
    _install_backend_deps(project_root)

    # Herramientas externas (not installed by pip)
    for cmd_name in ("aws", "session-manager-plugin"):
        result = subprocess.run(
            ["where", cmd_name] if sys.platform == "win32" else ["which", cmd_name],
            capture_output=True, shell=True,
        )
        if result.returncode == 0:
            success(f"  {cmd_name} found")
        else:
            warn(f"  {cmd_name} not found — install it first")


def _setup_external_services():
    """(legacy) Kept for backward compat; installation lives in install.sh."""
    warn("  Instalación de servicios externos la maneja install.sh.")


@app.command()
def setup(
    front: Annotated[
        bool,
        typer.Option(
            "--front",
            help="(compat) Sin efecto de instalación. La instalación la hace install.sh.",
        ),
    ] = False,
    back: Annotated[
        bool,
        typer.Option(
            "--back",
            help="(compat) Sin efecto de instalación. La instalación la hace install.sh.",
        ),
    ] = False,
):
    """Configurar la integración de shell (sin instalar dependencias).

    La instalación (Python/Node/AWS/Kafka/deps) la hace install.sh.
    Este comando solo deja lista la shell; no solicita, crea ni valida
    archivos `env.*` (se crean a mano desde los `.example` o con
    `horus make environment <nombre>`, cuando se necesiten).
    """
    if front and back:
        die("--front y --back no se pueden combinar")

    info("=== Horus Setup (config) ===")
    print()

    # Shell integration (no instala nada, solo configura)
    _setup_shell_and_config()

    print()
    success("Setup (config) completo. Instalaciones las maneja: bash install.sh")


def _editable_project_root() -> Path | None:
    """Raíz del clon si horus está instalado editable (modo desarrollo).

    Se mira el `direct_url.json` de la distribución: editable apunta a
    `file://...` (el clon); empaquetado apunta al git de GitHub.
    """
    try:
        from importlib.metadata import distribution

        dist = distribution("horus-devtool")
        direct = dist.read_text("direct_url.json")
    except Exception:  # noqa: BLE001 - sin metadatos: se asume empaquetado
        return None
    if not direct:
        return None
    try:
        import json
        from urllib.parse import unquote, urlparse

        data = json.loads(direct)
    except Exception:  # noqa: BLE001
        return None
    if not data.get("dir_info", {}).get("editable"):
        return None
    url = data.get("url", "")
    path = unquote(urlparse(url).path)
    # En Windows file:///C:/... deja la barra inicial; Path la tolera.
    root = Path(path)
    return root if (root / "pyproject.toml").is_file() else None


@app.command()
def update(
    no_deps: bool = typer.Option(
        False,
        "--no-deps",
        help="Solo código de Horus (sin reinstalar dependencias). Úsalo cuando no cambiaron dependencias.",
    ),
    background: bool = typer.Option(
        False,
        "--background",
        help="Ejecutar en segundo plano (log en ~/.horus/update.log).",
    ),
):
    """Update the horus command.

    Modo empaquetado (one-liner, sin clon): pip reinstala desde GitHub
    @master (el front viaja dentro del paquete). Modo desarrollo
    (editable): git pull + reinstall editable.
    """
    info("=== Horus Update ===")
    print()

    # En Windows el ejecutable de horus bloquea su reemplazo (WinError 32).
    # Si el entrypoint es un shim (horus/horus.exe, no `python -m ...`),
    # delegamos a un proceso python.exe en segundo plano para liberar el lock.
    background_requested = background is True
    argv0 = (sys.argv[0] or "").lower()
    running_as_windows_entrypoint = sys.platform == "win32" and not argv0.endswith(".py")
    if (background_requested or running_as_windows_entrypoint) and os.environ.get("HORUS_UPDATE_INNER") != "1":
        log_dir = Path.home() / ".horus"
        log_dir.mkdir(parents=True, exist_ok=True)
        log = log_dir / "update.log"
        env = dict(os.environ, HORUS_UPDATE_INNER="1")
        # Los flags de detach viven en un solo lugar (processes): nada de
        # escribirlos acá — el test de open_url_detached lo hace cumplir.
        from horus_library.adapters.processes import detached_popen_kwargs

        cmd = [sys.executable, "-m", "horus_cli.cli", "update"]
        if no_deps:
            cmd.append("--no-deps")
        with open(log, "w", encoding="utf-8") as lf:
            subprocess.Popen(
                cmd,
                stdout=lf,
                stderr=subprocess.STDOUT,
                env=env,
                close_fds=True,
                **detached_popen_kwargs(),
            )
        reason = " (Windows: libera el lock de horus.exe)" if running_as_windows_entrypoint and not background_requested else ""
        success(f"  Actualizando en segundo plano{reason} (log: {log})")
        info("  En unos segundos: horus version")
        return

    idx = _pip_index_args()
    project_root = _editable_project_root()
    dep_args = ["--no-deps"] if no_deps else []
    if project_root is not None:
        info("1/2 Pulling latest code (modo desarrollo, editable)...")
        pull = subprocess.run(
            ["git", "pull", "--ff-only"],
            cwd=str(project_root), text=True, check=False,
        )
        if pull.returncode != 0:
            warn("  git pull failed — continuing with current code")

        print()
        info("2/2 Reinstalling package (pip install -e .)...")
        install = subprocess.run(
            [sys.executable, "-m", "pip", "install", "-e", str(project_root), *idx, "--no-build-isolation", *dep_args],
            capture_output=True, text=True, check=False,
        )
        if install.returncode != 0:
            install = subprocess.run(
                [sys.executable, "-m", "pip", "install", "-e", str(project_root), *idx, *dep_args],
                capture_output=True, text=True, check=False,
            )
        if install.returncode != 0:
            err = install.stderr.strip()
            if sys.platform == "win32" and ("WinError 32" in err or "used by another process" in err.lower() or "utilizado por otro proceso" in err.lower()):
                die(
                    f"  Reinstall failed: {err}\n"
                    "  Hint: el ejecutable de horus está bloqueado. Reintenta con: horus update --background"
                )
            die(f"  Reinstall failed: {err}")
    else:
        url = os.environ.get(
            "HORUS_GIT_URL",
            "git+https://github.com/x-aolivares/horus-devtool.git@master",
        )
        mode = "solo código (--no-deps)" if no_deps else "código + dependencias"
        info(f"Modo empaquetado: reinstalando desde GitHub @master ({mode}, sin clon)...")
        install = subprocess.run(
            [sys.executable, "-m", "pip", "install", "--force-reinstall", "--upgrade", "--no-cache-dir", *dep_args, url, *idx],
            capture_output=True, text=True, check=False,
        )
        if install.returncode != 0:
            err = install.stderr.strip()
            if sys.platform == "win32" and ("WinError 32" in err or "used by another process" in err.lower() or "utilizado por otro proceso" in err.lower()):
                die(
                    f"  Reinstall failed: {err}\n"
                    "  Hint: el ejecutable de horus está bloqueado. Cierra otras instancias y reintenta, "
                    "o ejecuta directamente:\n"
                    f"  {sys.executable} -m pip install --force-reinstall \"{url}\""
                )
            die(f"  Reinstall failed: {err}")

    print()
    success("Update complete")
    version()


@app.command()
def uninstall(
    purge: bool = typer.Option(False, "--purge", help="Remove ALL dependencies (may break other packages)"),
):
    """Remove all horus artifacts: Kafka, logs, tracker, shell integration."""
    import shutil

    project_root = get_project_root()
    horus_home = Path.home() / ".horus"

    info("=== Horus Uninstall ===")
    print()

    # 1. Kill running Kafka processes
    info("Stopping Kafka processes...")
    try:
        # A la fuerza y sin preguntar: el desinstalador borra el storage
        # igual, asi que dejar el broker cerrando su metadata log a medias no
        # importa — el directorio se va.
        killed = 0
        for pid, name in java_processes():
            if "kafka.Kafka" in name or "main.jar" in name:
                kill_java(pid)
                killed += 1
        if killed:
            success(f"  Killed {killed} process(es)")
        else:
            success("  No Kafka processes running")
    except FileNotFoundError:
        warn("  jps not found — skipping process check")

    # 2. Delete Kafka binaries (keep config/)
    print()
    info("Kafka files:")
    kafka_dir = project_root / "devkit" / "kafka"
    for name in ("kafka-core", "kafka-ui", "temp-logs"):
        d = kafka_dir / name
        if d.exists():
            shutil.rmtree(d)
            success(f"  Removed {d}")
    if not (kafka_dir / "kafka-core").exists() and not (kafka_dir / "kafka-ui").exists():
        success("  Binaries already clean")

    # 3. Delete ~/.horus (tracker)
    print()
    info("Cache and logs:")
    if horus_home.exists():
        shutil.rmtree(horus_home)
        success(f"  Removed {horus_home}")
    else:
        success("  Not found (already clean)")

    # 4. Delete Kafka storage in /tmp
    print()
    info("Kafka storage:")
    tmp_dirs = [
        Path("/tmp/kraft-combined-logs"),
        Path(os.environ.get("TEMP", "")) / "kraft-combined-logs",
    ]
    cleaned = False
    for d in tmp_dirs:
        if d.exists():
            try:
                shutil.rmtree(d)
                success(f"  Removed {d}")
                cleaned = True
            except PermissionError:
                warn(f"  {d} locked - reboot or delete manually")
                cleaned = True
    if not cleaned:
        success("  Not found (already clean)")

    # 5. Remove shell integration from .bashrc
    print()
    info("Shell integration:")
    bashrc = Path.home() / ".bashrc"
    if bashrc.exists():
        content = bashrc.read_text()
        marker = 'eval "$(horus init bash)"'
        if marker in content:
            lines = content.splitlines()
            lines = [l for l in lines if marker not in l]
            bashrc.write_text("\n".join(lines) + "\n")
            success(f"  Removed eval line from {bashrc}")
        else:
            success("  No eval line found (already clean)")
    else:
        success("  No .bashrc found")

    print()
    success("Uninstall complete. Repo is clean.")

    # 6. Uninstall Python package + dependencies (last — code already in memory)
    print()
    info("Uninstalling Python package...")
    result = subprocess.run(
        [sys.executable, "-m", "pip", "uninstall", "horus-devtool", "-y"],
        capture_output=True, text=True, cwd=str(project_root),
    )
    if result.returncode == 0:
        success("  Package removed")
    else:
        warn(f"  Could not uninstall: {result.stderr.strip()}")

    # Remove dependencies that are no longer needed (read from pyproject.toml)
    import tomllib
    pyproject = project_root / "pyproject.toml"
    deps = []
    if pyproject.exists():
        with open(pyproject, "rb") as f:
            data = tomllib.load(f)
        deps = [
            d.split(">=")[0].split("~=")[0].split("==")[0].split("<")[0].strip()
            for d in data.get("project", {}).get("dependencies", [])
        ]

    if deps:
        removed = []
        kept = []
        for dep in deps:
            check = subprocess.run(
                [sys.executable, "-m", "pip", "show", dep],
                capture_output=True, text=True,
            )
            if check.returncode != 0:
                continue
            required_by = ""
            for line in check.stdout.splitlines():
                if line.startswith("Required-by:"):
                    required_by = line.split(":", 1)[1].strip()
            if purge or not required_by:
                subprocess.run(
                    [sys.executable, "-m", "pip", "uninstall", dep, "-y"],
                    capture_output=True,
                )
                removed.append(dep)
            else:
                kept.append(dep)
        if removed:
            success(f"  Dependencies removed: {', '.join(removed)}")
        if kept:
            info(f"  Dependencies kept (used by others): {', '.join(kept)}")


if __name__ == "__main__":
    app()
