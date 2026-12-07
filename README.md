# OpenTodo configuration

Self-host OpenTodo on a Linux machine with Docker Compose, systemd, and native Tailscale. No public port forwarding, static IP, separate database server, or external reverse proxy is required.

## Architecture

- OpenTodo uses the upstream `ghcr.io/opentodoapp/opentodo:stable` image.
- SQLite, attachments, and local backup archives live in the explicitly named external `opentodo-data` Docker volume, mounted at `/data`. OpenTodo initializes its own database.
- Docker publishes only `127.0.0.1:8080`. Tailscale Serve terminates HTTPS and makes the app available inside your tailnet, subject to your access rules. Do not enable Funnel.
- systemd supervises foreground Compose, waits for application readiness, restarts on process exit, and starts the service at boot. Docker's container restart policy is deliberately disabled.
- systemd also schedules image updates. Git controls deployment configuration, not application binaries or task data.

## Prerequisites

A systemd-based Linux host (including Linux Mint), Git, Docker Engine 28+ with the Compose v2 plugin, native Tailscale, Python 3, OpenSSL, `flock` (util-linux), and curl for manual health checks.

Install Docker from the official [Docker Engine instructions](https://docs.docker.com/engine/install/ubuntu/) (use Mint's Ubuntu base codename; LMDE uses Debian instructions). Install and authenticate Tailscale using the [Linux installation instructions](https://tailscale.com/kb/1031/install-linux).

```bash
sudo tailscale up
tailscale status
docker compose version
```

Enable MagicDNS and HTTPS certificates in the [Tailscale DNS settings](https://login.tailscale.com/admin/dns). The installer expects the machine to be connected and derives the HTTPS hostname automatically. Keep the host powered on, connected, and awake. Install Tailscale on each client device and sign into the same tailnet.

## Install

Clone this repository, inspect the files, then run:

```bash
git clone https://github.com/JustAnotherSoftwareDeveloper/opentodo-config.git
cd opentodo-config
sudo bash setup.sh
```

The installer stages files under `/opt/opentodo`, creates a root-only `.env` with a random setup token if no local environment file was supplied, creates the named volume once, installs the systemd units, pulls the initial image if missing, starts OpenTodo, sets up private Tailscale Serve, and enables the update timer. It refuses to take over an unmanaged installation, existing named volume, or conflicting Serve/Funnel configuration. On reinstallation it refuses to recreate a missing data volume, preventing a silent empty database.

Open the HTTPS URL printed by the script and create your owner account. Retrieve the setup token locally:

```bash
sudo grep '^OPENTODO_SETUP_TOKEN=' /opt/opentodo/.env
```

If you supplied an empty token, OpenTodo uses the generated one-time setup code; find it in `sudo journalctl -u opentodo.service`. Do not share either value.

### Local configuration

The tracked `.env.example` contains placeholders and safe defaults. No machine-specific values or credentials belong in Git. The optional checkout `.env` is ignored and copied during initial installation only. Normally let setup generate it automatically. Change the active environment with:

```bash
sudoedit /opt/opentodo/.env
sudo systemctl restart opentodo.service
```

The base URL must match the Tailscale HTTPS origin, without a trailing slash. Existing deployed environment files and the Docker volume are retained when setup is rerun. The installer replaces managed Compose and unit files from the checkout. Review changes before running it as root.

## Operations

| Task | Command |
| --- | --- |
| Status | `systemctl status opentodo.service` |
| Logs | `sudo journalctl -u opentodo.service -f` |
| Start | `sudo systemctl start opentodo.service` |
| Stop | `sudo systemctl stop opentodo.service` |
| Restart | `sudo systemctl restart opentodo.service` |
| Next update | `systemctl list-timers opentodo-update.timer` |
| Update now | `sudo systemctl start opentodo-update.service` |
| Update logs | `sudo journalctl -u opentodo-update.service` |
| Suspend updates | `sudo systemctl disable --now opentodo-update.timer` |
| Resume updates | `sudo systemctl enable --now opentodo-update.timer` |
| Check HTTPS proxy | `sudo tailscale serve status` |
| Local health/version | `curl -fsS http://127.0.0.1:8080/healthz` |

Use systemctl rather than detached Compose commands to control the normal application service.

## Updates

The timer runs at 04:00 host-local time on the first of each month. If the machine was off, a missed run is caught up on the next boot. The update service pulls the stable image; only after a successful pull does it request a restart of an active OpenTodo service. An intentionally stopped app is not restarted by the updater. There is a brief outage even if the image is unchanged. Normal application restarts do not pull.

The stable tag tracks upstream releases, including major versions, not development builds. Upstream handles migrations on startup and takes a pre-migration backup; automatic rollback is deliberately not implemented because migrating SQLite databases can make downgrades unsafe. Review [upstream releases](https://github.com/OpenTodoApp/OpenTodo/releases) before important upgrades, and disable the timer if you need a controlled maintenance window.

To change deployment configuration itself, not just the image:

```bash
git pull --ff-only
sudo bash setup.sh
```

## Backups and recovery

First-start environment presets request local hourly backups (up to 168 copies or seven days). After the first start, the application's saved backup settings take precedence. Verify in Settings → Server → Backups, run a manual backup, and confirm the archive is present. The local archives are on the same disk as the database; set up a second destination or copy archives to separate storage for disk-failure protection.

For an additional offline snapshot of the entire volume, first stop the service and copy the volume using Docker's documented volume backup procedure. Never copy SQLite files while the server is writing to them.

For a built-in backup restore, disable the update timer, stop the service, and follow [upstream backup and restore instructions](https://open-todo.app/docs/backups/). For example, if the desired unencrypted archive is already in the mounted data volume:

```bash
sudo systemctl disable --now opentodo-update.timer
sudo systemctl stop opentodo-update.service
sudo systemctl stop opentodo.service
sudo docker compose -f /opt/opentodo/compose.yaml run --rm --no-deps opentodo restore /data/backups/ARCHIVE.tar.gz
sudo systemctl start opentodo.service
```

The restore replaces live server data; first preserve the current state separately. Check restored data and client synchronization before re-enabling updates. Devices with newer changes may sync those changes back; restoring a backup is not necessarily a complete rollback across clients.

The volume is external, so Compose does not remove it even with `down -v`. **Never explicitly delete `opentodo-data` or prune unused named volumes unless you intend to destroy the data.** Keep independent backups.

## File layout

```text
compose.yaml                  # Runtime definition
.env.example                  # Public configuration template
.gitignore                    # Excludes instance secrets
setup.sh                      # Initial installation / config reapplication
systemd/
  opentodo.service            # Application lifecycle
  opentodo-update.service     # Stable image pull and restart
  opentodo-update.timer       # Monthly schedule
```

References: [OpenTodo Docker documentation](https://open-todo.app/docs/self-hosting/docker/), [Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve), [Docker volume backups](https://docs.docker.com/engine/storage/volumes/#back-up-restore-or-migrate-data-volumes).
