#!/bin/sh
# shortlink deploy entrypoint, run ONLY by the CI pipeline.
#
# Installed once at /srv/shortlink/vps-deploy.sh (root-owned, 755) and pinned
# to the CI deploy key in ~/.ssh/authorized_keys:
#
#   command="/srv/shortlink/vps-deploy.sh",restrict ssh-ed25519 AAAA… shortlink-ci
#
# `restrict` disables shells, forwarding and PTYs, so the key can do nothing
# but run this script. Input:
#   SSH_ORIGINAL_COMMAND  "<api tag> <web tag>": git tree hashes of api/ and
#                         web/, 40 lowercase hex characters each
#   stdin line 1          a short-lived GHCR token (the CI job's GITHUB_TOKEN)
#   stdin rest            docker-compose.yml from the commit being deployed
#
# .env holds the secrets and is never replaced: only its API_TAG and WEB_TAG
# lines are rewritten. A service whose tag didn't change is not restarted.
set -eu

# Overridable for local tests only; sshd does not pass client env to a forced command.
DIR="${SHORTLINK_DIR:-/srv/shortlink}"
REPO=ghcr.io/azizhudaya

die() { printf 'deploy: %s\n' "$*" >&2; exit 2; }
log() { printf 'deploy: %s\n' "$*"; }

set -f # no globbing while splitting the client's command
# shellcheck disable=SC2086 # word splitting is the point; validated below
set -- ${SSH_ORIGINAL_COMMAND:-}
set +f
[ $# -eq 2 ] || die "usage: <api tag> <web tag>"
for tag in "$1" "$2"; do
  case "$tag" in
    *[!0-9a-f]* | "") die "tags must be lowercase hex" ;;
  esac
  [ "${#tag}" -eq 40 ] || die "tags must be 40 characters"
done
API_TAG=$1
WEB_TAG=$2

cd "$DIR"
[ -f .env ] || die "$DIR/.env is missing (it holds the secrets; see .env.example)"

IFS= read -r GHCR_TOKEN
NEW_COMPOSE=$(mktemp "$DIR/.compose.XXXXXX")
NEW_ENV=$(mktemp "$DIR/.env-new.XXXXXX")
PREV_COMPOSE=$(mktemp "$DIR/.compose-prev.XXXXXX")
PREV_ENV=$(mktemp "$DIR/.env-prev.XXXXXX")
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  rm -f "$NEW_COMPOSE" "$NEW_ENV" "$PREV_COMPOSE" "$PREV_ENV"
  docker logout ghcr.io >/dev/null 2>&1 || true
}
trap cleanup EXIT
cat > "$NEW_COMPOSE"

# Same .env, with only the image tags replaced (GIT_SHA is the pre-pipeline name).
grep -vE '^(API_TAG|WEB_TAG|GIT_SHA)=' .env > "$NEW_ENV" || true
printf 'API_TAG=%s\nWEB_TAG=%s\n' "$API_TAG" "$WEB_TAG" >> "$NEW_ENV"

# Refuse a compose file that does not parse before touching anything live.
docker compose -f "$NEW_COMPOSE" --env-file "$NEW_ENV" config -q

cp -p .env "$PREV_ENV"
cp -p docker-compose.yml "$PREV_COMPOSE" 2>/dev/null || :

printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u ci --password-stdin >/dev/null

# A stalled registry download once held a deploy for 21 minutes. Bound each
# pull and retry once; nothing live has changed yet, so failing here leaves
# the running release untouched.
pull() {
  for attempt in 1 2; do
    if timeout 300 docker pull -q "$1" >/dev/null; then
      return 0
    fi
    printf 'deploy: pull of %s failed or timed out (attempt %s)\n' "$1" "$attempt" >&2
  done
  return 1
}
pull "$REPO/shortlink-api:$API_TAG" || die "could not pull shortlink-api:$API_TAG"
pull "$REPO/shortlink-web:$WEB_TAG" || die "could not pull shortlink-web:$WEB_TAG"

# The API runs its migrations on start, so "running" isn't "ready": ask its
# /healthz (which pings Postgres) over the edge network, from the Caddy
# container, the same path real traffic takes.
api_healthy() {
  i=0
  while [ "$i" -lt 30 ]; do
    docker exec caddy wget -q -T 2 -O /dev/null http://shortlink-api:8080/healthz 2>/dev/null && return 0
    i=$((i + 1))
    sleep 1
  done
  return 1
}

rollout() {
  # API first, so the UI never points at a missing backend. Unchanged tag →
  # unchanged definition → compose leaves that container alone.
  docker compose up -d --no-build --wait --wait-timeout 60 shortlink-api &&
    api_healthy &&
    docker compose up -d --no-build --wait --wait-timeout 90 shortlink-web
}

mv "$NEW_COMPOSE" docker-compose.yml
mv "$NEW_ENV" .env

if rollout; then
  log "shortlink-api on $API_TAG, shortlink-web on $WEB_TAG"
  # Keep the host tidy: drop shortlink images no container uses any more.
  for svc in api web; do
    keep=$API_TAG
    [ "$svc" = web ] && keep=$WEB_TAG
    docker image ls "$REPO/shortlink-$svc" --format '{{.Repository}}:{{.Tag}}' \
      | grep -v ":$keep\$" | xargs -r docker image rm >/dev/null 2>&1 || true
  done
  exit 0
fi

echo "deploy: rollout failed, restoring previous release" >&2
cp -p "$PREV_ENV" .env
[ -s "$PREV_COMPOSE" ] && cp -p "$PREV_COMPOSE" docker-compose.yml
docker compose up -d --no-build shortlink-api shortlink-web >&2 || true
exit 1
