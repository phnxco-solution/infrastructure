#!/bin/bash
# Provisions a fresh Ubuntu 22.04+ server, and brings a running one in line with this repo.
#
# Every setting it puts on the server is a file under host/, at the path it is installed to. To
# change one, change it there, pull on the server and run this again: only what changed is
# reloaded, and no container stops. Updates are update-host.sh's job.
#
# Usage, as root: bash /opt/infrastructure/scripts/setup.sh

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
require_root

SWAP_SIZE="2G"

# Installs host/<path> at /<path>. True only when that changed the file on the server.
put() {
  cmp -s "$HOST_DIR/$1" "/$1" && return 1
  install -D -o root -g root -m "${2:-644}" "$HOST_DIR/$1" "/$1" || exit 1
  echo "Updated /$1"
}

# =============================================================================
# 1. Packages
# =============================================================================

echo "=== Packages ==="
apt-get update
# A server that already runs containers is updated by update-host.sh
command -v docker &>/dev/null || apt-get upgrade -y
# The last line is what the app backups and the migration scripts need
apt-get install -y curl git htop tmux ufw fail2ban apache2-utils unattended-upgrades apt-listchanges ipset sysstat \
  python3 age tzdata unzip rsync

# rclone's own installer: Ubuntu's package is too old for the Google Drive login (backups/README.md)
if ! command -v rclone &>/dev/null; then
  curl -fsSL https://rclone.org/install.sh | bash
fi

# Ubuntu installs sysstat switched off. Without the setting, its next update stops the timers again.
sed -i 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
systemctl enable --now --quiet sysstat.service sysstat-collect.timer sysstat-summary.timer

# =============================================================================
# 2. User provisioning
# =============================================================================

echo "=== Users ==="
# In this order, a new server gives them the uids the docs rely on: 1000 and 1001
for user in "$ADMIN_USER" "$DEPLOY_USER"; do
  if ! id "$user" &>/dev/null; then
    adduser --disabled-password --gecos "" "$user"
    echo "Created user $user"
  fi

  # Root's keys go only to a user who has none. After that the user's own file decides, so a key
  # that is added or removed there stays that way. All of it runs as the user: root would follow a
  # link that somebody put in this folder, and hand over the file it points to.
  KEYS="/home/$user/.ssh/authorized_keys"
  as_user() { runuser -u "$user" -- "$@"; }
  as_user mkdir -p "/home/$user/.ssh"
  if ! as_user grep -qs '^[^#]' "$KEYS"; then
    if ! grep -qs '^[^#]' /root/.ssh/authorized_keys; then
      echo "FATAL: no SSH key for $user. Put yours in /root/.ssh/authorized_keys first." >&2
      exit 1
    fi
    as_user tee "$KEYS" </root/.ssh/authorized_keys >/dev/null
  fi
  as_user chmod 700 "/home/$user/.ssh"
  as_user chmod 600 "$KEYS"
  echo "SSH keys of $user: $(as_user grep -c . "$KEYS")"

  # Set sudo password (skip if already set)
  if [[ $(passwd -S "$user") == *" P "* ]]; then
    echo "Password already set for $user, skipping"
  elif [ -t 0 ]; then
    echo ""
    echo "Set a password for $user (used for sudo, not SSH):"
    passwd "$user"
  else
    echo "WARNING: stdin is not a TTY, skipping password prompt"
    echo "Set password manually after setup: passwd $user"
  fi
done

usermod -aG sudo "$ADMIN_USER"
visudo -cqf "$HOST_DIR/etc/sudoers.d/$DEPLOY_USER"
put "etc/sudoers.d/$DEPLOY_USER" 440 || true

# =============================================================================
# 3. Firewall (UFW): Cloudflare-only HTTP/HTTPS
# =============================================================================

echo "=== Firewall ==="

# Disable IPv6 in UFW (no IPv6 traffic expected behind Cloudflare)
sed -i 's/^IPV6=yes/IPV6=no/' /etc/default/ufw
# UFW sets kernel settings of its own at every boot. Have it apply ours, or it undoes some of them.
sed -i 's|^IPT_SYSCTL=.*|IPT_SYSCTL=/etc/sysctl.d/99-hardening.conf|' /etc/default/ufw

# Allow new SSH port before any SSH changes (lockout prevention)
ufw allow "$SSH_PORT/tcp"

# Remove blanket HTTP/HTTPS rules
ufw delete allow 80/tcp 2>/dev/null || true
ufw delete allow 443/tcp 2>/dev/null || true
ufw delete allow "Nginx Full" 2>/dev/null || true

# Allow HTTP/HTTPS only from Cloudflare IPs. ufw skips the rules it already has.
for ip in "${CF_IPV4[@]}"; do
  ufw allow from "$ip" to any port 80 proto tcp
  ufw allow from "$ip" to any port 443 proto tcp
done >/dev/null

# Only when needed, and before Docker is installed: these reload UFW, which wipes Docker's IPv6 rules
if [[ $(ufw status verbose) != *"Status: active"*"deny (incoming), allow (outgoing)"* ]]; then
  ufw default deny incoming
  ufw default allow outgoing
  ufw --force enable
fi
echo "Firewall configured: SSH:$SSH_PORT, HTTP/HTTPS:Cloudflare-only"

# =============================================================================
# 4. Docker install + daemon config
# =============================================================================

echo "=== Docker ==="
if ! command -v docker &>/dev/null; then
  curl -fsSL https://get.docker.com | sh
  echo "Docker installed"
fi
apt-mark hold "${DOCKER_PACKAGES[@]}"
usermod -aG docker "$DEPLOY_USER"

dockerd --validate --config-file "$HOST_DIR/etc/docker/daemon.json"
if put etc/docker/daemon.json; then
  if [ -n "$(docker ps -q)" ]; then
    # A restart would stop every app. Settings that a reload doesn't cover wait for the next reboot.
    systemctl reload docker
    echo "Docker reloaded, containers left running"
  else
    systemctl restart docker
    echo "Docker restarted"
  fi
fi

# =============================================================================
# 5. SSH hardening
# =============================================================================

echo "=== SSH ==="
put etc/issue.net || true

# Remove conflicting drop-ins (Hostinger/cloud-init may override our settings)
rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf

# Ubuntu 22.10+ uses ssh.socket activation, which binds the listen port itself
# and ignores the Port directive in sshd_config. Disable it so our Port setting
# takes effect and sshd runs as a normal long-lived service.
if systemctl list-unit-files ssh.socket &>/dev/null; then
  systemctl disable --now ssh.socket 2>/dev/null || true
fi
systemctl enable ssh.service 2>/dev/null || true

# Comment out Port in main config (Port is additive, both would listen)
sed -i 's/^Port /#Port /' /etc/ssh/sshd_config

# The 00 prefix is read first, so it wins over other drop-ins. sshd ignores the .previous copy.
SSH_CONF=/etc/ssh/sshd_config.d/00-hardening.conf
revert_ssh() {
  echo "FATAL: $1, reverting" >&2
  rm -f "$SSH_CONF"
  [ ! -f "$SSH_CONF.previous" ] || mv "$SSH_CONF.previous" "$SSH_CONF"
}

if [ -f "$SSH_CONF" ]; then cp -p "$SSH_CONF" "$SSH_CONF.previous"; fi
if put etc/ssh/sshd_config.d/00-hardening.conf || ! listening "$SSH_PORT"; then
  mkdir -p /run/sshd   # missing until sshd first runs, and sshd -t needs it
  if ! sshd -t; then
    revert_ssh "sshd config validation failed"
    exit 1
  fi
  systemctl restart ssh
  sleep 1
  if ! listening "$SSH_PORT"; then
    revert_ssh "SSH not listening on port $SSH_PORT"
    ufw allow 22/tcp
    systemctl restart ssh
    exit 1
  fi
  echo "SSH now listening on port $SSH_PORT"
fi
rm -f "$SSH_CONF.previous"

# Safe to remove the old port 22 rule
ufw delete allow ssh 2>/dev/null || true
ufw delete allow 22/tcp 2>/dev/null || true
if listening 22; then
  echo "WARNING: sshd is still listening on port 22, check sshd_config for remaining Port directives"
fi

# =============================================================================
# 6. fail2ban, kernel hardening, automatic security updates
# =============================================================================

echo "=== fail2ban, kernel, security updates ==="
if put etc/fail2ban/jail.local; then systemctl restart fail2ban; fi
put etc/sysctl.d/99-hardening.conf || true
sysctl -eqp /etc/sysctl.d/99-hardening.conf

UPDATES_CHANGED=false
if put etc/apt/apt.conf.d/20auto-upgrades; then UPDATES_CHANGED=true; fi
if put etc/apt/apt.conf.d/50unattended-upgrades; then UPDATES_CHANGED=true; fi
systemctl enable unattended-upgrades --quiet 2>/dev/null
if $UPDATES_CHANGED; then systemctl restart unattended-upgrades; fi

# =============================================================================
# 7. Directory structure + permissions
# =============================================================================

echo "=== Directories ==="
mkdir -p /opt/volumes/{mysql,redis,uptime-kuma,apps}
install -d -o root -g root -m 755 /opt/backups
install -d -o root -g root -m 700 /opt/backups/apps

# Targeted ownership (don't touch volume internals, containers manage their own UIDs)
chown -R "$DEPLOY_USER:$DEPLOY_USER" "$INFRA_ROOT"
chown "$DEPLOY_USER:$DEPLOY_USER" /opt/volumes /opt/volumes/apps
chmod 750 "$INFRA_ROOT"
chmod 700 /opt/volumes

# =============================================================================
# 8. Docker networks + Cloudflare-only for published 80/443 (Docker bypasses UFW)
# =============================================================================

echo "=== Docker networks and firewall ==="
docker network create traefik-public 2>/dev/null || echo "traefik-public network already exists"
docker network create backend 2>/dev/null || echo "backend network already exists"

for unit in docker-cloudflare-firewall infrastructure-after-update; do
  if put "etc/systemd/system/$unit.service"; then systemctl daemon-reload; fi
  systemctl enable --quiet "$unit.service"
done
# A UFW reload wipes Docker's IPv6 rules. Docker puts them back when it restarts, and live-restore
# keeps the containers running meanwhile.
ip6tables -S DOCKER-USER &>/dev/null || systemctl restart docker
# Restarted every time, so that new Cloudflare ranges are applied too
systemctl restart docker-cloudflare-firewall.service

# =============================================================================
# 9. Swap
# =============================================================================

echo "=== Swap ==="
if [ ! -f /swapfile ]; then
  fallocate -l $SWAP_SIZE /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo "Swap configured"
fi
grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab

# =============================================================================
# 10. Service hardening
# =============================================================================

echo "=== Service hardening ==="

# 644 (not 600): the setgid-crontab binary must read this to allow non-root
# users; 600 makes it unreadable and crontab fails closed for deploy
put etc/cron.allow || true

# Disable snapd (wastes RAM on a Docker server)
systemctl disable --now snapd.service 2>/dev/null || true
systemctl disable --now snapd.socket 2>/dev/null || true
systemctl disable --now snapd.seeded.service 2>/dev/null || true

# Secure shared memory
grep -q '/run/shm' /etc/fstab || echo 'tmpfs /run/shm tmpfs defaults,noexec,nosuid 0 0' >> /etc/fstab

# =============================================================================
# 11. Cron jobs
# =============================================================================

echo "=== Cron jobs ==="
put etc/cron.d/infrastructure || true

# =============================================================================
# Summary
# =============================================================================

echo ""
echo "==========================================="
echo "  Setup complete"
echo "==========================================="
echo ""
echo "  Check it: sudo bash $INFRA_ROOT/scripts/verify-setup.sh"
echo ""
echo "  On a new server:"
echo "    1. Test SSH:  ssh -p $SSH_PORT $ADMIN_USER@<server-ip>, and the same as $DEPLOY_USER"
echo "    2. Update GitHub Actions VPS_PORT secret to $SSH_PORT"
echo "    3. Create .env from .env.example and fill in secrets"
echo "    4. Add Cloudflare Origin Certificate to traefik/certs/"
echo "    5. Run: cd $INFRA_ROOT && docker compose up -d"
echo "    6. Configure app backups and enable timers: backups/README.md"
echo ""
