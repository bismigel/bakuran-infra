#!/usr/bin/env bash
# Restore the switch's bridge/VLAN configuration after a reflash or factory reset.
#
#   ssh root@192.168.10.3 'cat > /tmp/network.uci' < network/switch/network.uci
#   ssh root@192.168.10.3 'sh -s' < network/switch/restore-network.sh
#
# Run it from the console or with a second path to the switch in hand: this device is the only link between the
# router and the three cluster nodes, and a bad reload takes the estate down with it.
set -eu
F=${1:-/tmp/network.uci}
[ -f "$F" ] || { echo "no $F on the switch: copy network.uci there first" >&2; exit 1; }
cp -f /etc/config/network /etc/config/network.bak.$(date +%Y%m%d-%H%M)
uci import network < "$F"
uci commit network
echo "imported; reloading (SSH may drop for a second)"
reload_config
sleep 5
uci show network | grep -E "bridge-vlan\[[0-9]\]\.(vlan|ports)"
for p in lan1 lan2 lan3 lan4 lan5 lan6 lan7 lan8; do
  printf '%s=%s ' "$p" "$(cat /sys/class/net/$p/carrier 2>/dev/null)"
done; echo
