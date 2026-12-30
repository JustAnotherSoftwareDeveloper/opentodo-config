# OpenTodo configuration

Self-host OpenTodo on a Linux machine with Docker Compose, `systemd`, and a hardened Traefik reverse proxy (`traefik-config`) supporting selectable **private Tailscale** or **public HTTPS** ingress.

## Architecture

- Uses the upstream `ghcr.io/opentodoapp/opentodo:stable` image on internal port `8080` with **zero published host ports**.
- SQLite, attachments, and local backup archives live in the explicitly named external `opentodo-data` Docker volume mounted at `/data`.
- Selects its Traefik ingress plane via `OPENTODO_INGRESS_MODE` in `/opt/opentodo/.env`:
  - **`private` (default):** Joins external network `proxy`, sets `homelab.ingress=private`, `traefik.docker.network=proxy`, and `entrypoints=websecure` (Tailscale-only `traefik`).
  - **`public` (opt-in):** Joins external network `proxy-public`, sets `homelab.ingress=public`, `traefik.docker.network=proxy-public`, and `entrypoints=publicsecure` (isolated `traefik-public`), requires `OPENTODO_ALLOW_SIGNUP=false`, and pins `OPENTODO_TRUSTED_PROXIES` to `traefik-public`'s static IP (`172.30.0.2`).
- `systemd` supervises foreground Compose, waits for `/healthz`, restarts on failure, and schedules monthly image updates.

## Prerequisites

A systemd-based Linux host (including Linux Mint), Git, Docker Engine 28+ with Compose v2, OpenSSL, `flock`, `python3`, `curl`, and `traefik-config` running on `proxy` (and `proxy-public` with `PUBLIC_INGRESS_ENABLED=true` when using `public` mode).

## Install

```bash
git clone https://github.com/JustAnotherSoftwareDeveloper/opentodo-config.git
cd opentodo-config
cp .env.example .env
chmod 600 .env
# Edit .env to set OPENTODO_HOST, OPENTODO_BASE_URL, and ingress settings
sudo bash setup.sh
```

`setup.sh` stages files under `/opt/opentodo`, preserves any existing `/opt/opentodo/.env` and `opentodo-data` volume, validates ingress consistency (`OPENTODO_INGRESS_MODE`, `OPENTODO_TRAEFIK_ENTRYPOINT`, `OPENTODO_PROXY_NETWORK`, `OPENTODO_TRUSTED_PROXIES`, and `OPENTODO_ALLOW_SIGNUP=false` in public mode), installs systemd units, pulls the initial image if missing, starts `opentodo.service`, and enables `opentodo-update.timer`.

Retrieve the initial setup token locally:

```bash
sudo grep '^OPENTODO_SETUP_TOKEN=' /opt/opentodo/.env
```

If you left `OPENTODO_SETUP_TOKEN` empty, retrieve the generated one-time setup code from `sudo journalctl -u opentodo.service`.

## Switching Between Private and Public Ingress

### Enable public HTTPS ingress

1. Ensure `traefik-config` is deployed with `PUBLIC_INGRESS_ENABLED=true` so `proxy-public` (`172.30.0.0/24`) and `traefik-public` (`172.30.0.2`) are active.
2. Edit `/opt/opentodo/.env`:
   ```bash
   sudoedit /opt/opentodo/.env
   ```
   Set:
   ```env
   OPENTODO_HOST=todo.<public-subdomain>.duckdns.org
   OPENTODO_BASE_URL=https://todo.<public-subdomain>.duckdns.org
   OPENTODO_INGRESS_MODE=public
   OPENTODO_TRAEFIK_ENTRYPOINT=publicsecure
   OPENTODO_PROXY_NETWORK=proxy-public
   OPENTODO_TRUSTED_PROXIES=172.30.0.2
   OPENTODO_ALLOW_SIGNUP=false
   ```
   Remove any legacy `OPENTODO_LOCAL_PORT` entry if present.
3. Reapply:
   ```bash
   cd opentodo-config
   sudo bash setup.sh
   ```

### Roll back to private Tailscale ingress

Edit `/opt/opentodo/.env`:

```env
OPENTODO_HOST=todo.<private-subdomain>.duckdns.org
OPENTODO_BASE_URL=https://todo.<private-subdomain>.duckdns.org
OPENTODO_INGRESS_MODE=private
OPENTODO_TRAEFIK_ENTRYPOINT=websecure
OPENTODO_PROXY_NETWORK=proxy
```

Remove or update `OPENTODO_TRUSTED_PROXIES` if desired, then rerun `sudo bash setup.sh`. `opentodo-data` is preserved untouched.

## Security & Migration Notes

- **Trusted proxy pinning (`OPENTODO_TRUSTED_PROXIES=172.30.0.2`):** Pinning `OPENTODO_TRUSTED_PROXIES` strictly to `traefik-public`'s static IP prevents any peer container on `proxy-public` from spoofing `X-Forwarded-For` headers or bypassing per-IP login rate limits. `traefik-public` leaves `forwardedHeaders.insecure: false` so untrusted client `X-Forwarded-*` headers are overwritten at the edge.
- **Native authentication posture (no external login wall):** OpenTodo enforces `OPENTODO_BASE_URL` Origin/Host checks, `Secure` cookies, 1-year HSTS, disabled public registration (`OPENTODO_ALLOW_SIGNUP=false`), and built-in per-IP and per-account login lockouts. Placing an external forward-auth login wall in front of OpenTodo breaks native clients, background PWA/mobile sync, CalDAV, `/mcp`, and `/feeds/*`.
- **Domain cutover impact:** Keeping the same `OPENTODO_HOST` and `OPENTODO_BASE_URL` preserves WebAuthn passkeys, browser sessions, and client sync URLs automatically. Changing `OPENTODO_HOST` invalidates existing WebAuthn passkeys (scoped to the old RP ID) and sessions—log in with password credentials on the new hostname, re-register passkeys, and update PWA/mobile/CalDAV/MCP client URLs.

## Operations

| Task | Command |
| --- | --- |
| Status | `systemctl status opentodo.service` |
| Logs | `sudo journalctl -u opentodo.service -f` |
| Restart | `sudo systemctl restart opentodo.service` |
| Next update | `systemctl list-timers opentodo-update.timer` |
| Update now | `sudo systemctl start opentodo-update.service` |
| Health check | `curl -fsS https://todo.<subdomain>.duckdns.org/healthz` |

## Updates & Backups

`opentodo-update.timer` runs at `04:00` local time on the 1st of each month, pulling `ghcr.io/opentodoapp/opentodo:stable` and restarting `opentodo.service` only if already active.

First-start presets configure hourly local backups inside `opentodo-data` (keep 168 / 7 days). Verify backups in **Settings → Server → Backups** and copy archives off-host. To restore from an archive inside `/data/backups`:

```bash
sudo systemctl disable --now opentodo-update.timer
sudo systemctl stop opentodo-update.service opentodo.service
sudo docker compose -f /opt/opentodo/compose.yaml run --rm --no-deps opentodo restore /data/backups/ARCHIVE.tar.gz
sudo systemctl start opentodo.service
```

The `opentodo-data` volume is `external: true`. **Never delete `opentodo-data` or prune unused named volumes unless you intend to destroy task data.**

## File layout

```text
compose.yaml                  # Runtime definition (zero host ports, private/public Traefik labels)
.env.example                  # Public configuration template (placeholders only)
.gitignore                    # Excludes instance secrets
LICENSE                       # Personal Use Only License
setup.sh                      # Idempotent installer & ingress validator
systemd/
  opentodo.service            # Application lifecycle
  opentodo-update.service     # Stable image pull and restart
  opentodo-update.timer       # Monthly schedule
```

References: [OpenTodo Docker documentation](https://open-todo.app/docs/self-hosting/docker/), [OpenTodo Configuration](https://open-todo.app/docs/self-hosting/configuration/), [Traefik Docker Provider](https://doc.traefik.io/traefik/providers/docker/).
