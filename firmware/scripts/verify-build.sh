#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIR="${1:-bin/targets/ramips/mt7621}"

if [[ ! -d "$OUTPUT_DIR" ]]; then
	echo "ERROR: Build output directory does not exist: $OUTPUT_DIR" >&2
	exit 1
fi

find_single() {
	local pattern="$1"
	local matches=()
	while IFS= read -r -d '' file; do
		matches+=("$file")
	done < <(find "$OUTPUT_DIR" -maxdepth 1 -type f -name "$pattern" -print0 | sort -z)

	if [[ ${#matches[@]} -eq 0 ]]; then
		echo ""
	else
		echo "${matches[0]}"
	fi
}

KERNEL_BIN="$(find_single '*xiaomi_redmi-router-ac2100-squashfs-kernel1.bin')"
ROOTFS_BIN="$(find_single '*xiaomi_redmi-router-ac2100-squashfs-rootfs0.bin')"
SYSUPGRADE_BIN="$(find_single '*xiaomi_redmi-router-ac2100-squashfs-sysupgrade.bin')"
MANIFEST_FILE="$(find_single '*.manifest')"

missing=0
for label_var in "kernel1.bin:$KERNEL_BIN" "rootfs0.bin:$ROOTFS_BIN" "sysupgrade.bin:$SYSUPGRADE_BIN" "manifest:$MANIFEST_FILE"; do
	label="${label_var%%:*}"
	path="${label_var#*:}"
	if [[ -z "$path" || ! -f "$path" ]]; then
		echo "ERROR: Required build artifact missing: $label in $OUTPUT_DIR" >&2
		missing=1
	fi
done
if [[ "$missing" -ne 0 ]]; then
	exit 1
fi

KERNEL_BYTES=$(wc -c < "$KERNEL_BIN")
ROOTFS_BYTES=$(wc -c < "$ROOTFS_BIN")
SYSUPGRADE_BYTES=$(wc -c < "$SYSUPGRADE_BIN")

MAX_KERNEL_BYTES=4194304
WARN_KERNEL_BYTES=3670016

if [[ "$KERNEL_BYTES" -ge "$MAX_KERNEL_BYTES" ]]; then
	echo "ERROR: kernel1.bin size ($KERNEL_BYTES bytes) exceeds or reaches 4 MiB ceiling ($MAX_KERNEL_BYTES bytes)!" >&2
	exit 1
fi

if [[ "$KERNEL_BYTES" -gt "$WARN_KERNEL_BYTES" ]]; then
	echo "WARNING: kernel1.bin size ($KERNEL_BYTES bytes) exceeds 3.5 MiB ($WARN_KERNEL_BYTES bytes)." >&2
fi

FORBIDDEN_PKGS=(
	"kmod-mt7603"
	"kmod-mt7615"
	"kmod-mac80211"
	"kmod-cfg80211"
	"wpad-"
	"ppp-mod-pppoe"
	"odhcpd-ipv6only"
)

for pkg in "${FORBIDDEN_PKGS[@]}"; do
	if grep -E "^${pkg}" "$MANIFEST_FILE" >/dev/null 2>&1; then
		echo "ERROR: Forbidden package found in manifest: $pkg" >&2
		grep -E "^${pkg}" "$MANIFEST_FILE" >&2 || true
		exit 1
	fi
done

REQUIRED_PKGS=(
	"nikki"
	"mihomo-meta"
	"luci-app-nikki"
	"luci-app-nikki-ac2100"
	"zram-swap"
	"kmod-nft-tproxy"
	"kmod-nft-socket"
)

for pkg in "${REQUIRED_PKGS[@]}"; do
	if ! grep -E "^${pkg} " "$MANIFEST_FILE" >/dev/null 2>&1; then
		echo "ERROR: Required package missing from manifest: $pkg" >&2
		exit 1
	fi
done

echo "=== AC2100 ImmortalWrt Build Verification Summary ==="
printf "%-18s %10s bytes  (%s)\n" "kernel1.bin:" "$KERNEL_BYTES" "$(basename "$KERNEL_BIN")"
printf "%-18s %10s bytes  (%s)\n" "rootfs0.bin:" "$ROOTFS_BYTES" "$(basename "$ROOTFS_BIN")"
printf "%-18s %10s bytes  (%s)\n" "sysupgrade.bin:" "$SYSUPGRADE_BYTES" "$(basename "$SYSUPGRADE_BIN")"
echo "--- Key Package Versions ---"
for pkg in "${REQUIRED_PKGS[@]}"; do
	grep -E "^${pkg} " "$MANIFEST_FILE" || true
done
echo "=== Verification PASSED ==="
