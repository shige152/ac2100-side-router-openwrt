#!/bin/sh
set -e

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
	echo "Usage: $0 <lan_ip> <gateway_ip> [netmask]" >&2
	exit 1
fi

LAN_IP="$1"
GATEWAY_IP="$2"
NETMASK="${3:-255.255.255.0}"

valid_ipv4() {
	echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
	local IFS='.'
	set -- $1
	for octet in "$1" "$2" "$3" "$4"; do
		[ "$octet" -ge 0 ] 2>/dev/null && [ "$octet" -le 255 ] 2>/dev/null || return 1
	done
	return 0
}

valid_ipv4 "$LAN_IP" || { echo "ERROR: Invalid LAN IP: $LAN_IP" >&2; exit 1; }
valid_ipv4 "$GATEWAY_IP" || { echo "ERROR: Invalid gateway IP: $GATEWAY_IP" >&2; exit 1; }
valid_ipv4 "$NETMASK" || { echo "ERROR: Invalid netmask: $NETMASK" >&2; exit 1; }

if [ "$LAN_IP" = "$GATEWAY_IP" ]; then
	echo "ERROR: LAN IP and gateway IP cannot be identical ($LAN_IP)" >&2
	exit 1
fi

uci -q batch <<EOF
set network.lan.proto='static'
set network.lan.ipaddr='${LAN_IP}'
set network.lan.netmask='${NETMASK}'
set network.lan.gateway='${GATEWAY_IP}'
delete network.lan.dns
add_list network.lan.dns='223.5.5.5'
add_list network.lan.dns='119.29.29.29'
set dhcp.lan.ignore='1'
set dhcp.lan.ra=''
set dhcp.lan.dhcpv6=''
set dhcp.lan.ndp=''
commit network
commit dhcp
EOF

. /lib/functions.sh
tune_fw_zone() {
	local cfg="$1"
	local name=""
	config_get name "$cfg" name
	if [ "$name" = "lan" ]; then
		uci set "firewall.${cfg}.masq=1"
		uci set "firewall.${cfg}.mtu_fix=1"
	fi
}
config_load firewall
config_foreach tune_fw_zone zone
uci set firewall.@defaults[0].flow_offloading='0'
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci set firewall.@defaults[0].fullcone='0'
uci commit firewall

/etc/init.d/network reload
mkdir -p /etc/sysctl.d
cat <<'EOF' > /etc/sysctl.d/99-ac2100-side-router.conf
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
net.ipv4.conf.br-lan.send_redirects=0
EOF
sysctl -w net.ipv4.conf.all.send_redirects=0 net.ipv4.conf.default.send_redirects=0 net.ipv4.conf.br-lan.send_redirects=0 >/dev/null 2>&1 || true
/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
/etc/init.d/firewall reload >/dev/null 2>&1 || true

echo "OK: Side-router LAN updated to ${LAN_IP}/${NETMASK} via gateway ${GATEWAY_IP}."
