# Apollo Docker VPS Bot

**Maintainer:** `apollo12_5`  
**Backend:** Docker Engine only  
**Default command prefix:** `$`

Apollo is a Discord-controlled Linux container hosting bot with local and remote Docker nodes. It does not use LXC/LXD, Incus, QEMU or KVM to provision customer containers.

> **Important:** These are Docker containers, not hardware-virtualized VMs. Containers share the host kernel. A provider must permit Docker, cgroups, networking and the required storage-driver features. No installer can make Docker work on a provider that blocks those capabilities.

## Release contents

| File | Purpose |
|---|---|
| `bot.py` | Discord bot, commands, database and Docker orchestration |
| `docker_node_agent.py` | Authenticated remote-node API; no arbitrary host-shell endpoint |
| `install.sh` | Install, update and remote-node setup menu |
| `requirements.txt` | Complete Python runtime dependencies |
| `check.sh` | Syntax, dependency and host capability checks |
| `run.sh` | Foreground runner for manual debugging / non-systemd containers |
| `.env.example` | Private configuration template; contains no real credentials |
| `.gitignore` | Excludes credentials, databases, logs and virtual environments |
| `tests/test_cpu_limits.py` | Regression tests for CPU capping |

Keep the files together. Do not commit `.env`, bot tokens, node API keys, Cloudflare tokens, `vps.db`, logs or private deployment configuration.

## Requirements and limitations

- Ubuntu or Debian recommended for the installer.
- Root access for Docker, system packages and systemd service installation.
- Python 3.10+ (Python 3.12 is recommended) and outbound HTTPS to Discord and container registries.
- Docker Engine with a working daemon and CPU/memory cgroup controls.
- For hard per-container disk quotas, a compatible Docker storage driver and backing filesystem. The installer runs a small quota test; if it fails, fix the host storage configuration before offering hard disk quotas.
- For remote nodes, a reachable HTTPS hostname (Cloudflare Tunnel is supported) and a unique API key.

Some nested/free VPS environments block Docker daemon access, cgroup delegation, overlay filesystem features, firewall rules or registry access. Those hosts are not compatible until the provider enables the required capabilities.

## Install / update

1. Upload all release files to a GitHub repository. Never upload real credentials.
2. Clone the repository on the Debian/Ubuntu Docker host.
3. Run:

   ```bash
   sudo bash install.sh
   ```

4. Choose `1` to install. The installer installs OS packages, detects or installs Docker, checks the daemon, tests disk quota support, copies **all runtime/release files**, creates a Python virtual environment and installs every dependency listed in `requirements.txt`.
5. Cloudflare setup offers:
   - `1` Auto transport (recommended default)
   - `2` HTTP2 fallback
   - `3` Skip Cloudflare and configure it later
6. Enter the primary Discord account ID at the hidden-input prompt, bot display name, author, prefix, optional additional admin ID and Discord bot token. The primary ID and token are stored in `/etc/apollo-docker-vps-bot.env` with mode `0600`; they are not stored in the public source repository or printed in the admin list.
7. On a normal VPS with systemd, the installer creates and enables `apollo-docker-vps-bot.service` with automatic restart. In Codespaces or another container without systemd, it starts a background process and writes logs to `/opt/apollo-docker-vps-bot/bot.log`; workspace shutdown is not a 24/7 hosting solution.

Update later by running `sudo bash install.sh` and choosing `2`. The updater copies all release files, upgrades OS packages and reinstalls dependencies from the current `requirements.txt` before restarting the bot. On an older release without the new private account setting, it asks you to re-enter the private account ID and bot token once.

### Service and logs

```bash
sudo systemctl status apollo-docker-vps-bot
sudo journalctl -u apollo-docker-vps-bot -n 100 --no-pager
sudo journalctl -u apollo-docker-vps-bot -f
```

Without systemd:

```bash
tail -n 100 /opt/apollo-docker-vps-bot/bot.log
tail -f /opt/apollo-docker-vps-bot/bot.log
```

## CPU allocation behavior

The bot detects the CPU quota actually visible to the host process, including CPU affinity and cgroup v1/v2 quotas. If a user requests more CPUs than the node can provide, the effective limit is capped to the node's available CPU quota instead of passing an impossible value to Docker. For example, a request for 32 CPUs on a node limited to 2 CPUs is created with a 2-CPU ceiling. The bot reports the effective value.

Remote node agents expose the same quota calculation and clamp Docker `run`/`update` requests as a second enforcement layer. CPU limits are ceilings, not guaranteed dedicated physical cores.

## VPS auto-start and systemd

- The Docker daemon is enabled at boot when systemd is available.
- Every customer container is created with Docker restart policy `unless-stopped`.
- Docker automatically starts those containers again after the host boots and Docker Engine starts.
- The bot and remote node agent each have their own systemd service with `Restart=always` on systemd hosts.

A separate systemd unit per customer container is intentionally not created: Docker's restart policy is the correct lifecycle manager for Docker containers and avoids competing supervisors. A powered-off physical host still needs the provider or a human to power it on.

## Add a remote Docker node

1. In Discord, an authorized admin runs `$node create` and follows the prompts. Keep the generated API key private. Node IDs are assigned sequentially; the local node is normally ID 1.
2. On the remote Debian/Ubuntu host, clone the same release and run `sudo bash install.sh`.
3. Choose `3`, then enter the node name, API key and the assigned local agent port.
4. If Cloudflare is not already configured, choose option `1` or `2`; choose `3` to skip and configure a tunnel manually later.
5. In Cloudflare Zero Trust, add a Public Hostname route with service type `HTTP` and origin `http://localhost:<port>` (for example `http://localhost:8766`). Use a unique hostname per agent on the same host.
6. Register that HTTPS hostname in the main bot's node setup flow and verify with `$node list`.

The node agent binds to loopback only. Do not expose its port directly to the public Internet. Different physical hosts can each use their own localhost port; multiple agents on the same host must use different ports.

## Commands

- `$create <ram_gb> <cpu_cores> <disk_gb> @user` — admin VPS creation flow and OS selection.
- `$manage` — manage the caller's VPS.
- `$node create` / `$node list` / `$node edit <id>` — remote node management.
- `$docker-list [node_id]` — list Docker containers.
- `$maintenance on|off|status` — maintenance controls.
- `.announce <message>` — announcement to VPS owners.

Use `$help` in Discord for the current complete command list. Dot aliases are retained for compatibility with earlier releases.

## Validation and troubleshooting

Run the bundled checks:

```bash
bash check.sh
```

Host checks:

```bash
docker info
docker run --rm hello-world
docker info --format '{{.Driver}}'
docker run --rm --storage-opt size=128m alpine:3.20 true
cat /sys/fs/cgroup/cpu.max 2>/dev/null || true
```

Remote agent service:

```bash
sudo systemctl status apollo-docker-node-agent-8765
sudo journalctl -u apollo-docker-node-agent-8765 -f
```

If the disk-quota test fails, do not claim that hard disk quotas are enforced. If Docker cannot start a basic container, ask the VPS provider to enable Docker/cgroups/storage support or use another host.

## Security notes

- The primary account ID is entered during installation and stored outside the public repository in a root-only environment file. The bot does not reveal it in its admin-list response. Anyone with root access to the host can still inspect deployment secrets; protect server access and backups.
- A Discord user ID is not a password. Keeping it out of public source prevents casual discovery but does not make the account anonymous to Discord or to host administrators.
- Customer containers are not privileged and are not given the Docker socket, host devices or host namespaces.
- The node agent requires a long random API key, accepts the key in an HTTP header only, and should be routed through Cloudflare Tunnel or another authenticated private network.
- Rotate bot tokens, Cloudflare tokens and node API keys immediately if exposed.
- Docker shares the host kernel. This release is not independently security-certified for hostile multi-tenant workloads; review isolation, network rules, disk accounting, backups and abuse controls before production customer use.
