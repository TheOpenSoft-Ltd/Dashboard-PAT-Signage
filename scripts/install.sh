#!/usr/bin/env bash
# PAT Signage (DSM) installer for a sign board (Raspberry Pi OS / Debian).
#
# Installs the pat-sig CLI with pipx, copies the Django project to
# ~/.config/pat-sig/dsm, writes the device .env, creates the database and
# installs the MQTT watchdog timer. The systemd services (backend, kiosk,
# screen stream) are installed afterwards with `pat-sig install`.
#
# The device settings are asked on the terminal (also under `curl | bash`), or
# taken from PAT_SIG_* environment variables for an unattended install; see
# --help.
set -euo pipefail

REPO_OWNER="TheOpenSoft-Ltd"
REPO_NAME="Dashboard-PAT-Signage"

# What to install. By default the current code of a git ref (branch, tag or
# commit; default main). --version installs a published GitHub release asset
# instead: releases are not cut for every change, so "latest" can be far
# behind main.
INSTALL_REF="${INSTALL_REF:-main}"
INSTALL_VERSION="${INSTALL_VERSION:-}"
AUTO_INSTALL="${AUTO_INSTALL:-true}"
INSTALL_WATCHDOG="${INSTALL_WATCHDOG:-true}"
case "${PAT_SIG_NON_INTERACTIVE:-false}" in
  1|true|yes) NON_INTERACTIVE=true ;;
  *) NON_INTERACTIVE=false ;;
esac
# Where interactive answers are read from (overridable for tests).
TTY_DEV="${PAT_SIG_TTY:-/dev/tty}"

OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
DEVICE_TREE_MODEL_FILE="${DEVICE_TREE_MODEL_FILE:-/proc/device-tree/model}"
LIGHTDM_CONF="${LIGHTDM_CONF:-/etc/lightdm/lightdm.conf}"
RUNTIME_ROOT="${PAT_SIG_RUNTIME_ROOT:-/run/user}"

CONFIG_DIR="$HOME/.config/pat-sig"
PROJECT_DEST="$CONFIG_DIR/dsm"
ENV_FILE="$PROJECT_DEST/.env"
INSTALL_SOURCE_FILE="$CONFIG_DIR/install-source"

usage() {
  cat <<USAGE
Usage: install.sh [OPTIONS]

Install PAT Signage (DSM) on a sign board.

By default the current code of the main branch is installed. Use --ref for
another branch, tag or commit, or --version for a published GitHub release.

Options:
  --ref REF              Git branch, tag or commit to install (default: main)
  --version VER          Install the GitHub release VER (e.g. v0.1.0) instead
                         of a git ref; "latest" = the newest published release,
                         which can be far behind main
  --non-interactive      Never prompt; take the device settings from the
                         PAT_SIG_* variables below
  --no-watchdog          Do not install the MQTT watchdog timer
  --no-auto-install      Skip system package / Python / pipx installation
  -h, --help             Show help

Device settings (written to $ENV_FILE). Asked on the terminal,
unless set in the environment:
  PAT_SIG_DEVICE_ID          required: the sign's id, the MQTT topic prefix
  PAT_SIG_DSM_ID             the DSM (signage) UUID in the backend
  PAT_SIG_MQTT_BROKER        broker host (default localhost)
  PAT_SIG_MQTT_TLS_ENABLED   true / false (default false)
  PAT_SIG_MQTT_PORT          default 8883 with TLS, 1883 without
  PAT_SIG_MQTT_TLS_CA_CERTS  CA certificate path (blank = system trust store)
  PAT_SIG_MQTT_TLS_CERTFILE  client certificate path (mutual TLS, with the key)
  PAT_SIG_MQTT_TLS_KEYFILE   client private-key path (mutual TLS, with the cert)
  PAT_SIG_RTMP_URL           screen-stream target (blank = no stream service)
  PAT_SIG_SIGN_PAGE_URL      URL mode: the http(s) page the kiosk shows instead of
                             media tasks (blank = media tasks over MQTT; set =
                             no MQTT settings are asked or used)
  PAT_SIG_KIOSK_TRUST_SPKI   URL mode on a private host: base64 SHA-256 SPKI
                             pin(s) of its certificate, comma-separated (blank = none)
An existing .env is kept as it is.

Examples:
  curl -fsSL https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/main/scripts/install.sh | bash

  curl -fsSL https://raw.githubusercontent.com/$REPO_OWNER/$REPO_NAME/main/scripts/install.sh | bash -s -- --ref <branch-or-commit>

  PAT_SIG_DEVICE_ID=PAT-DXXXXX PAT_SIG_DSM_ID=<uuid> ./scripts/install.sh --non-interactive

USAGE
}

log() {
  printf '[pat-sig] %s\n' "$*" >&2
}

error() {
  printf '[pat-sig][error] %s\n' "$*" >&2
  exit 1
}

# Warnings are also repeated in the final summary, so they are not lost in the
# package-manager output.
WARNINGS=()
warn() {
  printf '[pat-sig][warning] %s\n' "$*" >&2
  WARNINGS+=("$*")
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

detect_linux_distro() {
  [[ -f "$OS_RELEASE_FILE" ]] || error "Cannot detect Linux distribution ($OS_RELEASE_FILE missing)"
  # Read in subshells so os-release's variables (ID, VERSION, ...) do not leak
  # into this script.
  # shellcheck source=/dev/null
  DISTRO_ID="$(. "$OS_RELEASE_FILE"; printf '%s' "${ID:-}")"
  # shellcheck source=/dev/null
  DISTRO_VERSION="$(. "$OS_RELEASE_FILE"; printf '%s' "${VERSION_ID:-}")"
}

# --- Board / desktop session -------------------------------------------------
# A Pi 5 class board (e.g. CM5) on Debian 12 (bookworm) differs from the X11
# boards this software was first deployed on: Wayland is the default desktop
# and there is no hardware H.264 encoder. Streaming behaviour is not changed
# here; the installer only says what does not work there today.
BOARD_MODEL=""
PI5_CLASS=false
SESSION_TYPE="unknown"
SESSION_SOURCE=""

detect_board() {
  if [[ -r "$DEVICE_TREE_MODEL_FILE" ]]; then
    BOARD_MODEL="$(tr -d '\0' <"$DEVICE_TREE_MODEL_FILE" 2>/dev/null || true)"
  fi
  case "$BOARD_MODEL" in
    *"Raspberry Pi 5"*|*"Compute Module 5"*) PI5_CLASS=true ;;
  esac
}

detect_session() {
  local sid rest t f session
  if command -v loginctl >/dev/null 2>&1; then
    while read -r sid rest; do
      [[ -n "$sid" ]] || continue
      t="$(loginctl show-session "$sid" -p Type --value 2>/dev/null || true)"
      case "$t" in
        wayland|x11)
          SESSION_TYPE="$t"
          SESSION_SOURCE="running desktop session"
          return 0
          ;;
      esac
    done < <(loginctl list-sessions --no-legend 2>/dev/null || true)
  fi
  for f in "$RUNTIME_ROOT"/*/wayland-[0-9]; do
    if [[ -S "$f" ]]; then
      SESSION_TYPE="wayland"
      SESSION_SOURCE="Wayland socket"
      return 0
    fi
  done
  # No desktop session yet (e.g. installing over SSH before the first login):
  # use the display manager's configured session, if any.
  if [[ -r "$LIGHTDM_CONF" ]]; then
    session="$(grep -E '^[[:space:]]*(autologin-session|user-session)[[:space:]]*=' "$LIGHTDM_CONF" 2>/dev/null | tail -n 1 || true)"
    session="$(trim "${session#*=}")"
    case "$session" in
      *wayfire*|*labwc*)
        SESSION_TYPE="wayland"
        SESSION_SOURCE="display manager setting ($session)"
        return 0
        ;;
      *-x)
        SESSION_TYPE="x11"
        SESSION_SOURCE="display manager setting ($session)"
        return 0
        ;;
    esac
  fi
  return 0
}

print_platform_notes() {
  local notes=() n
  local wayland_likely=false
  if [[ "$SESSION_TYPE" == "wayland" ]]; then
    wayland_likely=true
  elif [[ "$SESSION_TYPE" == "unknown" && "$PI5_CLASS" == true ]]; then
    wayland_likely=true
    notes+=("No desktop session found yet. Debian 12 (bookworm) and later start a Wayland desktop by default on this board; the Wayland notes below then apply.")
  fi
  if [[ "$wayland_likely" == true ]]; then
    notes+=("Wayland: the stream progress watchdog (stream_supervisor.py) is X11-only. On Wayland the stream unit runs stream.sh (wf-recorder) with no stall detection: a frozen stream is only restarted when the process exits.")
    notes+=("Wayland: the mouse cursor is not hidden (unclutter is X11-only).")
    notes+=("The signs in service run X11. On Raspberry Pi OS, raspi-config can switch the desktop to X11 (Advanced Options > Wayland); re-run 'pat-sig install' afterwards.")
  fi
  if [[ "$PI5_CLASS" == true ]]; then
    notes+=("Pi 5 class board (${BOARD_MODEL:-unknown model}): no hardware H.264 encoder. The stream is encoded in software (libx264), which costs CPU; STREAM_ENCODER=h264_v4l2m2m does not work here. Lower STREAM_RESOLUTION, STREAM_FPS or STREAM_BITRATE in the .env if the board runs hot.")
  fi
  [[ ${#notes[@]} -gt 0 ]] || return 0
  printf '\nPlatform notes (%s; desktop session: %s%s):\n' \
    "${BOARD_MODEL:-board model unknown}" "$SESSION_TYPE" "${SESSION_SOURCE:+, from $SESSION_SOURCE}"
  for n in "${notes[@]}"; do
    printf '  - %s\n' "$n"
  done
}

# --- Device settings (.env) --------------------------------------------------
HAVE_TTY=false
KEEP_ENV=false

# Open the terminal once on fd 3. Under `curl | bash` stdin is the script
# itself, so prompts must not read stdin.
open_tty() {
  [[ "$NON_INTERACTIVE" == true ]] && return 0
  if { exec 3<"$TTY_DEV"; } 2>/dev/null; then
    HAVE_TTY=true
  fi
  return 0
}

# ask VAR PROMPT DEFAULT ENVNAME
#   A value set in the environment variable ENVNAME is used without asking.
#   Otherwise the terminal is asked; without one, DEFAULT is used.
ask() {
  local var="$1" prompt="$2" default="$3" envname="$4" answer=""
  if [[ -n "${!envname+x}" ]]; then
    answer="$(trim "${!envname}")"
    printf -v "$var" '%s' "$answer"
    return 0
  fi
  if [[ "$HAVE_TTY" == true ]]; then
    if [[ -n "$default" ]]; then
      prompt="$prompt [$default]"
    fi
    printf '%s: ' "$prompt" >&2
    if ! IFS= read -r -u 3 answer && [[ -z "$answer" ]]; then
      printf '\n' >&2
      error "No answer for '$prompt' (end of input)"
    fi
    answer="$(trim "$answer")"
  fi
  printf -v "$var" '%s' "${answer:-$default}"
}

# ask_yes_no VAR PROMPT DEFAULT(true|false) ENVNAME
ask_yes_no() {
  local var="$1" prompt="$2" default="$3" envname="$4" hint raw
  if [[ "$default" == true ]]; then hint="Y/n"; else hint="y/N"; fi
  ask raw "$prompt ($hint)" "" "$envname"
  case "${raw,,}" in
    "") printf -v "$var" '%s' "$default" ;;
    y|yes|true|1) printf -v "$var" '%s' true ;;
    n|no|false|0) printf -v "$var" '%s' false ;;
    *) error "Expected yes or no for '$prompt' (got '$raw')" ;;
  esac
}

# A blank DEVICE_ID makes the sign subscribe to pat-sig/+/... - every sign's
# data, status and alert topics. MQTT wildcards and separators are refused too.
valid_device_id() {
  [[ -n "$1" && "$1" != *[[:space:]/+#]* ]]
}

# env_file_value FILE KEY -> the value of the last KEY= line ('' if none)
env_file_value() {
  local file="$1" key="$2" line value=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=(.*)$ ]]; then
      value="$(trim "${BASH_REMATCH[2]}")"
      if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
      fi
    fi
  done <"$file"
  printf '%s' "$value"
}

expand_home() {
  local p="$1"
  # A literal "~" typed at the prompt is not expanded by the shell.
  # shellcheck disable=SC2088
  if [[ "$p" == "~" ]]; then
    p="$HOME"
  elif [[ "$p" == "~/"* ]]; then
    p="$HOME/${p#"~/"}"
  fi
  printf '%s' "$p"
}

# check_tls_path VAR LABEL: expand ~, require an absolute path, warn when the
# file is not there yet (certificates are often copied on afterwards).
check_tls_path() {
  local var="$1" label="$2" p
  p="$(expand_home "${!var}")"
  printf -v "$var" '%s' "$p"
  [[ -n "$p" ]] || return 0
  [[ "$p" == /* ]] || error "$label must be an absolute path (got '$p')"
  if [[ ! -f "$p" ]]; then
    warn "$label $p does not exist yet: the sign cannot connect to the broker until it does"
  fi
}

CFG_DEVICE_ID="" CFG_DSM_ID="" CFG_MQTT_BROKER="" CFG_MQTT_PORT="" CFG_MQTT_TLS=false
CFG_TLS_CA="" CFG_TLS_CERT="" CFG_TLS_KEY="" CFG_RTMP_URL=""
CFG_SIGN_PAGE_URL="" CFG_TRUST_SPKI=""

# Collect the settings BEFORE the long download/install, so a missing answer
# fails in seconds and an unattended install never stops half-way at a prompt.
collect_env() {
  if [[ -f "$ENV_FILE" ]]; then
    local existing_id
    existing_id="$(env_file_value "$ENV_FILE" DEVICE_ID)"
    if ! valid_device_id "$existing_id"; then
      error "$ENV_FILE has a blank or invalid DEVICE_ID ('$existing_id'). A blank id subscribes this sign to every sign's topics. Set DEVICE_ID in that file (or move the file away to be asked again) and re-run."
    fi
    log "Keeping the existing config: $ENV_FILE (DEVICE_ID=$existing_id)"
    KEEP_ENV=true
    return 0
  fi

  open_tty
  if [[ "$HAVE_TTY" != true && -z "${PAT_SIG_DEVICE_ID+x}" ]]; then
    error "No terminal to ask for the device settings. Run the installer from a terminal, or set PAT_SIG_DEVICE_ID and the other PAT_SIG_* values (see --help)."
  fi

  log "Device settings for $ENV_FILE"
  while true; do
    ask CFG_DEVICE_ID "Device ID (e.g. PAT-DXXXXX)" "" PAT_SIG_DEVICE_ID
    valid_device_id "$CFG_DEVICE_ID" && break
    if [[ "$HAVE_TTY" != true || -n "${PAT_SIG_DEVICE_ID+x}" ]]; then
      error "DEVICE_ID '$CFG_DEVICE_ID' is blank or contains spaces, '/', '+' or '#'. A blank id subscribes this sign to every sign's topics."
    fi
    log "DEVICE_ID must not be blank or contain spaces, '/', '+' or '#' (a blank id subscribes this sign to every sign's topics)."
  done
  ask CFG_DSM_ID "DSM ID (UUID)" "" PAT_SIG_DSM_ID
  ask CFG_SIGN_PAGE_URL "Sign page URL for URL mode (blank = media tasks over MQTT)" "" PAT_SIG_SIGN_PAGE_URL
  if [[ -n "$CFG_SIGN_PAGE_URL" ]]; then
    [[ "$CFG_SIGN_PAGE_URL" =~ ^https?://[^[:space:]]+$ ]] || error "Sign page URL must start with http:// or https:// and have no spaces"
    ask CFG_TRUST_SPKI "Certificate SPKI pin(s) of that host (base64, comma-separated; blank = none)" "" PAT_SIG_KIOSK_TRUST_SPKI
    [[ "$CFG_TRUST_SPKI" =~ ^[A-Za-z0-9+/=,]*$ ]] || error "SPKI pins are base64 values separated by commas"
    log "URL mode: the kiosk shows the sign page; no MQTT settings are needed"
    CFG_MQTT_BROKER="" CFG_MQTT_PORT=1883 CFG_MQTT_TLS=false
  else
    ask CFG_MQTT_BROKER "MQTT broker host" "localhost" PAT_SIG_MQTT_BROKER
    ask_yes_no CFG_MQTT_TLS "Enable MQTT TLS?" false PAT_SIG_MQTT_TLS_ENABLED
    local port_default=1883
    if [[ "$CFG_MQTT_TLS" == true ]]; then port_default=8883; fi
    ask CFG_MQTT_PORT "MQTT broker port" "$port_default" PAT_SIG_MQTT_PORT
    [[ "$CFG_MQTT_PORT" =~ ^[0-9]+$ ]] || error "MQTT port must be a number (got '$CFG_MQTT_PORT')"

    if [[ "$CFG_MQTT_TLS" == true ]]; then
      ask CFG_TLS_CA "MQTT TLS CA certificate path (blank = system trust store)" "" PAT_SIG_MQTT_TLS_CA_CERTS
      ask CFG_TLS_CERT "MQTT TLS client certificate path (mutual TLS; blank = none)" "" PAT_SIG_MQTT_TLS_CERTFILE
      ask CFG_TLS_KEY "MQTT TLS client private-key path (mutual TLS; blank = none)" "" PAT_SIG_MQTT_TLS_KEYFILE
      check_tls_path CFG_TLS_CA "CA certificate"
      check_tls_path CFG_TLS_CERT "Client certificate"
      check_tls_path CFG_TLS_KEY "Client private key"
      if [[ -n "$CFG_TLS_CERT" && -z "$CFG_TLS_KEY" ]] || [[ -z "$CFG_TLS_CERT" && -n "$CFG_TLS_KEY" ]]; then
        error "The client certificate and private key go together: give both or neither"
      fi
    elif [[ -n "${PAT_SIG_MQTT_TLS_CA_CERTS:-}${PAT_SIG_MQTT_TLS_CERTFILE:-}${PAT_SIG_MQTT_TLS_KEYFILE:-}" ]]; then
      warn "MQTT TLS is off: the PAT_SIG_MQTT_TLS_* certificate paths are ignored"
    fi
  fi

  ask CFG_RTMP_URL "Screen-stream RTMP URL (blank = no stream service)" "" PAT_SIG_RTMP_URL
  if [[ -n "$CFG_RTMP_URL" && ! "$CFG_RTMP_URL" =~ ^rtmps?:// ]]; then
    error "RTMP URL must start with rtmp:// or rtmps://"
  fi
  if [[ "$HAVE_TTY" == true ]]; then
    exec 3<&-
  fi
  return 0
}

write_env() {
  if [[ "$KEEP_ENV" == true ]]; then
    return 0
  fi
  local v
  for v in "$CFG_DEVICE_ID" "$CFG_DSM_ID" "$CFG_MQTT_BROKER" "$CFG_MQTT_PORT" \
           "$CFG_TLS_CA" "$CFG_TLS_CERT" "$CFG_TLS_KEY" "$CFG_RTMP_URL" \
           "$CFG_SIGN_PAGE_URL" "$CFG_TRUST_SPKI"; do
    [[ "$v" != *$'\n'* ]] || error "A device setting contains a line break"
  done
  mkdir -p "$PROJECT_DEST"
  # The RTMP URL can carry a stream key: keep the file private to its owner.
  (
    umask 077
    cat >"$ENV_FILE" <<ENV
DEVICE_ID=$CFG_DEVICE_ID
DSM_ID=$CFG_DSM_ID
MQTT_BROKER=$CFG_MQTT_BROKER
MQTT_PORT=$CFG_MQTT_PORT
MQTT_TLS_ENABLED=$CFG_MQTT_TLS
MQTT_TLS_CA_CERTS=$CFG_TLS_CA
MQTT_TLS_CERTFILE=$CFG_TLS_CERT
MQTT_TLS_KEYFILE=$CFG_TLS_KEY
RTMP_URL=$CFG_RTMP_URL
SIGN_PAGE_URL=$CFG_SIGN_PAGE_URL
KIOSK_TRUST_SPKI=$CFG_TRUST_SPKI
ENV
  )
  chmod 600 "$ENV_FILE" 2>/dev/null || true
  log "Config written to $ENV_FILE"
}

# --- Python / tool provisioning -------------------------------------------
# pat-sig itself supports Python >= 3.9 (Django 4.2 LTS); this installer runs
# it on 3.11. Debian bullseye (and other older LTS) ship only Python 3.9 and
# have no `pipx` apt package, so we provision a prebuilt CPython 3.11 + pipx via
# uv WITHOUT touching the system Python.
PY_REQ_MINOR=11
UV_BIN="$HOME/.local/bin/uv"
PYTHON_BIN=""
PIPX_BIN=""

find_python() {
  # Print the path to a Python >= 3.$PY_REQ_MINOR on success; else return 1.
  local cand
  for cand in python3.13 python3.12 python3.11; do
    command -v "$cand" >/dev/null 2>&1 && { command -v "$cand"; return 0; }
  done
  if command -v python3 >/dev/null 2>&1 \
     && python3 -c "import sys; exit(0 if sys.version_info[:2] >= (3, $PY_REQ_MINOR) else 1)" 2>/dev/null; then
    command -v python3
    return 0
  fi
  return 1
}

ensure_uv() {
  if command -v uv >/dev/null 2>&1; then UV_BIN="$(command -v uv)"; return; fi
  [[ -x "$UV_BIN" ]] && return
  log "Installing uv (prebuilt Python provisioner)..."
  local target tmp
  case "$(uname -m)" in
    x86_64|amd64)  target="x86_64-unknown-linux-gnu" ;;
    aarch64|arm64) target="aarch64-unknown-linux-gnu" ;;
    armv7l)        target="armv7-unknown-linux-gnueabihf" ;;
    *) error "Unsupported architecture for uv: $(uname -m)" ;;
  esac
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/uv.tar.gz" \
    "https://github.com/astral-sh/uv/releases/latest/download/uv-${target}.tar.gz" \
    || error "Failed to download uv"
  tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
  mkdir -p "$HOME/.local/bin"
  install -m 755 "$tmp/uv-${target}/uv"  "$UV_BIN"
  install -m 755 "$tmp/uv-${target}/uvx" "$HOME/.local/bin/uvx" 2>/dev/null || true
  rm -rf "$tmp"
}

ensure_python() {
  if PYTHON_BIN="$(find_python)"; then
    log "Using Python: $PYTHON_BIN ($("$PYTHON_BIN" --version 2>&1))"
    return
  fi
  log "Python >= 3.$PY_REQ_MINOR not found; provisioning prebuilt CPython 3.$PY_REQ_MINOR via uv..."
  ensure_uv
  "$UV_BIN" python install "3.$PY_REQ_MINOR" || error "Failed to install Python 3.$PY_REQ_MINOR via uv"
  PYTHON_BIN="$("$UV_BIN" python find "3.$PY_REQ_MINOR")"
  [[ -x "$PYTHON_BIN" ]] || error "Provisioned Python interpreter not found"
  ln -sf "$PYTHON_BIN" "$HOME/.local/bin/python3.$PY_REQ_MINOR"
  log "Provisioned Python: $PYTHON_BIN"
}

# A pipx launcher can EXIST yet be broken: when the interpreter it was
# installed against is upgraded/pruned (common with uv-managed CPython), the
# `~/.local/bin/pipx` shim survives but its shebang Python no longer has the
# `pipx` module, so every call dies with "ModuleNotFoundError: No module named
# 'pipx'". Presence is therefore not enough — the launcher must actually run.
pipx_works() {
  local bin="$1"
  [[ -n "$bin" && -x "$bin" ]] || return 1
  "$bin" --version >/dev/null 2>&1
}

ensure_pipx() {
  local cand
  for cand in "$(command -v pipx 2>/dev/null)" "$HOME/.local/bin/pipx"; do
    [[ -n "$cand" ]] || continue
    if pipx_works "$cand"; then PIPX_BIN="$cand"; return; fi
    if [[ -e "$cand" ]]; then
      log "Found broken pipx launcher ($cand) — removing and reinstalling..."
      rm -f "$cand"
    fi
  done
  # Install pipx into ~/.local/bin. Two methods, in order of preference:
  #
  #   1. `pip install --user` on a *system* (non-uv) python3. Simplest path and
  #      the right choice on older distros (e.g. Debian bullseye, Python 3.9)
  #      where pip happily installs into the user site.
  #
  #   2. `uv tool install pipx`. Used when (1) is unavailable or refused. A
  #      uv-provisioned CPython is PEP 668 "externally-managed", so a plain
  #      `pip install` into it aborts with externally-managed-environment; uv's
  #      own tool installer is the supported way and sidesteps that. This is
  #      also the fallback on modern distros whose *system* python is itself
  #      externally-managed (e.g. Debian 12, Ubuntu 24.04). We must never
  #      pip-install into "$PYTHON_BIN" when it is uv-managed — that is the
  #      failure being fixed.
  local sys_py installed=false
  sys_py="$(command -v python3 2>/dev/null || true)"
  if [[ -n "$sys_py" && "$sys_py" != "$HOME/.local/"* ]] \
     && "$sys_py" -m pip --version >/dev/null 2>&1; then
    log "Installing pipx via $sys_py (pip --user)..."
    if "$sys_py" -m pip install --user --quiet pipx >&2; then
      installed=true
    else
      log "pip --user refused (externally-managed?) — falling back to uv"
    fi
  fi
  if [[ "$installed" != true ]]; then
    ensure_uv
    log "Installing pipx via uv tool install ($UV_BIN)..."
    "$UV_BIN" tool install pipx >&2 || error "Failed to install pipx (uv tool install)"
  fi
  PIPX_BIN="$HOME/.local/bin/pipx"
  pipx_works "$PIPX_BIN" || error "pipx not working after install"
  "$PIPX_BIN" ensurepath >/dev/null 2>&1 || true
}

# apt_has PKG: true when apt has an install candidate for PKG.
apt_has() {
  local cand
  cand="$(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ && !seen { print $2; seen = 1 }')" || true
  [[ -n "$cand" && "$cand" != "(none)" ]]
}

# apt_pick SPEC...: each SPEC is a package or "a|b" alternatives (first one
# apt can install wins). Sets APT_PICKED; a package apt does not have is
# reported and left out, so one missing name cannot fail the whole batch.
APT_PICKED=()
apt_pick() {
  local spec alt chosen
  local -a alts
  APT_PICKED=()
  for spec in "$@"; do
    chosen=""
    IFS='|' read -r -a alts <<<"$spec"
    for alt in "${alts[@]}"; do
      if apt_has "$alt"; then
        chosen="$alt"
        break
      fi
    done
    if [[ -n "$chosen" ]]; then
      APT_PICKED+=("$chosen")
    else
      warn "apt has no package ${spec//|/ or } on this system (skipped)"
    fi
  done
  return 0
}

install_system_packages() {
  # Best-effort: system tools + the kiosk browser. Python and pipx are
  # provisioned separately (ensure_python/ensure_pipx) so a missing distro
  # `pipx` package (e.g. on Debian bullseye) does not abort the install.
  detect_linux_distro
  log "Detected Linux ($DISTRO_ID${DISTRO_VERSION:+ $DISTRO_VERSION})"
  local UPDATE_CMD INSTALL_CMD use_apt=false
  local -a PACKAGES STREAM_PACKAGES
  # Screen-streaming tools for pat-sig-stream: ffmpeg (X11 x11grab) and
  # wf-recorder (Wayland). Installed in a SEPARATE command so a package that is
  # missing from a given repo (e.g. wf-recorder on minimal images) doesn't make
  # the core install (chromium/git) fail as a batch.
  STREAM_PACKAGES=(ffmpeg wf-recorder)
  case "$DISTRO_ID" in
    ubuntu|debian|raspbian|pop|linuxmint|elementary)
      UPDATE_CMD="sudo apt-get update"
      INSTALL_CMD="sudo apt-get install -y"
      use_apt=true
      # Kiosk browser: Raspberry Pi OS ships chromium-browser (renamed to
      # chromium in newer releases); plain Debian has only chromium. unclutter
      # hides the mouse cursor on the X11 seat (see KIOSK_LAUNCHER).
      PACKAGES=(git curl tar python3-pip "chromium-browser|chromium" unclutter)
      ;;
    fedora|rhel|centos|rocky|almalinux)
      UPDATE_CMD="sudo dnf check-update || true"
      INSTALL_CMD="sudo dnf install -y"
      PACKAGES=(git curl tar python3-pip chromium unclutter)
      ;;
    arch|archarm|manjaro|endeavouros)
      UPDATE_CMD="sudo pacman -Sy"
      INSTALL_CMD="sudo pacman -S --noconfirm"
      PACKAGES=(git curl tar python-pip chromium)
      ;;
    alpine)
      UPDATE_CMD="sudo apk update"
      INSTALL_CMD="sudo apk add"
      PACKAGES=(git curl tar py3-pip chromium)
      ;;
    *)
      log "Unknown distribution '$DISTRO_ID' — skipping system package install"
      return 0
      ;;
  esac

  eval "$UPDATE_CMD" || log "warning: package index update failed (continuing)"

  if [[ "$use_apt" == true ]]; then
    apt_pick "${PACKAGES[@]}"
    PACKAGES=("${APT_PICKED[@]}")
    case " ${PACKAGES[*]} " in
      *" chromium-browser "*|*" chromium "*) ;;
      *) warn "no Chromium package: 'pat-sig install' will skip the kiosk (the screen stays empty)" ;;
    esac
    apt_pick "${STREAM_PACKAGES[@]}"
    STREAM_PACKAGES=("${APT_PICKED[@]}")
  fi

  if [[ ${#PACKAGES[@]} -gt 0 ]]; then
    log "Installing system packages: ${PACKAGES[*]}"
    $INSTALL_CMD "${PACKAGES[@]}" || warn "some system packages failed to install: ${PACKAGES[*]}"
  fi
  if [[ ${#STREAM_PACKAGES[@]} -gt 0 ]]; then
    log "Installing screen-streaming packages: ${STREAM_PACKAGES[*]}"
    $INSTALL_CMD "${STREAM_PACKAGES[@]}" || warn "streaming packages failed to install: ${STREAM_PACKAGES[*]} (stream service optional)"
  fi
}

check_dependencies() {
  if [[ "$AUTO_INSTALL" == "true" ]]; then
    install_system_packages
    ensure_python
    ensure_pipx
  else
    PYTHON_BIN="$(find_python)" || error "Python >= 3.$PY_REQ_MINOR is required (not found)"
    if pipx_works "$(command -v pipx 2>/dev/null)"; then
      PIPX_BIN="$(command -v pipx)"
    elif pipx_works "$HOME/.local/bin/pipx"; then
      PIPX_BIN="$HOME/.local/bin/pipx"
    else
      error "a working pipx is required (omit --no-auto-install to provision it)"
    fi
    command -v git >/dev/null 2>&1 || error "git is required"
    command -v tar >/dev/null 2>&1 || error "tar is required"
  fi
  log "Dependencies ready (python: $PYTHON_BIN, pipx: $PIPX_BIN)"
}

REF_GIVEN=false
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ref)
        [[ $# -lt 2 ]] && error "--ref requires an argument"
        INSTALL_REF="$2"
        REF_GIVEN=true
        shift 2
        ;;
      --version)
        [[ $# -lt 2 ]] && error "--version requires an argument"
        INSTALL_VERSION="$2"
        shift 2
        ;;
      --non-interactive)
        NON_INTERACTIVE=true
        shift
        ;;
      --no-watchdog)
        INSTALL_WATCHDOG=false
        shift
        ;;
      --no-auto-install)
        AUTO_INSTALL="false"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        error "Unknown option: $1"
        ;;
    esac
  done
  if [[ "$REF_GIVEN" == true && -n "$INSTALL_VERSION" ]]; then
    error "Use either --ref or --version, not both"
  fi
  if [[ -z "$INSTALL_VERSION" ]]; then
    [[ -n "$INSTALL_REF" && "$INSTALL_REF" =~ ^[A-Za-z0-9._/-]+$ && "$INSTALL_REF" != -* && "$INSTALL_REF" != *..* ]] \
      || error "Invalid git ref: '$INSTALL_REF'"
  fi
  return 0
}

get_latest_release() {
  local api_url="https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/latest"
  curl -fsSL "$api_url" \
    | sed -En 's/.*"tag_name": "([^"]+)".*/\1/p'
}

# Sets SOURCE_URL and SOURCE_DESC for the requested ref / release.
resolve_source() {
  if [[ -n "$INSTALL_VERSION" ]]; then
    local version="$INSTALL_VERSION"
    if [[ "$version" == "latest" ]]; then
      log "Fetching the latest GitHub release (it can be far behind main; omit --version to install main)..."
      version="$(get_latest_release)"
      [[ -n "$version" ]] || error "Could not read the latest release tag"
      log "Latest release: $version"
    fi
    local version_tag="$version"
    [[ "$version_tag" =~ ^v ]] || version_tag="v$version_tag"
    # Strip the leading "v" (and a stray leading "." from malformed tags such as
    # "v.0.1.0") to derive the asset's version number.
    local version_number="${version_tag#v}"
    version_number="${version_number#.}"
    SOURCE_URL="https://github.com/$REPO_OWNER/$REPO_NAME/releases/download/$version_tag/pat_sig-${version_number}.tar.gz"
    SOURCE_DESC="release $version_tag"
  else
    SOURCE_URL="https://codeload.github.com/$REPO_OWNER/$REPO_NAME/tar.gz/$INSTALL_REF"
    SOURCE_DESC="git ref $INSTALL_REF"
  fi
}

TEMP_DIR=""
SOURCE_DIR=""
SOURCE_COMMIT=""

# Download the source and unpack it; sets SOURCE_DIR (the tree with
# pyproject.toml) and, for a git ref, SOURCE_COMMIT.
fetch_source() {
  resolve_source
  TEMP_DIR="$(mktemp -d)"
  local archive="$TEMP_DIR/source.tar.gz"
  log "Downloading $SOURCE_DESC..."
  curl -fsSL -o "$archive" "$SOURCE_URL" \
    || error "Download failed: $SOURCE_URL (check --ref / --version)"

  mkdir -p "$TEMP_DIR/src"
  tar -xzf "$archive" -C "$TEMP_DIR/src"
  # One top-level directory: pat_sig-X.Y.Z/ (release) or
  # Dashboard-PAT-Signage-<ref>/ (git ref).
  local dir
  for dir in "$TEMP_DIR/src"/*/; do
    SOURCE_DIR="${dir%/}"
    break
  done
  [[ -n "$SOURCE_DIR" && -f "$SOURCE_DIR/pyproject.toml" && -d "$SOURCE_DIR/src/pat_sig/module/dsm" ]] \
    || error "Unexpected archive layout from $SOURCE_URL"

  if [[ -z "$INSTALL_VERSION" ]] && command -v git >/dev/null 2>&1; then
    # GitHub archives carry the commit id in the tar header.
    SOURCE_COMMIT="$(set +o pipefail; gzip -dc "$archive" 2>/dev/null | git get-tar-commit-id 2>/dev/null || true)"
  fi
  if [[ -n "$SOURCE_COMMIT" ]]; then
    SOURCE_DESC="$SOURCE_DESC (commit ${SOURCE_COMMIT:0:12})"
  fi
  log "Source: $SOURCE_DESC, version $(sed -En '/^version = /{s/^version = "([^"]+)".*/\1/p;q;}' "$SOURCE_DIR/pyproject.toml")"
}

install_package() {
  # Remove an old version first: `pipx install` leaves an existing install
  # untouched (and still exits 0), so an upgrade would silently do nothing.
  # Uninstalling something that is not there is harmless.
  log "Removing any old PAT Signage version..."
  "$PIPX_BIN" uninstall pat-sig >/dev/null 2>&1 || true

  log "Installing PAT Signage (Python $("$PYTHON_BIN" --version 2>&1 | awk '{print $2}'))..."
  "$PIPX_BIN" install --python "$PYTHON_BIN" "$SOURCE_DIR" >&2 || error "pipx install failed"
}

copy_project() {
  local project_src="$SOURCE_DIR/src/pat_sig/module/dsm"
  [[ -d "$project_src" ]] || error "Project source not found in archive"

  log "Copying the Django project..."
  mkdir -p "$PROJECT_DEST"
  # Preserve an existing .env + db.sqlite3 across upgrades: a release archive
  # ships template copies of both, so stash any existing ones, copy the new
  # project over, then restore them.
  local preserve_bak item
  preserve_bak=$(mktemp -d)
  for item in .env db.sqlite3; do
    if [[ -f "$PROJECT_DEST/$item" ]]; then cp -p "$PROJECT_DEST/$item" "$preserve_bak/$item"; fi
  done
  cp -r "$project_src"/. "$PROJECT_DEST/"
  for item in .env db.sqlite3; do
    if [[ -f "$preserve_bak/$item" ]]; then cp -p "$preserve_bak/$item" "$PROJECT_DEST/$item"; fi
  done
  rm -rf "$preserve_bak"
  log "Project copied to:"
  log "  $PROJECT_DEST"
}

record_install_source() {
  mkdir -p "$CONFIG_DIR"
  {
    printf 'source=%s\n' "$SOURCE_DESC"
    printf 'url=%s\n' "$SOURCE_URL"
    printf 'commit=%s\n' "$SOURCE_COMMIT"
    printf 'installed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$INSTALL_SOURCE_FILE"
}

# The MQTT watchdog timer restarts pat-sig when it is stuck in the MQTT
# reconnect loop (scripts/mqtt-watchdog/). Harmless before `pat-sig install`:
# with no pat-sig log lines it does nothing.
install_mqtt_watchdog() {
  if [[ "$INSTALL_WATCHDOG" != true ]]; then
    log "Skipping the MQTT watchdog (--no-watchdog)"
    return 0
  fi
  local dir="$SOURCE_DIR/scripts/mqtt-watchdog"
  if [[ ! -f "$dir/pat-sig-mqtt-watchdog.sh" ]]; then
    warn "this source has no scripts/mqtt-watchdog (older release?): MQTT watchdog not installed"
    return 0
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found: MQTT watchdog not installed"
    return 0
  fi
  log "Installing the MQTT watchdog timer..."
  if sudo install -m 0755 "$dir/pat-sig-mqtt-watchdog.sh" /usr/local/bin/pat-sig-mqtt-watchdog.sh \
     && sudo install -m 0644 "$dir/pat-sig-mqtt-watchdog.service" /etc/systemd/system/pat-sig-mqtt-watchdog.service \
     && sudo install -m 0644 "$dir/pat-sig-mqtt-watchdog.timer" /etc/systemd/system/pat-sig-mqtt-watchdog.timer \
     && sudo systemctl daemon-reload \
     && sudo systemctl enable --now pat-sig-mqtt-watchdog.timer; then
    log "MQTT watchdog timer enabled (pat-sig-mqtt-watchdog.timer)"
  else
    warn "MQTT watchdog install failed (see above)"
  fi
}

migrate_db() {
  # Initialize the database (creates db.sqlite3 + tables in the installed dir).
  log "Applying database migrations..."
  local bin
  bin="$(command -v pat-sig 2>/dev/null || printf '%s' "$HOME/.local/bin/pat-sig")"
  if ! "$bin" run --migrate --no-server >/dev/null 2>&1; then
    warn "database migration failed here; 'pat-sig run' applies migrations when the service starts"
  fi
}

cleanup() {
  if [[ -n "${TEMP_DIR:-}" && -d "$TEMP_DIR" ]]; then
    rm -rf "$TEMP_DIR"
  fi
  return 0
}

print_summary() {
  cat <<EOF

✅ PAT Signage installation complete ($SOURCE_DESC)

Project:
  $PROJECT_DEST

Config:
  $ENV_FILE

Next steps:
  pat-sig install     # systemd services: backend, kiosk, screen stream
  pat-sig start
  pat-sig status

Not done by this installer: the MQTT client certificate and key (copy them
onto the board and keep the key private), remote access / VPN, and the LED
controller's own settings (change its factory access-point and admin password).

Update:
  re-run the installer (the .env and db.sqlite3 are kept)

Uninstall:
  pat-sig uninstall
  sudo systemctl disable --now pat-sig-mqtt-watchdog.timer
  sudo rm -f /etc/systemd/system/pat-sig-mqtt-watchdog.* /usr/local/bin/pat-sig-mqtt-watchdog.sh
  pipx uninstall pat-sig
  rm -rf $CONFIG_DIR
EOF
  print_platform_notes
  if [[ ${#WARNINGS[@]} -gt 0 ]]; then
    local w
    printf '\nWarnings:\n'
    for w in "${WARNINGS[@]}"; do
      printf '  - %s\n' "$w"
    done
  fi
  printf '\n'
}

main() {
  parse_args "$@"
  # pipx and the provisioned Python live in ~/.local/bin; make sure it is on
  # PATH for this run (a non-login shell may not include it).
  export PATH="$HOME/.local/bin:$PATH"
  trap cleanup EXIT

  detect_board
  detect_session
  log "Board: ${BOARD_MODEL:-unknown}; desktop session: $SESSION_TYPE"
  collect_env

  log "Checking dependencies..."
  check_dependencies

  # cleanup local conflicting installs
  rm -f "$HOME/.local/bin/pat-sig" 2>/dev/null || true

  fetch_source
  install_package
  copy_project
  write_env
  record_install_source
  migrate_db
  install_mqtt_watchdog
  print_summary
}
if [[ "${BASH_SOURCE[0]-$0}" == "$0" ]]; then
  main "$@"
fi
