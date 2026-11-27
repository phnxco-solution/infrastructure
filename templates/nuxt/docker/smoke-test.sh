#!/usr/bin/env bash
# Boots the freshly built image the way the VPS runs it and fails unless it migrates, passes its
# health check, runs unprivileged, serves the page with its built script and writes the daily log.
# The deploy workflow runs it before pushing.
#
#   docker/smoke-test.sh <image>
set -euo pipefail

export IMAGE="$1"

compose=(docker compose -f "$(dirname "$0")/smoke-test.yml")
base=http://127.0.0.1:8088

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

# DRIZZLE ONLY: migrate first, as docker/deploy.sh does, so the pages find their tables.
"${compose[@]}" up -d --quiet-pull --wait --wait-timeout 120 mysql
"${compose[@]}" run --rm -T web ./node_modules/.bin/drizzle-kit migrate

"${compose[@]}" up -d --wait --wait-timeout 60 web

if [ "$("${compose[@]}" exec -T web id -u)" = 0 ]; then
    fail "The image runs as root."
fi

page=$(curl -fsS "$base/")
script=$(grep -oE '/_nuxt/[^"]+\.js' <<< "$page" | head -1)
if [ -z "$script" ]; then
    fail "The page links no built script."
fi
curl -fsS -o /dev/null "$base$script"

# Add a check for each thing this app must do beyond its first page: an API route, a page that
# reads the database.

if ! "${compose[@]}" exec -T web sh -c 'grep -q Listening /app/logs/app-*.log'; then
    fail "The entrypoint wrote no daily log."
fi

echo "Smoke test passed."
