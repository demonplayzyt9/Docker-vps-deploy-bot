#!/usr/bin/env bash
# Apollo Docker VPS Bot - complete installer / updater / remote node setup
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/opt/apollo-docker-vps-bot"
VENV="$APP_DIR/venv"
ENV_FILE="/etc/apollo-docker-vps-bot.env"
SERVICE="apollo-docker-vps-bot"
DOCKER_INSTALLER="https://raw.githubusercontent.com/evilsaad0-hash/vm/main/docker-installer.sh"
CF_INSTALLER="https://raw.githubusercontent.com/hopingboyz/linux/main/cloudflare-installer.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info(){ echo -e "${GREEN}[+]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!]${NC} $*"; }
fail(){ echo -e "${RED}[x]${NC} $*" >&2; exit 1; }
need_root(){ [[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Run as root: sudo bash install.sh"; }
has_systemd(){ [[ "$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')" == "systemd" ]] && command -v systemctl >/dev/null 2>&1; }

install_base(){
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl git python3 python3-venv python3-pip python3-dev build-essential jq socat procps iproute2 util-linux
}

install_docker(){
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    info "Docker Engine is already available."
  else
    warn "Docker is missing or unavailable; running the configured Docker installer."
    local tmp; tmp="$(mktemp /tmp/apollo-docker-install.XXXXXX.sh)"
    curl -fsSL "$DOCKER_INSTALLER" -o "$tmp" || { rm -f "$tmp"; fail "Could not download Docker installer."; }
    bash "$tmp"; rm -f "$tmp"
  fi
  if has_systemd; then systemctl enable --now docker || true; fi
  docker info >/dev/null 2>&1 || fail "Docker daemon is unavailable. This provider/container may block Docker or its socket."
}

check_docker_capabilities(){
  docker info >/dev/null 2>&1 || fail "Docker daemon is not responding."
  local driver; driver="$(docker info --format '{{.Driver}}' 2>/dev/null || echo unknown)"
  info "Docker storage driver: $driver"
  docker run --rm --pull=missing hello-world >/dev/null 2>&1 || warn "Docker image pull/run test failed; check registry access and provider restrictions."
  if docker run --rm --pull=missing --storage-opt size=128m alpine:3.20 true >/dev/null 2>&1; then
    info "Writable-layer disk quota test passed."
  else
    warn "Writable-layer quota test failed. RAM/CPU limits may work, but disk quotas are not supported by this host configuration. VPS creation requiring a hard disk quota may fail safely."
  fi
  info "CPU quota visible to Docker host: $(docker run --rm --entrypoint sh alpine:3.20 -c 'cat /sys/fs/cgroup/cpu.max 2>/dev/null || nproc' 2>/dev/null || nproc)"
}

install_cloudflare_tunnel(){
  local choice protocol token tmp
  echo
  echo "Cloudflare Tunnel setup"
  echo "  1) Install / configure (Auto transport - recommended)"
  echo "  2) Install / configure (HTTP2 fallback)"
  echo "  3) Skip Cloudflare for now"
  read -rp "Choose [1/2/3, default 1]: " choice; choice="${choice:-1}"
  case "$choice" in
    3) info "Cloudflare setup skipped. You can configure it later and rerun install.sh."; return 0;;
    1) protocol=1;;
    2) protocol=2;;
    *) fail "Invalid Cloudflare option.";;
  esac
  if has_systemd && command -v cloudflared >/dev/null 2>&1 && systemctl is-active --quiet cloudflared; then
    info "An active cloudflared service already exists; preserving its current tunnel configuration."
    return 0
  fi
  if ! has_systemd; then warn "systemd is unavailable in this environment; cloudflared service installation may not persist. Skipping Cloudflare installer here."; return 0; fi
  read -rsp "Cloudflare Tunnel token (hidden input): " token; echo
  [[ -n "$token" ]] || fail "Cloudflare token cannot be empty."
  tmp="$(mktemp /tmp/apollo-cloudflare-install.XXXXXX.sh)"
  if ! curl -fsSL "$CF_INSTALLER" -o "$tmp"; then rm -f "$tmp"; unset token; fail "Could not download Cloudflare installer."; fi
  chmod 700 "$tmp"
  warn "Running the selected third-party Cloudflare installer as root. Review its source before production use."
  if ! printf '%s\n%s\n' "$protocol" "$token" | bash "$tmp"; then
    rm -f "$tmp"; unset token; fail "Cloudflare installer returned an error."
  fi
  rm -f "$tmp"; unset token
  if ! systemctl is-active --quiet cloudflared; then warn "cloudflared is not active yet. Check: journalctl -u cloudflared -n 80 --no-pager"; fi
}

copy_release(){
  mkdir -p "$APP_DIR" "$APP_DIR/tests"
  for f in bot.py docker_node_agent.py requirements.txt README.md install.sh .gitignore .env.example check.sh run.sh tests/test_cpu_limits.py; do
    [[ -f "$ROOT_DIR/$f" ]] && install -m 0644 "$ROOT_DIR/$f" "$APP_DIR/$f"
  done
  chmod 0755 "$APP_DIR/install.sh" "$APP_DIR/check.sh" "$APP_DIR/run.sh"
  install -m 0755 "$APP_DIR/docker_node_agent.py" /usr/local/bin/docker_node_agent.py
}

write_env(){
  local token owner_id botname prefix extra_admin author
  echo
  read -rsp "Primary Discord account ID (private input): " owner_id; echo
  [[ "$owner_id" =~ ^[0-9]{15,25}$ ]] || fail "Enter a valid numeric Discord account ID."
  read -rp "Bot display name [Apollo Docker VPS]: " botname; botname="${botname:-Apollo Docker VPS}"
  read -rp "Bot author [apollo12_5]: " author; author="${author:-apollo12_5}"
  read -rp "Command prefix [$]: " prefix; prefix="${prefix:-$}"
  read -rp "Additional admin Discord ID (optional): " extra_admin
  read -rsp "Discord bot token (hidden input): " token; echo
  [[ -n "$token" && "$token" != *$'\n'* ]] || fail "Discord token cannot be empty or contain a newline."
  [[ "$botname" != *$'\n'* && "$author" != *$'\n'* && "$prefix" != *$'\n'* ]] || fail "Configuration values must be single-line text."
  [[ -z "$extra_admin" || "$extra_admin" =~ ^[0-9]{15,25}$ ]] || fail "Additional admin ID must be numeric."
  umask 077
  printf 'APOLLO_OWNER_ID=%s\nDISCORD_TOKEN=%s\nBOT_NAME=%s\nPREFIX=%s\nEXTRA_ADMIN_IDS=%s\nBOT_DEVELOPER=%s\n' \
    "$owner_id" "$token" "$botname" "$prefix" "$extra_admin" "$author" > "$ENV_FILE"
  chmod 0600 "$ENV_FILE"
  unset token owner_id
  info "Private configuration saved with root-only permissions."
}

write_bot_unit(){
  cat > "/etc/systemd/system/${SERVICE}.service" <<EOF
[Unit]
Description=Apollo Docker VPS Discord Bot
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
Environment=PYTHONUNBUFFERED=1
ExecStart=$VENV/bin/python $APP_DIR/bot.py
Restart=always
RestartSec=5
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
EOF
}

start_bot(){
  if has_systemd; then
    write_bot_unit
    systemctl daemon-reload
    systemctl enable --now "$SERVICE"
    sleep 3
    if ! systemctl is-active --quiet "$SERVICE"; then journalctl -u "$SERVICE" -n 60 --no-pager || true; fail "Bot service did not stay active."; fi
    info "Bot service is active. Logs: journalctl -u $SERVICE -f"
  else
    warn "systemd is not PID 1 here (e.g. Codespaces). Starting a background process; it will not survive workspace shutdown."
    if [[ -f "$APP_DIR/bot.pid" ]]; then kill "$(cat "$APP_DIR/bot.pid")" 2>/dev/null || true; fi
    (cd "$APP_DIR" && APOLLO_ENV_FILE="$ENV_FILE" nohup "$VENV/bin/python" -u "$APP_DIR/bot.py" >> "$APP_DIR/bot.log" 2>&1 & echo $! > "$APP_DIR/bot.pid")
    sleep 3
    kill -0 "$(cat "$APP_DIR/bot.pid")" 2>/dev/null || { tail -n 60 "$APP_DIR/bot.log" || true; fail "Bot failed to start. See $APP_DIR/bot.log"; }
    info "Bot process started. Logs: tail -f $APP_DIR/bot.log"
  fi
}

install_bot(){
  need_root; install_base; install_docker; check_docker_capabilities; install_cloudflare_tunnel
  copy_release
  python3 -m venv "$VENV"
  "$VENV/bin/python" -m pip install --upgrade pip wheel setuptools
  "$VENV/bin/python" -m pip install --upgrade -r "$APP_DIR/requirements.txt"
  write_env
  start_bot
}

update_bot(){
  need_root; install_base
  [[ -d "$APP_DIR" ]] || fail "Bot is not installed. Choose Install first."
  copy_release
  "$VENV/bin/python" -m pip install --upgrade pip wheel setuptools
  "$VENV/bin/python" -m pip install --upgrade -r "$APP_DIR/requirements.txt"
  if [[ ! -s "$ENV_FILE" ]] || ! grep -q '^APOLLO_OWNER_ID=[0-9][0-9]*$' "$ENV_FILE"; then
    warn "Legacy configuration detected. The upgraded release now stores the primary account ID privately; please complete the secure configuration prompts."
    write_env
  fi
  if has_systemd; then systemctl daemon-reload; systemctl restart "$SERVICE"; systemctl is-active --quiet "$SERVICE" || fail "Bot failed to restart; check journalctl -u $SERVICE -n 80";
  else
    if [[ -f "$APP_DIR/bot.pid" ]]; then kill "$(cat "$APP_DIR/bot.pid")" 2>/dev/null || true; fi
    (cd "$APP_DIR" && APOLLO_ENV_FILE="$ENV_FILE" nohup "$VENV/bin/python" -u "$APP_DIR/bot.py" >> "$APP_DIR/bot.log" 2>&1 & echo $! > "$APP_DIR/bot.pid")
  fi
  info "Bot source and every declared Python dependency have been updated."
}

install_node_agent(){
  need_root; install_base; install_docker; check_docker_capabilities
  local node_name api_key port service envfile
  read -rp "Node name: " node_name
  [[ "$node_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || fail "Node name must be 1-64 safe characters."
  read -rp "Node API key (from the main bot node registration): " api_key
  [[ ${#api_key} -ge 24 ]] || fail "API key is too short."
  read -rp "Node agent port [8765]: " port; port="${port:-8765}"
  [[ "$port" =~ ^[0-9]{2,5}$ ]] && ((port>=1024 && port<=65535)) || fail "Invalid port."
  install_cloudflare_tunnel
  service="apollo-docker-node-agent-${port}"; envfile="/etc/${service}.env"
  install -m 0755 "$ROOT_DIR/docker_node_agent.py" /usr/local/bin/docker_node_agent.py
  umask 077; printf 'NODE_API_KEY=%s\nNODE_AGENT_PORT=%s\nNODE_NAME=%s\n' "$api_key" "$port" "$node_name" > "$envfile"; chmod 0600 "$envfile"
  if has_systemd; then
    cat > "/etc/systemd/system/${service}.service" <<EOF
[Unit]
Description=Apollo Docker VPS Node Agent - $node_name
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=simple
User=root
EnvironmentFile=$envfile
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 /usr/local/bin/docker_node_agent.py
Restart=always
RestartSec=4
TimeoutStopSec=20

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable --now "$service"
    sleep 2; systemctl is-active --quiet "$service" || { journalctl -u "$service" -n 50 --no-pager || true; fail "Node agent failed to start."; }
  else
    warn "systemd unavailable; node agent will not persist after workspace shutdown."
    nohup env NODE_API_KEY="$api_key" NODE_AGENT_PORT="$port" NODE_NAME="$node_name" python3 /usr/local/bin/docker_node_agent.py >/var/log/${service}.log 2>&1 &
  fi
  echo
  info "Node '$node_name' agent listening locally at http://localhost:$port"
  echo "Cloudflare Zero Trust -> Tunnels -> Public Hostnames -> Service HTTP -> http://localhost:$port"
  echo "Use a separate hostname for this node; do not expose port $port directly."
  echo "Agent logs: journalctl -u $service -f (systemd) or /var/log/${service}.log"
}

menu(){
  while true; do
    echo
    echo "=================================================="
    echo "          APOLLO DOCKER VPS BOT INSTALLER"
    echo "                    apollo12_5"
    echo "=================================================="
    echo "1) Install bot (all files + all Python packages)"
    echo "2) Update / upgrade bot and packages"
    echo "3) Install remote Docker node agent"
    echo "4) Exit"
    read -rp "Select option [1-4]: " choice
    case "$choice" in
      1) install_bot;;
      2) update_bot;;
      3) install_node_agent;;
      4) exit 0;;
      *) warn "Invalid option.";;
    esac
  done
}
menu
