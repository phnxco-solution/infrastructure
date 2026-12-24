#!/bin/bash
# Packs everything that is not in git into one archive, to move to a new VPS. Run it on the OLD one.
#
# It takes every site down and leaves it down: what customers do here after the archive is made would
# be lost, and both servers would send the same emails. The slow workers stop first, while the sites
# are still up. If it fails or is cancelled halfway, everything starts again.
#
# Usage: sudo bash /opt/infrastructure/scripts/migrate-pack.sh [--practice | --undo]
#   --practice  copy the running server and stop nothing, to try the move out. Not for the real move.
#   --undo      the move is off: start everything on this server again

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

STOPPED=/var/lib/infrastructure/stopped-for-move
STAGING=/var/lib/infrastructure/migration

# Restart, not start: Docker goes on stopping a container after a Ctrl-C, and a start would come too
# early. Redis is first in the list, because the apps need it.
start_again() {
  echo "Starting everything on this server again." >&2
  xargs -r docker restart <"$STOPPED" >/dev/null && rm -f "$STOPPED"
}

case "${1:-}" in
  "") MODE=final ;;
  --practice) MODE=practice ;;
  --undo)
    [ -f "$STOPPED" ] || { echo "Nothing on this server was stopped for a move." >&2; exit 1; }
    start_again
    exit
    ;;
  *) sed -n 's/^# \(Usage:.*\)/\1/p' "${BASH_SOURCE[0]}" >&2; exit 1 ;;
esac

# In the home folder, so that it can be copied over SSH. Only its owner can read it.
ARCHIVE=/home/$ADMIN_USER/migration-$MODE.tar.gz

# Goes by STOPPING and not by the exit code, which is 0 when the connection drops
STOPPING=false
cleanup() {
  set +e   # the terminal may be gone, and the sites have to come back anyway
  rm -rf "$STAGING"
  if $STOPPING; then start_again; fi
}
trap cleanup EXIT

# =============================================================================
echo "=== Check this server ==="
# =============================================================================

DATABASES=$(databases)
echo "  Databases: $(xargs <<<"$DATABASES")"

git_here() { git --no-optional-locks -c safe.directory="$INFRA_ROOT" -C "$INFRA_ROOT" "$@"; }
CHANGED=$(git_here status --porcelain --untracked-files=no | cut -c4-)
[ -z "$CHANGED" ] || echo "  ! Changed by hand and not in git, so this does NOT move: $(xargs <<<"$CHANGED")"

SIZE=$(du -smc /opt/volumes/{redis,uptime-kuma,apps} | awk 'END { print $1 }')
FREE=$(df -m --output=avail "/home/$ADMIN_USER" | awk 'END { print $1 }')
DUMPS=$(du -sm /opt/volumes/mysql | cut -f1)
echo "  Files: $SIZE MB, free space: $FREE MB"
if [ "$FREE" -lt $((SIZE + 2 * DUMPS + 500)) ]; then
  echo "Not enough free space for the archive." >&2
  exit 1
fi

if [ $MODE = final ]; then
  echo ""
  echo "This takes every site on this server down, and they stay down until DNS points to the new one."
  echo "Don't deploy from now on. To try the move out first, run this with --practice."
  read -rp "Take the sites down? [y/N] " answer
  [[ $answer == [yY]* ]] || exit 0

  STOPPING=true
  mkdir -p "$(dirname "$STOPPED")"
  # Added to the list, not written over it: a second run finds the apps stopped already
  { docker ps --filter name='^redis$' --format '{{.Names}}'
    docker ps --format '{{.Names}}' | grep -vxE 'mysql|redis' || true; } >>"$STOPPED"

  echo "=== Stop the slow workers (the sites stay up) ==="
  slow_workers | xargs -r docker stop
  echo "=== Stop everything except MySQL (the sites are down now) ==="
  grep -vx redis "$STOPPED" | xargs -r docker stop >/dev/null
  docker stop redis >/dev/null
fi

# =============================================================================
echo "=== Export the databases ==="
# =============================================================================

rm -rf "$STAGING"
install -d -m 700 "$STAGING"
mkdir -p "$STAGING/migration"/{mysql,keys}
for db in $DATABASES; do
  mysql_root mysqldump --databases "$db" --single-transaction --routines --triggers --events \
    | gzip -1 >"$STAGING/migration/mysql/$db.sql.gz"
  echo "  $db: $(du -h "$STAGING/migration/mysql/$db.sql.gz" | cut -f1)"
done
mysql_root mysql -N -e "SELECT DISTINCT user FROM mysql.user WHERE user NOT LIKE 'mysql.%' AND user <> 'root'" \
  >"$STAGING/migration/mysql-users"

# =============================================================================
echo "=== Pack ==="
# =============================================================================

# Read as the user, like everything in a folder they control: root would follow a link they put there
for user in "$ADMIN_USER" "$DEPLOY_USER"; do
  runuser -u "$user" -- cat "/home/$user/.ssh/authorized_keys" >"$STAGING/migration/keys/$user"
done
runuser -u "$DEPLOY_USER" -- cat "/home/$DEPLOY_USER/.docker/config.json" \
  >"$STAGING/migration/docker-login.json" 2>/dev/null || true

cat >"$STAGING/migration/info" <<INFO
mode=$MODE
host=$(hostname)
machine=$(cat /etc/machine-id)
date=$(date '+%F %H:%M %Z')
commit=$(git_here rev-parse --short HEAD)
size=$((SIZE + DUMPS))
INFO

# All that git doesn't have: every .env, the certificates, and whatever else was put there by hand
git_here ls-files --others --exclude='__pycache__' -z | sed -z 's|^|opt/infrastructure/|' >"$STAGING/files"

FOLDERS=(opt/volumes/{redis,uptime-kuma,apps})
[ ! -d /etc/infrastructure-backup ] || FOLDERS+=(etc/infrastructure-backup)

set +e
tar -c --numeric-owner -I 'gzip -1' -C "$STAGING" migration -C / --null -T "$STAGING/files" "${FOLDERS[@]}" \
  | runuser -u "$ADMIN_USER" -- sh -c 'rm -f "$1"; umask 077; cat >"$1"' sh "$ARCHIVE"
RESULT=("${PIPESTATUS[@]}")
set -e
# 1 means that a file changed while it was read, which is normal while the apps are running
if [ "${RESULT[1]}" -ne 0 ] || [ "${RESULT[0]}" -gt 1 ] || { [ "${RESULT[0]}" -eq 1 ] && [ $MODE = final ]; }; then
  echo "The archive could not be written." >&2
  exit 1
fi
STOPPING=false

echo ""
echo "  Packed: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
echo ""
echo "  1. On your Mac:"
echo "     scp -3 -P $SSH_PORT $ADMIN_USER@<old IP>:$(basename "$ARCHIVE") $ADMIN_USER@<new IP>:"
echo "  2. On the new VPS:"
echo "     sudo bash $INFRA_ROOT/scripts/migrate-unpack.sh $ARCHIVE"
if [ $MODE = final ]; then
  echo ""
  echo "  The sites stay down until DNS points to the new VPS. If the move is off:"
  echo "     sudo bash $INFRA_ROOT/scripts/migrate-pack.sh --undo"
fi
