#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="${1:-.}"

if [[ ! -d "$ROOT_DIR" ]]; then
	echo "ERROR: ImmortalWrt root directory not found: $ROOT_DIR" >&2
	exit 1
fi

echo "==> Applying AC2100 side-router source patches in: $ROOT_DIR"

PYTHON_BIN="$(command -v python3 || command -v python || true)"
if [[ -z "$PYTHON_BIN" ]]; then
	echo "ERROR: python3 or python is required" >&2
	exit 1
fi

"$PYTHON_BIN" - "$ROOT_DIR" <<'PYEOF'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])

# 1. Strip Wi-Fi packages strictly inside Device/xiaomi_redmi-router-ac2100 in mt7621.mk
mt7621_mk = root / "target/linux/ramips/image/mt7621.mk"
if not mt7621_mk.is_file():
	raise SystemExit(f"ERROR: Missing file: {mt7621_mk}")

text = mt7621_mk.read_text(encoding="utf-8")
block_re = re.compile(
	r"(define Device/xiaomi_redmi-router-ac2100\b.*?^\s*endef)",
	re.MULTILINE | re.DOTALL,
)
match = block_re.search(text)
if not match:
	raise SystemExit("ERROR: Could not locate Device/xiaomi_redmi-router-ac2100 block in mt7621.mk")

block = match.group(1)
new_lines = []
for line in block.splitlines():
	if "DEVICE_PACKAGES" in line:
		cleaned = re.sub(r"\bkmod-mt7603\b", "", line)
		cleaned = re.sub(r"\bkmod-mt7615-firmware\b", "", cleaned)
		cleaned = re.sub(r"[ \t]+", " ", cleaned).rstrip()
		if re.fullmatch(r"\s*DEVICE_PACKAGES\s*\+?=", cleaned):
			continue
		new_lines.append(cleaned)
	else:
		new_lines.append(line)

new_block = "\n".join(new_lines)
if "kmod-mt7603" in new_block or "kmod-mt7615-firmware" in new_block:
	raise SystemExit("ERROR: Failed to strip Wi-Fi packages from xiaomi_redmi-router-ac2100 block")

updated = text[:match.start(1)] + new_block + text[match.end(1):]
mt7621_mk.write_text(updated, encoding="utf-8", newline="\n")
print("Patched:", mt7621_mk)

# 2. Remove wpad-openssl and usb feature in mt7621/target.mk
target_mk = root / "target/linux/ramips/mt7621/target.mk"
if not target_mk.is_file():
	raise SystemExit(f"ERROR: Missing file: {target_mk}")

t_text = target_mk.read_text(encoding="utf-8")
t_lines = []
found_features = False
found_default_pkgs = False
for line in t_text.splitlines():
	if re.match(r"^\s*FEATURES\s*\+?=", line):
		found_features = True
		line = re.sub(r"\busb\b", "", line)
		line = re.sub(r"[ \t]+", " ", line).rstrip()
	elif re.match(r"^\s*DEFAULT_PACKAGES\s*\+?=", line):
		found_default_pkgs = True
		line = re.sub(r"\bwpad-openssl\b", "", line)
		line = re.sub(r"[ \t]+", " ", line).rstrip()
	t_lines.append(line)

if not found_features or not found_default_pkgs:
	raise SystemExit("ERROR: Expected FEATURES or DEFAULT_PACKAGES lines not found in target.mk")

t_new = "\n".join(t_lines) + ("\n" if t_text.endswith("\n") else "")
if re.search(r"^\s*FEATURES.*\busb\b", t_new, re.MULTILINE) or "wpad-openssl" in t_new:
	raise SystemExit("ERROR: Failed to strip usb/wpad-openssl in target.mk")

target_mk.write_text(t_new, encoding="utf-8", newline="\n")
print("Patched:", target_mk)

# 3. Disable CONFIG_USB_SUPPORT, CONFIG_DEBUG_INFO, CONFIG_DEBUG_PINCTRL in config-6.6
#    (intentionally DO NOT disable CONFIG_IPV6)
kconfig = root / "target/linux/ramips/mt7621/config-6.6"
if not kconfig.is_file():
	raise SystemExit(f"ERROR: Missing file: {kconfig}")

k_text = kconfig.read_text(encoding="utf-8")
disable_syms = ["CONFIG_USB_SUPPORT", "CONFIG_DEBUG_INFO", "CONFIG_DEBUG_PINCTRL"]
k_lines = k_text.splitlines()
seen = set()
out_lines = []
for line in k_lines:
	matched_sym = None
	for sym in disable_syms:
		if re.match(rf"^{sym}=|^# {sym} is not set$", line):
			matched_sym = sym
			break
	if matched_sym:
		if matched_sym not in seen:
			out_lines.append(f"# {matched_sym} is not set")
			seen.add(matched_sym)
	else:
		out_lines.append(line)

for sym in disable_syms:
	if sym not in seen:
		out_lines.append(f"# {sym} is not set")

k_new = "\n".join(out_lines) + "\n"
for sym in disable_syms:
	if f"# {sym} is not set" not in k_new or f"{sym}=y" in k_new:
		raise SystemExit(f"ERROR: Failed to unset {sym} in config-6.6")

kconfig.write_text(k_new, encoding="utf-8", newline="\n")
print("Patched:", kconfig)

# 4. Strip with_gvisor build tag from feeds/nikki/mihomo-meta/Makefile
mihomo_mk = root / "feeds/nikki/mihomo-meta/Makefile"
if not mihomo_mk.is_file():
	raise SystemExit(f"ERROR: Missing file: {mihomo_mk} (did feeds update/install run?)")

m_text = mihomo_mk.read_text(encoding="utf-8")
if not re.search(r"^GO_PKG_TAGS:=.*$", m_text, re.MULTILINE):
	raise SystemExit("ERROR: GO_PKG_TAGS line not found in feeds/nikki/mihomo-meta/Makefile")

m_new = re.sub(r"^GO_PKG_TAGS:=.*$", "GO_PKG_TAGS:=", m_text, flags=re.MULTILINE)
if "with_gvisor" in m_new:
	raise SystemExit("ERROR: with_gvisor tag still present in mihomo-meta/Makefile")

mihomo_mk.write_text(m_new, encoding="utf-8", newline="\n")
print("Patched:", mihomo_mk)
PYEOF

echo "==> All ImmortalWrt AC2100 patches verified and applied cleanly."
