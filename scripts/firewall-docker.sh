#!/bin/bash
# Restrict Docker-published web ports (80/443) to Cloudflare source IPs.
#
# Docker inserts its own iptables rules (DOCKER/DOCKER-USER chains) that bypass
# UFW entirely, so the "Cloudflare-only" rule in setup.sh does NOT apply to
# container-published ports. The only place Docker honors for filtering
# forwarded traffic is the DOCKER-USER chain — so the restriction lives here.
#
# Scoped to the public interface only: inter-container traffic (app->mysql,
# nginx->fpm) arrives on docker bridge interfaces and is unaffected.
#
# Idempotent. Run at boot after docker via docker-cloudflare-firewall.service.

set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"

PUB_IF=$(ip route show default | awk '/default/{print $5; exit}')
if [ -z "$PUB_IF" ]; then
  echo "FATAL: could not determine public interface" >&2
  exit 1
fi
echo "Public interface: $PUB_IF"

apply() {
  local ipt="$1" set="$2" family="$3"; shift 3
  local ranges=("$@")

  ipset create "$set" hash:net $family -exist
  ipset flush "$set"
  for ip in "${ranges[@]}"; do ipset add "$set" "$ip" -exist; done

  # Remove any prior copy of our rule (idempotent re-run), then insert at top
  while $ipt -D DOCKER-USER -i "$PUB_IF" -p tcp -m multiport --dports 80,443 \
        -m set ! --match-set "$set" src -j DROP -m comment --comment "cf-only" 2>/dev/null; do :; done
  $ipt -I DOCKER-USER -i "$PUB_IF" -p tcp -m multiport --dports 80,443 \
        -m set ! --match-set "$set" src -j DROP -m comment --comment "cf-only"
  echo "$ipt: 80/443 on $PUB_IF restricted to $set"
}

apply iptables  cf4 ""              "${CF_IPV4[@]}"
apply ip6tables cf6 "family inet6"  "${CF_IPV6[@]}"

echo "Done — non-Cloudflare traffic to published 80/443 is now dropped."
