#!/usr/bin/env bash
# Install or reapply the tracked configuration. Run from a trusted checkout.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run: sudo bash setup.sh"
[[ $# -eq 0 ]] || die "No arguments expected"

src=$(cd -- "$(dirname -- "$0")" && pwd -P)
dest=/opt/opentodo
units=/etc/systemd/system
unit_names=(opentodo.service opentodo-update.service opentodo-update.timer)

for cmd in docker tailscale systemctl timedatectl python3 openssl flock; do
    command -v "$cmd" >/dev/null || die "Missing prerequisite: $cmd (see README)"
done
[[ -x /usr/bin/docker ]] || die "Docker must be at /usr/bin/docker"
docker compose version >/dev/null || die "Docker Compose v2 is required"
# Prevent overlapping installer runs. The lock is held until this process exits.
exec 9>/run/lock/opentodo-config.lock
flock -n 9 || die "Another setup process is running"
systemctl enable --now docker.service tailscaled.service

version=$(docker version --format '{{.Server.Version}}')
[[ $version =~ ^([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 28 )) ||
    die "Docker Engine 28+ is required for safe loopback port publishing"

# Derive the instance URL without embedding a private hostname in Git.
host=$(tailscale status --json | python3 -c '
import json, sys
s = json.load(sys.stdin)
if s.get("BackendState") != "Running":
    sys.exit("Tailscale is not connected; run sudo tailscale up first")
print(s["Self"]["DNSName"].rstrip("."))
')
[[ $host =~ ^[a-zA-Z0-9.-]+\.ts\.net$ ]] || die "No valid Tailscale DNS name"
url="https://$host"

# Refuse to overwrite existing Serve/Funnel configuration, except for the
# exact private HTTPS proxy this installer manages.
check_serve() {
    tailscale serve status --json | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
c = json.loads(raw) if raw else {}
if not c or not any(c.values()):
    sys.exit(0 if sys.argv[2] == "allow-empty" else "Tailscale Serve is not configured")
key = sys.argv[1] + ":443"
tcp = c.get("TCP") or {}
web = c.get("Web") or {}
funnel = c.get("AllowFunnel") or {}
if (set(tcp) == {"443"} and tcp["443"].get("HTTPS") is True
    and set(web) == {key}
    and web[key].get("Handlers") == {"/": {"Proxy": "http://127.0.0.1:8080"}}
    and not any(funnel.values()) and not c.get("Foreground")):
    sys.exit(0)
sys.exit("Existing Serve/Funnel configuration differs. Review sudo tailscale serve status before continuing.")
' "$host" "$1"
}
check_serve allow-empty

# Protect installations not created by this repository.
if [[ ! -f $dest/.managed-by-opentodo-config ]]; then
    for path in "$dest"/compose.yaml "$dest"/docker-compose.yml "$dest"/.env "$dest"/app.env; do
        [[ ! -e $path ]] || die "Existing unmanaged installation: $path"
    done
    for unit in "${unit_names[@]}"; do
        [[ ! -e $units/$unit ]] || die "Existing unmanaged unit: $unit"
    done
    if docker container inspect opentodo >/dev/null 2>&1 ||
       docker volume inspect opentodo-data >/dev/null 2>&1; then
        die "Existing OpenTodo container or volume; back up and migrate manually"
    fi
    install -d -m 0750 -o root -g root "$dest"
    docker volume create opentodo-data >/dev/null
    touch "$dest/.managed-by-opentodo-config"
else
    docker volume inspect opentodo-data >/dev/null 2>&1 ||
        die "Data volume is missing; recover it from backup before proceeding"
fi

# Never replace an existing deployed .env. A local .env is optional.
if [[ ! -e $dest/.env ]]; then
    if [[ -f $src/.env ]]; then
        install -m 0600 -o root -g root "$src/.env" "$dest/.env"
    else
        token=$(openssl rand -hex 32)
        timezone=$(timedatectl show -p Timezone --value)
        sed -e "s|^OPENTODO_BASE_URL=.*|OPENTODO_BASE_URL=$url|" \
            -e "s|^OPENTODO_SETUP_TOKEN=.*|OPENTODO_SETUP_TOKEN=$token|" \
            -e "s|^TZ=.*|TZ=$timezone|" "$src/.env.example" > "$dest/.env"
    fi
fi
chmod 0600 "$dest/.env"
# Require the deployed base URL to match the actual private HTTPS endpoint.
grep -Fxq "OPENTODO_BASE_URL=$url" "$dest/.env" ||
    die "Set OPENTODO_BASE_URL=$url in $dest/.env and rerun"

install -m 0644 -o root -g root "$src/compose.yaml" "$dest/compose.yaml"
for unit in "${unit_names[@]}"; do
    install -m 0644 -o root -g root "$src/systemd/$unit" "$units/$unit"
done

cd "$dest"
docker compose config --quiet
# Initial image download only. Normal releases come from the update service.
if ! docker image inspect ghcr.io/opentodoapp/opentodo:stable >/dev/null 2>&1; then
    docker compose pull opentodo
fi
systemctl daemon-reload
systemctl enable opentodo.service
systemctl restart opentodo.service

tailscale serve --bg --https=443 http://127.0.0.1:8080
check_serve require-configured
systemctl enable --now opentodo-update.timer
printf '\nOpenTodo: %s/\n' "$url"
printf 'Initial setup token: sudo grep ^OPENTODO_SETUP_TOKEN= %s/.env\n' "$dest"
printf 'If token is empty, retrieve the one-time setup code from: sudo journalctl -u opentodo.service\n'
printf 'Verify backups in Settings before relying on automatic updates.\n'
printf 'Check the monthly schedule: systemctl list-timers opentodo-update.timer\n'
