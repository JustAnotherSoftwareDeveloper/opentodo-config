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

for cmd in docker systemctl timedatectl openssl flock python3; do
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
    die "Docker Engine 28+ is required (found $version)"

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

# Validate hostname, canonical URL, ingress mode, proxy trust, and signup safeguards.
eval "$(python3 - "$dest/.env" <<'PY'
import ipaddress, pathlib, re, shlex, sys

env = {}
for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    env[k.strip()] = v.strip()

host = env.get("OPENTODO_HOST", "")
if not re.fullmatch(r"[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?", host):
    sys.exit("Set OPENTODO_HOST (e.g. todo.<subdomain>.duckdns.org) in /opt/opentodo/.env and rerun")
if host in {
    "todo.your-subdomain.duckdns.org",
    "todo.your-private-subdomain.duckdns.org",
    "todo.your-public-subdomain.duckdns.org",
}:
    sys.exit("Replace placeholder OPENTODO_HOST in /opt/opentodo/.env and rerun")

expected_url = f"https://{host}"
if env.get("OPENTODO_BASE_URL", "") != expected_url:
    sys.exit(f"Set OPENTODO_BASE_URL={expected_url} in /opt/opentodo/.env and rerun")

mode = env.get("OPENTODO_INGRESS_MODE", "").lower() or "private"
if mode not in ("private", "public"):
    sys.exit(f"OPENTODO_INGRESS_MODE must be 'private' or 'public' (got '{mode}')")

expected_ep = "publicsecure" if mode == "public" else "websecure"
expected_net = "proxy-public" if mode == "public" else "proxy"

ep = env.get("OPENTODO_TRAEFIK_ENTRYPOINT", "")
if ep and ep != expected_ep:
    sys.exit(
        f"OPENTODO_TRAEFIK_ENTRYPOINT='{ep}' conflicts with OPENTODO_INGRESS_MODE='{mode}' "
        f"(expected '{expected_ep}')"
    )

net = env.get("OPENTODO_PROXY_NETWORK", "")
if net and net != expected_net:
    sys.exit(
        f"OPENTODO_PROXY_NETWORK='{net}' conflicts with OPENTODO_INGRESS_MODE='{mode}' "
        f"(expected '{expected_net}')"
    )

if mode == "public":
    signup = env.get("OPENTODO_ALLOW_SIGNUP", "false").lower()
    if signup == "true":
        sys.exit("Refusing public exposure with OPENTODO_ALLOW_SIGNUP=true; set OPENTODO_ALLOW_SIGNUP=false")

    trusted = env.get("OPENTODO_TRUSTED_PROXIES", "")
    if not trusted:
        sys.exit(
            "Set OPENTODO_TRUSTED_PROXIES (e.g. 172.30.0.2 matching traefik-public's pinned IP) "
            "in /opt/opentodo/.env when OPENTODO_INGRESS_MODE=public"
        )
    entries = [e.strip() for e in trusted.split(",") if e.strip()]
    if not entries:
        sys.exit("OPENTODO_TRUSTED_PROXIES cannot be empty in public mode")
    for entry in entries:
        if entry == "*":
            sys.exit("Wildcard OPENTODO_TRUSTED_PROXIES='*' is disallowed in public mode")
        try:
            net_obj = ipaddress.ip_network(entry, strict=False)
        except ValueError:
            sys.exit(f"Invalid IP/CIDR in OPENTODO_TRUSTED_PROXIES: '{entry}'")
        if net_obj.prefixlen == 0:
            sys.exit(f"Overly broad OPENTODO_TRUSTED_PROXIES entry disallowed in public mode: '{entry}'")

print(f"host={shlex.quote(host)}")
print(f"url={shlex.quote(expected_url)}")
print(f"ingress_mode={shlex.quote(mode)}")
print(f"expected_ep={shlex.quote(expected_ep)}")
print(f"expected_net={shlex.quote(expected_net)}")
PY
)"

# Synchronize derived Traefik entrypoint and proxy network keys in /opt/opentodo/.env
# so Compose labels and network attachment always match OPENTODO_INGRESS_MODE.
python3 - "$dest/.env" "$ingress_mode" "$expected_ep" "$expected_net" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
updates = {
    "OPENTODO_INGRESS_MODE": sys.argv[2],
    "OPENTODO_TRAEFIK_ENTRYPOINT": sys.argv[3],
    "OPENTODO_PROXY_NETWORK": sys.argv[4],
}
seen = set()
out = []
for line in p.read_text(encoding="utf-8").splitlines():
    matched = False
    for k, v in updates.items():
        if line.startswith(f"{k}="):
            out.append(f"{k}={v}")
            seen.add(k)
            matched = True
            break
    if not matched:
        out.append(line)
for k, v in updates.items():
    if k not in seen:
        out.append(f"{k}={v}")
p.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
chmod 0600 "$dest/.env"

# Ensure the target external Traefik proxy network exists.
if [[ "$ingress_mode" == "public" ]]; then
    if ! docker network inspect "$expected_net" >/dev/null 2>&1; then
        die "Docker network '${expected_net}' does not exist. Enable PUBLIC_INGRESS_ENABLED=true in /opt/traefik/.env and run traefik-config/install.sh first so '${expected_net}' is created with deterministic subnet IPAM."
    fi
else
    if ! docker network inspect "$expected_net" >/dev/null 2>&1; then
        docker network create "$expected_net" >/dev/null
    fi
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

printf '\nOpenTodo (%s ingress via %s / %s): %s/\n' "$ingress_mode" "$expected_ep" "$expected_net" "$url"
printf 'Initial setup token: sudo grep ^OPENTODO_SETUP_TOKEN= %s/.env\n' "$dest"
printf 'If token is empty, retrieve the one-time setup code from: sudo journalctl -u opentodo.service\n'
printf 'Verify backups in Settings before relying on automatic updates.\n'
printf 'Check the monthly schedule: systemctl list-timers opentodo-update.timer\n'
