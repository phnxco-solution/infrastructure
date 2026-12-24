#!/bin/bash
# Checks the data and the apps after migrate-unpack.sh, which runs this at its end. Changes nothing.
#
# Usage: sudo bash /opt/infrastructure/scripts/verify-migration.sh [--practice]
#   --practice  Uptime Kuma is off on purpose

set -uo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

PASS=0
FAIL=0
pass() { echo "  ✓ $1"; PASS=$((PASS + 1)); }
fail() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }

# =============================================================================
echo "=== Containers ==="
# =============================================================================

SERVICES="traefik mysql redis autoheal"
[ "${1:-}" = --practice ] || SERVICES="$SERVICES uptime-kuma"
for service in $SERVICES; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$service" 2>/dev/null)" = true ]; then
    pass "$service is running"
  else
    fail "$service is not running"
  fi
done

for dir in "$INFRA_ROOT"/apps/*/; do
  app=$(basename "$dir")
  running=$(docker ps --filter "label=com.docker.compose.project=$app" --format '{{.Label "com.docker.compose.service"}}' | sort | xargs)
  if [ -n "$running" ]; then pass "$app is running: $running"; else fail "$app has no running container"; fi
done

BAD=$({ docker ps -a --filter status=exited --filter status=created --filter status=restarting --format '{{.Names}}'
  docker ps --filter health=unhealthy --format '{{.Names}}'; } | xargs)
if [ -z "$BAD" ]; then pass "No container is stopped or unhealthy"; else fail "Stopped or unhealthy: $BAD"; fi

# =============================================================================
echo ""
echo "=== Data ==="
# =============================================================================

for db in $(databases); do
  tables=$(mysql_root mysql -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$db'")
  if [ "$tables" -gt 0 ]; then pass "Database $db: $tables tables"; else fail "Database $db is empty"; fi
done

for dir in "$INFRA_ROOT"/apps/*/; do
  app=$(basename "$dir")
  if [ ! -f "$dir/.env" ]; then
    fail "$app has no .env"
    continue
  fi
  if app_database "$dir/.env"; then
    if docker exec -e MYSQL_PWD="$DB_PASSWORD" mysql mysql -h127.0.0.1 -u"$DB_USERNAME" -e 'SELECT 1' "$DB_DATABASE" &>/dev/null; then
      pass "$app can log in to $DB_DATABASE"
    else
      fail "$app can't log in to $DB_DATABASE as $DB_USERNAME"
    fi
  fi

  if grep -q 'php artisan' "$dir/docker-compose.yml"; then owner=82:82; else owner=1000:1000; fi
  for folder in $(grep -oE '/opt/volumes/apps/[^:]+' "$dir/docker-compose.yml" | sort -u); do
    if [ "$(stat -c %u:%g "$folder" 2>/dev/null)" = "$owner" ]; then
      pass "$folder belongs to the app"
    else
      fail "$folder is missing or doesn't belong to $owner"
    fi
  done
done

# =============================================================================
echo ""
echo "=== Sites, asked on this server ==="
# =============================================================================

for dir in "$INFRA_ROOT"/apps/*/; do
  app=$(basename "$dir")
  hosts=$(grep -v '^ *#' "$dir/docker-compose.yml")
  domain=$(grep -oP 'Host\(`\K[^`]+' <<<"$hosts" | head -1)
  # An app with only a pattern, ^[a-z0-9-]+\.example\.rs$: any name that fits it reaches the app
  [ -n "$domain" ] || domain=$(grep -oP 'HostRegexp\(`\^\K[^`$]+' <<<"$hosts" | head -1 | sed 's/\[[^]]*\]+/check/; s/\\//g')
  if [ -z "$domain" ]; then
    fail "$app: no domain found in its docker-compose.yml"
    continue
  fi
  body=$(curl -sk --max-time 10 --resolve "$domain:443:127.0.0.1" -w '\n%{http_code}' "https://$domain/")
  code=${body##*$'\n'}
  if [[ $body == "404 page not found"* ]]; then
    fail "$domain: Traefik knows no running container for it"
  elif [ "$code" -ge 200 ] && [ "$code" -lt 500 ]; then
    pass "$domain answers ($code)"
  else
    fail "$domain doesn't answer (${code})"
  fi
done

echo ""
echo "==========================================="
echo "  Results: $PASS passed, $FAIL failed"
echo "==========================================="
[ "$FAIL" -eq 0 ]
