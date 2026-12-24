#!/bin/bash
# Updates the server's packages, Docker included, and reboots it.
#
# The workers that need more than a minute to stop go first, while the sites stay up: a reboot
# would cut their jobs off. It can take as long as their longest job, so run it inside tmux.
# The reboot is not optional: after Docker's packages are updated, Traefik, Autoheal and Uptime Kuma
# hold Docker's old socket, and running containers survive only its patch releases.
#
# Usage: sudo bash /opt/infrastructure/scripts/update-host.sh
#        sudo bash /opt/infrastructure/scripts/update-host.sh --after-reboot

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

STOPPED=/var/lib/infrastructure/stopped-workers

if [ "${1:-}" = "--after-reboot" ]; then
  [ ! -f "$STOPPED" ] || xargs -r docker start <"$STOPPED"
  rm -f "$STOPPED"
  exec bash "$INFRA_ROOT/scripts/verify-setup.sh"
fi

if [ -f "$STOPPED" ]; then
  echo "The workers of the last update are still stopped. Run this with --after-reboot first." >&2
  exit 1
fi
if [ "$(docker info -f '{{.LiveRestoreEnabled}}')" != true ]; then
  echo "Docker would stop every app while it updates. Run scripts/setup.sh first." >&2
  exit 1
fi
if [ "$(systemctl show -p ActiveState --value infrastructure-app-backup.service)" = activating ]; then
  echo "The app backup is running. Try again when it is done." >&2
  exit 1
fi

# Whatever goes wrong before the reboot, Docker is held again and the workers come back. Restart, not
# start: Docker goes on stopping a worker after a Ctrl-C, and a start would come too early.
undo() {
  echo "Not updated. Starting the workers again; one that is busy finishes its job first." >&2
  apt-mark hold "${DOCKER_PACKAGES[@]}"
  xargs -r docker restart <"$STOPPED"
  rm -f "$STOPPED"
}
trap undo EXIT

echo "=== Stop the slow workers (the sites stay up) ==="
mkdir -p "$(dirname "$STOPPED")"
docker ps -q | xargs -r docker inspect -f '{{.Name}} {{.Config.StopTimeout}}' \
  | awk '$2 + 0 > 60 { print substr($1, 2) }' >"$STOPPED"
cat "$STOPPED"
xargs -r docker stop <"$STOPPED" >/dev/null

echo "=== Update packages ==="
apt-get update
apt-mark unhold "${DOCKER_PACKAGES[@]}"
# The reboot restarts every service, so needrestart has nothing to ask about
NEEDRESTART_SUSPEND=1 apt-get -y --with-new-pkgs upgrade
apt-mark hold "${DOCKER_PACKAGES[@]}"

trap - EXIT
echo ""
echo "Rebooting. Once it is back: sudo bash $INFRA_ROOT/scripts/update-host.sh --after-reboot"
systemctl reboot
