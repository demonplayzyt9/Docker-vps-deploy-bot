# Apollo Docker VPS Bot

**Made by apollo12_5**

A Discord-controlled Docker container hosting bot. The deployment backend uses Docker Engine only; it does not provision guests through LXC/LXD, Incus, QEMU or KVM.

> **Important:** This provisions Linux containers, not hardware-virtualized machines. Containers share the host kernel. A provider must permit a functioning Docker daemon, cgroups/resource controls, image downloads and the required storage driver features. No bot can promise support on every free or paid VPS provider.

## Features

- Built-in local Docker node (Node ID 1 on a new database).
- Additional remote Docker nodes with automatically allocated IDs and agent ports.
- Docker container create/start/stop/restart/delete and in-container command execution.
- RAM and CPU constraints through Docker memory and CPU limits.
- Disk quota is enforced only when the host's Docker storage driver/filesystem supports it; deployment fails rather than silently pretending the quota works.
- TCP/UDP forwarding, maintenance mode and admin announcements.
- `$` is the default command prefix. Dot aliases remain enabled for compatibility.
- Remote node agent listens on loopback and is intended to be published through Cloudflare Tunnel, not exposed directly.

## Requirements

- Debian or Ubuntu for the supplied installer.
- Root/sudo access.
- A Discord bot token and a Discord server where the bot can read/send messages and DM VPS owners.
- Docker-capable host. Some nested/free VPS providers disable Docker, cgroups, overlay/project quotas or outbound registry access; those hosts are not compatible.
- A Cloudflare Zero Trust account and a Tunnel token for each host that needs to run `cloudflared`.

## Main bot installation

1. Create a GitHub repository and upload the project files (`bot.py`, `docker_node_agent.py`, `install.sh`, `requirements.txt`, `README.md`). Do not upload bot tokens, node API keys, SQLite databases or Cloudflare credentials.
2. On the primary Debian/Ubuntu VPS, clone the repository and enter its directory.
3. Run:

   ```bash
   sudo bash install.sh
   ```

4. Choose `1) Install bot`.
5. The installer updates apt metadata, installs base tools, detects/installs Docker, tests the Docker daemon and writable-layer quota, then installs Cloudflare Tunnel before asking for the bot configuration.
6. The Cloudflare installer supports protocol `1 = Normal (Auto)` and `2 = HTTP2`. The project selects `1` by default: Cloudflare's Auto mode negotiates the transport and can fall back when QUIC/UDP is unavailable. To force HTTP2 for a restricted network, run it with `sudo env APOLLO_CF_PROTOCOL=2 bash install.sh`.
7. Paste the Cloudflare Tunnel token when prompted. Then enter the bot display name, author (default `apollo12_5`), command prefix (default `$`), optional additional admin ID and Discord bot token.
8. Check the service:

   ```bash
   systemctl status apollo-docker-vps-bot
   journalctl -u apollo-docker-vps-bot -f
   ```

The built-in owner account is fixed in the bot source. Additional admin IDs are optional. A public repository cannot keep a hardcoded ID secret from people who inspect its source; the obfuscation only discourages casual searches.

## Add a remote Docker node

### On the main Discord bot

1. Run `$node create` as an admin.
2. Enter the node name. The bot assigns the next node ID, creates a long random API key and assigns a unique agent port (starting at `8766`; Node 1 is the built-in local node).
3. Keep the API key private. The bot displays the exact port and the Cloudflare origin URL, for example `http://localhost:8766`.

### On the remote VPS

1. Clone the same GitHub repository on the remote Debian/Ubuntu VPS.
2. Run `sudo bash install.sh` and choose option `3`.
3. Enter the same node name (letters, numbers, dots, underscores and hyphens; no spaces), the API key shown by `$node create`, and the exact port assigned by the main bot.
4. The installer detects/installs Docker, checks it, installs Cloudflare Tunnel if it is not already active, installs a dedicated systemd service for that node/port, and prints the Cloudflare route target.
5. In Cloudflare Zero Trust, open **Networks → Tunnels → your tunnel → Public Hostnames** and add a unique hostname for this node:
   - Service type: `HTTP`
   - URL: `http://localhost:<assigned-port>` (example: `http://localhost:8766`)
6. Save the hostname route. Return to the main bot and send the HTTPS hostname when `$node create` asks for it (example `https://node-2.example.com`).
7. Run `$node list` to verify that the node is reachable.

For multiple node agents on the **same host**, use a different port for each agent and add a separate Cloudflare Public Hostname route for each port under the same tunnel. Do not expose agent ports directly to the public internet. For nodes on different VPS hosts, each host's `localhost` refers to that host, so the same port can technically be reused; this project allocates unique ports globally to make setup unambiguous.

The upstream Cloudflare installer asks for a tunnel token and installs a service named `cloudflared`. If that service is already active on a host, the project preserves the existing tunnel configuration instead of overwriting it. Add additional Public Hostname routes to that same tunnel for additional local agent ports.

## Installer menu

- `1` Install bot (Docker check/install → Cloudflare Tunnel → bot configuration → systemd service)
- `2` Update/upgrade system packages, Python packages and bot files
- `3` Install a remote Docker node agent
- `4` Exit

## Bot commands

- `$node create` — guided remote-node registration
- `$node list` — node status and available resources
- `$node edit <id>` — update a node's HTTPS URL or metadata
- `$docker-list [node_id]` — list Docker containers on a node
- `$maintenance on|off|status` or `.maintenance on|off|status` — admin maintenance control
- `.announce <message>` — DM the announcement to users who own VPS records
- `$create <ram_gb> <cpu_cores> <disk_gb> @user` — admin deployment flow (follow OS prompts)

## Diagnostics

On each Docker host:

```bash
docker info
docker run --rm hello-world
docker info --format '{{.Driver}}'
df -T /
systemctl status cloudflared
```

For a node agent:

```bash
systemctl status apollo-docker-node-agent-<port>
journalctl -u apollo-docker-node-agent-<port> -f
curl -sS -H 'X-Node-Key: YOUR_NODE_API_KEY' http://127.0.0.1:<port>/api/ping
```

If Docker is blocked by the provider, the daemon is unavailable, registry downloads fail, or storage quotas cannot be enforced, do not advertise that VPS as compatible.

## Public hosting security notes

- Docker containers share the host kernel; they are not full VMs and do not provide the same isolation boundary as a hypervisor.
- Customer containers are intentionally not privileged. Do not add `--privileged`, host namespace access or the Docker socket to customer containers.
- The node agent exposes a constrained API protected by a random API key and should only be reached through Cloudflare Tunnel.
- Never commit Discord tokens, Cloudflare Tunnel tokens, node API keys, database files or environment files.
- This project is not production-certified for hostile multi-tenant workloads. Conduct an independent security review and live isolation/resource-accounting tests before accepting public customers.
