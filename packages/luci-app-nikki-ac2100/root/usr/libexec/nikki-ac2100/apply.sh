#!/bin/sh
set -eu

ENABLE_NIKKI=0
ASYNC_RELOAD=0
JOB_MODE=0
for arg in "$@"; do
	case "$arg" in
		--enable) ENABLE_NIKKI=1 ;;
		--async-reload) ASYNC_RELOAD=1 ;;
		--job) JOB_MODE=1 ;;
	esac
done

PROFILE_NAME="$(uci -q get nikki_ac2100.general.profile_name || echo 'ac2100-merged.yaml')"
case "$PROFILE_NAME" in
	""|*/*|*..*)
		PROFILE_NAME="ac2100-merged.yaml"
		;;
esac

PROFILES_DIR="/etc/nikki/profiles"
RUN_DIR="/etc/nikki/run"
TMP_YAML="/tmp/${PROFILE_NAME}.tmp"
TEST_DIR="/tmp/ac2100-mihomo-test.$$"
TARGET_YAML="${PROFILES_DIR}/${PROFILE_NAME}"
STATE_FILE="/tmp/ac2100-apply.state"
LOG_FILE="/tmp/ac2100-apply.log"
PID_FILE="/tmp/ac2100-apply.pid"
JOB_OK=0

mkdir -p "$PROFILES_DIR" "${RUN_DIR}/providers/proxy" "${RUN_DIR}/providers/rule" /var/log/nikki

cleanup_tmp() {
	rc=$?
	rm -rf "$TMP_YAML" "$TEST_DIR"
	if [ "$JOB_MODE" = "1" ]; then
		if [ "$JOB_OK" = "1" ] && [ "$rc" -eq 0 ]; then
			printf 'ok\n' > "$STATE_FILE"
		else
			printf 'error\n' > "$STATE_FILE"
		fi
		rm -f "$PID_FILE"
	fi
}
trap cleanup_tmp EXIT

if [ "$JOB_MODE" = "1" ]; then
	printf '%s\n' "$$" > "$PID_FILE"
	printf 'running\n' > "$STATE_FILE"
	exec >"$LOG_FILE" 2>&1
fi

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
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR"
ln -s "${RUN_DIR}/providers" "${TEST_DIR}/providers"
for f in "${RUN_DIR}"/*.dat "${RUN_DIR}"/*.mmdb "${RUN_DIR}"/*.metadb; do
	if [ -e "$f" ]; then
		ln -s "$f" "${TEST_DIR}/$(basename "$f")"
	fi
done
TEST_OUT="$(
	GOMEMLIMIT=48MiB \
	GOMAXPROCS=2 \
	SKIP_SYSTEM_IPV6_CHECK=1 \
	SAFE_PATHS="/etc/nikki:/tmp" \
	/usr/bin/mihomo -d "$TEST_DIR" -f "$TMP_YAML" -t 2>&1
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
if [ "$ASYNC_RELOAD" = "1" ]; then
	if [ "$ENABLE_NIKKI" = "1" ]; then
		( /etc/init.d/nikki restart ) </dev/null >/dev/null 2>&1 &
		echo "OK: Profile validated and saved; Nikki restart triggered in background."
	elif [ "$NIKKI_ENABLED" = "1" ]; then
		( /etc/init.d/nikki reload ) </dev/null >/dev/null 2>&1 &
		echo "OK: Profile validated and saved; Nikki reload triggered in background."
	else
		echo "OK: Profile validated and saved (Nikki is currently disabled)."
	fi
else
	if [ "$ENABLE_NIKKI" = "1" ]; then
		/etc/init.d/nikki restart
		echo "OK: Profile validated, applied, and Nikki restarted."
	elif [ "$NIKKI_ENABLED" = "1" ]; then
		/etc/init.d/nikki reload
		echo "OK: Profile validated, applied, and Nikki reloaded."
	else
		echo "OK: Profile validated and saved (Nikki is currently disabled)."
	fi
fi

JOB_OK=1
