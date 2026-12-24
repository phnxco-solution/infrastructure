#!/bin/bash
# Updates the server's packages, Docker included, and reboots it. It shows what is waiting and asks
# first, so run it any time to look.
#
# It backs up the apps, then stops the workers that need more than a minute to stop, while the sites
# stay up: a reboot would cut their jobs off. That can take as long as their longest job, so it runs
# inside tmux and goes on if the connection drops. Run this again to watch it.
# The reboot is not optional: after Docker's packages are updated, Traefik, Autoheal and Uptime Kuma
# hold Docker's old socket, and running containers survive only its patch releases. Once the server is
# back, infrastructure-after-update.service starts the workers and checks the server.
#
# Usage: sudo bash /opt/infrastructure/scripts/update-host.sh [--force]
#   --force  back up and reboot even when nothing is waiting

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

STOPPED=/var/lib/infrastructure/stopped-workers
LOG=/var/log/infrastructure-update.log
SESSION=update-host

# =============================================================================
# The update, inside tmux
# =============================================================================

# Whatever goes wrong before the reboot, Docker is held again and the workers come back. Restart, not
# start: Docker goes on stopping a worker after a Ctrl-C, and a start would come too early.
undo() {
  echo "Not updated. Starting the workers again; one that is busy finishes its job first." >&2
  apt-mark hold "${DOCKER_PACKAGES[@]}"
  xargs -r docker restart <"$STOPPED"
  rm -f "$STOPPED"
}

if [ "${1:-}" = --run ]; then
  echo "=== Back up the apps ==="
  "$INFRA_ROOT/backups/backup.sh" run || { echo "The backup failed, so nothing was updated." >&2; exit 1; }

  echo "=== Stop the slow workers (the sites stay up) ==="
  mkdir -p "$(dirname "$STOPPED")"
  trap undo EXIT
  docker ps -q | xargs -r docker inspect -f '{{.Name}} {{.Config.StopTimeout}}' \
    | awk '$2 + 0 > 60 { print substr($1, 2) }' >"$STOPPED"
  cat "$STOPPED"
  xargs -r docker stop <"$STOPPED" >/dev/null

  echo "=== Update packages ==="
  apt-mark unhold "${DOCKER_PACKAGES[@]}"
  # It never asks anything, since nobody may be watching: a settings file that setup.sh changed stays
  # as it is, and the reboot restarts every service anyway
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -y --with-new-pkgs \
    -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold upgrade
  apt-mark hold "${DOCKER_PACKAGES[@]}"

  trap - EXIT
  echo "=== Reboot ==="
  echo "Give it a few minutes, then run this again to see the result."
  systemctl reboot
  exit
fi

# =============================================================================
# After the reboot, run by infrastructure-after-update.service
# =============================================================================

if [ "${1:-}" = --after-reboot ]; then
  echo "=== After the reboot ==="
  xargs -r docker start <"$STOPPED" || true   # one that is missing shows up in the check
  # Up to 5 minutes for the health checks
  for _ in {1..60}; do
    [ -n "$(docker ps -q --filter health=starting)" ] || break
    sleep 5
  done
  RESULT=0
  bash "$INFRA_ROOT/scripts/verify-setup.sh" || RESULT=$?
  rm -f "$STOPPED"   # only now, because whoever looks earlier waits for this to finish
  exit $RESULT
fi

# =============================================================================
# What you see when you run it
# =============================================================================

unset TMUX   # it may be run from inside a tmux of your own
# In a terminal the server doesn't know, every tmux command fails, the check below included
infocmp "${TERM:-}" &>/dev/null || export TERM=xterm-256color
# What is left on the screen once the tmux window closes
finish() {
  if tmux has-session -t "$SESSION" 2>/dev/null; then
    echo "Still running. Run this again to watch it."
  else
    tail -n 15 "$LOG"
  fi
}

if tmux has-session -t "$SESSION" 2>/dev/null; then
  tmux attach -t "$SESSION"
  finish
  exit
fi

if [ -f "$STOPPED" ]; then
  echo "The server just came back. Starting the workers and checking it, which takes a few minutes."
  systemctl start infrastructure-after-update.service 2>/dev/null || true   # its result is shown below
fi

if [ -f "$LOG" ]; then
  echo "=== Last update, $(date -r "$LOG" '+%F %H:%M') ==="
  sed -n '/^=== After the reboot/,$p' "$LOG" | grep -E '^ +(✗|!|Results)' || tail -n 5 "$LOG"
  echo "  All of it: $LOG"
fi

if [ "$(docker info -f '{{.LiveRestoreEnabled}}')" != true ]; then
  echo "Docker would stop every app while it updates. Run scripts/setup.sh first." >&2
  exit 1
fi

echo "=== Waiting ==="
apt-get update -qq || { echo "The package lists could not be refreshed, so nothing was updated." >&2; exit 1; }
# Everything an upgrade would replace, Docker included. A package that somebody else holds back, such
# as cloud-init on Hostinger's servers, stays as it is and doesn't count.
OTHER_HOLDS=$(apt-mark showhold | grep -vxF "$(printf '%s\n' "${DOCKER_PACKAGES[@]}")" | xargs || true)
WAITING=$(apt-get -s --with-new-pkgs --ignore-hold upgrade | awk -v holds=" $OTHER_HOLDS " '
  $1 == "Inst" && $3 ~ /^\[/ && !index(holds, " " $2 " ") { print "  " $2, $3, "to", substr($4, 2) }')
[ -z "$WAITING" ] || echo "$WAITING"
[ ! -f /var/run/reboot-required ] || echo "  A reboot, for updates that are already installed"

if [ -z "$WAITING" ] && [ ! -f /var/run/reboot-required ]; then
  echo "  Nothing to update"
  [ "${1:-}" = --force ] || exit 0
fi

echo ""
echo "This backs up the apps, stops the slow workers (up to an hour), updates and reboots."
echo "The sites are down only for the reboot. Don't deploy until it is done."
read -rp "Start? [y/N] " answer
[[ $answer == [yY]* ]] || exit 0

tmux new-session -s "$SESSION" \
  "bash '$INFRA_ROOT/scripts/update-host.sh' --run 2>&1 | tee -i '$LOG'"
finish
