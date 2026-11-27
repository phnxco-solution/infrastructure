#!/usr/bin/env bash
# Boots freshly built images the way the VPS runs them and fails unless the app migrates on MySQL,
# runs unprivileged, answers through nginx with its built assets, and the worker and scheduler stay
# up. The deploy workflow runs it before pushing.
#
#   docker/smoke-test.sh <app image> <nginx image>
set -euo pipefail

export APP_IMAGE="$1" NGINX_IMAGE="$2"
APP_KEY="base64:$(openssl rand -base64 32)"
export APP_KEY

compose=(docker compose -f "$(dirname "$0")/smoke-test.yml")
base=http://127.0.0.1:8088
# What Traefik adds in production: the request came in over https for the app's host.
web=(-H "Host: {{APP_DOMAIN}}" -H "X-Forwarded-Proto: https")

finish() {
    local status=$?
    if [ "$status" -ne 0 ]; then
        "${compose[@]}" logs --tail 50 || true
    fi
    "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap finish EXIT

fail() {
    echo "$1" >&2
    exit 1
}

"${compose[@]}" up -d --quiet-pull --wait --wait-timeout 180 app nginx
"${compose[@]}" exec -T app php artisan migrate --force
# Must say mysql and redis: a sqlite or database driver here means the app ignored its environment.
"${compose[@]}" exec -T app php artisan about --only=environment,drivers

if [ "$("${compose[@]}" exec -T app id -u)" = 0 ]; then
    fail "The app image runs as root."
fi

curl -fsS -o /dev/null "${web[@]}" "$base/up"
page=$(curl -fsS "${web[@]}" "$base/")
script=$(grep -oE '/build/assets/[^"]+\.js' <<< "$page" | head -1)
if [ -z "$script" ]; then
    fail "The page links no built script."
fi
curl -fsS -o /dev/null "${web[@]}" "$base$script"

# Add a check for each thing this app must do beyond its first page: a signed-out API call, a
# route on a second host, a file served from storage.

"${compose[@]}" up -d --no-deps --wait --wait-timeout 60 worker scheduler

echo "Smoke test passed."
