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

for cmd in docker systemctl timedatectl openssl flock; do
    command -v "$cmd" >/dev/null || die "Missing prerequisite: $cmd (see README)"
done
[[ -x /usr/bin/docker ]] || die "Docker must be at /usr/bin/docker"
docker compose version >/dev/null || die "Docker Compose v2 is required"
# Prevent overlapping installer runs. The lock is held until this process exits.
exec 9>/run/lock/opentodo-config.lock
flock -n 9 || die "Another setup process is running"
systemctl enable --now docker.service

version=$(docker version --format '{{.Server.Version}}')
[[ $version =~ ^([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 28 )) ||
    die "Docker Engine 28+ is required for safe loopback port publishing"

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
        sed -e "s|^OPENTODO_SETUP_TOKEN=.*|OPENTODO_SETUP_TOKEN=$token|" \
            -e "s|^TZ=.*|TZ=$timezone|" "$src/.env.example" > "$dest/.env"
        chmod 0600 "$dest/.env"
        die "Created $dest/.env — set OPENTODO_HOST and OPENTODO_BASE_URL, then rerun: sudo bash setup.sh"
    fi
fi
chmod 0600 "$dest/.env"

# Validate Traefik hostname and canonical base URL without embedding private domains in Git.
host=$(awk -F= '/^OPENTODO_HOST=/{sub(/^[^=]*=/,""); print; exit}' "$dest/.env")
[[ $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] ||
    die "Set OPENTODO_HOST (e.g. todo.<subdomain>.duckdns.org) in $dest/.env and rerun"
[[ "$host" != "todo.your-subdomain.duckdns.org" ]] ||
    die "Replace placeholder OPENTODO_HOST in $dest/.env and rerun"

url="https://$host"
grep -Fxq "OPENTODO_BASE_URL=$url" "$dest/.env" ||
    die "Set OPENTODO_BASE_URL=$url in $dest/.env and rerun"

# Ensure the shared external Traefik proxy network exists.
if ! docker network inspect proxy >/dev/null 2>&1; then
    docker network create proxy >/dev/null
fi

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
systemctl enable --now opentodo-update.timer

printf '\nOpenTodo: %s/\n' "$url"
printf 'Initial setup token: sudo grep ^OPENTODO_SETUP_TOKEN= %s/.env\n' "$dest"
printf 'If token is empty, retrieve the one-time setup code from: sudo journalctl -u opentodo.service\n'
printf 'Verify backups in Settings before relying on automatic updates.\n'
printf 'Check the monthly schedule: systemctl list-timers opentodo-update.timer\n'
