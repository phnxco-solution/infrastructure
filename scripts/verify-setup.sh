#!/bin/bash
# Checks the server against this repo: every setting under host/, what setup.sh installs, and that
# no container was left stopped. Changes nothing.
#
# Usage: sudo bash /opt/infrastructure/scripts/verify-setup.sh

set -uo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

PASS=0
FAIL=0
WARN=0

pass() { echo "  ✓ $1"; ((PASS++)); }
fail() { echo "  ✗ $1"; ((FAIL++)); }
warn() { echo "  ! $1"; ((WARN++)); }

check() {
  if eval "$1" &>/dev/null; then
    pass "$2"
  else
    fail "$2"
  fi
}

# same_as_repo <file in the repo> <file on the server>
same_as_repo() {
  if [ ! -f "$2" ]; then
    fail "$2 is missing"
  elif cmp -s "$1" "$2"; then
    pass "$2"
  else
    fail "$2 differs from the repo (- repo, + server)"
    diff -U0 "$1" "$2" | sed '1,2d;/^@@/d;s/^/      /'
  fi
}

# =============================================================================
echo "=== Settings from host/ ==="
# =============================================================================

while IFS= read -r file; do
  same_as_repo "$HOST_DIR/$file" "/$file"
done < <(cd "$HOST_DIR" && find . -type f | sed 's|^\./||' | sort)

# =============================================================================
echo ""
echo "=== User & Sudo ==="
# =============================================================================

for user in "$ADMIN_USER" "$DEPLOY_USER"; do
  check "id $user" "$user exists"
  check "test -s /home/$user/.ssh/authorized_keys" "$user has an SSH key"
  check "[ \$(stat -c %a /home/$user/.ssh) = 700 ]" "$user: .ssh directory is 700"
  check "[ \$(stat -c %a /home/$user/.ssh/authorized_keys) = 600 ]" "$user: authorized_keys is 600"
  check "passwd -S $user | grep -q ' P '" "$user has a password set (for sudo)"
done
check "id -nG $ADMIN_USER | grep -qw sudo" "$ADMIN_USER is in the sudo group"
check "id -nG $DEPLOY_USER | grep -qw docker" "$DEPLOY_USER is in the docker group"

# Root needs no password anyway, and cloud images say so in a file of their own
NOPASSWD=$(grep -rsE '^[^#]*NOPASSWD' /etc/sudoers /etc/sudoers.d | grep -v ':root[[:space:]]')
if [ -n "$NOPASSWD" ]; then
  fail "sudo without a password is allowed: $NOPASSWD"
else
  pass "Sudo requires a password"
fi

# =============================================================================
echo ""
echo "=== SSH ==="
# =============================================================================

check "listening $SSH_PORT" "sshd listening on port $SSH_PORT"
check "! listening 22" "Port 22 is closed"
check "sshd -t" "sshd config is valid"

# What sshd really uses, after every drop-in
SSHD=$(sshd -T 2>/dev/null)
check "grep -qx 'permitrootlogin no' <<<\"\$SSHD\"" "Root login disabled"
check "grep -qx 'passwordauthentication no' <<<\"\$SSHD\"" "Password authentication disabled"
# One line per allowed user
LOGINS=$(awk '$1 == "allowusers" { print $2 }' <<<"$SSHD" | sort | xargs)
check "[ '$LOGINS' = '$DEPLOY_USER $ADMIN_USER' ]" "Only $DEPLOY_USER and $ADMIN_USER may log in"

# =============================================================================
echo ""
echo "=== Firewall ==="
# =============================================================================

UFW=$(ufw status)
check "grep -q 'Status: active' <<<\"\$UFW\"" "UFW is active"
check "[[ \$(ufw status verbose) == *'deny (incoming), allow (outgoing)'* ]]" "UFW blocks whatever isn't allowed"
check "grep -q '^$SSH_PORT/tcp' <<<\"\$UFW\"" "SSH port $SSH_PORT allowed"
check "! grep -qE '^(22(/tcp)?|OpenSSH) ' <<<\"\$UFW\"" "Port 22 not allowed"
check "! grep -qE '^(80|443)(/tcp)? .*Anywhere' <<<\"\$UFW\"" "No blanket HTTP/HTTPS rules"
check "grep -q '^IPV6=no' /etc/default/ufw" "IPv6 disabled in UFW"
check "grep -q '^IPT_SYSCTL=/etc/sysctl.d/99-hardening.conf' /etc/default/ufw" "UFW applies our kernel settings, not its own"

MISSING=0
for ip in "${CF_IPV4[@]}"; do
  [ "$(grep -cF " $ip" <<<"$UFW")" -ge 2 ] || ((MISSING++))
done
check "[ $MISSING -eq 0 ]" "HTTP/HTTPS allowed from every Cloudflare range"

# Docker bypasses UFW: these rules are what keeps the published ports Cloudflare-only
check "systemctl is-enabled docker-cloudflare-firewall && systemctl is-active docker-cloudflare-firewall" "docker-cloudflare-firewall enabled and active"
check "iptables -S DOCKER-USER | grep -q 'cf4 src.*cf-only.*DROP'" "Docker's 80/443 are Cloudflare-only (IPv4)"
check "ip6tables -S DOCKER-USER | grep -q 'cf6 src.*cf-only.*DROP'" "Docker's 80/443 are Cloudflare-only (IPv6)"
check "[ \$(ipset list cf4 | grep -c /) -eq ${#CF_IPV4[@]} ] && [ \$(ipset list cf6 | grep -c /) -eq ${#CF_IPV6[@]} ]" "Every Cloudflare range is in the Docker firewall"

check "fail2ban-client status sshd" "fail2ban: SSH jail is active"
check "fail2ban-client status recidive" "fail2ban: recidive jail is active"

# =============================================================================
echo ""
echo "=== Kernel ==="
# =============================================================================

while read -r key value; do
  check "[ \"\$(sysctl -n $key)\" = $value ]" "$key = $value"
done < <(sed -n 's/^\([a-z0-9_.]*\) = \(.*\)$/\1 \2/p' "$HOST_DIR/etc/sysctl.d/99-hardening.conf")

# =============================================================================
echo ""
echo "=== Docker ==="
# =============================================================================

check "docker info" "Docker is running"
check "[ \"\$(docker info -f '{{.LiveRestoreEnabled}}')\" = true ]" "Containers keep running while Docker restarts (live-restore)"
check "[ \"\$(docker info -f '{{.LoggingDriver}}')\" = json-file ]" "Docker log driver: json-file"
check "docker network inspect traefik-public" "traefik-public network exists"
check "docker network inspect backend" "backend network exists"

HELD=$(apt-mark showhold)
for package in "${DOCKER_PACKAGES[@]}"; do
  check "grep -qx '$package' <<<\"\$HELD\"" "$package is held back from apt upgrade"
done

# Left out: the one-off containers of 'docker compose run'
STOPPED=$(docker ps -a --filter status=exited --filter status=created --filter status=dead \
  --format '{{.Names}} {{.Label "com.docker.compose.oneoff"}}' | awk '$2 != "True" { print $1 }' | xargs)
if [ -z "$STOPPED" ]; then
  pass "No container is stopped"
else
  fail "Stopped containers: $STOPPED"
fi

UNHEALTHY=$(docker ps --filter health=unhealthy --format '{{.Names}}' | xargs)
if [ -z "$UNHEALTHY" ]; then
  pass "No container is unhealthy"
else
  fail "Unhealthy containers: $UNHEALTHY"
fi

# After Docker's packages are updated, a container that mounts the socket holds the old one until it
# is restarted, and Traefik then misses every new deploy
if grep -qs 'docker\.sock//deleted' /proc/[0-9]*/mountinfo; then
  fail "A container still holds Docker's old socket: docker restart traefik autoheal uptime-kuma"
else
  pass "Traefik, Autoheal and Uptime Kuma are on Docker's current socket"
fi

# =============================================================================
echo ""
echo "=== Directories & Swap ==="
# =============================================================================

for dir in /opt/volumes/mysql /opt/volumes/redis /opt/volumes/uptime-kuma /opt/volumes/apps /opt/backups/apps; do
  check "test -d $dir" "$dir exists"
done
check "[ \$(stat -c %U $INFRA_ROOT) = $DEPLOY_USER ]" "$INFRA_ROOT owned by $DEPLOY_USER"
check "[ \$(stat -c %a /opt/volumes) = 700 ]" "/opt/volumes permissions: 700"

check "swapon --show | grep -q /swapfile" "Swap active"
check "grep -q /swapfile /etc/fstab" "Swap in fstab (persistent)"
check "grep -q /run/shm /etc/fstab" "Shared memory hardened in fstab"

# =============================================================================
echo ""
echo "=== Updates & Cron ==="
# =============================================================================

check "systemctl is-active unattended-upgrades" "unattended-upgrades is running"
check "! systemctl is-active snapd" "snapd is disabled"
check "systemctl is-enabled sysstat && systemctl is-enabled sysstat-collect.timer && systemctl is-active sysstat-collect.timer" "sysstat records CPU, memory and load for sar"
check "grep -qx 'ENABLED=\"true\"' /etc/default/sysstat" "sysstat stays on after its own updates"

check "systemctl is-enabled infrastructure-after-update" "update-host.sh can finish its work after the reboot"
if [ -f /var/run/reboot-required ]; then
  warn "Updates are waiting for a reboot: run scripts/update-host.sh in a quiet hour"
else
  pass "No update is waiting for a reboot"
fi

if crontab -u "$DEPLOY_USER" -l &>/dev/null; then
  warn "$DEPLOY_USER has a crontab of its own; the server's jobs belong in host/etc/cron.d/infrastructure"
else
  pass "No cron jobs outside the repo for $DEPLOY_USER"
fi

# =============================================================================
echo ""
echo "=== App Backups ==="
# =============================================================================

check "command -v age && command -v rclone" "age and rclone are installed"

BACKUP_CONFIG=/etc/infrastructure-backup/config.json
if [ ! -f "$BACKUP_CONFIG" ]; then
  fail "$BACKUP_CONFIG is missing (see backups/README.md)"
elif python3 -c 'import json, sys; a, b = (json.load(open(f))["apps"] for f in sys.argv[1:]); sys.exit(a != b)' \
  "$INFRA_ROOT/backups/config.example.json" "$BACKUP_CONFIG"; then
  pass "Backed-up apps match backups/config.example.json"
else
  fail "The apps in $BACKUP_CONFIG differ from backups/config.example.json"
fi

for unit in "$INFRA_ROOT"/backups/systemd/*; do
  same_as_repo "$unit" "/etc/systemd/system/$(basename "$unit")"
done
for timer in "$INFRA_ROOT"/backups/systemd/*.timer; do
  timer=$(basename "$timer")
  check "systemctl is-enabled $timer && systemctl is-active $timer" "$timer enabled and active"
done

# =============================================================================
# Summary
# =============================================================================

echo ""
echo "==========================================="
echo "  Results: $PASS passed, $FAIL failed, $WARN warnings"
echo "==========================================="
echo ""

if [ "$FAIL" -gt 0 ]; then
  echo "  FAILED: the server doesn't match the repo"
  exit 1
fi
echo "  The server matches the repo"
