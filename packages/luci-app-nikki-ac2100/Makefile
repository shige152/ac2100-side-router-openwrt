include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-nikki-ac2100
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

LUCI_TITLE:=AC2100 Side-Router Companion for Nikki
LUCI_DESCRIPTION:=3-Source Node Merger (Airport + Self-Hosted + SOCKS5), Quick Rules, Pure IPv4 Anti-Leak DNS, and 128MB Memory Watchdog for Redmi AC2100.
LUCI_DEPENDS:=+luci-base +luci-app-nikki +nikki +yq +zram-swap
LUCI_PKGARCH:=all

define Package/luci-app-nikki-ac2100/conffiles
/etc/config/nikki_ac2100
endef

define Build/Prepare/luci-app-nikki-ac2100
	chmod 0755 \
		$(PKG_BUILD_DIR)/root/etc/init.d/nikki-ac2100-watchdog \
		$(PKG_BUILD_DIR)/root/etc/uci-defaults/99_z_ac2100_tune \
		$(PKG_BUILD_DIR)/root/usr/libexec/nikki-ac2100/* \
		$(PKG_BUILD_DIR)/root/usr/share/rpcd/ucode/luci.nikki_ac2100
	chmod 0644 \
		$(PKG_BUILD_DIR)/root/etc/config/nikki_ac2100 \
		$(PKG_BUILD_DIR)/root/usr/share/nikki-ac2100/version.json \
		$(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-nikki-ac2100.json \
		$(PKG_BUILD_DIR)/root/usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
