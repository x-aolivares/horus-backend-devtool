#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# uninstall.sh — Desinstalador de horus-devtool.
#
# Espejo exacto de install.sh: revierte en orden inverso todo lo que el
# instalador creó/instaló. No toca nada que no haya sido instalado por horus.
#
# Uso (desde el repo):
#   bash uninstall.sh
#
# Uso (one-liner):
#   bash <(curl -fsSL --ssl-no-revoke https://raw.githubusercontent.com/x-aolivares/horus-devtool/master/uninstall.sh)
#
# Variables opcionales:
#   HORUS_INSTALL_DIR  Directorio del repo clonado por el instalador (default: $PWD/horus-devtool)
#   HORUS_HOME         Directorio de datos de horus (default: ~/.horus)
#   HORUS_NO_RELOAD    Si está definido, no abre una shell nueva al final
#   HORUS_PURGE_REPO   Si es "1", también elimina el repo clonado en HORUS_INSTALL_DIR
#                      (solo si fue clonado por el instalador, fuera del cwd)
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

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

# --- Contexto de plataforma (igual que install.sh) ---------------------------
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
# Default: buscar el repo clonado en el directorio actual (donde se ejecutó).
INSTALL_DIR="${HORUS_INSTALL_DIR:-$PWD/horus-devtool}"
LEGACY_INSTALL_DIR="$HOME/horus-devtool"

# --- Localizar el repo (misma lógica que install.sh) -------------------------
resolve_repo() {
  RUNNING_FROM_REPO=0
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
  if [ -f "./pyproject.toml" ] && grep -q 'horus-devtool' ./pyproject.toml 2>/dev/null; then
    REPO_DIR="$(pwd)"
    RUNNING_FROM_REPO=1
    return
  fi
  # Si no estamos dentro del repo, buscar el clon: en el cwd, en el legacy,
  # en el padre del CWD (p. ej. correr desde ~) y en las raíces legadas
  # conocidas de Windows. Solo se acepta si es ESTE repo (remoto horus-devtool).
  local cand
  for cand in "$INSTALL_DIR" "$LEGACY_INSTALL_DIR" "$(dirname "$PWD")/horus-devtool" "/c/Development/tools/horus-devtool" "/c/Development/horus-devtool"; do
    if [ -d "$cand/.git" ] && [ -f "$cand/pyproject.toml" ] && { git -C "$cand" remote get-url origin 2>/dev/null | grep -q 'horus-devtool'; }; then
      REPO_DIR="$cand"
      RUNNING_FROM_REPO=0
      return
    fi
  done
  REPO_DIR=""
  RUNNING_FROM_REPO=0
}

# --- Utilidades (mismo contrato que install.sh) ------------------------------
win_to_posix() {
  local p="${1//\\//}"
  if [[ "$p" =~ ^[A-Za-z]:/ ]]; then
    local drive="${p:0:1}"
    p="/${drive,,}${p:2}"
  fi
  printf '%s' "$p"
}

# Quita $1 del PATH de Usuario de Windows (inverso de persist_windows_user_path).
unpersist_windows_user_path() {
  local posix_dir="$1"
  command -v powershell.exe >/dev/null 2>&1 || return 0
  local win_dir
  win_dir="$(cygpath -w "$posix_dir" 2>/dev/null || printf '%s' "$posix_dir" | sed -E 's#^/([A-Za-z])/#\U\1:\\#; s#/#\\#g')"
  [ -n "$win_dir" ] || return 0
  powershell.exe -NoProfile -Command "
    \$p = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (\$p) {
      \$parts = \$p -split ';' | Where-Object { \$_ -ne '' -and \$_ -ne '$win_dir' }
      [Environment]::SetEnvironmentVariable('Path', (\$parts -join ';'), 'User')
    }
  " >/dev/null 2>&1 || true
}

remove_path_block() {
  # Elimina del ~/.bashrc el bloque que install.sh agregó:
  #   linea en blanco (opcional) + comentario marcador + linea export PATH=...
  # Solo borra si el marcador existe. No toca otras entradas.
  local label="$1"
  local bashrc="$HOME/.bashrc"
  local marker="# horus: ${label}"
  [ -f "$bashrc" ] || return 0
  if ! grep -qF "$marker" "$bashrc"; then
    return 0
  fi

  local tmp
  tmp="$(mktemp "${bashrc}.XXXXXX")"
  # Borra la línea del marcador y la línea export PATH siguiente; también
  # colapsa una línea en blanco previa que el instalador insertó.
  awk -v marker="$marker" '
    BEGIN { skip_next=0; prev_blank=0; blank_line="" }
    {
      if (skip_next) { skip_next=0; next }
      if (index($0, marker) > 0) {
        # descartar línea en blanco anterior (la que insertó el instalador)
        blank_line=""
        prev_blank=0
        skip_next=1
        next
      }
      if (prev_blank) { print blank_line }
      if ($0 == "") { prev_blank=1; blank_line=$0; next }
      prev_blank=0
      print $0
    }
    END { if (prev_blank) print blank_line }
  ' "$bashrc" > "$tmp"

  mv "$tmp" "$bashrc"
  success "PATH eliminado de ~/.bashrc ($label)"
}

remove_path_line_containing() {
  # Elimina líneas export PATH=... que contengan la ruta dada (por si el formato
  # difiere). Solo toca líneas que contengan el marcador horus o la ruta exacta
  # dentro de $TOOLS_DIR.
  local needle="$1"
  local bashrc="$HOME/.bashrc"
  [ -f "$bashrc" ] || return 0
  grep -qF "$needle" "$bashrc" || return 0

  local tmp
  tmp="$(mktemp "${bashrc}.XXXXXX")"
  grep -vF "$needle" "$bashrc" > "$tmp" || true
  mv "$tmp" "$bashrc"
  success "Entrada PATH removida de ~/.bashrc ($needle)"
}

safe_rmdir_if_empty() {
  local dir="$1"
  [ -d "$dir" ] || return 0
  if [ -z "$(ls -A "$dir" 2>/dev/null)" ]; then
    rmdir "$dir"
    success "Directorio vacío eliminado: $dir"
  fi
}

# --- Detección de lo instalado (misma convención que install.sh) -------------
MANAGED_PYTHON_DIR="$TOOLS_DIR/python"
MANAGED_NODE_DIR="$TOOLS_DIR/node"

managed_python_exists() {
  [ -d "$MANAGED_PYTHON_DIR" ]
}

managed_node_exists() {
  [ -d "$MANAGED_NODE_DIR" ]
}

find_python_for_uninstall() {
  # Prioridad: el python gestionado por horus (si aún existe), luego el que
  # tenga horus instalado, luego python3/python del sistema.
  local candidates=()
  if [ "$PLATFORM" = "windows" ]; then
    [ -x "$MANAGED_PYTHON_DIR/python.exe" ] && candidates+=("$MANAGED_PYTHON_DIR/python.exe")
  else
    [ -x "$MANAGED_PYTHON_DIR/bin/python3" ] && candidates+=("$MANAGED_PYTHON_DIR/bin/python3")
    [ -x "$MANAGED_PYTHON_DIR/bin/python" ] && candidates+=("$MANAGED_PYTHON_DIR/bin/python")
  fi
  # Luego el Python de Odín (layout versionado: current/) y por último el PATH.
  if [ "$PLATFORM" = "windows" ]; then
    [ -x "$HOME/.odin/tools/python/current/python.exe" ] && candidates+=("$HOME/.odin/tools/python/current/python.exe")
    [ -x "$HOME/.odin/tools/python/python.exe" ] && candidates+=("$HOME/.odin/tools/python/python.exe")
  else
    [ -x "$HOME/.odin/tools/python/current/bin/python3" ] && candidates+=("$HOME/.odin/tools/python/current/bin/python3")
    [ -x "$HOME/.odin/tools/python/bin/python3" ] && candidates+=("$HOME/.odin/tools/python/bin/python3")
  fi
  candidates+=(python3 python)

  local c
  for c in "${candidates[@]}"; do
    command -v "$c" >/dev/null 2>&1 || continue
    # Si este python puede importar/ver el paquete, es buen candidato.
    if "$c" -m pip show horus-devtool >/dev/null 2>&1; then
      printf '%s' "$c"
      return 0
    fi
  done
  return 1
}

# --- 1) Frontend: node_modules (instalado por install.sh) --------------------
uninstall_frontend_deps() {
  local frontend=""
  if [ -n "$REPO_DIR" ] && [ -d "$REPO_DIR/frontend" ]; then
    frontend="$REPO_DIR/frontend"
  elif [ -d "./frontend" ]; then
    frontend="./frontend"
  fi

  if [ -n "$frontend" ] && [ -d "$frontend/node_modules" ]; then
    info "[frontend] Eliminando node_modules en $frontend/node_modules ..."
    rm -rf "$frontend/node_modules"
    success "[frontend] node_modules eliminado."
  else
    info "[frontend] node_modules no encontrado (nada que hacer)."
  fi
}

# --- 2) Backend: desinstalar paquete pip -------------------------------------
uninstall_backend_deps() {
  # Si el python es el gestionado, basta con borrar el directorio completo
  # (lo hace uninstall_python). Solo desinstalamos vía pip cuando el paquete
  # quedó instalado en un Python del sistema que NO vamos a borrar.
  if managed_python_exists; then
    info "[backend] El paquete fue instalado en el Python gestionado ($MANAGED_PYTHON_DIR); se eliminará junto con ese directorio."
    return 0
  fi

  local py
  py="$(find_python_for_uninstall || true)"
  if [ -z "$py" ]; then
    info "[backend] horus-devtool no está instalado en ningún Python detectable (nada que hacer)."
    return 0
  fi

  info "[backend] Desinstalando horus-devtool del Python de sistema: $py ..."
  if "$py" -m pip uninstall -y horus-devtool >/dev/null 2>&1; then
    success "[backend] Paquete horus-devtool desinstalado."
  else
    warn "[backend] No se pudo desinstalar horus-devtool con $py (puede no estar instalado)."
  fi

  # Limpiar scripts/entrypoints residuales si quedaron
  local scripts_dir
  if [ "$PLATFORM" = "windows" ]; then
    scripts_dir="$("$py" -c "import sys, pathlib; print(pathlib.Path(sys.executable).parent / 'Scripts')" 2>/dev/null || true)"
  else
    scripts_dir="$("$py" -c "import sys, pathlib; p=pathlib.Path(sys.executable).parent; print(p if p.name!='bin' else p)" 2>/dev/null || true)"
  fi
  if [ -n "$scripts_dir" ]; then
    for name in horus horus.exe horus.cmd horus-script.py; do
      if [ -e "$scripts_dir/$name" ]; then
        rm -f "$scripts_dir/$name"
        success "[backend] Entrypoint eliminado: $scripts_dir/$name"
      fi
    done
  fi
}

# --- 3) Angular CLI global ---------------------------------------------------
uninstall_angular_cli() {
  # Si Node es el gestionado, se va con el directorio completo.
  if managed_node_exists; then
    info "[angular] Angular CLI está en el Node gestionado ($MANAGED_NODE_DIR); se eliminará junto con ese directorio."
    return 0
  fi

  # Si usamos un Node de sistema, solo removemos el CLI global si existe.
  if command -v npm >/dev/null 2>&1; then
    if npm list -g --depth=0 @angular/cli >/dev/null 2>&1; then
      info "[angular] Desinstalando @angular/cli global del Node de sistema ..."
      if npm uninstall -g @angular/cli >/dev/null 2>&1; then
        success "[angular] @angular/cli global desinstalado."
      else
        warn "[angular] No se pudo desinstalar @angular/cli global."
      fi
    else
      info "[angular] @angular/cli global no encontrado en Node de sistema (nada que hacer)."
    fi
  else
    info "[angular] npm no disponible; no hay Angular CLI global que remover."
  fi
}

# --- 4) Node gestionado ------------------------------------------------------
uninstall_node() {
  if managed_node_exists; then
    info "[node] Eliminando Node.js gestionado en $MANAGED_NODE_DIR ..."
    rm -rf "$MANAGED_NODE_DIR"
    success "[node] Node.js gestionado eliminado."
  else
    info "[node] No hay Node.js gestionado en $MANAGED_NODE_DIR (nada que hacer)."
  fi
}

# --- 5) Python gestionado ----------------------------------------------------
uninstall_python() {
  if managed_python_exists; then
    info "[python] Eliminando Python gestionado en $MANAGED_PYTHON_DIR ..."
    rm -rf "$MANAGED_PYTHON_DIR"
    success "[python] Python gestionado eliminado."
  else
    info "[python] No hay Python gestionado en $MANAGED_PYTHON_DIR (nada que hacer)."
  fi
}

# --- 6) AWS CLI / Session Manager Plugin -------------------------------------
uninstall_awscli() {
  local marker="$HORUS_HOME/state/installed_awscli_v2"
  if [ ! -f "$marker" ]; then
    info "[aws] AWS CLI no fue instalado por horus (nada que hacer)."
    return 0
  fi
  local mode
  mode="$(cat "$marker" 2>/dev/null || true)"
  info "[aws] Eliminando AWS CLI instalado por horus ($mode) ..."

  if [ "$mode" = "pip-user" ]; then
    # Instalado como paquete Python (user-level). Si el python gestionado se va
    # a borrar, desaparece con él; si es python de sistema, desinstalar paquete.
    if managed_python_exists; then
      info "[aws] AWS CLI (pip) está en el Python gestionado; se eliminará con ese directorio."
    else
      local py
      py="$(find_python_for_uninstall || true)"
      if [ -n "$py" ]; then
        if "$py" -m pip uninstall -y awscli >/dev/null 2>&1; then
          success "[aws] Paquete awscli desinstalado."
        else
          warn "[aws] pip uninstall de awscli falló con $py (¿sin pip?); se limpia el entrypoint residual igual."
          local scripts_dir
          if [ "$PLATFORM" = "windows" ]; then
            scripts_dir="$("$py" -c "import sys, pathlib; print(pathlib.Path(sys.executable).parent / 'Scripts')" 2>/dev/null || true)"
          else
            scripts_dir="$("$py" -c "import sys, pathlib; p=pathlib.Path(sys.executable).parent; print(p if p.name!='bin' else p)" 2>/dev/null || true)"
          fi
          if [ -n "$scripts_dir" ]; then
            for name in aws aws.exe aws.cmd aws-script.py; do
              if [ -e "$scripts_dir/$name" ]; then
                rm -f "$scripts_dir/$name"
                success "[aws] Entrypoint eliminado: $scripts_dir/$name"
              fi
            done
          fi
        fi
      fi
    fi
    rm -f "$marker"
    success "[aws] AWS CLI (pip, usuario) eliminado."
    return 0
  fi

  # Legacy: instalaciones nativas antiguas
  if [ "$mode" = "local" ]; then
    rm -rf "$TOOLS_DIR/aws-cli" "$TOOLS_DIR/aws" "$TOOLS_DIR/bin/aws" "$TOOLS_DIR/bin/aws_completer"
    remove_path_block "AWS CLI"
  fi
  rm -f "$marker"
  success "[aws] AWS CLI eliminado."
}

uninstall_session_manager_plugin() {
  local marker="$HORUS_HOME/state/installed_session_manager_plugin"
  if [ ! -f "$marker" ]; then
    info "[ssm] session-manager-plugin no fue instalado por horus (nada que hacer)."
    return 0
  fi
  local mode
  mode="$(cat "$marker" 2>/dev/null || true)"
  info "[ssm] Eliminando session-manager-plugin instalado por horus ($mode) ..."

  # Instalación user-level actual: $TOOLS_DIR/session-manager-plugin
  if [ -d "$TOOLS_DIR/session-manager-plugin" ]; then
    rm -rf "$TOOLS_DIR/session-manager-plugin"
    success "[ssm] Directorio $TOOLS_DIR/session-manager-plugin eliminado."
  fi

  remove_path_block "Session Manager Plugin"
  rm -f "$marker"
  success "[ssm] session-manager-plugin eliminado."
}

# --- 7) PATH / shell integration en ~/.bashrc -------------------------------
clean_bashrc_path() {
  info "Limpiando entradas de PATH e integración de shell en ~/.bashrc ..."
  # Marcadores exactos que install.sh escribió. Los de Maven son de la época
  # en que Horus lo instalaba directo (hoy lo gestiona Odin: su PATH lo
  # limpia el --release de Odin); quedan por si el bloque viejo está presente.
  remove_path_block "Maven"
  remove_path_block "MAVEN_HOME"
  remove_path_block "Python Scripts (horus)"
  remove_path_block "Session Manager Plugin"
  remove_path_block "Node.js"
  remove_path_block "Python Scripts"
  remove_path_block "Python"

  local bashrc="$HOME/.bashrc"
  [ -f "$bashrc" ] || return 0

  # Integración de shell que agrega `horus setup`: eval "$(horus init bash)"
  if grep -qF 'eval "$(horus init bash)"' "$bashrc" 2>/dev/null; then
    local tmp
    tmp="$(mktemp "${bashrc}.XXXXXX")"
    grep -vF 'eval "$(horus init bash)"' "$bashrc" > "$tmp" || true
    mv "$tmp" "$bashrc"
    success "Shell integration (eval horus init) eliminada de ~/.bashrc"
  fi

  # Limpieza defensiva: cualquier línea residual que apunte dentro de $TOOLS_DIR.
  if grep -qF "$TOOLS_DIR" "$bashrc" 2>/dev/null; then
    local tmp
    tmp="$(mktemp "${bashrc}.XXXXXX")"
    grep -vF "$TOOLS_DIR" "$bashrc" > "$tmp" || true
    mv "$tmp" "$bashrc"
    success "Entradas PATH residuales bajo $TOOLS_DIR eliminadas de ~/.bashrc"
  fi

  # Simétrico a persist_path en install: quitar también del PATH de Usuario.
  if [ "$PLATFORM" = "windows" ]; then
    unpersist_windows_user_path "$TOOLS_DIR/python"
    unpersist_windows_user_path "$TOOLS_DIR/python/Scripts"
    unpersist_windows_user_path "$TOOLS_DIR/node"
    unpersist_windows_user_path "$TOOLS_DIR/java/bin"
    unpersist_windows_user_path "$TOOLS_DIR/session-manager-plugin/bin"
  fi
}

# --- 8) Kafka (descargado/configurado por horus setup) ----------------------
uninstall_kafka() {
  local kafka_dir=""
  if [ -n "${REPO_DIR:-}" ] && [ -d "$REPO_DIR/devkit/kafka" ]; then
    kafka_dir="$REPO_DIR/devkit/kafka"
  elif [ -d "./devkit/kafka" ]; then
    kafka_dir="./devkit/kafka"
  fi
  [ -n "$kafka_dir" ] || { info "[kafka] No se encontró devkit/kafka (nada que hacer)."; return 0; }

  info "[kafka] Limpiando artefactos de Kafka ..."
  local name d
  for name in kafka-core kafka-ui temp-logs; do
    d="$kafka_dir/$name"
    if [ -d "$d" ]; then
      rm -rf "$d"
      success "[kafka] Eliminado: $d"
    fi
  done
}

# --- 9) Limpieza de directorios ---------------------------------------------
cleanup_dirs() {
  info "Limpiando directorios de horus ..."

  # Herramientas gestionadas + estado + logs/tracker (todo lo de ~/.horus)
  if [ -d "$HORUS_HOME" ]; then
    rm -rf "$HORUS_HOME"
    success "Directorio horus eliminado: $HORUS_HOME"
  fi

  # build/ editable residual en el repo (install.sh lo genera via pip install -e)
  if [ -n "$REPO_DIR" ]; then
    for d in "$REPO_DIR/backend/build" "$REPO_DIR/build"; do
      if [ -d "$d" ]; then
        # Solo borrar metadata de build editable conocida, no datos del usuario.
        if [ -d "$d/lib" ] || ls "$d"/*.egg-link >/dev/null 2>&1; then
          rm -rf "$d"
          success "Build editable eliminado: $d"
        fi
      fi
    done
    # egg-info en src dirs (generado por editable install)
    find "$REPO_DIR/backend" -maxdepth 3 -type d -name "*.egg-info" -exec rm -rf {} + 2>/dev/null || true
  fi
}

# --- 10) Repo clonado --------------------------------------------------------
maybe_remove_repo() {
  # Regla:
  # - si se ejecuta DENTRO del repo: NO borrar el código fuente.
  # - si se ejecuta FUERA del repo: borrar el repo clonado por el instalador.
  if [ "${RUNNING_FROM_REPO:-0}" = "1" ]; then
    info "Repo no eliminado (estás dentro del repo)."
    return 0
  fi

  local target="${REPO_DIR:-$INSTALL_DIR}"
  if [ -z "$target" ] || [ ! -d "$target" ]; then
    info "No se detectó repo horus-devtool para eliminar."
    return 0
  fi

  local cwd
  cwd="$(pwd)"
  case "$cwd/" in
    "$target"/*|"$target")
      warn "No se elimina el repo porque es el directorio actual ($target)."
      return 0
      ;;
  esac

  info "Eliminando repo en $target ..."
  rm -rf "$target"
  success "Repo eliminado: $target"
}

# --- Verificación final ------------------------------------------------------
verify_clean() {
  info "Verificando desinstalación ..."
  local leftovers=0

  if [ -d "$MANAGED_PYTHON_DIR" ]; then
    warn "Queda Python gestionado: $MANAGED_PYTHON_DIR"; leftovers=1
  else
    success "Python gestionado: eliminado"
  fi

  if [ -d "$MANAGED_NODE_DIR" ]; then
    warn "Queda Node gestionado: $MANAGED_NODE_DIR"; leftovers=1
  else
    success "Node.js gestionado: eliminado"
  fi

  if [ -n "${REPO_DIR:-}" ] && [ -d "$REPO_DIR/frontend/node_modules" ]; then
    warn "Queda frontend/node_modules: $REPO_DIR/frontend/node_modules"; leftovers=1
  else
    success "frontend/node_modules: eliminado"
  fi

  local bashrc="$HOME/.bashrc"
  if [ -f "$bashrc" ] && grep -qF "# horus:" "$bashrc"; then
    warn "Quedan entradas 'horus' en ~/.bashrc"; leftovers=1
  else
    success "~/.bashrc: sin entradas horus"
  fi

  if [ -f "$bashrc" ] && grep -qF "$TOOLS_DIR" "$bashrc"; then
    warn "Quedan rutas $TOOLS_DIR en ~/.bashrc"; leftovers=1
  else
    success "~/.bashrc: sin rutas de $TOOLS_DIR"
  fi

  if [ -f "$bashrc" ] && grep -qF 'eval "$(horus init bash)"' "$bashrc"; then
    warn "Queda shell integration (eval horus init) en ~/.bashrc"; leftovers=1
  else
    success "~/.bashrc: sin shell integration horus"
  fi

  if [ -d "$HORUS_HOME" ]; then
    warn "Queda directorio $HORUS_HOME"; leftovers=1
  else
    success "~/.horus: eliminado"
  fi

  # Kafka (instalado por horus setup)
  if [ -n "${REPO_DIR:-}" ]; then
    local kd
    for kd in kafka-core kafka-ui temp-logs; do
      if [ -d "$REPO_DIR/devkit/kafka/$kd" ]; then
        warn "Queda $REPO_DIR/devkit/kafka/$kd"; leftovers=1
      fi
    done
  fi

  # horus en PATH (puede ser de otro python de sistema; solo avisamos)
  if command -v horus >/dev/null 2>&1; then
    warn "El comando 'horus' todavía existe en PATH: $(command -v horus)"
    warn "Si proviene de un Python de sistema, se desinstaló el paquete pero queda otro entrypoint en PATH."
    leftovers=1
  else
    success "Comando 'horus': no está en PATH"
  fi

  return $leftovers
}


ODIN_INSTALL_URL="${ODIN_INSTALL_URL:-https://raw.githubusercontent.com/x-aolivares/odin-devtool/master/install.sh}"
release_via_odin() {
  info "Liberando runtimes via Odin (service: horus-devtool) ..."
  local -a _auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then _auth=(-H "Authorization: Bearer $GITHUB_TOKEN");
  elif [ -n "${GH_TOKEN:-}" ]; then _auth=(-H "Authorization: Bearer $GH_TOKEN"); fi
  if bash <(curl -fsSL --ssl-no-revoke "${_auth[@]}" "$ODIN_INSTALL_URL") --service horus-devtool --release; then
    success "Odin procesó la liberación de horus-devtool."
    return 0
  else
    warn "No se pudo liberar via Odin; se continúa con desinstalación local."
    return 1
  fi
}
# --- Main --------------------------------------------------------------------
main() {
  printf '\n%s=== horus-devtool uninstall (%s/%s) ===%s\n\n' "$C_CYAN" "$PLATFORM" "$ARCH_NORM" "$C_RESET"

  resolve_repo
  if [ -n "${REPO_DIR:-}" ]; then
    info "Repo: $REPO_DIR"
  else
    info "Repo: no detectado (se limpiarán herramientas gestionadas y PATH)"
  fi
  info "HORUS_HOME: $HORUS_HOME"
  info "TOOLS_DIR:  $TOOLS_DIR"
  echo

  # Orden inverso al install.sh
  uninstall_frontend_deps
  echo
  uninstall_backend_deps
  echo
  local skip_runtime=0
  if release_via_odin; then
    skip_runtime=1
    info "Runtimes gestionados por Odin: se omite borrado físico local (Odin hace GC por consumidores)."
  fi
  echo
  if [ "$skip_runtime" -eq 0 ]; then
    uninstall_angular_cli
    echo
    uninstall_awscli
    echo
    uninstall_session_manager_plugin
    echo
    uninstall_node
    echo
    uninstall_python
    echo
    uninstall_kafka
  else
    info "Omitiendo borrado físico de runtimes (delegado a Odin)."
  fi
  echo
  clean_bashrc_path
  echo
  cleanup_dirs
  echo
  maybe_remove_repo

  echo
  if verify_clean; then
    success "Desinstalación completa. No quedaron artefactos gestionados por horus."
  else
    warn "Desinstalación terminada con advertencias (revisar arriba)."
  fi

  echo
  # Recargar shell para que el PATH limpio aplique.
  if [ -t 0 ] && [ -t 1 ] && [ -z "${HORUS_NO_RELOAD:-}" ]; then
    info "Abriendo una nueva shell con el PATH limpio..."
    exec "${SHELL:-bash}" -i
  fi

  echo "Siguientes pasos:"
  echo "  source ~/.bashrc          # recargar PATH en esta terminal"
}

main "$@"
