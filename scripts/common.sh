# Shared by the scripts that set up, check, update and firewall the server.

INFRA_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
HOST_DIR="$INFRA_ROOT/host"
ADMIN_USER=usanzadunje   # the owner's own login, with sudo
DEPLOY_USER=deploy       # owns this repo and runs the apps; GitHub deploys as this user
SSH_PORT=$(awk '$1 == "Port" { print $2 }' "$HOST_DIR/etc/ssh/sshd_config.d/00-hardening.conf")

# Held back from apt upgrades, because updating them restarts Docker. update-host.sh updates them.
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io)

# The only addresses that may reach 80 and 443. traefik/traefik.yml trusts the same ones.
# https://www.cloudflare.com/ips-v4
CF_IPV4=(
  173.245.48.0/20
  103.21.244.0/22
  103.22.200.0/22
  103.31.4.0/22
  141.101.64.0/18
  108.162.192.0/18
  190.93.240.0/20
  188.114.96.0/20
  197.234.240.0/22
  198.41.128.0/17
  162.158.0.0/15
  104.16.0.0/13
  104.24.0.0/14
  172.64.0.0/13
  131.0.72.0/22
)

# https://www.cloudflare.com/ips-v6 (Docker also publishes on [::])
CF_IPV6=(
  2400:cb00::/32
  2606:4700::/32
  2803:f800::/32
  2405:b500::/32
  2405:8100::/32
  2a06:98c0::/29
  2c0f:f248::/32
)

require_root() {
  [ "$EUID" -eq 0 ] || { echo "Run this with sudo." >&2; exit 1; }
}

listening() {
  [ -n "$(ss -tlnH "sport = :$1")" ]
}
