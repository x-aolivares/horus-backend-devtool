"""Smoke test for the whole `horus setup` flow.

setup() was crashing at step 1 on an undefined name (`_win_to_posix`), which
meant the command could never complete. Testing the dependency helpers in
isolation did not catch it, because the crash was in a different step. This
test drives setup() end to end with every side effect stubbed, so any step
raising (NameError, AttributeError, bad argv) fails the suite.

Nothing here may touch the real filesystem, the real ~/.bashrc, or the network.
"""

import builtins
from pathlib import Path
from types import SimpleNamespace

import pytest

import horus_cli.cli as cli


def _stub_everything(monkeypatch, tmp_path):
    """Neutralize all of setup()'s side effects."""

    repo_root = tmp_path / "repo"
    (repo_root / "backend" / "config").mkdir(parents=True)
    (repo_root / "frontend").mkdir()
    (repo_root / "frontend" / "package.json").write_text("{}")
    (repo_root / "pyproject.toml").write_text("[project]\nname = 'test'\n")
    monkeypatch.setattr(cli, "get_project_root", lambda: repo_root)

    # Never touch the developer's real ~/.bashrc.
    monkeypatch.setattr(Path, "home", classmethod(lambda cls: tmp_path))

    calls = []

    def _run(cmd, **kw):
        calls.append(cmd)
        return SimpleNamespace(returncode=0, stderr="", stdout="")

    monkeypatch.setattr(cli.subprocess, "run", _run)
    monkeypatch.setattr(cli.shutil, "which", lambda name: f"/usr/bin/{name}")

    # Decline every interactive prompt (config examples, wrapper replacement).
    monkeypatch.setattr(builtins, "input", lambda *a, **k: "n")

    # Kafka download is a real network fetch — stub it.
    import horus_library.adapters.kafka.setup as kafka_setup

    monkeypatch.setattr(kafka_setup, "setup_kafka_configs", lambda cfg: None)
    monkeypatch.setattr(kafka_setup, "setup_kafka", lambda cfg: True)

    monkeypatch.setattr(
        cli, "Config", lambda *a, **k: SimpleNamespace(profile="test-profile")
    )

    return calls


def test_setup_runs_to_completion(monkeypatch, tmp_path, capsys):
    """setup() must reach its final line without raising."""
    _stub_everything(monkeypatch, tmp_path)

    cli.setup()

    out = capsys.readouterr().out
    assert "Setup (config) completo" in out, f"setup() did not finish. Output was:\n{out}"


def test_setup_does_not_crash_on_any_step(monkeypatch, tmp_path, capsys):
    """Guards the whole body: a fresh .bashrc exercises the write branches."""
    _stub_everything(monkeypatch, tmp_path)

    # Empty .bashrc -> setup must create it and append PATH + shell integration.
    (tmp_path / ".bashrc").write_text("")

    cli.setup()

    out = capsys.readouterr().out
    assert "Setup (config) completo" in out
    assert "Traceback" not in out and "NameError" not in out


def test_setup_runs_when_bashrc_missing_entirely(monkeypatch, tmp_path, capsys):
    _stub_everything(monkeypatch, tmp_path)
    assert not (tmp_path / ".bashrc").exists()

    cli.setup()

    assert "Setup (config) completo" in capsys.readouterr().out


def test_setup_does_not_install_deps(monkeypatch, tmp_path, capsys):
    """Setup is config-only now; install.sh owns dependency installation."""
    calls = _stub_everything(monkeypatch, tmp_path)
    (tmp_path / ".bashrc").write_text("")

    cli.setup()

    joined = [" ".join(c) for c in calls]
    assert not any("pip install -e" in c for c in joined), "setup must not install backend deps"
    assert not any(c.endswith("npm install") or " npm install" in c for c in joined), (
        "setup must not install frontend deps"
    )


def test_setup_is_idempotent(monkeypatch, tmp_path, capsys):
    """Running setup twice must not corrupt .bashrc."""
    _stub_everything(monkeypatch, tmp_path)

    cli.setup()
    first = (tmp_path / ".bashrc").read_text(encoding="utf-8")
    capsys.readouterr()

    cli.setup()
    second = (tmp_path / ".bashrc").read_text(encoding="utf-8")

    assert "Setup (config) completo" in capsys.readouterr().out
    assert first.count('eval "$(horus init bash)"') == second.count(
        'eval "$(horus init bash)"'
    ), "second run duplicated the shell integration line"
    assert first.count("Python Scripts on PATH") == second.count("Python Scripts on PATH")


# --- --front / --back ------------------------------------------------------
#
# Compat: flags are accepted but installation is owned by install.sh.


def test_setup_without_flags_runs_config_only(monkeypatch, tmp_path, capsys):
    calls = _stub_everything(monkeypatch, tmp_path)

    cli.setup(front=False, back=False)

    out = capsys.readouterr().out
    assert "Setup (config) completo" in out
    joined = [" ".join(c) for c in calls]
    assert not any("pip install -e" in c for c in joined)
    assert not any("npm install" in c for c in joined)


def test_setup_front_flag_is_accepted_compat_noop(monkeypatch, tmp_path, capsys):
    calls = _stub_everything(monkeypatch, tmp_path)

    cli.setup(front=True, back=False)

    out = capsys.readouterr().out
    assert "Setup (config) completo" in out
    joined = [" ".join(c) for c in calls]
    assert not any("pip install -e" in c for c in joined)
    assert not any("npm install" in c for c in joined)


def test_setup_back_flag_is_accepted_compat_noop(monkeypatch, tmp_path, capsys):
    calls = _stub_everything(monkeypatch, tmp_path)

    cli.setup(front=False, back=True)

    out = capsys.readouterr().out
    assert "Setup (config) completo" in out
    joined = [" ".join(c) for c in calls]
    assert not any("pip install -e" in c for c in joined)
    assert not any("npm install" in c for c in joined)


def test_setup_rejects_both_flags(monkeypatch, tmp_path):
    calls = _stub_everything(monkeypatch, tmp_path)

    with pytest.raises(SystemExit):
        cli.setup(front=True, back=True)

    assert calls == [], "no debe instalar nada cuando los flags se contradicen"


def test_setup_does_not_request_or_create_env_files(monkeypatch, tmp_path, capsys):
    """setup() no solicita ni crea env.* (ni reclama env.base/entornos).

    Los .env se crean a mano desde los .example o con
    `horus make environment`, nunca como efecto de setup/install.
    """
    calls = _stub_everything(monkeypatch, tmp_path)
    cfg_dir = tmp_path / "repo" / "backend" / "config"
    (cfg_dir / "env.base.example").write_text("A=1\n", encoding="utf-8")
    (cfg_dir / "env.local.example").write_text("B=2\n", encoding="utf-8")
    (tmp_path / ".bashrc").write_text("")

    def _boom(*a, **k):
        raise AssertionError("setup() no debe pedir nada por input()")

    monkeypatch.setattr(builtins, "input", _boom)

    cli.setup()

    assert not (cfg_dir / "env.base").exists()
    assert not (cfg_dir / "env.local").exists()
    out = capsys.readouterr().out
    assert "Create from" not in out
    assert "env.base falta" not in out
    assert "No hay entornos creados" not in out
    assert "Config files" not in out


def test_setup_final_message_points_to_install_sh(monkeypatch, tmp_path, capsys):
    _stub_everything(monkeypatch, tmp_path)

    cli.setup()
    out = capsys.readouterr().out
    assert "Setup (config) completo" in out
    assert "install.sh" in out
