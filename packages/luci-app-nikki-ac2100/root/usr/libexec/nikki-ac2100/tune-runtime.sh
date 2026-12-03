#!/bin/sh
set -e

NO_RELOAD=0
if [ "${1:-}" = "--no-reload" ]; then
	NO_RELOAD=1
fi

if ! command -v uci >/dev/null 2>&1; then
	exit 0
fi

DIRTY_nikki=0
DIRTY_firewall=0
DIRTY_dhcp=0
DIRTY_network=0

uci_ensure() {
	local pkg="$1"
	local key="$2"
	local want="$3"
	local cur=""
	cur="$(uci -q get "$key" 2>/dev/null || true)"
	if [ "$cur" != "$want" ]; then
		uci set "${key}=${want}"
		eval "DIRTY_${pkg}=1"
	fi
}

uci_del_if_set() {
	local pkg="$1"
	local key="$2"
	local cur=""
	cur="$(uci -q get "$key" 2>/dev/null || true)"
	if [ -n "$cur" ]; then
		uci -q delete "$key" || true
		eval "DIRTY_${pkg}=1"
	fi
}

# 1. Nikki side-router safe defaults
uci_ensure nikki "nikki.config.test_profile" "0"
uci_ensure nikki "nikki.mixin.fake_ip_cache" "0"
uci_ensure nikki "nikki.mixin.selection_cache" "1"
uci_ensure nikki "nikki.procd.env_disable_quic_go_gso" "1"
uci_ensure nikki "nikki.proxy.router_proxy" "0"

# 2. Firewall single-arm hairpin NAT safety
uci_ensure firewall "firewall.@defaults[0].flow_offloading" "0"
uci_ensure firewall "firewall.@defaults[0].flow_offloading_hw" "0"
uci_ensure firewall "firewall.@defaults[0].fullcone" "0"

if [ -r /lib/functions.sh ]; then
	. /lib/functions.sh
	tune_fw_zone() {
		local cfg="$1"
		local name=""
		config_get name "$cfg" name
		if [ "$name" = "lan" ]; then
			uci_ensure firewall "firewall.${cfg}.masq" "1"
			uci_ensure firewall "firewall.${cfg}.mtu_fix" "1"
		fi
	}
	config_load firewall
	config_foreach tune_fw_zone zone
fi

# 3. Disable conflicting dnsmasq DNS hijack / stale cache / AAAA leak & LAN IPv6 RA
uci_ensure dhcp "dhcp.@dnsmasq[0].dns_redirect" "0"
uci_ensure dhcp "dhcp.@dnsmasq[0].filter_aaaa" "1"
uci_ensure dhcp "dhcp.@dnsmasq[0].min_cache_ttl" "0"
uci_ensure dhcp "dhcp.@dnsmasq[0].use_stale_cache" "0"
uci_ensure dhcp "dhcp.@dnsmasq[0].cachesize" "500"
uci_ensure dhcp "dhcp.lan.ignore" "1"
uci_ensure dhcp "dhcp.lan.ra" "disabled"
uci_ensure dhcp "dhcp.lan.dhcpv6" "disabled"
uci_ensure dhcp "dhcp.lan.ndp" "disabled"

uci_del_if_set network "network.lan.ip6assign"

[ "$DIRTY_nikki" = "1" ] && uci commit nikki
[ "$DIRTY_firewall" = "1" ] && uci commit firewall
[ "$DIRTY_dhcp" = "1" ] && uci commit dhcp
[ "$DIRTY_network" = "1" ] && uci commit network

# 4. Idempotent sysctl file (avoid unnecessary SPI-NAND flash writes)
mkdir -p /etc/sysctl.d
SYSCTL_CONF="/etc/sysctl.d/99-ac2100-side-router.conf"
SYSCTL_TMP="/tmp/99-ac2100-side-router.conf.$$"
cat <<'EOF' > "$SYSCTL_TMP"
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
net.ipv4.conf.br-lan.send_redirects=0
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv4.conf.br-lan.accept_redirects=0
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
net.ipv4.conf.br-lan.rp_filter=0
net.ipv4.tcp_mtu_probing=1
net.netfilter.nf_conntrack_tcp_timeout_established=1200
vm.vfs_cache_pressure=150
EOF
if [ ! -f "$SYSCTL_CONF" ] || ! cmp -s "$SYSCTL_TMP" "$SYSCTL_CONF"; then
	mv -f "$SYSCTL_TMP" "$SYSCTL_CONF"
	chmod 0644 "$SYSCTL_CONF"
else
	rm -f "$SYSCTL_TMP"
fi
sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1 || true

# 5. Deduplicate /etc/crontabs/root only when duplicate lines exist
CRON_FILE="/etc/crontabs/root"
if [ -f "$CRON_FILE" ]; then
	CRON_TMP="/tmp/ac2100-crontab.$$"
	awk '!seen[$0]++' "$CRON_FILE" > "$CRON_TMP"
	if ! cmp -s "$CRON_TMP" "$CRON_FILE"; then
		mv -f "$CRON_TMP" "$CRON_FILE"
		chmod 0600 "$CRON_FILE"
		[ "$NO_RELOAD" = "0" ] && /etc/init.d/cron reload >/dev/null 2>&1 || true
	else
		rm -f "$CRON_TMP"
	fi
fi

# 6. Apply changed services when not in uci-defaults first-boot mode
if [ "$NO_RELOAD" = "0" ]; then
	if [ "$DIRTY_network" = "1" ]; then
		/etc/init.d/network reload >/dev/null 2>&1 || true
	fi
	if [ "$DIRTY_dhcp" = "1" ]; then
		/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
		nft delete table inet dnsmasq 2>/dev/null || true
	fi
	if [ "$DIRTY_firewall" = "1" ]; then
		/etc/init.d/firewall restart >/dev/null 2>&1 || true
	fi
fi

exit 0
