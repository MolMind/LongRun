#!/usr/bin/env bash
# Deploy only LongRun. The shared proxy's import and read-only mounts are
# provisioned separately, see services/relay/nas/README.md.
set -euo pipefail
cd "$(dirname "$0")/../services/relay"
host="${LONGRUN_NAS_HOST:-Nas}"
root="${LONGRUN_NAS_ROOT:-/opt/IdeaLoom/LongRun}"
[[ "$root" =~ ^/[a-zA-Z0-9_./-]+$ && "$root" != *..* && "$host" != -* ]] || exit 2
remote() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "$@"; }
stage=$(remote "umask 077; mkdir -p '$root/.releases' && mktemp -d '$root/.releases/relay.XXXXXXXX'")
[[ "$stage" == "$root"/.releases/relay.* && "${stage##*.}" =~ ^[a-zA-Z0-9]+$ ]] || exit 2
echo "LongRun NAS release and rollback files: $stage"
# An explicit allowlist keeps credentials, state, local virtual environments
# and AppleDouble files out of both the upload and the Docker build context.
COPYFILE_DISABLE=1 tar -czf - .dockerignore Dockerfile requirements.txt server.py docker-compose.nas.yml \
    README.md nas/{longrun.caddy,longrun.inc,compose.ingress.yaml,README.md} |
    remote "mkdir -p '$stage/new' && tar -xzf - -C '$stage/new'"
if ! remote "cd '$root/services/relay' && cmp -s requirements.txt '$stage/new/requirements.txt' && \
    test -n \"\$(find wheelhouse -name '*.whl' -print -quit)\" && cp -a wheelhouse '$stage/new/'"; then
    python3 - <<'PY' | remote "mkdir -p '$stage/new/wheelhouse' && tar -xzf - -C '$stage/new/wheelhouse'"
import pathlib, subprocess, sys, tarfile, tempfile
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run([sys.executable, "-m", "pip", "download", "--only-binary=:all:",
                    "--platform", "manylinux_2_17_x86_64", "--python-version", "312", "--implementation", "cp",
                    "--abi", "cp312", "--dest", tmp, "-r", "requirements.txt"], stdout=sys.stderr, check=True)
    with tarfile.open(fileobj=sys.stdout.buffer, mode="w|gz") as tar:
        for wheel in pathlib.Path(tmp).glob("*.whl"):
            tar.add(wheel, arcname=wheel.name)
PY
fi

remote "bash -s -- '$root' '$stage'" <<'REMOTE'
set -euo pipefail
root=$1
stage=$2
relay=$root/services/relay
site=$root/ingress/longrun.caddy
backup=$stage/previous
proxy=deploy-proxy-1
endpoint=wss://api.gameghostgo.com/LongRun/v1/ws
api=https://api.gameghostgo.com/LongRun
umask 077
exec 9>"$root/.releases/deploy.lock"
flock -n 9 || { echo "Relay deployment in progress" >&2; exit 1; }
docker exec "$proxy" test -d /etc/caddy/sites.d
docker network inspect idealoom_default >/dev/null
mkdir -p "$relay/nas" "$relay/data" "$backup" "$root/ingress"
chown 1000:10 "$relay/data"
chmod 700 "$relay/data"
cd "$relay"
compose() { docker compose -f docker-compose.nas.yml "$@"; }
caddy() { docker exec "$proxy" caddy "$1" --config /etc/caddy/Caddyfile --adapter caddyfile; }
check() { curl --noproxy '*' -fsS --max-time 8 --retry 3 --connect-to api.gameghostgo.com:443:127.0.0.1:8683 "$api/$1"; }
image=$(docker inspect --format '{{.Image}}' longrun-relay-1 2>/dev/null || true)
if [ -n "$image" ]; then
    test -s .env || { echo "Missing Relay credentials" >&2; exit 1; }
    docker image tag "$image" "longrun-relay:previous-${stage##*.}"
fi
if [ -s .env ]; then
    cp -p .env "$backup/.env"
    grep -Eq '^LONGRUN_RELAY_BOOTSTRAP_TOKEN=.+' .env
    grep -Ev '^LONGRUN_RELAY_(PUBLIC_URL|API_URL|ALLOW_INSECURE)=' .env >"$stage/new/.env"
else
    printf 'LONGRUN_RELAY_BOOTSTRAP_TOKEN=%s\nLONGRUN_RELAY_DB=/data/relay.sqlite3\n' "$(openssl rand -hex 32)" >"$stage/new/.env"
fi
printf 'LONGRUN_RELAY_PUBLIC_URL=%s\nLONGRUN_RELAY_API_URL=%s\nLONGRUN_RELAY_ALLOW_INSECURE=1\n' "$endpoint" "$api" >>"$stage/new/.env"
chmod 600 "$stage/new/.env"
files=(Dockerfile .dockerignore requirements.txt server.py docker-compose.nas.yml README.md nas/longrun.caddy nas/longrun.inc nas/compose.ingress.yaml nas/README.md)
for file in "${files[@]}"; do
    if test -e "$file"; then cp -a --parents "$file" "$backup"; fi
done
if [ -f "$site" ]; then cp -p "$site" "$backup/site"; fi
changed_site=0
redeploy=0
rollback() {
    trap - ERR
    set +e
    echo "Relay deployment failed. Restoring $backup" >&2
    for file in "${files[@]}" .env; do
        if test -f "$backup/$file"; then cp -p "$backup/$file" "$file"; fi
    done
    if [ -d "$backup/wheelhouse" ]; then
        mv wheelhouse "$stage/failed-wheelhouse" && cp -a "$backup/wheelhouse" .
    fi
    if [ "$changed_site" = 1 ]; then
        if [ -f "$backup/site" ]; then cp -p "$backup/site" "$site"; else mv "$site" "$stage/failed-site"; fi
        caddy reload
    fi
    if [ -n "$image" ]; then
        docker image tag "$image" longrun-relay:nas
        if [ "$redeploy" = 1 ]; then compose up -d --no-build --no-deps --wait --wait-timeout 75 relay; fi
    fi
    exit 1
}
trap rollback ERR
for file in "${files[@]}"; do install -m 644 "$stage/new/$file" "$file"; done
mv "$stage/new/.env" .env
if [ -d wheelhouse ]; then mv wheelhouse "$backup/wheelhouse"; fi
mv "$stage/new/wheelhouse" .
compose config --quiet
compose build relay
if ! cmp -s nas/longrun.caddy "$site"; then
    install -m 644 nas/longrun.caddy "$site.new"
    mv "$site.new" "$site"
    changed_site=1
    caddy validate
    caddy reload
fi
redeploy=1
compose up -d --no-deps --no-build --wait --wait-timeout 75 relay
check readyz | grep -Fq '"ok":true'
check '' | grep -Fq "$endpoint"
trap - ERR
compose ps relay
REMOTE
curl -fsS --max-time 15 --retry 3 https://api.gameghostgo.com/LongRun/readyz | grep -Fq '"ok":true'
curl -fsS --max-time 15 --retry 3 https://api.gameghostgo.com/LongRun/ | grep -Fq 'wss://api.gameghostgo.com/LongRun/v1/ws'
echo "LongRun HTTPS and WSS address verified."
