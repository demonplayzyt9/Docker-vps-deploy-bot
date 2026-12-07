#!/usr/bin/env bash
# Docker-only VPS Discord bot installer / updater / remote-node agent
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/opt/apollo-docker-vps-bot"
VENV="$APP_DIR/venv"
ENV_FILE="/etc/apollo-docker-vps-bot.env"
SERVICE="apollo-docker-vps-bot"
NODE_SERVICE="apollo-docker-node-agent"
DOCKER_INSTALLER="https://raw.githubusercontent.com/evilsaad0-hash/vm/main/docker-installer.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info(){ echo -e "${GREEN}[+]${NC} $*"; }
warn(){ echo -e "${YELLOW}[!]${NC} $*"; }
fail(){ echo -e "${RED}[x]${NC} $*" >&2; exit 1; }
need_root(){ [[ $EUID -eq 0 ]] || fail "Run as root: sudo bash install.sh"; }

install_base(){
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl git python3 python3-venv python3-pip jq openssl socat
}

install_docker(){
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    info "Docker daemon is already available."
    return
  fi
  warn "Docker is missing/unavailable. Running the requested Docker installer script."
  curl -fsSL "$DOCKER_INSTALLER" -o /tmp/apollo-docker-installer.sh || fail "Could not download Docker installer."
  bash /tmp/apollo-docker-installer.sh
  rm -f /tmp/apollo-docker-installer.sh
  systemctl enable --now docker || true
  docker info >/dev/null 2>&1 || fail "Docker CLI installed, but daemon is unavailable. This VPS/provider may block Docker."
}

check_docker_capabilities(){
  docker info >/dev/null 2>&1 || fail "Docker daemon is not responding."
  local driver
  driver="$(docker info --format '{{.Driver}}' 2>/dev/null || true)"
  [[ "$driver" == "overlay2" ]] || warn "Storage driver is '$driver'. Per-container disk quotas via --storage-opt may not be supported. VPS creation will fail closed if Docker rejects the requested quota."
  if ! docker run --rm --pull=missing hello-world >/dev/null 2>&1; then
    warn "Docker image pull/run test failed. Check provider networking, registry access and daemon permissions."
  fi
  if ! docker run --rm --pull=missing --storage-opt size=128m alpine:3.20 true >/dev/null 2>&1; then
    warn "Docker writable-layer quota test failed. RAM/CPU can work, but the bot will refuse VPS creation when the requested disk quota cannot be enforced."
  else
    info "Docker writable-layer quota test passed."
  fi
  info "Docker daemon check passed; nested virtualization is not used."
}

install_cloudflare_tunnel(){
  # The supplied installer supports protocol 1=auto and 2=HTTP2. Auto is the
  # correct default: cloudflared negotiates QUIC/HTTP2 according to reachability.
  local script token protocol_choice arch os_id
  need_root
  [[ -r /etc/os-release ]] || fail "Cannot identify Linux distribution."
  . /etc/os-release
  os_id="${ID:-unknown}"
  [[ "$os_id" == "ubuntu" || "$os_id" == "debian" ]] || fail "The requested Cloudflare installer supports Debian/Ubuntu only (detected: $os_id)."
  arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  case "$arch" in
    amd64|arm64|x86_64|aarch64) ;;
    *) fail "Unsupported architecture for the Cloudflare installer: $arch" ;;
  esac
  command -v cloudflared >/dev/null 2>&1 && systemctl is-active --quiet cloudflared && {
    info "Cloudflared is already installed and active; keeping its existing tunnel configuration."
    return
  }
  echo
  info "Installing Cloudflare Tunnel client (Debian/Ubuntu, $arch)."
  info "Protocol 1 (Auto) is selected: Cloudflare negotiates the best available transport."
  info "Protocol 2 (HTTP2) is only a manual fallback for networks that block QUIC/UDP."
  protocol_choice="${APOLLO_CF_PROTOCOL:-1}"
  [[ "$protocol_choice" == "1" || "$protocol_choice" == "2" ]] || fail "APOLLO_CF_PROTOCOL must be 1 or 2."
  read -rsp "Paste this VPS's Cloudflare Tunnel token (from Zero Trust) [input hidden]: " token
  echo
  [[ -n "$token" ]] || fail "Cloudflare Tunnel token cannot be empty."
  script="$(mktemp /tmp/apollo-cloudflare-installer.XXXXXX.sh)"
  if ! curl -fsSL "https://raw.githubusercontent.com/hopingboyz/linux/main/cloudflare-installer.sh" -o "$script"; then
    rm -f "$script"; unset token; fail "Could not download the requested Cloudflare installer."
  fi
  # The upstream script asks first for protocol, then for token/command.
  if ! printf '%s\n%s\n' "$protocol_choice" "$token" | bash "$script"; then
    rm -f "$script"; unset token; fail "Cloudflare Tunnel installation failed."
  fi
  rm -f "$script"
  unset token
  systemctl is-active --quiet cloudflared || fail "Cloudflared service is not active. Check: journalctl -u cloudflared -n 80"
  info "Cloudflare Tunnel installed and active. Configure its Public Hostname route in Zero Trust after the node agent is installed."
}

write_env(){
  mkdir -p /etc
  local token botname prefix extra_admin author
  read -rp "Bot display name [Apollo Docker VPS]: " botname
  botname="${botname:-Apollo Docker VPS}"
  read -rp "Bot author [apollo12_5]: " author
  author="${author:-apollo12_5}"
  read -rp "Command prefix [$]: " prefix
  prefix="${prefix:-$}"
  read -rp "Additional admin Discord ID (optional; built-in owner is fixed): " extra_admin
  read -rsp "Discord bot token: " token; echo
  [[ -n "$token" ]] || fail "Discord token cannot be empty."
  umask 077
  cat > "$ENV_FILE" <<EOF
DISCORD_TOKEN=$token
BOT_NAME=$botname
PREFIX=$prefix
EXTRA_ADMIN_IDS=$extra_admin
BOT_DEVELOPER=$author
EOF
  chmod 600 "$ENV_FILE"
  unset token
}

install_bot(){
  need_root; install_base; install_docker; check_docker_capabilities; install_cloudflare_tunnel
  mkdir -p "$APP_DIR"
  install -m 0644 "$ROOT_DIR/bot.py" "$APP_DIR/bot.py"
  install -m 0755 "$ROOT_DIR/docker_node_agent.py" /usr/local/bin/docker_node_agent.py
  python3 -m venv "$VENV"
  "$VENV/bin/pip" install --upgrade pip wheel
  "$VENV/bin/pip" install --upgrade discord.py requests
  write_env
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
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$SERVICE"
  sleep 3
  if ! systemctl is-active --quiet "$SERVICE"; then
    journalctl -u "$SERVICE" -n 40 --no-pager || true
    fail "Bot service did not stay active. Check the Discord token and logs above."
  fi
  info "Bot installed and service is active. Logs: journalctl -u $SERVICE -f"
}

update_bot(){
  need_root; install_base
  [[ -d "$APP_DIR" ]] || fail "Bot not installed yet. Choose Install first."
  apt-get upgrade -y
  "$VENV/bin/pip" install --upgrade pip wheel discord.py requests
  install -m 0644 "$ROOT_DIR/bot.py" "$APP_DIR/bot.py"
  install -m 0755 "$ROOT_DIR/docker_node_agent.py" /usr/local/bin/docker_node_agent.py
  systemctl daemon-reload
  systemctl restart "$SERVICE"
  info "System packages, Python packages and bot files updated."
}

install_node_agent(){
  need_root; install_base; install_docker; check_docker_capabilities
  local node_name api_key port service envfile token script protocol_choice
  read -rp "Node name (must match the name registered in the main bot): " node_name
  [[ "$node_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || fail "Use 1-64 letters, numbers, dots, underscores or hyphens (no spaces)."
  read -rp "Node API key (copy from the main bot's \$node create output): " api_key
  [[ ${#api_key} -ge 24 ]] || fail "API key is too short. Create the node in the main bot first."
  read -rp "Node agent port [8765]: " port; port="${port:-8765}"
  [[ "$port" =~ ^[0-9]{2,5}$ ]] && (( port >= 1024 && port <= 65535 )) || fail "Invalid port (use 1024-65535)."
  install_cloudflare_tunnel
  service="apollo-docker-node-agent-${port}"
  envfile="/etc/${service}.env"
  if systemctl list-unit-files "${service}.service" --no-legend | grep -q "${service}.service"; then
    warn "An agent service already exists for port $port; it will be updated."
    systemctl stop "$service" || true
  fi
  install -m 0755 "$ROOT_DIR/docker_node_agent.py" /usr/local/bin/docker_node_agent.py
  umask 077
  cat > "$envfile" <<EOF
NODE_API_KEY=$api_key
NODE_AGENT_PORT=$port
NODE_NAME=$node_name
EOF
  chmod 600 "$envfile"
  cat > "/etc/systemd/system/${service}.service" <<EOF
[Unit]
Description=Apollo Docker VPS Node Agent - ${node_name}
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
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$service"
  sleep 2
  systemctl is-active --quiet "$service" || { journalctl -u "$service" -n 40 --no-pager || true; fail "Node agent did not start."; }
  echo
  info "Node '$node_name' agent is running on 127.0.0.1:$port."
  echo "=================================================="
  echo "CLOUDFLARE TUNNEL PUBLIC HOSTNAME CONFIGURATION"
  echo "=================================================="
  echo "In Cloudflare Zero Trust -> Networks -> Tunnels -> your tunnel -> Public Hostnames:"
  echo "  Service type: HTTP"
  echo "  URL: http://localhost:$port"
  echo "Use a unique hostname for each node (for example node-${port}.yourdomain.com)."
  echo "Then register that HTTPS hostname and this API key in the main bot's \$node create flow."
  echo "Agent service: systemctl status $service"
  echo "Agent logs:    journalctl -u $service -f"
  echo "The agent binds to loopback only; do not expose port $port directly to the internet."
}

menu(){
  clear || true
  echo "=================================================="
  echo "       APOLLO DOCKER VPS BOT INSTALLER"
  echo "                  Made by apollo12_5"
  echo "=================================================="
  echo "1) Install bot (Docker detect/install + configure)"
  echo "2) Update / upgrade bot and all packages"
  echo "3) Install remote Docker node agent (name + unique port + Cloudflare route)"
  echo "4) Exit"
  read -rp "Select option [1-4]: " choice
  case "$choice" in
    1) install_bot;;
    2) update_bot;;
    3) install_node_agent;;
    4) exit 0;;
    *) fail "Invalid option.";;
  esac
}
menu
