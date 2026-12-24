#!/bin/bash
# Restores the archive of migrate-pack.sh on a NEW VPS, starts everything and checks it. It wipes the
# data that is on this server first, and can be run again, for example with the final archive after a
# practice one.
#
# With a practice archive, the workers, the schedulers and Uptime Kuma stay off: the old server is
# still live, and customers would get every email twice.
#
# Usage: sudo bash /opt/infrastructure/scripts/migrate-unpack.sh <archive>

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

STAGING=/var/lib/infrastructure/migration
trap 'rm -rf "$STAGING"' EXIT

ARCHIVE=${1:-}
[ -f "$ARCHIVE" ] || { sed -n 's/^# \(Usage:.*\)/\1/p' "${BASH_SOURCE[0]}" >&2; exit 1; }

# =============================================================================
echo "=== Check the archive and this server ==="
# =============================================================================

docker network inspect traefik-public backend >/dev/null || { echo "Run scripts/setup.sh first." >&2; exit 1; }

# This reads the archive to its end, so one that is damaged or cut off stops here
rm -rf "$STAGING"
install -d -m 700 "$STAGING"
tar -xzf "$ARCHIVE" -C "$STAGING" migration
info() { sed -n "s/^$1=//p" "$STAGING/migration/info"; }
MODE=$(info mode)

if [ "$(info machine)" = "$(cat /etc/machine-id)" ]; then
  echo "This is the server that the archive was made on. Run this on the new one." >&2
  exit 1
fi

echo "  $MODE archive, made on $(info host) at $(info date), $(du -h "$ARCHIVE" | cut -f1)"
echo "  Databases: $(basename -a -s .sql.gz "$STAGING"/migration/mysql/*.sql.gz | xargs)"

COMMIT=$(git -c safe.directory="$INFRA_ROOT" -C "$INFRA_ROOT" rev-parse --short HEAD)
[ "$COMMIT" = "$(info commit)" ] || echo "  ! The old server is on commit $(info commit) of this repo, this one on $COMMIT"

FREE=$(df -m --output=avail /opt | awk 'END { print $1 }')
if [ "$FREE" -lt $(($(info size) + 500)) ]; then
  echo "Not enough free space: $(info size) MB to restore, $FREE MB free." >&2
  exit 1
fi

export DOCKER_CONFIG=/home/$DEPLOY_USER/.docker   # the GHCR login is deploy's
if ! grep -qs 'ghcr\.io' "$STAGING/migration/docker-login.json" "$DOCKER_CONFIG/config.json"; then
  echo "The app images are private, and there is no GHCR login in the archive or on this server." >&2
  echo "Log in first (README.md, \"Log into GHCR on the VPS\"), then run this again." >&2
  exit 1
fi

echo ""
echo "This replaces every app, database and file on this server ($(hostname))."
read -rp "Continue? [y/N] " answer
[[ $answer == [yY]* ]] || exit 0

# =============================================================================
echo "=== Restore the files ==="
# =============================================================================

docker ps -aq | xargs -r docker rm -f >/dev/null
for dir in mysql redis uptime-kuma apps; do
  find "/opt/volumes/$dir" -mindepth 1 -delete
done
# The owners come along by number, as the containers need them
tar -xzf "$ARCHIVE" -C / --numeric-owner --anchored --exclude=migration
chown -R "$DEPLOY_USER:$DEPLOY_USER" "$INFRA_ROOT"   # GitHub deploys as this user and reads every .env
chown "$DEPLOY_USER:$DEPLOY_USER" /opt/volumes/apps

for user in "$ADMIN_USER" "$DEPLOY_USER"; do
  # As the user, and added to the keys that are already here
  KEYS="/home/$user/.ssh/authorized_keys"
  MERGED=$({ runuser -u "$user" -- cat "$KEYS"; cat "$STAGING/migration/keys/$user"; } | awk 'NF && !seen[$0]++')
  runuser -u "$user" -- tee "$KEYS" <<<"$MERGED" >/dev/null
  echo "  SSH keys of $user: $(grep -c . <<<"$MERGED")"
done

if [ -s "$STAGING/migration/docker-login.json" ]; then
  runuser -u "$DEPLOY_USER" -- sh -c 'umask 077; mkdir -p "$1"; cat >"$1/config.json"' sh "$DOCKER_CONFIG" \
    <"$STAGING/migration/docker-login.json"
fi

# =============================================================================
echo "=== Restore the databases ==="
# =============================================================================

cd "$INFRA_ROOT"
docker compose up -d --quiet-pull mysql redis
# Over TCP: while MySQL sets itself up it answers only on its socket, and then restarts
for _ in {1..90}; do
  mysql_root mysql -h127.0.0.1 -e 'SELECT 1' &>/dev/null && break
  sleep 2
done
mysql_root mysql -h127.0.0.1 -e 'SELECT 1' >/dev/null || { docker logs --tail 20 mysql; exit 1; }

for dump in "$STAGING"/migration/mysql/*.sql.gz; do
  gunzip -c "$dump" | mysql_root mysql
  echo "  $(basename "$dump" .sql.gz)"
done

for env in "$INFRA_ROOT"/apps/*/.env; do
  app_database "$env" || continue
  password=$(sed "s/\\\\/\\\\\\\\/g; s/'/''/g" <<<"$DB_PASSWORD")
  mysql_root mysql <<SQL
CREATE USER IF NOT EXISTS '$DB_USERNAME'@'%';
ALTER USER '$DB_USERNAME'@'%' IDENTIFIED BY '$password';
GRANT ALL PRIVILEGES ON \`$DB_DATABASE\`.* TO '$DB_USERNAME'@'%';
SQL
  echo "  User $DB_USERNAME for $DB_DATABASE"
done
MISSING=$(comm -23 <(sort -u "$STAGING/migration/mysql-users") \
  <(mysql_root mysql -N -e 'SELECT DISTINCT user FROM mysql.user' | sort -u) | xargs)
[ -z "$MISSING" ] || echo "  ! No app's .env has these MySQL users of the old server, so they are not here: $MISSING"

# =============================================================================
echo "=== Start everything ==="
# =============================================================================

# In a practice run, "--scale worker=0 --scale scheduler=0" and so on for one compose project
stay_off() {
  [ "$MODE" = practice ] || return 0
  docker compose --project-directory "$1" config --format json | python3 -c '
import json, re, sys
for name, service in json.load(sys.stdin)["services"].items():
    command = " ".join(service.get("command") or [])
    if name == "uptime-kuma" or re.search(r"queue:work|horizon|schedule:work", command):
        print("--scale", f"{name}=0")'
}

FAILED=()
for dir in "$INFRA_ROOT" "$INFRA_ROOT"/apps/*/; do
  name=$(basename "$dir")
  # The newest images: after a practice run, the ones on this server may be older
  # shellcheck disable=SC2046
  if docker compose --project-directory "$dir" up -d --quiet-pull --pull always $(stay_off "$dir"); then
    echo "  ✓ $name"
  else
    echo "  ✗ $name"
    FAILED+=("$name")
  fi
done

echo "=== Wait for the health checks (up to 5 minutes) ==="
wait_for_health
RESULT=0
if [ "$MODE" = practice ]; then CHECK=--practice; else CHECK=; fi
bash "$INFRA_ROOT/scripts/verify-migration.sh" $CHECK || RESULT=$?
if [ ${#FAILED[@]} -gt 0 ]; then
  echo "  Did not start: ${FAILED[*]}" >&2
  RESULT=1
fi

echo ""
if [ "$MODE" = practice ]; then
  echo "  This was a practice run. The old server is still the live one, so the workers, the schedulers"
  echo "  and Uptime Kuma are off here. For the real move, run migrate-pack.sh without --practice there,"
  echo "  and this again with its archive."
else
  echo "  Everything above fine? Then switch over: README.md, VPS-to-VPS Migration, \"Switch over\"."
fi
exit $RESULT
