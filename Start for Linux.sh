#!/usr/bin/env bash
# WTR-Lab Start — Oracle Linux / RHEL / Rocky / Alma (dnf)
# Supports x86_64 and aarch64.
#
# Usage:
#   chmod +x "Start for Linux.sh"
#   ./"Start for Linux.sh"
#
# Run WITHOUT sudo (script asks for sudo only for packages).
#
# One-time .env setup: BOT_TOKENn, SERVER_IDn (s4=coord), DB_PASSWORD, limits, etc.
# Later changes: edit .env or use the bot /set command — this script will
# NOT re-prompt for values already set in .env.
#
# Coordinator address (NFS + chapter Postgres) — change it in ONE place:
#   COORD_PRIVATE_IP=10.0.0.211 COORD_PUBLIC_IP=129.146.240.172 ./"Start for Linux.sh"
# (PRIVATE_IP / PUBLIC_IP are accepted as aliases.) The values are saved in .env
# and injected into NFS_SERVER_IP, the /etc/fstab NFS entry and the host part of
# CHAPTER_DATABASE_URL. If you give nothing and the saved NFS/Postgres address
# no longer answers, the script asks for them (Enter accepts the defaults below).
#
# After data/.setup_done exists: skip installs; only ensure services + start app.

set -euo pipefail
cd "$(dirname "$0")"

VENV_PY="./.venv/bin/python"
ENV_FILE="./.env"
REQ_FILE="./requirements.txt"
APP_FILE="./app.py"
MARKER="./data/.setup_done"
NOVNC_DIR="${HOME}/noVNC"
CLOUDFLARED_BIN_PATH="${HOME}/bin/cloudflared"
DISPLAY_NUM=99
VNC_PORT=5901
NOVNC_PORT=6080
GITHUB_ZIP_URL="${GITHUB_ZIP_URL:-https://github.com/patrick-mulinge/WTR-Lab-crawler/archive/refs/heads/linuxmultiworker.zip}"
# Last-resort defaults offered at the prompt (Enter = accept). Not used when
# COORD_PRIVATE_IP / COORD_PUBLIC_IP are given or already saved in .env.
COORD_PRIVATE_IP_DEFAULT="${COORD_PRIVATE_IP_DEFAULT:-10.0.0.211}"
COORD_PUBLIC_IP_DEFAULT="${COORD_PUBLIC_IP_DEFAULT:-129.146.240.172}"

IS_INTERACTIVE=0
ARCH="$(uname -m)"

info()  { echo "[*] $*"; }
ok()    { echo "[+] $*"; }
warn()  { echo "[!] $*"; }
err()   { echo "[x] $*" >&2; }


detect_interactive() {
  if [[ -t 0 ]] && [[ -t 1 ]]; then IS_INTERACTIVE=1; else IS_INTERACTIVE=0; fi
}


prompt_or_env() {
  local var="$1"
  local prompt="$2"
  local default="${3-}"
  local current="${!var-}"
  if [[ -n "$current" ]]; then
    printf -v "$var" '%s' "$current"
    return
  fi
  if [[ "$IS_INTERACTIVE" -eq 1 ]]; then
    local answer=""
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " answer || true
      answer="${answer:-$default}"
    else
      read -r -p "$prompt: " answer || true
    fi
    printf -v "$var" '%s' "$(echo "$answer" | xargs)"
  else
    printf -v "$var" '%s' "$default"
  fi
}


dotenv_get() {
  local key="$1"
  [[ -f "$ENV_FILE" ]] || return 0
  grep -E "^${key}=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- || true
}


dotenv_set() {
  # Values go through ENVIRON, not sed, so passwords/URLs containing & | \ are safe.
  local key="$1"
  local value="$2"
  local tmp
  tmp="$(mktemp)"
  touch "$ENV_FILE"
  if grep -qE "^${key}=" "$ENV_FILE" 2>/dev/null; then
    K="$key" V="$value" awk '
      index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; next }
      { print }' "$ENV_FILE" >"$tmp"
    mv "$tmp" "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  else
    echo "${key}=${value}" >>"$ENV_FILE"
    rm -f "$tmp"
  fi
}


# ---------------------------------------------------------------------------
# Coordinator address helpers   (BEGIN COORD HELPERS)
# ---------------------------------------------------------------------------
is_ipv4() {
  local o
  [[ "${1-}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}

# tcp_open HOST PORT -> 0 if something answers within 4s
tcp_open() {
  timeout 4 bash -c 'exec 3<>/dev/tcp/$0/$1' "$1" "$2" >/dev/null 2>&1
}

URL_RE='^([A-Za-z][A-Za-z0-9+.-]*://)(.*@)?([^@/:?#]+)(:[0-9]+)?([/?#].*)?$'

url_host() {
  if [[ "${1-}" =~ $URL_RE ]]; then printf '%s' "${BASH_REMATCH[3]}"; fi
  return 0
}

url_port() {
  local p=""
  if [[ "${1-}" =~ $URL_RE ]]; then p="${BASH_REMATCH[4]#:}"; fi
  printf '%s' "${p:-5432}"
  return 0
}

# url_with_host URL NEWHOST -> URL with only the host swapped (user/pass/port/db kept)
url_with_host() {
  if [[ "${1-}" =~ $URL_RE ]]; then
    printf '%s%s%s%s%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$2" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}"
  else
    printf '%s' "${1-}"
  fi
  return 0
}

# Set COORD_PRIVATE_IP / COORD_PUBLIC_IP once; everything else is derived:
#   NFS_SERVER_IP            <- private IP
#   CHAPTER_DATABASE_URL host <- private IP, or public IP when the private one is
#                               not reachable from this machine (worker outside the VCN)
ensure_coordinator_address() {
  local sid is_coord=0 priv pub db_key db_url h p need=0 reason="" nfs_ip choice="" explicit=0

  sid="$(dotenv_get SERVER_IDn)"
  [[ -n "$sid" ]] || sid="$(dotenv_get SERVER_ID)"
  case "${sid,,}" in s4|coord|coordinator) is_coord=1 ;; esac

  # 1) env vars win, then what is saved in .env
  priv="${COORD_PRIVATE_IP-}"; [[ -n "$priv" ]] || priv="${PRIVATE_IP-}"
  pub="${COORD_PUBLIC_IP-}";   [[ -n "$pub"  ]] || pub="${PUBLIC_IP-}"
  [[ -n "$priv$pub" ]] && explicit=1
  [[ -n "$priv" ]] || priv="$(dotenv_get COORD_PRIVATE_IP)"
  [[ -n "$pub"  ]] || pub="$(dotenv_get COORD_PUBLIC_IP)"
  if [[ -n "$priv" ]] && ! is_ipv4 "$priv"; then warn "Ignoring invalid private IP '$priv'"; priv=""; fi
  if [[ -n "$pub"  ]] && ! is_ipv4 "$pub";  then warn "Ignoring invalid public IP '$pub'";  pub="";  fi

  # first Postgres URL found (CHAPTER_DATABASE_URL is the one app.py prefers)
  db_key="CHAPTER_DATABASE_URL"; db_url="$(dotenv_get CHAPTER_DATABASE_URL)"
  if [[ -z "$db_url" ]]; then db_key="DATABASE_URL"; db_url="$(dotenv_get DATABASE_URL)"; fi
  h="$(url_host "$db_url")"; p="$(url_port "$db_url")"

  # 2) nothing given: only bother the user when the saved settings are dead
  if [[ -z "$priv" ]]; then
    nfs_ip="$(dotenv_get NFS_SERVER_IP)"
    if [[ "$is_coord" -eq 0 && -n "$nfs_ip" ]] && ! tcp_open "$nfs_ip" 2049; then
      need=1; reason="NFS server $nfs_ip:2049 does not answer"
    fi
    if [[ -n "$db_url" ]] && is_ipv4 "$h" && ! tcp_open "$h" "$p"; then
      need=1; reason="Postgres $h:$p does not answer"
    fi
    if [[ "$is_coord" -eq 0 && -z "$nfs_ip" && -z "$db_url" ]]; then
      need=1; reason="coordinator address not set yet"
    fi
    if [[ "$need" -eq 0 && "$IS_INTERACTIVE" -eq 0 ]]; then
      ok "Coordinator address: saved NFS/Postgres settings answer — nothing to change."
      return 0
    fi
    if [[ "$need" -eq 0 ]]; then
      info "Coordinator address not recorded in .env yet — saving it once (future IP changes become one step)."
    else
      warn "Coordinator address needed: $reason."
    fi
    if [[ "$IS_INTERACTIVE" -eq 1 ]]; then
      echo "Enter the coordinator's CURRENT addresses (Enter = default in brackets)."
      echo "  (or run: COORD_PRIVATE_IP=x.x.x.x COORD_PUBLIC_IP=y.y.y.y ./\"Start for Linux.sh\")"
      while true; do
        priv=""
        prompt_or_env priv "Coordinator PRIVATE IP (VCN)" "$COORD_PRIVATE_IP_DEFAULT"
        is_ipv4 "$priv" && break
        warn "Not a valid IPv4 address."
      done
      if [[ -z "$pub" ]]; then
        while true; do
          pub=""
          prompt_or_env pub "Coordinator PUBLIC IP" "$COORD_PUBLIC_IP_DEFAULT"
          is_ipv4 "$pub" && break
          warn "Not a valid IPv4 address."
        done
      fi
    else
      priv="$COORD_PRIVATE_IP_DEFAULT"
      warn "Non-interactive: using default private IP $priv (set COORD_PRIVATE_IP to override)."
    fi
  fi

  # 3) pick the Postgres host this machine can actually reach
  choice="$priv"
  if [[ -n "$db_url" ]] && is_ipv4 "$h"; then
    if tcp_open "$priv" "$p"; then
      choice="$priv"
    elif [[ "$is_coord" -eq 1 ]] && tcp_open 127.0.0.1 "$p"; then
      choice="127.0.0.1"
      info "Coordinator: Postgres answers on 127.0.0.1:$p only."
    else
      warn "Cannot reach Postgres at private $priv:$p from this machine."
      if [[ -z "$pub" && "$IS_INTERACTIVE" -eq 1 ]]; then
        while true; do
          pub=""
          prompt_or_env pub "Coordinator PUBLIC IP (worker outside the VCN)" "$COORD_PUBLIC_IP_DEFAULT"
          is_ipv4 "$pub" && break
          warn "Not a valid IPv4 address."
        done
      fi
      if [[ -n "$pub" ]] && tcp_open "$pub" "$p"; then
        choice="$pub"
        ok "Using public IP $pub for Postgres."
      else
        warn "Public IP didn't answer either — keeping private $priv. Check Postgres listen_addresses,"
        warn "pg_hba.conf, the VM firewall and the OCI security list for port $p."
      fi
    fi
  fi

  # 4) inject
  dotenv_set COORD_PRIVATE_IP "$priv"
  [[ -z "$pub" ]] || dotenv_set COORD_PUBLIC_IP "$pub"
  if [[ "$(dotenv_get NFS_SERVER_IP)" != "$priv" ]]; then
    dotenv_set NFS_SERVER_IP "$priv"
    ok "NFS_SERVER_IP -> $priv"
  fi
  local key cur ch new
  for key in CHAPTER_DATABASE_URL DATABASE_URL; do
    cur="$(dotenv_get "$key")"
    [[ -n "$cur" ]] || continue
    ch="$(url_host "$cur")"
    if is_ipv4 "$ch"; then
      if [[ "$ch" != "$choice" ]]; then
        new="$(url_with_host "$cur" "$choice")"
        dotenv_set "$key" "$new"
        ok "$key host $ch -> $choice"
      fi
    else
      info "$key uses hostname '$ch' — left unchanged."
    fi
  done
  ok "Coordinator private=$priv public=${pub:-unset} (saved in .env)"
}
# (END COORD HELPERS)


project_ok() { [[ -f "$APP_FILE" && -f "$REQ_FILE" ]]; }


ensure_project() {
  if project_ok; then
    ok "Project files found."
    return
  fi
  warn "app.py or requirements.txt missing — downloading..."
  [[ -n "$GITHUB_ZIP_URL" ]] || { err "No GITHUB_ZIP_URL"; exit 1; }
  local tmpzip tmpdir inner
  tmpzip="$(mktemp)"
  tmpdir="$(mktemp -d)"
  curl -fsSL "$GITHUB_ZIP_URL" -o "$tmpzip"
  unzip -q "$tmpzip" -d "$tmpdir"
  inner="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d | head -1)"
  [[ -n "$inner" ]] || { err "Empty archive"; exit 1; }
  cp -R "$inner"/* .
  rm -rf "$tmpzip" "$tmpdir"
  project_ok || { err "Download incomplete"; exit 1; }
  ok "Project downloaded."
}


detect_os() {
  [[ -f /etc/os-release ]] || { err "No /etc/os-release"; exit 1; }
  # shellcheck disable=SC1091
  source /etc/os-release
  command -v dnf >/dev/null 2>&1 || { err "dnf required"; exit 1; }
  ok "OS: ${PRETTY_NAME:-$ID}  arch=$ARCH"
}


ensure_sudo() {
  if [[ $EUID -eq 0 ]]; then
    err "Do not run as root. Use: ./\"Start for Linux.sh\""
    exit 1
  fi
  command -v sudo >/dev/null 2>&1 || { err "sudo required"; exit 1; }
  sudo -v
  ok "sudo OK."
}


pkg_installed() { rpm -q "$1" >/dev/null 2>&1; }


# Install packages one-by-one so a missing name never blocks the rest
pkg_install_each() {
  local p
  for p in "$@"; do
    if pkg_installed "$p"; then
      ok "$p already installed."
      continue
    fi
    info "Installing $p ..."
    if sudo dnf install -y "$p"; then
      ok "$p installed."
    else
      warn "Could not install $p (skipping)."
    fi
  done
}


ensure_basic_tools() {
  info "Basic tools..."
  pkg_install_each ca-certificates curl wget unzip gnupg2 tar file
}


ensure_env_first() {
  info "Checking .env (one-time prompts only for missing keys)..."
  mkdir -p data
  touch "$ENV_FILE"
  chmod 600 "$ENV_FILE"

  local token server_id db_url allowed admin_ids admin_chat
  local cap daily tmin tmax headless

  token="$(dotenv_get BOT_TOKENn)"
  server_id="$(dotenv_get SERVER_IDn)"
  db_url="$(dotenv_get CHAPTER_DATABASE_URL)"
  [[ -n "$db_url" ]] || db_url="$(dotenv_get DATABASE_URL)"
  allowed="$(dotenv_get ALLOWED_USER_IDS)"
  admin_ids="$(dotenv_get ADMIN_USER_IDS)"
  admin_chat="$(dotenv_get ADMIN_CHAT_ID)"
  cap="$(dotenv_get CHAPTER_CAP)"
  daily="$(dotenv_get DAILY_TASK_LIMIT)"
  tmin="$(dotenv_get CHAPTER_THROTTLE_MIN)"
  tmax="$(dotenv_get CHAPTER_THROTTLE_MAX)"
  headless="$(dotenv_get HEADLESS)"

  if [[ "$IS_INTERACTIVE" -eq 0 ]]; then
    if [[ -z "$token" || "$token" == *"your_token"* ]]; then
      err "Non-interactive: set BOT_TOKENn in .env or environment."
      exit 1
    fi
    # Do not invent a coordinator id offline; app.py picks a random worker id if unset.
    ok ".env present (non-interactive)."
    return
  fi

  local need_wizard=0
  if [[ -z "$token" || "$token" == *"your_token"* ]]; then need_wizard=1; fi
  if [[ -z "$server_id" ]]; then need_wizard=1; fi

  if [[ "$need_wizard" -eq 0 ]]; then
    ok "BOT_TOKENn and SERVER_IDn already set — skipping prompts."
    ok "  SERVER_IDn=$server_id  (edit .env or /set to change)"
    [[ -n "$(dotenv_get CLOUDFLARED_BIN)" ]] || dotenv_set CLOUDFLARED_BIN "$CLOUDFLARED_BIN_PATH"
    [[ -n "$(dotenv_get NOVNC_WEB_DIR)" ]] || dotenv_set NOVNC_WEB_DIR "$NOVNC_DIR"
    [[ -n "$(dotenv_get CHROME_PROFILE_DIR)" ]] || dotenv_set CHROME_PROFILE_DIR "data/chrome-profile"
    [[ -n "$(dotenv_get REMOTE_SOLVE)" ]] || dotenv_set REMOTE_SOLVE "1"
    return
  fi

  echo
  echo "=========================================="
  echo "   First-time .env setup (one time only)"
  echo "=========================================="
  echo "Later: edit .env or use bot /set — this script will not ask again."
  echo

  if [[ -z "$token" || "$token" == *"your_token"* ]]; then
    token="${BOT_TOKENn:-}"
    while true; do
      prompt_or_env token "BOT_TOKENn (required, not BOT_TOKEN)" ""
      [[ -n "$token" ]] && break
      warn "Token required."
    done
    dotenv_set BOT_TOKENn "$token"
  else
    ok "BOT_TOKENn already set."
  fi

  if [[ -z "$server_id" ]]; then
    server_id="${SERVER_IDn:-}"
    echo
    echo "SERVER_IDn — unique id for this WTR machine (s4 = coordinator)."
    echo "  s1     = coordinator (by convention)"
    echo "  s2-s10 = workers"
    prompt_or_env server_id "SERVER_IDn (blank=random worker; s4=coordinator)" ""
    server_id="$(echo "$server_id" | tr '[:upper:]' '[:lower:]' | xargs)"
    [[ -n "$server_id" ]] || server_id=""
    if [[ -n "$server_id" ]]; then dotenv_set SERVER_IDn "$server_id"; fi
  else
    ok "SERVER_IDn already set: $server_id"
  fi

  # Northflank = light writes (tasks, heartbeats, premium, email locks).
  db_password="$(dotenv_get DB_PASSWORD)"
  if [[ -z "$db_password" ]]; then
    echo
    echo "DB_PASSWORD — Northflank shared TASK queue (multi-worker)."
    echo "  Leave empty = local SQLite tasks only (single server)."
    echo "  Host/db/user are built into app.py; only the password is in .env."
    db_password=""
    prompt_or_env db_password "DB_PASSWORD (Northflank tasks, optional)" ""
    dotenv_set DB_PASSWORD "$db_password"
  else
    ok "DB_PASSWORD already set (not re-prompting)."
  fi

  # Coordinator Postgres = heavy chapter metadata (pulls per chapter, chapter index).
  if [[ -z "$db_url" ]]; then
    echo
    echo "CHAPTER_DATABASE_URL — coordinator CHAPTER metadata Postgres (same-region workers)."
    echo "  Per-chapter pull records and chapter index go here (not Northflank)."
    echo "  Example: postgresql://wtr:pass@COORD_PRIVATE_IP:5432/wtr_chapters"
    echo "  Leave empty = local SQLite for chapter metadata."
    db_url="${CHAPTER_DATABASE_URL:-${DATABASE_URL:-}}"
    prompt_or_env db_url "CHAPTER_DATABASE_URL (coordinator chapters, optional)" ""
    if [[ -n "$db_url" ]]; then dotenv_set CHAPTER_DATABASE_URL "$db_url"; fi
  else
    ok "CHAPTER_DATABASE_URL already set (not re-prompting)."
  fi

  # NFS export range. The coordinator address itself (NFS_SERVER_IP and the
  # Postgres host) is handled by ensure_coordinator_address.
  nfs_cidr="$(dotenv_get NFS_EXPORT_CIDR)"
  if [[ -z "$nfs_cidr" ]]; then
    prompt_or_env nfs_cidr "NFS_EXPORT_CIDR (VCN)" "10.0.0.0/16"
    dotenv_set NFS_EXPORT_CIDR "${nfs_cidr:-10.0.0.0/16}"
  fi

  qp="$(dotenv_get QUEUE_POOL)"
  if [[ -z "$qp" ]]; then
    echo
    echo "QUEUE_POOL — which tasks this machine claims:"
    echo "  normal  = free queue (default)"
    echo "  premium = premium queue only"
    echo "  both    = either"
    qp=""
    prompt_or_env qp "QUEUE_POOL" "normal"
    dotenv_set QUEUE_POOL "${qp:-normal}"
  else
    ok "QUEUE_POOL already set: $qp"
  fi

  lib="$(dotenv_get NFS_LIBRARY_PATH)"
  [[ -n "$lib" ]] || lib="$(dotenv_get LIBRARY_DIR)"
  if [[ -z "$lib" ]]; then
    echo
    echo "NFS_LIBRARY_PATH — chapter files root (NFS mount on workers, or local data/library)."
    echo "  Example: /home/opc/data/library"
    lib=""
    prompt_or_env lib "NFS_LIBRARY_PATH (optional, default data/library)" ""
    if [[ -n "$lib" ]]; then
      dotenv_set NFS_LIBRARY_PATH "$lib"
    fi
  else
    ok "NFS_LIBRARY_PATH already set: $lib"
  fi

  if [[ -z "$cap" ]]; then
    prompt_or_env allowed "ALLOWED_USER_IDS (optional)" ""
    prompt_or_env admin_ids "ADMIN_USER_IDS (optional)" ""
    prompt_or_env admin_chat "ADMIN_CHAT_ID (optional)" ""
    prompt_or_env cap "CHAPTER_CAP" "0"
    prompt_or_env daily "DAILY_TASK_LIMIT" "0"
    prompt_or_env tmin "CHAPTER_THROTTLE_MIN" "18"
    prompt_or_env tmax "CHAPTER_THROTTLE_MAX" "24"
    prompt_or_env headless "HEADLESS (0=visible for Turnstile)" "0"
    local remote_solve=""
    prompt_or_env remote_solve "REMOTE_SOLVE (1=send user a one-time Turnstile link)" "1"
    dotenv_set ALLOWED_USER_IDS "$allowed"
    dotenv_set ADMIN_USER_IDS "$admin_ids"
    dotenv_set ADMIN_CHAT_ID "$admin_chat"
    dotenv_set OUTPUT_GROUPS ""
    dotenv_set CHAPTER_CAP "${cap:-0}"
    dotenv_set DAILY_TASK_LIMIT "${daily:-0}"
    dotenv_set CHAPTER_THROTTLE_MIN "${tmin:-18}"
    dotenv_set CHAPTER_THROTTLE_MAX "${tmax:-24}"
    dotenv_set PROGRESS_UPDATE_SECONDS "25"
    dotenv_set HEADLESS "${headless:-0}"
    dotenv_set REMOTE_SOLVE "${remote_solve:-1}"
  fi

  dotenv_set CHROME_PROFILE_DIR "data/chrome-profile"
  dotenv_set CLOUDFLARED_BIN "$CLOUDFLARED_BIN_PATH"
  dotenv_set NOVNC_WEB_DIR "$NOVNC_DIR"
  dotenv_set VNC_PORT "$VNC_PORT"
  dotenv_set NOVNC_PORT "$NOVNC_PORT"
  # Older installs: default ON if key missing
  [[ -n "$(dotenv_get REMOTE_SOLVE)" ]] || dotenv_set REMOTE_SOLVE "1"

  ok ".env ready (SERVER_IDn=$(dotenv_get SERVER_IDn))."
}


pick_python_bin() {
  local cand
  for cand in python3.12 python3.11 python3.10 python3; do
    if command -v "$cand" >/dev/null 2>&1; then
      if "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
        echo "$cand"
        return 0
      fi
    fi
  done
  return 1
}


ensure_python() {
  local bin=""
  bin="$(pick_python_bin 2>/dev/null || true)"
  if [[ -n "$bin" ]]; then
    export WTR_PYTHON_BIN="$bin"
    ok "Python: $($bin --version 2>&1) ($bin)"
    return
  fi
  warn "Python 3.10+ missing — installing..."
  pkg_install_each python3 python3-pip python3-devel
  pkg_install_each python3.12 python3.12-pip python3.12-devel
  pkg_install_each python3.11 python3.11-pip python3.11-devel
  pkg_install_each gcc gcc-c++ make libffi-devel openssl-devel
  bin="$(pick_python_bin 2>/dev/null || true)"
  export WTR_PYTHON_BIN="${bin:-python3}"
  command -v "$WTR_PYTHON_BIN" >/dev/null || { err "No python"; exit 1; }
  ok "Using $WTR_PYTHON_BIN"
}


ensure_venv() {
  if [[ -x "$VENV_PY" ]] && "$VENV_PY" -m pip --version >/dev/null 2>&1; then
    ok "venv OK."
    return
  fi
  [[ -d .venv ]] && rm -rf .venv
  info "Creating .venv..."
  "${WTR_PYTHON_BIN:-python3}" -m venv .venv
  "$VENV_PY" -m ensurepip --upgrade 2>/dev/null || true
  "$VENV_PY" -m pip --version >/dev/null || { err "pip missing in venv"; exit 1; }
  ok "venv created."
}


ensure_deps() {
  info "pip install -r requirements.txt ..."
  "$VENV_PY" -m pip install --upgrade pip setuptools wheel
  "$VENV_PY" -m pip install -r "$REQ_FILE"
  "$VENV_PY" -m pip install 'websockify>=0.11' || true
  "$VENV_PY" -m pip install 'psycopg2-binary>=2.9' || true
  ok "Python deps installed."
}


chrome_installed() {
  command -v google-chrome >/dev/null 2>&1 \
    || command -v google-chrome-stable >/dev/null 2>&1
}


ensure_chrome() {
  if chrome_installed; then
    ok "Google Chrome: $(command -v google-chrome || command -v google-chrome-stable)"
    return
  fi
  local tmp_rpm
  tmp_rpm="$(mktemp --suffix=.rpm)"
  case "$ARCH" in
    x86_64|amd64)
      info "Downloading Chrome x86_64 RPM..."
      curl -fL "https://dl.google.com/linux/direct/google-chrome-stable_current_x86_64.rpm" -o "$tmp_rpm"
      sudo dnf install -y "$tmp_rpm" || true
      ;;
    aarch64|arm64)
      info "Downloading Chrome aarch64 RPM..."
      if curl -fL "https://dl.google.com/linux/direct/google-chrome-stable_current_aarch64.rpm" -o "$tmp_rpm" 2>/dev/null; then
        sudo dnf install -y "$tmp_rpm" || true
      elif curl -fL "https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.rpm" -o "$tmp_rpm" 2>/dev/null; then
        sudo dnf install -y "$tmp_rpm" || true
      else
        err "Chrome ARM RPM not available."
        rm -f "$tmp_rpm"
        exit 1
      fi
      ;;
    *)
      err "Unsupported arch: $ARCH"
      rm -f "$tmp_rpm"
      exit 1
      ;;
  esac
  rm -f "$tmp_rpm"
  chrome_installed || { err "Chrome install failed"; exit 1; }
  ok "Google Chrome installed."
}


uc_driver_path() {
  local p
  p="$("$VENV_PY" -c 'import pathlib, seleniumbase; print(pathlib.Path(seleniumbase.__file__).parent / "drivers" / "uc_driver")' 2>/dev/null || true)"
  if [[ -n "$p" ]]; then
    echo "$p"
  else
    echo ".venv/lib/python3.12/site-packages/seleniumbase/drivers/uc_driver"
  fi
}


ensure_arm_uc_driver() {
  case "$ARCH" in
    aarch64|arm64) ;;
    *) return 0 ;;
  esac

  [[ -x "$VENV_PY" ]] || return 0

  local dest
  dest="$(uc_driver_path)"
  mkdir -p "$(dirname "$dest")"

  if [[ -e "$dest" ]]; then
    local kind
    kind="$(file -b "$dest" 2>/dev/null || true)"
    if echo "$kind" | grep -qiE 'ARM aarch64|aarch64'; then
      ok "uc_driver already aarch64 — not replacing."
      return 0
    fi
    warn "uc_driver is not aarch64 ($kind) — replacing from Chrome for Testing..."
  else
    info "No uc_driver yet — fetching linux-arm64 chromedriver..."
  fi

  if ! chrome_installed; then
    warn "Chrome not installed; skip ARM driver fetch."
    return 0
  fi

  local ver
  ver="$(google-chrome --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  [[ -n "$ver" ]] || ver="$(google-chrome-stable --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  if [[ -z "$ver" ]]; then
    warn "Could not read Chrome version."
    return 0
  fi
  info "Chrome version $ver — downloading chromedriver linux-arm64..."

  local tmp src
  tmp="$(mktemp -d)"
  if ! curl -fL \
      "https://storage.googleapis.com/chrome-for-testing-public/${ver}/linux-arm64/chromedriver-linux-arm64.zip" \
      -o "$tmp/cd.zip"; then
    warn "Download failed for $ver linux-arm64 chromedriver."
    rm -rf "$tmp"
    return 0
  fi
  unzip -q -o "$tmp/cd.zip" -d "$tmp"
  src="$(find "$tmp" -type f -name chromedriver | head -1)"
  if [[ -z "$src" || ! -f "$src" ]]; then
    warn "chromedriver binary not found in zip."
    rm -rf "$tmp"
    return 0
  fi
  cp "$src" "$dest"
  chmod +x "$dest"
  rm -rf "$tmp"
  ok "Installed aarch64 uc_driver → $dest"
  file "$dest" || true
}


ensure_display_packages() {
  info "Display / VNC packages (one at a time; no openbox)..."
  pkg_install_each xorg-x11-server-Xvfb tigervnc-server xorg-x11-xauth mesa-libGL
}


ensure_novnc() {
  if [[ -f "$NOVNC_DIR/vnc.html" ]]; then
    ok "noVNC: $NOVNC_DIR"
    return
  fi
  info "Installing noVNC..."
  local tmp
  tmp="$(mktemp -d)"
  if curl -fsSL "https://github.com/novnc/noVNC/archive/refs/tags/v1.5.0.tar.gz" -o "$tmp/novnc.tgz"; then
    tar -xzf "$tmp/novnc.tgz" -C "$tmp"
    rm -rf "$NOVNC_DIR"
    mv "$tmp"/noVNC-* "$NOVNC_DIR"
    ok "noVNC installed."
  else
    warn "noVNC download failed."
  fi
  rm -rf "$tmp"
}


ensure_cloudflared() {
  if command -v cloudflared >/dev/null 2>&1; then
    ok "cloudflared: $(command -v cloudflared)"
    dotenv_set CLOUDFLARED_BIN "$(command -v cloudflared)"
    return
  fi
  if [[ -x "$CLOUDFLARED_BIN_PATH" ]]; then
    ok "cloudflared: $CLOUDFLARED_BIN_PATH"
    dotenv_set CLOUDFLARED_BIN "$CLOUDFLARED_BIN_PATH"
    return
  fi
  info "Installing cloudflared..."
  mkdir -p "$(dirname "$CLOUDFLARED_BIN_PATH")"
  local url=""
  case "$ARCH" in
    x86_64|amd64) url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" ;;
    aarch64|arm64) url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64" ;;
    *) warn "No cloudflared for $ARCH"; return ;;
  esac
  if curl -fL "$url" -o "$CLOUDFLARED_BIN_PATH"; then
    chmod +x "$CLOUDFLARED_BIN_PATH"
    dotenv_set CLOUDFLARED_BIN "$CLOUDFLARED_BIN_PATH"
    ok "cloudflared installed."
  else
    warn "cloudflared download failed."
  fi
}


start_xvfb_if_needed() {
  if pgrep -f "Xvfb :${DISPLAY_NUM}" >/dev/null 2>&1; then
    ok "Xvfb :${DISPLAY_NUM} running."
  else
    if ! command -v Xvfb >/dev/null 2>&1; then
      warn "Xvfb not installed."
      return
    fi
    info "Starting Xvfb :${DISPLAY_NUM}..."
    nohup Xvfb ":${DISPLAY_NUM}" -screen 0 1280x720x24 -ac +extension GLX +render -noreset \
      >>"${HOME}/xvfb.log" 2>&1 &
    sleep 1
    ok "Xvfb started."
  fi
}

# ---------------------------------------------------------------------------
# NFS: s4 exports library; other servers mount it
# Defaults (override in .env): NFS_SERVER_IP, NFS_EXPORT_CIDR, NFS_LIBRARY_PATH
# ---------------------------------------------------------------------------
# Worker side: a mount (or fstab line) that still points at the coordinator's OLD
# address would otherwise be reported as "already mounted" and never fixed.
fix_stale_nfs() {
  local lib="$1" ip="$2" src want tmp
  want="$ip:$lib"
  # findmnt only reads /proc, so it cannot hang on a dead NFS server.
  src="$(findmnt -rn -o SOURCE -M "$lib" 2>/dev/null | head -1 || true)"
  if [[ -n "$src" && "$src" != "$want" ]]; then
    warn "NFS at $lib is mounted from $src, expected $want — detaching the old mount."
    sudo umount -f -l "$lib" 2>/dev/null || sudo umount -l "$lib" 2>/dev/null || true
  fi
  if [[ -f /etc/fstab ]] && awk -v m="$lib" -v w="$want" \
      '$1 !~ /^#/ && $2 == m && $3 ~ /^nfs/ && $1 != w { f = 1 } END { exit f ? 0 : 1 }' /etc/fstab; then
    tmp="$(mktemp)"
    awk -v m="$lib" -v w="$want" \
      '!($1 !~ /^#/ && $2 == m && $3 ~ /^nfs/ && $1 != w) { print }' /etc/fstab >"$tmp"
    if [[ -s "$tmp" ]]; then
      sudo cp /etc/fstab /etc/fstab.wtr.bak 2>/dev/null || true
      sudo cp "$tmp" /etc/fstab && ok "Removed old NFS entry for $lib from /etc/fstab (backup: /etc/fstab.wtr.bak)"
    fi
    rm -f "$tmp"
  fi
}


# Coordinator side: warn-only checks (never edits Postgres or the firewall).
check_coordinator_services() {
  local priv port la
  priv="$(dotenv_get COORD_PRIVATE_IP)"
  [[ -n "$priv" ]] || return 0
  port="$(url_port "$(dotenv_get CHAPTER_DATABASE_URL)")"
  if command -v psql >/dev/null 2>&1 && sudo -n -u postgres true 2>/dev/null; then
    la="$(sudo -n -u postgres psql -tAc 'SHOW listen_addresses' 2>/dev/null | head -1 || true)"
    if [[ -n "$la" ]]; then
      if [[ "$la" == "*" || "$la" == *"0.0.0.0"* || "$la" == *"$priv"* ]]; then
        ok "Postgres listen_addresses='$la' covers $priv"
      else
        warn "Postgres listen_addresses='$la' does NOT include $priv — workers cannot connect."
        warn "  Fix: set listen_addresses = '*' (or '$priv') in postgresql.conf, then restart Postgres."
      fi
    fi
  fi
  if tcp_open "$priv" "$port"; then
    ok "Postgres answers on $priv:$port"
  else
    warn "Nothing answers on $priv:$port (Postgres down, wrong listen_addresses, or firewall)."
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && sudo -n firewall-cmd --state >/dev/null 2>&1; then
    if ! sudo -n firewall-cmd --list-all 2>/dev/null | grep -qE "postgresql|${port}/tcp"; then
      warn "firewalld has no rule for Postgres. Run: sudo firewall-cmd --permanent --add-service=postgresql && sudo firewall-cmd --reload"
    fi
  fi
  warn "Also confirm pg_hba.conf allows the VCN range, and the OCI security list allows 5432 and 2049 from it."
}


ensure_nfs() {
  local sid lib ip cidr
  sid="$(dotenv_get SERVER_IDn)"
  [[ -n "$sid" ]] || sid="$(dotenv_get SERVER_ID)"
  lib="$(dotenv_get NFS_LIBRARY_PATH)"
  [[ -n "$lib" ]] || lib="${HOME}/data/library"
  ip="$(dotenv_get NFS_SERVER_IP)"
  [[ -n "$ip" ]] || ip="$(dotenv_get COORD_PRIVATE_IP)"
  [[ -n "$ip" ]] || ip="$COORD_PRIVATE_IP_DEFAULT"
  cidr="$(dotenv_get NFS_EXPORT_CIDR)"
  [[ -n "$cidr" ]] || cidr="10.0.0.0/16"

  # Must run before anything touches $lib: stat/ls on a dead NFS mount can hang.
  if ! [[ "${sid,,}" == "s4" || "${sid,,}" == "coord" || "${sid,,}" == "coordinator" ]]; then
    fix_stale_nfs "$lib" "$ip"
  fi

  info "Checking NFS library at $lib (SERVER_IDn=${sid:-unset})..."
  mkdir -p "$(dirname "$lib")" 2>/dev/null || sudo mkdir -p "$(dirname "$lib")"
  [[ -d "$lib" ]] || sudo mkdir -p "$lib"
  # Top level only: a recursive chown on $(dirname "$lib") would walk the whole
  # NFS library over the network and look like the script hung.
  if [[ "$(stat -c %u "$(dirname "$lib")" 2>/dev/null)" != "$(id -u)" ]]; then
    sudo chown "$(id -u):$(id -g)" "$(dirname "$lib")" 2>/dev/null || true
  fi

  # Install NFS tools only when missing (was running dnf/apt on every start).
  if ! command -v mount.nfs >/dev/null 2>&1 && ! command -v exportfs >/dev/null 2>&1; then
    info "Installing NFS packages..."
    if command -v dnf >/dev/null 2>&1; then
      sudo dnf install -y nfs-utils >/dev/null 2>&1 || true
    elif command -v apt-get >/dev/null 2>&1; then
      sudo apt-get install -y nfs-common nfs-kernel-server >/dev/null 2>&1 || true
    fi
  fi

  if [[ "${sid,,}" == "s4" || "${sid,,}" == "coord" || "${sid,,}" == "coordinator" ]]; then
    info "NFS server mode (SERVER_IDn=$sid) exporting $lib to $cidr"
    if [[ "$(stat -c %u "$lib" 2>/dev/null)" != "$(id -u)" ]]; then
      sudo chown "$(id -u):$(id -g)" "$lib" 2>/dev/null || true
    fi
    sudo chmod 775 "$lib" 2>/dev/null || true
    echo "$lib $cidr(rw,sync,no_subtree_check,no_root_squash)" | sudo tee /etc/exports >/dev/null
    sudo systemctl enable --now nfs-server 2>/dev/null || sudo systemctl enable --now nfs-kernel-server 2>/dev/null || true
    sudo exportfs -ra 2>/dev/null || true
    if command -v firewall-cmd >/dev/null 2>&1; then
      sudo firewall-cmd --permanent --add-service=nfs 2>/dev/null || true
      sudo firewall-cmd --permanent --add-service=rpc-bind 2>/dev/null || true
      sudo firewall-cmd --permanent --add-service=mountd 2>/dev/null || true
      sudo firewall-cmd --reload 2>/dev/null || true
    fi
    ok "NFS export ready: $lib"
    check_coordinator_services
  else
    info "NFS client mode (SERVER_IDn=${sid:-worker}) mount $ip:$lib → $lib"
    if timeout 10 mountpoint -q "$lib" 2>/dev/null; then
      ok "NFS already mounted at $lib"
    else
      tcp_open "$ip" 2049 || warn "Cannot reach $ip:2049 — wrong COORD_PRIVATE_IP, NFS server down, or OCI security list/firewall blocks 2049."
      if timeout 30 sudo mount -t nfs4 -o vers=4,timeo=30,retrans=2 "$ip:$lib" "$lib" 2>/dev/null; then
        ok "Mounted NFS $ip:$lib"
      else
        warn "NFS mount failed ($ip:$lib). Check export, firewall, and COORD_PRIVATE_IP / NFS_SERVER_IP in .env"
      fi
    fi
    if ! grep -qF "$ip:$lib" /etc/fstab 2>/dev/null; then
      echo "$ip:$lib $lib nfs4 defaults,_netdev 0 0" | sudo tee -a /etc/fstab >/dev/null || true
    fi
  fi
  # chrome-profile must stay local and writable
  mkdir -p "${HOME}/data/chrome-profile" 2>/dev/null || true
  if [[ "$(stat -c %u "${HOME}/data/chrome-profile" 2>/dev/null)" != "$(id -u)" ]]; then
    sudo chown -R "$(id -u):$(id -g)" "${HOME}/data/chrome-profile" 2>/dev/null || true
  fi
  ok "NFS step done."
}


start_vnc_if_needed() {
  if pgrep -x x0vncserver >/dev/null 2>&1 || ss -ltn 2>/dev/null | grep -q ":${VNC_PORT}"; then
    ok "x0vncserver / :${VNC_PORT} up."
    return
  fi
  local vnc_bin
  vnc_bin="$(command -v x0vncserver || true)"
  if [[ -z "$vnc_bin" ]]; then
    warn "x0vncserver not found."
    return
  fi
  info "Starting x0vncserver..."
  nohup "$vnc_bin" -display ":${DISPLAY_NUM}" -rfbport "$VNC_PORT" \
    -localhost yes -SecurityTypes None >>"${HOME}/x0vncserver.log" 2>&1 &
  sleep 1
  ok "x0vncserver started."
}


start_websockify_if_needed() {
  if ss -ltn 2>/dev/null | grep -q ":${NOVNC_PORT}"; then
    ok "websockify / :${NOVNC_PORT} up."
    return
  fi
  [[ -f "$NOVNC_DIR/vnc.html" ]] || { warn "noVNC missing"; return; }
  [[ -x "$VENV_PY" ]] || return
  info "Starting websockify..."
  nohup "$VENV_PY" -u -m websockify --web "$NOVNC_DIR" \
    "127.0.0.1:${NOVNC_PORT}" "127.0.0.1:${VNC_PORT}" \
    >>"${HOME}/websockify.log" 2>&1 &
  sleep 1
  ok "websockify started."
}


ensure_cron_watchdogs() {
  local tmp vnc_bin
  tmp="$(mktemp)"
  crontab -l 2>/dev/null | grep -v 'x0vncserver' | grep -v 'websockify' | grep -v "Xvfb :${DISPLAY_NUM}" >"$tmp" || true
  vnc_bin="$(command -v x0vncserver || echo /usr/bin/x0vncserver)"
  cat >>"$tmp" <<EOF
@reboot /usr/bin/Xvfb :${DISPLAY_NUM} -screen 0 1280x720x24 -ac +extension GLX +render -noreset >> ${HOME}/xvfb.log 2>&1
@reboot sleep 2; ${vnc_bin} -display :${DISPLAY_NUM} -rfbport ${VNC_PORT} -localhost yes -SecurityTypes None >> ${HOME}/x0vncserver.log 2>&1
@reboot sleep 3; ${PWD}/.venv/bin/python -u -m websockify --web ${NOVNC_DIR} 127.0.0.1:${NOVNC_PORT} 127.0.0.1:${VNC_PORT} >> ${HOME}/websockify.log 2>&1
*/5 * * * * pgrep -f 'Xvfb :${DISPLAY_NUM}' >/dev/null || /usr/bin/Xvfb :${DISPLAY_NUM} -screen 0 1280x720x24 -ac +extension GLX +render -noreset >> ${HOME}/xvfb.log 2>&1
*/5 * * * * pgrep -x x0vncserver >/dev/null || ${vnc_bin} -display :${DISPLAY_NUM} -rfbport ${VNC_PORT} -localhost yes -SecurityTypes None >> ${HOME}/x0vncserver.log 2>&1
*/5 * * * * ss -ltn | grep -q ':${NOVNC_PORT}' || ${PWD}/.venv/bin/python -u -m websockify --web ${NOVNC_DIR} 127.0.0.1:${NOVNC_PORT} 127.0.0.1:${VNC_PORT} >> ${HOME}/websockify.log 2>&1
EOF
  crontab "$tmp"
  rm -f "$tmp"
  ok "Cron watchdogs installed."
}


ensure_data_dir() { mkdir -p data data/chrome-profile data/library; }
mark_setup_done() { ensure_data_dir; date -Iseconds >"$MARKER"; }
test_setup_done() {
  [[ -f "$MARKER" && -x "$VENV_PY" && -f "$ENV_FILE" ]] \
    && "$VENV_PY" -m pip --version >/dev/null 2>&1
}


fix_project_permissions() {
  local u g
  u="$(id -un)"; g="$(id -gn)"
  for item in .venv data "$ENV_FILE"; do
    [[ -e "$item" ]] && sudo chown -R "$u:$g" "$item" 2>/dev/null || true
  done
}


stop_chrome_if_needed() {
  info "Stopping previous app.py / Chrome / driver..."
  pkill -9 -f 'app\.py|uc_driver|google-chrome|chromedriver' 2>/dev/null || true
  sleep 2
  ok "Cleared."
}


mkdir -p data
detect_interactive

echo
echo "=========================================="
echo "   WTR-Lab Start (x86_64 + aarch64)"
echo "=========================================="
echo

detect_os
ensure_sudo
ensure_basic_tools
ensure_project
ensure_data_dir
ensure_env_first
ensure_coordinator_address

if ! test_setup_done; then
  info "First-time setup..."
  ensure_python
  ensure_display_packages
  ensure_chrome
  ensure_venv
  ensure_deps
  ensure_arm_uc_driver
  ensure_novnc
  ensure_cloudflared
  mark_setup_done
  fix_project_permissions
  ok "Setup complete."
else
  ok "Setup already done — skip installs; start services + app only."
  if [[ ! -x "$VENV_PY" ]]; then
    ensure_python
    ensure_venv
    ensure_deps
  fi
  chrome_installed || ensure_chrome
  ensure_arm_uc_driver
fi

export DISPLAY=":${DISPLAY_NUM}"
ensure_nfs
start_xvfb_if_needed
start_vnc_if_needed
start_websockify_if_needed
ensure_cron_watchdogs

stop_chrome_if_needed

echo
echo "=========================================="
echo "          Starting app.py"
echo "=========================================="
echo
echo "SERVER_IDn=$(dotenv_get SERVER_IDn)  DISPLAY=$DISPLAY  arch=$ARCH"
if grep -qE '^HEADLESS=0' "$ENV_FILE" 2>/dev/null; then
  echo "HEADLESS=0 — solve Turnstile over VNC, then /solved"
else
  echo "HEADLESS=1 — set HEADLESS=0 in .env for visible Chrome"
fi
echo "VNC 127.0.0.1:${VNC_PORT}  noVNC 127.0.0.1:${NOVNC_PORT}"
echo

LOG_FILE="${HOME}/bot.log"
info "nohup app.py → $LOG_FILE"
nohup "$VENV_PY" "$APP_FILE" >"$LOG_FILE" 2>&1 &
WORKER_PID=$!
sleep 1
if kill -0 "$WORKER_PID" 2>/dev/null; then
  ok "Started PID $WORKER_PID"
  echo "  tail -f $LOG_FILE"
  echo "Stop: pkill -9 -f 'app.py|uc_driver|google-chrome|chromedriver'"
else
  err "app.py failed — see $LOG_FILE"
  exit 1
fi
