#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# install.sh — Bootstrap de horus-devtool.
#
# Garantiza el toolchain (Python, Node/npm, Angular CLI, Java, Maven) en las
# versiones definidas en backend/config/env.base(.example), instala dependencias
# y deja `horus` y las herramientas instaladas listos en el PATH. Es
# idempotente: se puede correr varias veces.
#
# Uso (desde el repo):
#   bash install.sh
#
# Uso (one-liner, solo el comando + su web, SIN clonar — modo empaquetado):
#   bash <(curl -fsSL --ssl-no-revoke https://raw.githubusercontent.com/x-aolivares/horus-devtool/master/install.sh)
#   └─ pip instala horus desde GitHub @master en el Python de Odín; el front
#      Angular viaja dentro del paquete (horus_api/static/). Actualizar: horus update
#
# (la forma con pipe `curl ... | bash` también funciona, pero no puede recargar
#  la shell actual automáticamente; en ese caso ejecuta: source ~/.bashrc)
#
# Variables opcionales:
#   HORUS_GIT_URL      URL pip del paquete (default: git+https://github.com/x-aolivares/horus-devtool.git@master)
#   HORUS_PYTHON_VERSION / HORUS_NODE_VERSION / HORUS_NPM_VERSION / HORUS_ANGULAR_CLI_VERSION
#                      Sobrescriben las versiones del env.base (Maven lo
#                      versiona Odin en su toolchain.env)
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# --- Colores (sin depender de rich; esto corre antes de Python) --------------
if [ -t 1 ]; then
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_CYAN=$'\033[36m'; C_RESET=$'\033[0m'
else
  C_GREEN=""; C_YELLOW=""; C_RED=""; C_CYAN=""; C_RESET=""
fi
info()    { printf '%s[horus]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
success() { printf '%s[ok]%s    %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()    { printf '%s[warn]%s  %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
die()     { printf '%s[err]%s   %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

# --- Contexto de plataforma --------------------------------------------------
OS="$(uname -s 2>/dev/null || echo unknown)"
case "$OS" in
  MINGW*|MSYS*|CYGWIN*) PLATFORM="windows" ;;
  Darwin*)              PLATFORM="mac" ;;
  Linux*)               PLATFORM="linux" ;;
  *)                    PLATFORM="linux" ;;
esac

ARCH="$(uname -m 2>/dev/null || echo x86_64)"
case "$ARCH" in
  x86_64|amd64) ARCH_NORM="x64" ;;
  arm64|aarch64) ARCH_NORM="arm64" ;;
  *) ARCH_NORM="x64" ;;
esac

HORUS_HOME="${HORUS_HOME:-$HOME/.horus}"
TOOLS_DIR="$HORUS_HOME/tools"
mkdir -p "$TOOLS_DIR"

# --- Localizar o clonar el repo ----------------------------------------------
REPO_URL_DEFAULT="https://github.com/x-aolivares/horus-backend-devtool.git"
REPO_URL="${HORUS_REPO_URL:-$REPO_URL_DEFAULT}"
FRONTEND_REPO_URL_DEFAULT="https://github.com/x-aolivares/horus-frontend-devtool.git"
FRONTEND_REPO_URL="${HORUS_FRONTEND_REPO_URL:-$FRONTEND_REPO_URL_DEFAULT}"
# Modo empaquetado (one-liner fuera de un clon): pip desde GitHub, sin clonar.
PACKAGED_MODE=0
HORUS_GIT_URL="${HORUS_GIT_URL:-git+https://github.com/x-aolivares/horus-backend-devtool.git@master}"

resolve_repo() {
  RUNNING_FROM_REPO=0
  # 1) Si el script vive dentro del repo, úsalo.
  local src="${BASH_SOURCE[0]:-}"
  if [ -n "$src" ] && [ -f "$src" ]; then
    local script_dir
    script_dir="$(cd "$(dirname "$src")" && pwd)"
    if [ -f "$script_dir/pyproject.toml" ]; then
      REPO_DIR="$script_dir"
      RUNNING_FROM_REPO=1
      return
    fi
  fi
  # 2) Si el cwd es el repo.
  if [ -f "./pyproject.toml" ] && grep -q 'horus-devtool' ./pyproject.toml 2>/dev/null; then
    REPO_DIR="$(pwd)"
    RUNNING_FROM_REPO=1
    return
  fi
  # 3) Modo curl|bash (fuera del repo): EMPAQUETADO — no se clona nada.
  # El comando `horus` (con su web dentro del paquete) se instala con pip
  # desde GitHub @master en el Python de Odín. Actualizar: `horus update`.
  # El modo editable queda para correr este script dentro de un clon.
  PACKAGED_MODE=1
  REPO_DIR=""
  RUNNING_FROM_REPO=0
}

# --- Leer versiones (KEY=VALUE) desde env.base -------------------------------
read_env_key() {
  local key="$1" file="$2"
  [ -f "$file" ] || return 1
  # toma la última definición no comentada
  local line
  line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 || true)"
  [ -n "$line" ] || return 1
  printf '%s' "${line#*=}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

load_versions() {
  local base=""
  if [ -f "$REPO_DIR/backend/config/env.base" ]; then
    base="$REPO_DIR/backend/config/env.base"
  elif [ -f "$REPO_DIR/backend/config/env.base.example" ]; then
    base="$REPO_DIR/backend/config/env.base.example"
  fi

  PYTHON_VERSION="${HORUS_PYTHON_VERSION:-}"
  NODE_VERSION="${HORUS_NODE_VERSION:-}"
  NPM_VERSION="${HORUS_NPM_VERSION:-}"
  ANGULAR_CLI_VERSION="${HORUS_ANGULAR_CLI_VERSION:-}"

  if [ -n "$base" ]; then
    [ -n "$PYTHON_VERSION" ]     || PYTHON_VERSION="$(read_env_key PYTHON_VERSION "$base" || true)"
    [ -n "$NODE_VERSION" ]       || NODE_VERSION="$(read_env_key NODE_VERSION "$base" || true)"
    [ -n "$NPM_VERSION" ]        || NPM_VERSION="$(read_env_key NPM_VERSION "$base" || true)"
    [ -n "$ANGULAR_CLI_VERSION" ]|| ANGULAR_CLI_VERSION="$(read_env_key ANGULAR_CLI_VERSION "$base" || true)"
  fi

  PYTHON_VERSION="${PYTHON_VERSION:-3.14.3}"
  NODE_VERSION="${NODE_VERSION:-24.15.0}"
  NPM_VERSION="${NPM_VERSION:-11.12.1}"
  ANGULAR_CLI_VERSION="${ANGULAR_CLI_VERSION:-22.1.6}"
  KAFKA_VERSION="${KAFKA_VERSION:-4.3.1}"
  KAFKA_SCALA_VERSION="${KAFKA_SCALA_VERSION:-2.13}"
  KAFDROP_VERSION="${KAFDROP_VERSION:-4.2.0}"

  PYTHON_MM="${PYTHON_VERSION%.*}"       # 3.14
  PYTHON_MM_NODOT="${PYTHON_MM//./}"      # 314
}

# --- Utilidades --------------------------------------------------------------
version_gte() {
  # $1 >= $2 (semver simple major.minor.patch)
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

prepend_path() {
  local dir="$1"
  case ":$PATH:" in
    *":$dir:"*) ;;
    *) export PATH="$dir:$PATH" ;;
  esac
}

win_to_posix() {
  local p="${1//\\//}"
  if [[ "$p" =~ ^[A-Za-z]:/ ]]; then
    local drive="${p:0:1}"
    p="/${drive,,}${p:2}"
  fi
  printf '%s' "$p"
}

persist_path() {
  local dir_posix="$1" label="$2"
  local bashrc="$HOME/.bashrc"
  local marker="# horus: ${label}"
  if ! { [ -f "$bashrc" ] && grep -qF "$dir_posix" "$bashrc"; }; then
    {
      echo ""
      echo "$marker"
      echo "export PATH=\"$dir_posix:\$PATH\""
    } >> "$bashrc"
    success "PATH actualizado en ~/.bashrc ($label)"
  fi
  # En Windows, PowerShell/CMD leen el PATH de Usuario del sistema (no
  # ~/.bashrc): sin esto las herramientas existen solo dentro de Git Bash.
  if [ "$PLATFORM" = "windows" ]; then
    persist_windows_user_path "$dir_posix" "$label"
  fi
}

# Agrega $1 (ruta POSIX /c/...) al PATH de Usuario de Windows, sin duplicados.
persist_windows_user_path() {
  local posix_dir="$1" label="$2"
  command -v powershell.exe >/dev/null 2>&1 || return 0
  local win_dir
  win_dir="$(cygpath -w "$posix_dir" 2>/dev/null || printf '%s' "$posix_dir" | sed -E 's#^/([A-Za-z])/#\U\1:\\#; s#/#\\#g')"
  [ -n "$win_dir" ] || return 0
  if powershell.exe -NoProfile -Command "
    \$p = [Environment]::GetEnvironmentVariable('Path', 'User')
    \$parts = @()
    if (\$p) { \$parts = \$p -split ';' | Where-Object { \$_ -ne '' } }
    \$filtered = @(\$parts | Where-Object { \$_.ToLowerInvariant() -ne '$win_dir'.ToLowerInvariant() })
    \$new = (@('$win_dir') + \$filtered) -join ';'
    if (\$new -ne (\$parts -join ';')) {
      [Environment]::SetEnvironmentVariable('Path', \$new, 'User')
      Write-Output 'added'
    } else { Write-Output 'present' }
  " 2>/dev/null | grep -q '^added$'; then
    success "PATH de Usuario de Windows actualizado ($label): $win_dir"
  fi
}

persist_env_var() {
  # Persiste `export NAME="valor"` en ~/.bashrc con marcador `# horus: <label>`.
  # No duplica si el marcador o un export de la variable ya están (ej. JAVA_HOME de Odin).
  local name="$1" value="$2" label="$3"
  local bashrc="$HOME/.bashrc"
  local marker="# horus: ${label}"
  if [ -f "$bashrc" ] && { grep -qF "$marker" "$bashrc" || grep -qE "^export ${name}=" "$bashrc"; }; then
    return 0
  fi
  {
    echo ""
    echo "$marker"
    echo "export ${name}=\"${value}\""
  } >> "$bashrc"
  success "${name} configurado en ~/.bashrc"
}

download() {
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --ssl-no-revoke --retry 3 --retry-delay 1 -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$out" "$url"
  else
    die "Necesito curl o wget para descargar $url"
  fi
}

# --- Python ------------------------------------------------------------------
PYTHON_CMD=""

python_matches() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || return 1
  local ver
  ver="$("$cmd" -c 'import sys; print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null || true)"
  [ -n "$ver" ] || return 1
  # Acepta misma minor (3.14.x) o superior a la pedida.
  local mm="${ver%.*}"
  [ "$mm" = "$PYTHON_MM" ] && return 0
  version_gte "$ver" "$PYTHON_VERSION"
}

locate_python() {
  local candidates=()
  if [ "$PLATFORM" = "windows" ]; then
    # Layout versionado de Odín: current/ primero (ruta estable a la activa).
    local odin_py="$HOME/.odin/tools/python/current/python.exe"
    [ -x "$odin_py" ] && candidates+=("$odin_py")
    local local_py="$TOOLS_DIR/python/python.exe"
    [ -x "$local_py" ] && candidates+=("$local_py")
    # py launcher
    if command -v py >/dev/null 2>&1; then
      local py_path
      py_path="$(py -${PYTHON_MM} -c 'import sys; print(sys.executable)' 2>/dev/null || true)"
      [ -n "$py_path" ] && candidates+=("$py_path")
    fi
  else
    local odin_py="$HOME/.odin/tools/python/current/bin/python${PYTHON_MM}"
    [ -x "$odin_py" ] && candidates+=("$odin_py")
    odin_py="$HOME/.odin/tools/python/current/bin/python3"
    [ -x "$odin_py" ] && candidates+=("$odin_py")
    local local_py="$TOOLS_DIR/python/bin/python${PYTHON_MM}"
    [ -x "$local_py" ] && candidates+=("$local_py")
    local_py="$TOOLS_DIR/python/bin/python3"
    [ -x "$local_py" ] && candidates+=("$local_py")
  fi
  candidates+=(python3 python)

  for c in "${candidates[@]}"; do
    if python_matches "$c"; then
      PYTHON_CMD="$c"
      return 0
    fi
  done
  return 1
}

install_python_windows() {
  local ver="$PYTHON_VERSION"
  local arch_tag="amd64"
  [ "$ARCH_NORM" = "arm64" ] && arch_tag="arm64"
  local installer="python-${ver}-${arch_tag}.exe"
  local url="https://www.python.org/ftp/python/${ver}/${installer}"
  local tmp="$TOOLS_DIR/$installer"
  local target_win
  target_win="$(cygpath -w "$TOOLS_DIR/python" 2>/dev/null || echo "$TOOLS_DIR\\python" | sed 's#/#\\#g')"

  info "Descargando Python ${ver} (${arch_tag}) desde python.org ..."
  rm -f "$tmp" 2>/dev/null || true
  download "$url" "$tmp"

  info "Instalando Python ${ver} (instalación de usuario, sin privilegios de admin) ..."
  # Instalador oficial: silencioso, solo para el usuario, agrega pip, sin test suite.
  # PrependPath=0 porque nosotros gestionamos el PATH de forma explícita.
  # OJO: en Git Bash (MSYS) los args con '/' se convierten a rutas (ej. /quiet -> C:/Program Files/Git/quiet).
  # Usamos '//' para desactivar la conversión.
  local rc=0
  MSYS_NO_PATHCONV=1 "$tmp" //quiet InstallAllUsers=0 PrependPath=0 Include_pip=1 Include_test=0 \
         SimpleInstall=1 TargetDir="$target_win" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "Instalador silencioso falló (rc=$rc); reintentando en modo interactivo..."
    MSYS_NO_PATHCONV=1 "$tmp" InstallAllUsers=0 PrependPath=0 Include_pip=1 Include_test=0 \
         SimpleInstall=1 TargetDir="$target_win"
  fi
  rm -f "$tmp"

  if [ -x "$TOOLS_DIR/python/python.exe" ]; then
    PYTHON_CMD="$TOOLS_DIR/python/python.exe"
    return 0
  fi
  # fallback: el launcher puede haberlo registrado
  if command -v py >/dev/null 2>&1; then
    local py_path
    py_path="$(py -${PYTHON_MM} -c 'import sys; print(sys.executable)' 2>/dev/null || true)"
    if [ -n "$py_path" ] && python_matches "$py_path"; then
      PYTHON_CMD="$py_path"
      return 0
    fi
  fi
  die "Python ${ver} no quedó disponible tras la instalación."
}

install_python_unix() {
  local ver="$PYTHON_VERSION"
  local tgz="Python-${ver}.tgz"
  local url="https://www.python.org/ftp/python/${ver}/${tgz}"
  local src="$TOOLS_DIR/src"
  local prefix="$TOOLS_DIR/python"
  mkdir -p "$src"

  info "Descargando Python ${ver} (source) desde python.org ..."
  download "$url" "$src/$tgz"

  info "Compilando Python ${ver} (esto puede tardar unos minutos) ..."
  rm -rf "$src/Python-${ver}"
  tar -xzf "$src/$tgz" -C "$src"
  (cd "$src/Python-${ver}" && ./configure --prefix="$prefix" --enable-optimizations >/dev/null && make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)" >/dev/null && make install >/dev/null) \
    || die "Falló la compilación de Python ${ver}. En Linux/Mac instalá las dependencias de build (build-essential, libssl-dev, zlib1g-dev, libffi-dev, etc.) o instalá Python ${ver} con tu gestor de paquetes."

  PYTHON_CMD="$prefix/bin/python${PYTHON_MM}"
  [ -x "$PYTHON_CMD" ] || PYTHON_CMD="$prefix/bin/python3"
}

ensure_python() {
  info "Verificando Python (requiere ${PYTHON_MM}.x) ..."
  if locate_python; then
    local ver
    ver="$("$PYTHON_CMD" -c 'import sys; print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null || true)"
    success "Python ${ver} encontrado: $PYTHON_CMD"
  else
    warn "Python ${PYTHON_MM}.x no está instalado. Se instalará ${PYTHON_VERSION}."
    if [ "$PLATFORM" = "windows" ]; then
      install_python_windows
    else
      install_python_unix
    fi
    local ver
    ver="$("$PYTHON_CMD" -c 'import sys; print("%d.%d.%d"%sys.version_info[:3])' 2>/dev/null || true)"
    success "Python ${ver} instalado: $PYTHON_CMD"
  fi

  # Asegurar pip
  if ! "$PYTHON_CMD" -m pip --version >/dev/null 2>&1; then
    info "Instalando pip..."
    "$PYTHON_CMD" -m ensurepip --upgrade >/dev/null 2>&1 || true
  fi
  "$PYTHON_CMD" -m pip --version >/dev/null 2>&1 || die "pip no está disponible en $PYTHON_CMD"

  # PATH para esta sesión + persistencia
  if [ "$PLATFORM" = "windows" ]; then
    local py_dir py_scripts
    py_dir="$(cd "$(dirname "$PYTHON_CMD")" && pwd)"
    py_scripts="$py_dir/Scripts"
    prepend_path "$py_scripts"
    prepend_path "$py_dir"
    persist_path "$(win_to_posix "$py_dir")" "Python"
    persist_path "$(win_to_posix "$py_scripts")" "Python Scripts"
  else
    local py_dir
    py_dir="$(cd "$(dirname "$PYTHON_CMD")" && pwd)"
    prepend_path "$py_dir"
    persist_path "$py_dir" "Python"
  fi
}

# --- Node / npm --------------------------------------------------------------
NODE_CMD=""

node_matches() {
  command -v node >/dev/null 2>&1 || return 1
  local ver
  ver="$(node -v 2>/dev/null | tr -d 'v\r')" || true
  [ -n "$ver" ] || return 1
  # misma major o >= la pedida
  local want_major="${NODE_VERSION%%.*}"
  local have_major="${ver%%.*}"
  [ "$have_major" = "$want_major" ] && return 0
  version_gte "$ver" "$NODE_VERSION"
}

locate_node() {
  # Preferir el de Odín (layout versionado: current -> activa; fuente única
  # de runtimes), luego el gestionado por horus.
  local odin_node="$HOME/.odin/tools/node/current"
  if [ "$PLATFORM" = "windows" ]; then
    if [ -x "$odin_node/node.exe" ]; then
      prepend_path "$odin_node"
      export PATH="$odin_node:$PATH"
    fi
  else
    if [ -x "$odin_node/bin/node" ]; then
      prepend_path "$odin_node/bin"
    fi
  fi
  local managed="$TOOLS_DIR/node"
  if [ "$PLATFORM" = "windows" ]; then
    if [ -x "$managed/node.exe" ]; then
      prepend_path "$managed"
      export PATH="$managed:$PATH"
    fi
  else
    if [ -x "$managed/bin/node" ]; then
      prepend_path "$managed/bin"
    fi
  fi
  if node_matches; then
    NODE_CMD="$(command -v node)"
    return 0
  fi
  return 1
}

install_node_windows() {
  local ver="$NODE_VERSION"
  local arch_tag="$ARCH_NORM" # x64 / arm64
  local name="node-v${ver}-win-${arch_tag}"
  local url="https://nodejs.org/dist/v${ver}/${name}.zip"
  local tmp="$TOOLS_DIR/${name}.zip"
  local dest="$TOOLS_DIR/node"

  info "Descargando Node.js ${ver} (${arch_tag}) desde nodejs.org ..."
  rm -f "$tmp" 2>/dev/null || true
  download "$url" "$tmp"

  info "Instalando Node.js ${ver} en $dest ..."
  rm -rf "$TOOLS_DIR/${name}" "$dest"
  if command -v unzip >/dev/null 2>&1; then
    unzip -qo "$tmp" -d "$TOOLS_DIR"
  elif command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "Expand-Archive -Force -Path '$(cygpath -w "$tmp" 2>/dev/null || echo "$tmp")' -DestinationPath '$(cygpath -w "$TOOLS_DIR" 2>/dev/null || echo "$TOOLS_DIR")'"
  else
    die "Necesito 'unzip' o PowerShell para extraer Node.js"
  fi
  mv "$TOOLS_DIR/${name}" "$dest"
  rm -f "$tmp"

  prepend_path "$dest"
  persist_path "$(win_to_posix "$dest")" "Node.js"
}

install_node_unix() {
  local ver="$NODE_VERSION"
  local os_tag="linux"
  [ "$PLATFORM" = "mac" ] && os_tag="darwin"
  local arch_tag="$ARCH_NORM"
  local name="node-v${ver}-${os_tag}-${arch_tag}"
  local url="https://nodejs.org/dist/v${ver}/${name}.tar.xz"
  local tmp="$TOOLS_DIR/${name}.tar.xz"
  local dest="$TOOLS_DIR/node"

  info "Descargando Node.js ${ver} (${os_tag}-${arch_tag}) desde nodejs.org ..."
  download "$url" "$tmp"

  info "Instalando Node.js ${ver} en $dest ..."
  rm -rf "$TOOLS_DIR/${name}" "$dest"
  mkdir -p "$TOOLS_DIR"
  tar -xJf "$tmp" -C "$TOOLS_DIR"
  mv "$TOOLS_DIR/${name}" "$dest"
  rm -f "$tmp"

  prepend_path "$dest/bin"
  persist_path "$dest/bin" "Node.js"
}

ensure_node() {
  info "Verificando Node.js (requiere ${NODE_VERSION%%.*}.x, objetivo ${NODE_VERSION}) ..."
  if locate_node; then
    local ver
    ver="$(node -v 2>/dev/null | tr -d 'v\r')"
    success "Node.js ${ver} encontrado: $NODE_CMD"
  else
    warn "Node.js no está instalado o no cumple la versión. Se instalará ${NODE_VERSION}."
    if [ "$PLATFORM" = "windows" ]; then
      install_node_windows
    else
      install_node_unix
    fi
    hash -r 2>/dev/null || true
    locate_node || die "Node.js ${NODE_VERSION} no quedó disponible tras la instalación."
    success "Node.js $(node -v 2>/dev/null | tr -d 'v\r') instalado: $NODE_CMD"
  fi

  # npm: viene con Node, pero aseguramos la versión requerida.
  ensure_npm
}

ensure_npm() {
  if ! command -v npm >/dev/null 2>&1; then
    die "npm no está disponible aunque Node sí. Reinstalá Node ${NODE_VERSION}."
  fi
  local current
  current="$(npm -v 2>/dev/null | tr -d '\r')"
  if [ "$current" = "$NPM_VERSION" ]; then
    success "npm ${current} (ok)"
    return 0
  fi
  info "Ajustando npm a ${NPM_VERSION} (actual: ${current}) ..."
  if npm install -g "npm@${NPM_VERSION}" >/dev/null 2>&1; then
    hash -r 2>/dev/null || true
    success "npm $(npm -v 2>/dev/null | tr -d '\r') listo"
  else
    warn "No se pudo fijar npm@${NPM_VERSION} (se usará ${current})."
  fi
}

# --- Angular CLI -------------------------------------------------------------
ensure_angular_cli() {
  info "Verificando Angular CLI (${ANGULAR_CLI_VERSION}) ..."
  local current=""
  current="$(npm list -g --depth=0 @angular/cli 2>/dev/null | grep -oE '@angular/cli@[0-9]+\.[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
  if [ "$current" = "$ANGULAR_CLI_VERSION" ]; then
    success "Angular CLI ${current} (ok)"
    return 0
  fi
  if [ -n "$current" ]; then
    info "Angular CLI ${current} difiere del objetivo ${ANGULAR_CLI_VERSION}; se ajustará."
  fi
  info "Instalando Angular CLI @${ANGULAR_CLI_VERSION} ..."
  npm install -g "@angular/cli@${ANGULAR_CLI_VERSION}"
  hash -r 2>/dev/null || true
  local installed=""
  installed="$(npm list -g --depth=0 @angular/cli 2>/dev/null | grep -oE '@angular/cli@[0-9]+\.[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
  if [ "$installed" = "$ANGULAR_CLI_VERSION" ]; then
    success "Angular CLI ${installed} instalado"
  else
    warn "Angular CLI no se pudo confirmar en ${ANGULAR_CLI_VERSION} (detectado: ${installed:-ninguno})."
  fi
}

# --- AWS CLI / Session Manager Plugin ---------------------------------------
# IMPORTANTE: todo a nivel de usuario, SIN permisos de administrador.

aws_cli_works() {
  command -v aws >/dev/null 2>&1 || return 1
  aws --version >/dev/null 2>&1
}

java_works() {
  command -v java >/dev/null 2>&1
}

ensure_java() {
  local required_major="${JAVA_VERSION:-25}"
  info "Verificando Java (requiere ${required_major}+) ..."
  if java_works; then
    local ver
    ver="$(java -version 2>&1 | head -n 1 || true)"
    success "Java encontrado: ${ver}"
    return 0
  fi

  local dest="$TOOLS_DIR/java"
  local api_os api_arch archive ext
  case "$PLATFORM" in
    windows) api_os="windows"; ext="zip" ;;
    mac)     api_os="mac";     ext="tar.gz" ;;
    *)       api_os="linux";   ext="tar.gz" ;;
  esac
  case "$ARCH_NORM" in
    arm64) api_arch="aarch64" ;;
    *)     api_arch="x64" ;;
  esac

  local url="https://api.adoptium.net/v3/binary/latest/${required_major}/ga/${api_os}/${api_arch}/jdk/hotspot/normal/eclipse"
  local tmp="$TOOLS_DIR/java-download.${ext}"
  info "Descargando Java ${required_major} (Temurin, ${api_os}-${api_arch}) ..."
  rm -f "$tmp" 2>/dev/null || true
  download "$url" "$tmp"

  info "Extrayendo Java en $dest ..."
  rm -rf "$dest"
  mkdir -p "$dest"
  if [ "$ext" = "zip" ]; then
    if command -v unzip >/dev/null 2>&1; then
      unzip -qo "$tmp" -d "$dest"
    elif command -v powershell.exe >/dev/null 2>&1; then
      powershell.exe -NoProfile -Command "Expand-Archive -Force -Path '$(cygpath -w "$tmp" 2>/dev/null || echo "$tmp")' -DestinationPath '$(cygpath -w "$dest" 2>/dev/null || echo "$dest")'"
    else
      rm -f "$tmp"
      warn "Necesito 'unzip' o PowerShell para extraer Java."
      return 0
    fi
  else
    tar -xzf "$tmp" -C "$dest"
  fi
  rm -f "$tmp"

  # El archivo extrae un directorio versionado (jdk-25...). Mover su contenido a $dest.
  local inner
  inner="$(find "$dest" -mindepth 1 -maxdepth 1 -type d | head -n 1 || true)"
  if [ -n "$inner" ] && [ -d "$inner/bin" ]; then
    local tmpdir="$TOOLS_DIR/.java-tmp"
    rm -rf "$tmpdir"
    mv "$inner" "$tmpdir"
    rm -rf "$dest"
    mv "$tmpdir" "$dest"
  fi

  local bin_dir="$dest/bin"
  if [ -d "$bin_dir" ]; then
    prepend_path "$bin_dir"
    persist_path "$(win_to_posix "$bin_dir")" "Java"
    # JAVA_HOME para herramientas que lo requieran.
    export JAVA_HOME="$(win_to_posix "$dest")"
    local java_home_line="export JAVA_HOME=\"$(win_to_posix "$dest")\""
    local bashrc="$HOME/.bashrc"
    local marker="# horus: JAVA_HOME"
    if [ -f "$bashrc" ] && grep -qF "$marker" "$bashrc"; then
      true
    else
      {
        echo ""
        echo "$marker"
        echo "$java_home_line"
      } >> "$bashrc"
      success "JAVA_HOME configurado en ~/.bashrc"
    fi
    hash -r 2>/dev/null || true
    if java_works; then
      success "Java listo: $(java -version 2>&1 | head -n 1)"
      mkdir -p "$HORUS_HOME/state" && echo "${required_major}" > "$HORUS_HOME/state/installed_java"
    else
      warn "Java instalado en $dest pero no quedó en PATH. Revisá $bin_dir."
    fi
  else
    warn "No se encontró bin/java dentro de $dest."
  fi
}

ensure_awscli() {
  info "Verificando AWS CLI ..."
  if aws_cli_works; then
    success "AWS CLI encontrado: $(aws --version 2>&1 | head -n 1)"
    return 0
  fi

  # Instalación user-level: usamos el paquete Python 'awscli' (v1) en el Python
  # gestionado. Sin MSI, sin sudo, sin admin. El entrypoint 'aws' queda en el
  # Scripts/bin del Python y ya lo agregamos al PATH.
  info "Instalando AWS CLI (Python, nivel usuario) en el Python gestionado ..."
  local _pip_index="${ODIN_PIP_INDEX_URL-${PIP_INDEX_URL-https://pypi.org/simple}}"
  local -a _pip_idx_args=()
  [ -n "$_pip_index" ] && _pip_idx_args+=(--index-url "$_pip_index")
  if "$PYTHON_CMD" -m pip install --upgrade "${_pip_idx_args[@]}" "awscli>=1.45.0" >/dev/null 2>&1; then
    hash -r 2>/dev/null || true
    if aws_cli_works; then
      success "AWS CLI listo (Python): $(aws --version 2>&1 | head -n 1)"
      mkdir -p "$HORUS_HOME/state" && echo "pip-user" > "$HORUS_HOME/state/installed_awscli_v2"
      return 0
    fi
  fi

  warn "No se pudo instalar AWS CLI por pip ahora; quedará disponible tras 'instalar dependencias' (awscli está en requirements)."
}

session_manager_plugin_works() {
  command -v session-manager-plugin >/dev/null 2>&1
}

ensure_session_manager_plugin() {
  info "Verificando AWS Session Manager Plugin ..."
  if session_manager_plugin_works; then
    success "session-manager-plugin encontrado: $(command -v session-manager-plugin)"
    return 0
  fi

  # Instalación user-level: descargar el paquete zip y extraer en $TOOLS_DIR.
  # Sin instalador, sin sudo, sin admin.
  local dest="$TOOLS_DIR/session-manager-plugin"
  mkdir -p "$dest"

  if [ "$PLATFORM" = "windows" ]; then
    local url="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/windows/SessionManagerPlugin.zip"
    local tmp="$TOOLS_DIR/SessionManagerPlugin.zip"
    info "Descargando Session Manager Plugin (zip, usuario) desde AWS ..."
    rm -f "$tmp" 2>/dev/null || true
    download "$url" "$tmp"
    info "Extrayendo Session Manager Plugin en $dest ..."
    rm -rf "$dest"
    mkdir -p "$dest"
    if command -v unzip >/dev/null 2>&1; then
      unzip -qo "$tmp" -d "$dest"
    elif command -v powershell.exe >/dev/null 2>&1; then
      powershell.exe -NoProfile -Command "Expand-Archive -Force -Path '$(cygpath -w "$tmp" 2>/dev/null || echo "$tmp")' -DestinationPath '$(cygpath -w "$dest" 2>/dev/null || echo "$dest")'"
    else
      rm -f "$tmp"
      warn "Necesito 'unzip' o PowerShell para extraer Session Manager Plugin."
      return 0
    fi
    rm -f "$tmp"
    # Algunos paquetes traen un package.zip interno (contiene bin/session-manager-plugin.exe)
    if [ -f "$dest/package.zip" ]; then
      if command -v unzip >/dev/null 2>&1; then
        unzip -qo "$dest/package.zip" -d "$dest"
      elif command -v powershell.exe >/dev/null 2>&1; then
        powershell.exe -NoProfile -Command "Expand-Archive -Force -Path '$(cygpath -w "$dest/package.zip" 2>/dev/null || echo "$dest/package.zip")' -DestinationPath '$(cygpath -w "$dest" 2>/dev/null || echo "$dest")'"
      fi
    fi
    # El zip trae bin/session-manager-plugin.exe
    local p
    for p in "$dest/bin" "$dest" "$dest/SessionManagerPlugin/bin"; do
      if [ -x "$p/session-manager-plugin.exe" ] || [ -f "$p/session-manager-plugin.exe" ]; then
        prepend_path "$p"
        persist_path "$(win_to_posix "$p")" "Session Manager Plugin"
        break
      fi
    done
  elif [ "$PLATFORM" = "mac" ]; then
    local arch_tag="mac_arm64"
    [ "$ARCH_NORM" = "x64" ] && arch_tag="mac"
    local url="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/${arch_tag}/sessionmanager-bundle.zip"
    local tmp="$TOOLS_DIR/sessionmanager-bundle.zip"
    info "Descargando Session Manager Plugin (zip, usuario) desde AWS ..."
    rm -f "$tmp" 2>/dev/null || true
    download "$url" "$tmp"
    rm -rf "$dest" "$TOOLS_DIR/sessionmanager-bundle"
    unzip -qo "$tmp" -d "$TOOLS_DIR" >/dev/null
    rm -f "$tmp"
    if [ -d "$TOOLS_DIR/sessionmanager-bundle" ]; then
      # bundle trae bin/session-manager-plugin
      mkdir -p "$dest/bin"
      cp -f "$TOOLS_DIR/sessionmanager-bundle/bin/"* "$dest/bin/" 2>/dev/null || true
      rm -rf "$TOOLS_DIR/sessionmanager-bundle"
    fi
    prepend_path "$dest/bin"
    persist_path "$dest/bin" "Session Manager Plugin"
  else
    local arch_tag="64bit"
    [ "$ARCH_NORM" = "arm64" ] && arch_tag="arm64"
    local url="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_${arch_tag}/session-manager-plugin"
    # También hay bundle zip; preferimos binario directo si existe, sino bundle.
    local bin_url="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/linux_${arch_tag}/session-manager-plugin"
    mkdir -p "$dest/bin"
    info "Descargando Session Manager Plugin (binario, usuario) desde AWS ..."
    if download "$bin_url" "$dest/bin/session-manager-plugin" 2>/dev/null; then
      chmod +x "$dest/bin/session-manager-plugin"
    else
      local url2="https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_${arch_tag}/sessionmanager-bundle.zip"
      local tmp="$TOOLS_DIR/sessionmanager-bundle.zip"
      download "$url2" "$tmp"
      rm -rf "$TOOLS_DIR/sessionmanager-bundle"
      unzip -qo "$tmp" -d "$TOOLS_DIR" >/dev/null
      rm -f "$tmp"
      cp -f "$TOOLS_DIR/sessionmanager-bundle/bin/"* "$dest/bin/" 2>/dev/null || true
      rm -rf "$TOOLS_DIR/sessionmanager-bundle"
      chmod +x "$dest/bin/"* 2>/dev/null || true
    fi
    prepend_path "$dest/bin"
    persist_path "$dest/bin" "Session Manager Plugin"
  fi

  hash -r 2>/dev/null || true
  if session_manager_plugin_works; then
    success "session-manager-plugin listo: $(command -v session-manager-plugin)"
    mkdir -p "$HORUS_HOME/state" && echo "user-local" > "$HORUS_HOME/state/installed_session_manager_plugin"
  else
    warn "session-manager-plugin no quedó en PATH. Si usás túneles SSM, revisá $dest."
  fi
}

# --- Kafka (server + UI) -----------------------------------------------------
# Misma lógica que horus_library.adapters.kafka.setup, pero en bash para que
# la instalación no dependa de comandos internos de la app.

kafka_configured_path() {
  # Install location for Kafka binaries/tools. Defaults to the standardized
  # horus tools dir (~/.horus/tools/kafka), same as Python/Node.
  # KAFKA_PATH can override the install location (env or config).
  local base=""
  if [ -f "$REPO_DIR/backend/config/env.base" ]; then
    base="$REPO_DIR/backend/config/env.base"
  elif [ -f "$REPO_DIR/backend/config/env.base.example" ]; then
    base="$REPO_DIR/backend/config/env.base.example"
  fi
  local p="${KAFKA_PATH:-}"
  [ -z "$p" ] && [ -n "$base" ] && p="$(read_env_key KAFKA_PATH "$base" || true)"
  if [ -n "$p" ]; then
    # Soporta rutas estilo Git Bash (/c/...) en Windows.
    if [ "$PLATFORM" = "windows" ]; then
      case "$p" in
        /[a-zA-Z]/*) p="$(echo "$p" | sed -E 's#^/([a-zA-Z])/#\U\1:/#')" ;;
      esac
    fi
    printf '%s' "$p"
  else
    printf '%s' "$TOOLS_DIR/kafka"
  fi
}

kafka_project_config_dir() {
  printf '%s' "$REPO_DIR/devkit/kafka/config"
}

ensure_kafka() {
  info "Verificando Kafka (server + UI) ..."
  local kafka_base kafka_core kafka_ui project_config
  kafka_base="$(kafka_configured_path)"
  kafka_core="$kafka_base/kafka-core"
  kafka_ui="$kafka_base/kafka-ui"
  project_config="$(kafka_project_config_dir)"

  local kafka_version="${KAFKA_VERSION:-4.3.1}"
  local scala_version="${KAFKA_SCALA_VERSION:-2.13}"
  local kafdrop_version="${KAFDROP_VERSION:-4.2.0}"
  local kafka_url="https://downloads.apache.org/kafka/${kafka_version}/kafka_${scala_version}-${kafka_version}.tgz"
  local kafdrop_url="https://github.com/obsidiandynamics/kafdrop/releases/download/${kafdrop_version}/kafdrop-${kafdrop_version}.jar"

  mkdir -p "$kafka_base"

  # Configs del proyecto (source of truth) — se quedan en el repo/devkit.
  mkdir -p "$project_config/server" "$project_config/ui"
  if [ ! -f "$project_config/server/server.properties" ]; then
    cat > "$project_config/server/server.properties" <<'EOF'
# Kafka Server (KRaft Mode)
# See: https://kafka.apache.org/documentation/#configuration
EOF
    success "  Creado devkit/kafka/config/server/server.properties"
  fi
  if [ ! -f "$project_config/ui/config.yml" ]; then
    cat > "$project_config/ui/config.yml" <<'EOF'
# Kafdrop UI — works out of the box
# See: https://github.com/obsidiandynamics/kafdrop#configuration
EOF
    success "  Creado devkit/kafka/config/ui/config.yml"
  fi

  # Kafka server
  if [ -f "$kafka_core/bin/kafka-server-start.sh" ]; then
    success "  Kafka server OK (${kafka_version})"
  else
    info "  Kafka server no encontrado — instalando ${kafka_version}..."
    local tgz="$kafka_base/kafka_${scala_version}-${kafka_version}.tgz"
    local extracted="$kafka_base/kafka_${scala_version}-${kafka_version}"
    rm -f "$tgz"
    download "$kafka_url" "$tgz"
    info "  Extrayendo Kafka..."
    rm -rf "$extracted"
    # Usar rutas relativas dentro del dir: en Windows/MSYS, un path con "C:/"
    # hace que GNU tar lo interprete como host remoto (sintaxis host:path).
    (cd "$kafka_base" && tar -xzf "kafka_${scala_version}-${kafka_version}.tgz")
    if [ -d "$extracted" ]; then
      rm -rf "$kafka_core"
      mv "$extracted" "$kafka_core"
    fi
    rm -f "$tgz"

    # kraft config esperado por el servicio
    mkdir -p "$kafka_core/config/kraft"
    if [ -f "$kafka_core/config/server.properties" ] && [ ! -f "$kafka_core/config/kraft/server.properties" ]; then
      cp "$kafka_core/config/server.properties" "$kafka_core/config/kraft/server.properties"
    fi
    success "  Kafka server instalado"
  fi

  # Kafdrop UI
  mkdir -p "$kafka_ui"
  if [ -f "$kafka_ui/main.jar" ]; then
    success "  Kafdrop UI OK (${kafdrop_version})"
  else
    info "  Kafdrop UI no encontrado — instalando ${kafdrop_version}..."
    rm -f "$kafka_ui/main.jar"
    download "$kafdrop_url" "$kafka_ui/main.jar"
    success "  Kafdrop UI instalado"
  fi
}

# --- Instalación binaria (self-contained) -----------------------------------
HORUS_RELEASE_REPO="${HORUS_RELEASE_REPO:-x-aolivares/horus-backend-devtool}"

install_horus_binary() {
  info "[backend] Intentando instalar Horus binario (self-contained)..."
  local os arch asset url tmp bin_dir
  case "$PLATFORM" in
    windows) os="windows" ;;
    mac) os="macos" ;;
    linux) os="linux" ;;
    *) os="linux" ;;
  esac
  case "$ARCH_NORM" in
    x64) arch="x64" ;;
    arm64) arch="arm64" ;;
    *) arch="x64" ;;
  esac
  asset="horus-${os}-${arch}"
  [ "$PLATFORM" = "windows" ] && asset="${asset}.exe"

  url="https://github.com/${HORUS_RELEASE_REPO}/releases/latest/download/${asset}"
  tmp="$(mktemp 2>/dev/null || mktemp -t horus-bin)"
  info "[backend] Descargando $url"
  if ! curl -fsSL --ssl-no-revoke "$url" -o "$tmp"; then
    warn "[backend] No se encontró binario precompilado ($asset). Se usará fallback pip."
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi

  bin_dir="$HORUS_HOME/bin"
  mkdir -p "$bin_dir"
  if [ "$PLATFORM" = "windows" ]; then
    mv "$tmp" "$bin_dir/horus.exe"
  else
    mv "$tmp" "$bin_dir/horus"
    chmod +x "$bin_dir/horus"
  fi
  prepend_path "$bin_dir"
  persist_path "$(win_to_posix "$bin_dir")" "Horus"
  success "[backend] Horus binario instalado en $bin_dir"
  return 0
}

install_web_dist_release() {
  local url tmp web_dir
  url="https://github.com/${HORUS_RELEASE_REPO}/releases/latest/download/horus-web-dist.zip"
  web_dir="$HORUS_HOME/web"
  tmp="$(mktemp 2>/dev/null || mktemp -t horus-web).zip"
  info "[frontend] Descargando web dist desde release..."
  if ! curl -fsSL --ssl-no-revoke "$url" -o "$tmp"; then
    warn "[frontend] No se encontró horus-web-dist.zip en release."
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  mkdir -p "$web_dir"
  rm -rf "$web_dir"/*
  if command -v unzip >/dev/null 2>&1; then
    unzip -qo "$tmp" -d "$web_dir/_tmp"
  else
    "$PYTHON_CMD" -m zipfile -e "$tmp" "$web_dir/_tmp" 2>/dev/null || { warn "[frontend] No se pudo extraer web dist"; rm -f "$tmp"; return 1; }
  fi
  # zip contains browser/...
  if [ -d "$web_dir/_tmp/browser" ]; then
    cp -r "$web_dir/_tmp/browser"/* "$web_dir"/
  else
    cp -r "$web_dir/_tmp"/* "$web_dir"/
  fi
  rm -rf "$web_dir/_tmp" "$tmp"
  success "[frontend] Web dist instalado en $web_dir"
}

# --- Dependencias del proyecto -----------------------------------------------
install_backend_deps() {
  if [ "$PACKAGED_MODE" = "1" ]; then
    # Camino preferido: binario self-contained (no depende de Python del usuario)
    if install_horus_binary; then
      install_web_dist_release || warn "[frontend] Web dist no descargada (se puede instalar luego)."
      export HORUS_BIN_ONLY=1
      return 0
    fi

    info "[backend] Fallback: instalando el comando horus (empaquetado pip) con $PYTHON_CMD ..."
    local _pip_index="${ODIN_PIP_INDEX_URL-${PIP_INDEX_URL-https://pypi.org/simple}}"
    export PIP_INDEX_URL="$_pip_index"
    unset PIP_EXTRA_INDEX_URL PIP_NO_INDEX 2>/dev/null || true
    local pip_index_args=()
    [ -n "$_pip_index" ] && pip_index_args+=(--index-url "$_pip_index")
    # Asegurar pip (algunos entornos de Odin/Python vienen sin pip)
    if ! "$PYTHON_CMD" -m pip --version >/dev/null 2>&1; then
      info "[backend] pip no disponible en $PYTHON_CMD; ejecutando ensurepip..."
      "$PYTHON_CMD" -m ensurepip --upgrade >/dev/null 2>&1 || true
    fi
    if ! "$PYTHON_CMD" -m pip --version >/dev/null 2>&1; then
      warn "[backend] pip no disponible. Intentando instalar pip con get-pip.py..."
      local getpip
      getpip="$(mktemp 2>/dev/null || mktemp -t getpip).py"
      if curl -fsSL "https://bootstrap.pypa.io/get-pip.py" -o "$getpip" 2>/dev/null; then
        "$PYTHON_CMD" "$getpip" "${pip_index_args[@]}" >/dev/null 2>&1 || true
      fi
      rm -f "$getpip" 2>/dev/null || true
    fi
    "$PYTHON_CMD" -m pip --version >/dev/null 2>&1 || { warn "[backend] pip no disponible en $PYTHON_CMD"; return 1; }
    "$PYTHON_CMD" -m pip install --upgrade pip "${pip_index_args[@]}" >/dev/null 2>&1 || warn "No se pudo actualizar pip (continuando)."
    if "$PYTHON_CMD" -m pip install "${pip_index_args[@]}" --force-reinstall --upgrade --no-cache-dir "$HORUS_GIT_URL"; then
      success "[backend] Comando horus instalado (empaquetado)."
      return 0
    fi
    warn "[backend] Falló la instalación empaquetada. Si necesitás el front en desarrollo, cloná el repo y corré install.sh desde adentro."
    return 1
  fi
  info "[backend] Instalando paquete (editable) con $PYTHON_CMD ..."
  # Política por defecto: PyPI público. Evita índices corporativos (JFrog) que
  # pueden servir artefactos corruptos (ej. setuptools con hash 0 bytes).
  local _pip_index="${ODIN_PIP_INDEX_URL-${PIP_INDEX_URL-https://pypi.org/simple}}"
  export PIP_INDEX_URL="$_pip_index"
  unset PIP_EXTRA_INDEX_URL PIP_NO_INDEX 2>/dev/null || true

  local pip_index_args=()
  [ -n "$_pip_index" ] && pip_index_args+=(--index-url "$_pip_index")

  # Asegurar pip (algunos entornos de Odin/Python vienen sin pip)
  if ! "$PYTHON_CMD" -m pip --version >/dev/null 2>&1; then
    info "[backend] pip no disponible en $PYTHON_CMD; ejecutando ensurepip..."
    "$PYTHON_CMD" -m ensurepip --upgrade >/dev/null 2>&1 || true
  fi
  if ! "$PYTHON_CMD" -m pip --version >/dev/null 2>&1; then
    warn "[backend] pip no disponible. Intentando instalar pip con get-pip.py..."
    local getpip
    getpip="$(mktemp 2>/dev/null || mktemp -t getpip).py"
    if curl -fsSL "https://bootstrap.pypa.io/get-pip.py" -o "$getpip" 2>/dev/null; then
      "$PYTHON_CMD" "$getpip" "${pip_index_args[@]}" >/dev/null 2>&1 || true
    fi
    rm -f "$getpip" 2>/dev/null || true
  fi
  "$PYTHON_CMD" -m pip --version >/dev/null 2>&1 || { warn "[backend] pip no disponible en $PYTHON_CMD"; return 1; }

  "$PYTHON_CMD" -m pip install --upgrade pip "${pip_index_args[@]}" >/dev/null 2>&1 || warn "No se pudo actualizar pip (continuando)."
  "$PYTHON_CMD" -m pip install "${pip_index_args[@]}" "setuptools>=68" wheel >/dev/null 2>&1 || true

  # build isolation re-descarga setuptools; desactivado porque ya lo preinstalamos
  # desde el índice controlado.
  if "$PYTHON_CMD" -m pip install "${pip_index_args[@]}" -e "$REPO_DIR" --no-build-isolation; then
    success "[backend] Dependencias Python instaladas."
    return 0
  fi

  warn "[backend] Falló la instalación editable. Reintentando con build isolation..."
  if "$PYTHON_CMD" -m pip install "${pip_index_args[@]}" -e "$REPO_DIR"; then
    success "[backend] Dependencias Python instaladas."
    return 0
  fi

  warn "[backend] Falló la instalación. Si el error es hash mismatch de setuptools, ejecuta:"
  warn "  $PYTHON_CMD -m pip install --index-url ${_pip_index:-https://pypi.org/simple} 'setuptools>=68' wheel"
  warn "  $PYTHON_CMD -m pip install -e '$REPO_DIR' --index-url ${_pip_index:-https://pypi.org/simple} --no-build-isolation"
  return 1
}

resolve_frontend_dir() {
  # Fuente de verdad: repo horus-frontend-devtool (separado). No hay carpeta frontend/ en backend.
  local candidates=(
    "${HORUS_FRONTEND_DIR:-}"
    "${REPO_DIR:+$REPO_DIR/../horus-frontend}"
    "${REPO_DIR:+$REPO_DIR/../horus-frontend-devtool}"
  )
  local c
  for c in "${candidates[@]}"; do
    [ -n "$c" ] || continue
    if [ -f "$c/package.json" ]; then
      echo "$c"; return 0
    fi
  done
  return 1
}

build_frontend_static() {
  # Construye el frontend y lo copia al destino web de Horus (~/.horus/web).
  # horus web sirve este directorio (desacoplado del paquete backend).
  local frontend="$1"
  local web_dir="$HORUS_HOME/web"
  if ! command -v npm >/dev/null 2>&1; then
    warn "[frontend] npm no disponible; no se puede construir frontend."
    return 1
  fi
  info "[frontend] Instalando dependencias (npm ci/install) ..."
  (cd "$frontend" && (npm ci 2>/dev/null || npm install))
  info "[frontend] Construyendo frontend (npm run build) ..."
  (cd "$frontend" && npm run build)
  local dist="$frontend/dist/browser"
  [ -d "$dist" ] || { warn "[frontend] No se encontró dist/browser tras build."; return 1; }
  mkdir -p "$web_dir"
  rm -rf "$web_dir"/*
  cp -r "$dist"/* "$web_dir"/
  success "[frontend] Build web instalado en $web_dir"
}

install_frontend_deps() {
  if [ "${HORUS_BIN_ONLY:-0}" = "1" ]; then
    info "[frontend] Binario self-contained instalado; web dist ya gestionada."
    return 0
  fi
  local frontend
  frontend="$(resolve_frontend_dir || true)"

  # Modo empaquetado (curl|bash, sin checkout): clonar frontend y construir.
  if [ -z "$frontend" ] && [ "$PACKAGED_MODE" = "1" ]; then
    if command -v git >/dev/null 2>&1; then
      local tmp
      tmp="$(mktemp -d 2>/dev/null || mktemp -d -t horus-frontend)"
      info "[frontend] Descargando frontend desde $FRONTEND_REPO_URL ..."
      if git clone --depth 1 "$FRONTEND_REPO_URL" "$tmp/horus-frontend" >/dev/null 2>&1; then
        frontend="$tmp/horus-frontend"
      else
        warn "[frontend] No se pudo clonar frontend repo. Se usará static empaquetado si existe."
        rm -rf "$tmp" 2>/dev/null || true
        return 0
      fi
      # build y limpiar
      if build_frontend_static "$frontend"; then
        rm -rf "$tmp" 2>/dev/null || true
        return 0
      else
        warn "[frontend] No se pudo construir frontend (se mantiene static existente)."
        rm -rf "$tmp" 2>/dev/null || true
        return 0
      fi
    else
      warn "[frontend] git no disponible; no se puede descargar frontend. Se usará static empaquetado si existe."
      return 0
    fi
  fi

  if [ -z "$frontend" ]; then
    warn "[frontend] No se encontró repo frontend (horus-frontend-devtool). Omite build web; se usará static existente si está."
    return 0
  fi
  info "[frontend] Usando frontend: $frontend"
  build_frontend_static "$frontend" || warn "[frontend] No se pudo construir frontend (se mantiene static existente)."
}

ensure_horus_on_path() {
  # El entry point `horus` queda en el Scripts/bin del Python usado.
  local scripts_dir
  if [ "$PLATFORM" = "windows" ]; then
    scripts_dir="$("$PYTHON_CMD" -c "import sys, pathlib; print(pathlib.Path(sys.executable).parent / 'Scripts')")"
  else
    scripts_dir="$("$PYTHON_CMD" -c "import sys, pathlib; p=pathlib.Path(sys.executable).parent; print(p if p.name!='bin' else p)")"
  fi
  local scripts_posix
  scripts_posix="$(win_to_posix "$scripts_dir")"
  prepend_path "$scripts_posix"
  prepend_path "$scripts_dir"
  # Sin persistir: este Scripts es el del Python de Odín y Odín ya lo
  # persistió (Git Bash + PATH de Usuario de Windows) al instalar Python.
  # Horus no duplica esa propiedad ni con bloque `# horus:` ni en Windows.

  # Shim ~/.local/bin por conveniencia en Unix
  if [ "$PLATFORM" != "windows" ]; then
    mkdir -p "$HOME/.local/bin"
    prepend_path "$HOME/.local/bin"
  fi
}

verify() {
  info "Verificando instalación ..."
  local ok=1
  if command -v horus >/dev/null 2>&1; then
    success "horus: $(command -v horus)"
  else
    warn "horus no está en PATH todavía en esta sesión."
    ok=0
  fi
  if command -v node >/dev/null 2>&1; then
    success "node: $(node -v 2>/dev/null | tr -d '\r')"
  else
    warn "node no está en PATH"; ok=0
  fi
  if command -v npm >/dev/null 2>&1; then
    success "npm: $(npm -v 2>/dev/null | tr -d '\r')"
  else
    warn "npm no está en PATH"; ok=0
  fi
  if command -v java >/dev/null 2>&1; then
    success "java: $(java -version 2>&1 | head -n 1 | tr -d '\r')"
  else
    warn "java no está en PATH"; ok=0
  fi
  if command -v mvn >/dev/null 2>&1; then
    success "mvn: $(mvn -v 2>/dev/null | head -n 1 | tr -d '\r')"
  else
    warn "mvn no está en PATH (los builds Java lo necesitan)"; ok=0
  fi
  if command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
    success "python: $(command -v python3 2>/dev/null || command -v python)"
  else
    warn "python no está en PATH en esta sesión"
  fi
  return $ok
}

# --- Odin (source of truth for runtimes) ------------------------------------
ODIN_INSTALL_URL="${ODIN_INSTALL_URL:-https://raw.githubusercontent.com/x-aolivares/odin-devtool/master/install.sh}"

ensure_via_odin() {
  local service="horus-devtool"
  local needs="python,node,npm,angular,java,maven,awscli,session-manager,kafka"
  info "Asegurando runtimes via Odin (source of truth) ..."
  info "  servicio: $service"
  info "  needs:    $needs"
  local -a _auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then _auth=(-H "Authorization: Bearer $GITHUB_TOKEN");
  elif [ -n "${GH_TOKEN:-}" ]; then _auth=(-H "Authorization: Bearer $GH_TOKEN"); fi
  if bash <(curl -fsSL --ssl-no-revoke "${_auth[@]}" "$ODIN_INSTALL_URL") --service "$service" --need "$needs"; then
    success "Runtimes asegurados por Odin."
  else
    warn "Odin terminó con errores parciales; se continúa con la instalación del proyecto (revisá arriba)."
  fi

  # Odin corre como proceso hijo: su PATH no llega a esta shell. Agregar los
  # binarios de Odin acá para que install_frontend_deps/verify encuentren
  # npm/node/java (mismo problema que resolvemos abajo para PYTHON_CMD).
  # Maven va en $needs como el resto: lo instala Odin (capacidad `maven`,
  # versión en su toolchain.env) y acá solo se activa/persiste su bin.
  local odin_pair odin_dir odin_label
  local -a odin_pairs=(
    "$HOME/.odin/tools/node/current|Odin Node"
    "$HOME/.odin/tools/node/current/bin|Odin Node bin"
    "$HOME/.odin/tools/node|Odin Node raiz"
    "$HOME/.odin/tools/node/bin|Odin Node bin raiz"
    "$HOME/.odin/tools/python/current|Odin Python actual"
    "$HOME/.odin/tools/python/current/Scripts|Odin Python Scripts actual"
    "$HOME/.odin/tools/python/current/bin|Odin Python bin actual"
    "$HOME/.odin/tools/python|Odin Python"
    "$HOME/.odin/tools/python/Scripts|Odin Python Scripts"
    "$HOME/.odin/tools/python/bin|Odin Python bin"
    "$HOME/.odin/tools/java/current/bin|Odin Java actual"
    "$HOME/.odin/tools/java/bin|Odin Java"
    "$HOME/.odin/tools/session-manager-plugin/bin|Odin Session Manager Plugin"
    "$HOME/.odin/tools/kafka/current/kafka-core/bin|Odin Kafka actual"
    "$HOME/.odin/tools/kafka/kafka-core/bin|Odin Kafka"
    "$HOME/.odin/tools/maven/current/bin|Odin Maven actual"
    "$HOME/.odin/tools/maven/bin|Odin Maven"
  )
  for odin_pair in "${odin_pairs[@]}"; do
    odin_dir="${odin_pair%%|*}"
    odin_label="${odin_pair##*|}"
    prepend_path "$odin_dir"
    # Odín es la única verdad del PATH de sus dependencias: Horus NO persiste
    # estos directorios ni en ~/.bashrc (`# horus:`) ni en el PATH de Usuario
    # de Windows. Antes lo hacía (con append), duplicaba la propiedad del PATH
    # y dejaba entradas `.odin` que el uninstall de Horus luego trataba de
    # limpiar. Odín ya persistió al instalar (Git Bash + Windows/PowerShell);
    # acá basta dejarlo en el PATH de esta sesión.
    :
  done
  # JAVA_HOME de Odin tampoco llega a esta shell (lo usa Maven, p. ej.).
  if [ -z "${JAVA_HOME:-}" ] && [ -d "$HOME/.odin/tools/java/bin" ]; then
    export JAVA_HOME="$HOME/.odin/tools/java"
    persist_env_var JAVA_HOME "$HOME/.odin/tools/java" "JAVA_HOME"
  fi
  hash -r 2>/dev/null || true

  # Re-resolver python después de Odin (puede haberlo instalado en ~/.odin/tools).
  # Layout versionado de Odín: la ruta estable es tools/python/current
  # (apunta a la versión activa); la ruta plana vieja ya no existe, y caer al
  # `python3` del PATH puede agarrar el stub de Microsoft Store (no corre).
  PYTHON_CMD=""
  if [ -n "${PYTHON_BIN:-}" ]; then
    PYTHON_CMD="$PYTHON_BIN"
  elif [ "$PLATFORM" = "windows" ] && [ -x "$TOOLS_DIR/python/python.exe" ]; then
    PYTHON_CMD="$TOOLS_DIR/python/python.exe"
  elif [ -x "$HOME/.odin/tools/python/current/python.exe" ]; then
    PYTHON_CMD="$HOME/.odin/tools/python/current/python.exe"
  elif [ -x "$HOME/.odin/tools/python/python.exe" ]; then
    PYTHON_CMD="$HOME/.odin/tools/python/python.exe"
  elif [ -x "$HOME/.odin/tools/python/current/bin/python3" ]; then
    PYTHON_CMD="$HOME/.odin/tools/python/current/bin/python3"
  elif [ -x "$HOME/.odin/tools/python/bin/python3" ]; then
    PYTHON_CMD="$HOME/.odin/tools/python/bin/python3"
  elif command -v python3 >/dev/null 2>&1 && python3 -V >/dev/null 2>&1; then
    PYTHON_CMD="$(command -v python3)"
  elif command -v python >/dev/null 2>&1 && python -V >/dev/null 2>&1; then
    PYTHON_CMD="$(command -v python)"
  fi
}

# --- Main --------------------------------------------------------------------
main() {
  printf '\n%s=== horus-devtool bootstrap (%s/%s) ===%s\n\n' "$C_CYAN" "$PLATFORM" "$ARCH_NORM" "$C_RESET"

  resolve_repo
  if [ "$PACKAGED_MODE" = "1" ]; then
    info "Modo empaquetado (one-liner): se instala solo el comando horus, sin clon."
  else
    info "Repo: $REPO_DIR"
    cd "$REPO_DIR"
    # Registrar la ruta en el registro único de Odín (odin open horus).
    # Canónico: ~/.odin/state/deps/repos/horus.path (el legacy state/repos/
    # se escribe también por compat con Odín viejo). Best-effort:
    # si ~/.odin no es escribible, no debe frenar la instalación de Horus.
    mkdir -p "$HOME/.odin/state/deps/repos" "$HOME/.odin/state/repos" 2>/dev/null && printf '%s\n' "$REPO_DIR" > "$HOME/.odin/state/deps/repos/horus.path" 2>/dev/null && printf '%s\n' "$REPO_DIR" > "$HOME/.odin/state/repos/horus.path" 2>/dev/null || true
  fi

  load_versions
  info "Versiones objetivo (proyecto): Python ${PYTHON_VERSION} | Node ${NODE_VERSION} | npm ${NPM_VERSION} | Angular CLI ${ANGULAR_CLI_VERSION} | Maven: el de Odin (toolchain.env)"
  info "Runtimes los gestiona Odin (source of truth): $ODIN_INSTALL_URL"
  echo

  # 1) Runtimes/herramientas (delegado a Odin)
  ensure_via_odin
  echo

  # 2) Bootstrap del paquete (proyecto)
  install_backend_deps
  echo
  install_frontend_deps
  echo
  ensure_horus_on_path
  echo

  # 3) Config/shell (solo validación/creación de env files; sin instalaciones)
  info "Configuración (horus setup: env files / shell integration) ..."
  if command -v horus >/dev/null 2>&1; then
    horus setup || warn "horus setup terminó con advertencias (revisá la salida arriba)."
  else
    "$PYTHON_CMD" -c "from horus_cli.cli import app; app(['setup'], standalone_mode=False)" \
      || warn "horus setup terminó con advertencias (revisá la salida arriba)."
  fi

  echo
  verify || true

  echo
  success "Instalación completa. Todo listo."
  echo

  # Cargar PATH automáticamente: si la terminal es interactiva (stdin+stdout
  # son TTY), reemplazamos este proceso por una shell nueva que hereda el PATH
  # que ya exportamos en esta sesión (y ~/.bashrc ya quedó persistido para las
  # próximas). Funciona con `bash install.sh` y con `bash <(curl ...)`.
  # NO aplica a `curl ... | bash` (stdin es pipe).
  if [ -t 0 ] && [ -t 1 ] && [ -z "${HORUS_NO_RELOAD:-}" ]; then
    info "Abriendo una nueva shell con el PATH actualizado..."
    exec "${SHELL:-bash}" -i
  fi

  echo "Siguientes pasos:"
  echo "  source ~/.bashrc          # cargar PATH en esta terminal"
  echo "  horus                     # usar la herramienta"
  echo
  echo "Tip: para compartir este instalador:"
  echo "  bash <(curl -fsSL --ssl-no-revoke ${REPO_URL%.git}/raw/master/install.sh)"
}

main "$@"
