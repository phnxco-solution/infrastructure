#!/usr/bin/env bash
# Boots the freshly built image the way the VPS runs it and fails unless it passes its health check,
# serves the page with its built script, hands deep links to the router and ships no unfilled
# placeholder in its nginx config. The deploy workflow runs it before pushing.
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

"${compose[@]}" up -d --wait --wait-timeout 60

# nginx resolves the backend only per request, so an unfilled backend placeholder would boot fine.
if "${compose[@]}" exec -T web grep -rq '{{' /etc/nginx/conf.d; then
    fail "The nginx config still holds a template placeholder."
fi

page=$(curl -fsS "$base/")
script=$(grep -oE '/assets/[^"]+\.js' <<< "$page" | head -1)
if [ -z "$script" ]; then
    fail "The page links no built script."
fi
curl -fsS -o /dev/null "$base$script"

if [ "$(curl -fsS "$base/smoke-test/deep-link")" != "$page" ]; then
    fail "A deep link did not get the app's page."
fi

echo "Smoke test passed."
