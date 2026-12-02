#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
	echo "Usage: $0 <out_dir> [commit_sha]" >&2
	exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$REPO_ROOT/packages/luci-app-nikki-ac2100"
OUT_DIR="$1"

if [[ ! -d "$PKG_DIR/root" || ! -d "$PKG_DIR/htdocs" ]]; then
	echo "ERROR: Package directories not found under: $PKG_DIR" >&2
	exit 1
fi

PKG_VERSION="$(awk -F':=' '/^PKG_VERSION:=/{print $2; exit}' "$PKG_DIR/Makefile" | tr -d '[:space:]')"
PKG_VERSION="${PKG_VERSION:-1.0.0}"

COMMIT_SHA="${2:-}"
if [[ -z "$COMMIT_SHA" ]]; then
	if command -v git >/dev/null 2>&1 && git -C "$REPO_ROOT" rev-parse --short=7 HEAD >/dev/null 2>&1; then
		COMMIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD)"
	else
		COMMIT_SHA="local"
	fi
fi

BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
TARBALL_NAME="luci-app-nikki-ac2100-latest.tar.gz"

mkdir -p "$OUT_DIR"
OUT_ABS="$(cd "$OUT_DIR" && pwd)"
STAGE="$(mktemp -d)"
cleanup() {
	rm -rf "$STAGE"
}
trap cleanup EXIT

mkdir -p \
	"$STAGE/usr/libexec/nikki-ac2100" \
	"$STAGE/usr/share/nikki-ac2100" \
	"$STAGE/usr/share/luci/menu.d" \
	"$STAGE/usr/share/rpcd/acl.d" \
	"$STAGE/usr/share/rpcd/ucode" \
	"$STAGE/etc/init.d" \
	"$STAGE/www/luci-static/resources/view/nikki"

cp -f "$PKG_DIR/root/usr/libexec/nikki-ac2100/"* "$STAGE/usr/libexec/nikki-ac2100/"
cp -f "$PKG_DIR/root/usr/share/luci/menu.d/luci-app-nikki-ac2100.json" "$STAGE/usr/share/luci/menu.d/"
cp -f "$PKG_DIR/root/usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json" "$STAGE/usr/share/rpcd/acl.d/"
cp -f "$PKG_DIR/root/usr/share/rpcd/ucode/luci.nikki_ac2100" "$STAGE/usr/share/rpcd/ucode/"
cp -f "$PKG_DIR/root/etc/init.d/nikki-ac2100-watchdog" "$STAGE/etc/init.d/"
cp -f "$PKG_DIR/htdocs/luci-static/resources/view/nikki/ac2100.js" "$STAGE/www/luci-static/resources/view/nikki/"

printf '{"version":"%s","commit":"%s","built_at":"%s"}\n' \
	"$PKG_VERSION" "$COMMIT_SHA" "$BUILT_AT" > "$STAGE/usr/share/nikki-ac2100/version.json"

chmod 0755 \
	"$STAGE/usr/libexec/nikki-ac2100/"* \
	"$STAGE/usr/share/rpcd/ucode/luci.nikki_ac2100" \
	"$STAGE/etc/init.d/nikki-ac2100-watchdog"

chmod 0644 \
	"$STAGE/usr/share/nikki-ac2100/version.json" \
	"$STAGE/usr/share/luci/menu.d/luci-app-nikki-ac2100.json" \
	"$STAGE/usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json" \
	"$STAGE/www/luci-static/resources/view/nikki/ac2100.js"

TARBALL_PATH="$OUT_ABS/$TARBALL_NAME"
tar -czf "$TARBALL_PATH" -C "$STAGE" usr etc www

# Guard against accidental config/uci-defaults inclusion or traversal entries
LISTING="$(tar -tzf "$TARBALL_PATH")"
if echo "$LISTING" | grep -Eq '(^|/)\.\.(/|$)|^/|etc/config/|etc/uci-defaults/'; then
	echo "ERROR: Unsafe or forbidden entry detected in $TARBALL_NAME" >&2
	echo "$LISTING" >&2
	exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
	SHA256="$(sha256sum "$TARBALL_PATH" | awk '{print tolower($1)}')"
elif command -v shasum >/dev/null 2>&1; then
	SHA256="$(shasum -a 256 "$TARBALL_PATH" | awk '{print tolower($1)}')"
else
	echo "ERROR: Neither sha256sum nor shasum is available" >&2
	exit 1
fi

printf '{\n  "version": "%s",\n  "commit": "%s",\n  "built_at": "%s",\n  "tarball": "%s",\n  "sha256": "%s"\n}\n' \
	"$PKG_VERSION" "$COMMIT_SHA" "$BUILT_AT" "$TARBALL_NAME" "$SHA256" > "$OUT_ABS/manifest.json"

echo "Built OTA bundle: $TARBALL_PATH (v$PKG_VERSION, commit=$COMMIT_SHA, sha256=$SHA256)"
