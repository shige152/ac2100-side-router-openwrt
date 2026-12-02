#!/bin/sh
set -eu

ENABLE_NIKKI=0
if [ "${1:-}" = "--enable" ]; then
	ENABLE_NIKKI=1
fi

PROFILE_NAME="$(uci -q get nikki_ac2100.general.profile_name || echo 'ac2100-merged.yaml')"
case "$PROFILE_NAME" in
	""|*/*|*..*)
		PROFILE_NAME="ac2100-merged.yaml"
		;;
esac

PROFILES_DIR="/etc/nikki/profiles"
RUN_DIR="/etc/nikki/run"
TMP_YAML="/tmp/${PROFILE_NAME}.tmp"
TARGET_YAML="${PROFILES_DIR}/${PROFILE_NAME}"

mkdir -p "$PROFILES_DIR" "${RUN_DIR}/providers/proxy" "${RUN_DIR}/providers/rule" /var/log/nikki

cleanup_tmp() {
	rm -f "$TMP_YAML"
}
trap cleanup_tmp EXIT INT TERM

echo "[1/4] Synthesizing Mihomo profile..."
if ! ucode -S /usr/libexec/nikki-ac2100/synth.uc --output "$TMP_YAML"; then
	echo "ERROR: Profile synthesis failed; live config unchanged." >&2
	exit 1
fi

echo "[2/4] Verifying YAML structure with yq..."
if ! yq -M -e 'has("proxy-groups") and has("rules")' "$TMP_YAML" >/dev/null 2>&1; then
	echo "ERROR: Synthesized YAML failed structural check; live config unchanged." >&2
	exit 1
fi

echo "[3/4] Validating with mihomo -t..."
TEST_OUT="$(
	GOMEMLIMIT=48MiB \
	GOMAXPROCS=2 \
	SKIP_SYSTEM_IPV6_CHECK=1 \
	SAFE_PATHS="/etc/nikki:/tmp" \
	/usr/bin/mihomo -d "$RUN_DIR" -f "$TMP_YAML" -t 2>&1
)" || {
	echo "ERROR: mihomo -t validation failed; live config unchanged:" >&2
	echo "$TEST_OUT" >&2
	exit 1
}

echo "$TEST_OUT"

echo "[4/4] Activating profile ${TARGET_YAML}..."
mv -f "$TMP_YAML" "$TARGET_YAML"
uci set nikki.config.profile="file:${PROFILE_NAME}"
if [ "$ENABLE_NIKKI" = "1" ]; then
	uci set nikki.config.enabled="1"
fi
uci commit nikki

NIKKI_ENABLED="$(uci -q get nikki.config.enabled || echo '0')"
if [ "$ENABLE_NIKKI" = "1" ]; then
	/etc/init.d/nikki restart
	echo "OK: Profile validated, applied, and Nikki restarted."
elif [ "$NIKKI_ENABLED" = "1" ]; then
	/etc/init.d/nikki reload
	echo "OK: Profile validated, applied, and Nikki reloaded."
else
	echo "OK: Profile validated and saved (Nikki is currently disabled)."
fi
