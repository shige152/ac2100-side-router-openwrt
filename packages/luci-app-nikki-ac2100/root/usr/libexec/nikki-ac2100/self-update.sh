#!/bin/sh
set -eu

CMD="${1:-}"
if [ -z "$CMD" ]; then
	echo "Usage: $0 <check|update> [--async-restart] [--force]" >&2
	exit 1
fi
shift

ASYNC_RESTART=0
FORCE_UPDATE=0
while [ "$#" -gt 0 ]; do
	case "$1" in
		--async-restart) ASYNC_RESTART=1 ;;
		--force) FORCE_UPDATE=1 ;;
		*)
			echo "ERROR: Unknown option: $1" >&2
			exit 1
			;;
	esac
	shift
done

AC2100_ROOT="${AC2100_ROOT:-/}"
AC2100_SKIP_SERVICES="${AC2100_SKIP_SERVICES:-0}"
if [ "$AC2100_ROOT" = "/" ]; then
	TARGET_ROOT="/"
	TARGET_PREFIX=""
else
	TARGET_ROOT="${AC2100_ROOT%/}"
	TARGET_PREFIX="$TARGET_ROOT"
fi

VERSION_FILE="${TARGET_PREFIX}/usr/share/nikki-ac2100/version.json"
WORK_DIR="$(mktemp -d /tmp/ac2100-ota.XXXXXX)"
cleanup() {
	rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

json_escape() {
	printf '%s' "$1" | tr '\r\n' '  ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

json_get() {
	file="$1"
	key="$2"
	if command -v jsonfilter >/dev/null 2>&1; then
		jsonfilter -i "$file" -e "@.${key}" 2>/dev/null || true
		return 0
	fi
	awk -v k="$key" '
	{
		line = $0
		pat = "\"" k "\"[[:space:]]*:[[:space:]]*\""
		if (match(line, pat)) {
			rest = substr(line, RSTART + RLENGTH)
			idx = index(rest, "\"")
			if (idx > 0) {
				print substr(rest, 1, idx - 1)
				exit
			}
		}
	}' "$file"
}

get_uci_or_env() {
	env_val="$1"
	uci_opt="$2"
	def_val="$3"
	if [ -n "$env_val" ]; then
		printf '%s' "$env_val"
		return 0
	fi
	if command -v uci >/dev/null 2>&1; then
		val="$(uci -q get "nikki_ac2100.general.${uci_opt}" || true)"
		if [ -n "$val" ]; then
			printf '%s' "$val"
			return 0
		fi
	fi
	printf '%s' "$def_val"
}

CUR_VERSION="1.0.0"
CUR_COMMIT="local"
if [ -f "$VERSION_FILE" ]; then
	v="$(json_get "$VERSION_FILE" "version")"
	c="$(json_get "$VERSION_FILE" "commit")"
	[ -n "$v" ] && CUR_VERSION="$v"
	[ -n "$c" ] && CUR_COMMIT="$c"
fi

OTA_REPO="$(get_uci_or_env "${AC2100_OTA_REPO:-}" "ota_repo" "shige152/ac2100-side-router-openwrt")"
OTA_SOURCE="$(get_uci_or_env "${AC2100_OTA_SOURCE:-}" "ota_source" "auto")"
OTA_CUSTOM_URL="$(get_uci_or_env "${AC2100_OTA_CUSTOM_URL:-}" "ota_custom_base_url" "")"

GITHUB_BASE="https://github.com/${OTA_REPO}/releases/download/plugin-latest"
JSDELIVR_BASE="https://fastly.jsdelivr.net/gh/${OTA_REPO}@plugin-dist"
JSDELIVR_FALLBACK_BASE="https://gcore.jsdelivr.net/gh/${OTA_REPO}@plugin-dist"

MANIFEST_FILE="${WORK_DIR}/manifest.json"
ACTIVE_SOURCE=""
ACTIVE_BASE=""

try_fetch_manifest() {
	src_name="$1"
	base_url="${2%/}"
	conn_to="$3"
	max_to="$4"
	if curl -fsSL --connect-timeout "$conn_to" -m "$max_to" -o "$MANIFEST_FILE" "${base_url}/manifest.json" 2>/dev/null; then
		ACTIVE_SOURCE="$src_name"
		ACTIVE_BASE="$base_url"
		return 0
	fi
	return 1
}

resolve_and_fetch_manifest() {
	case "$OTA_SOURCE" in
		github)
			try_fetch_manifest "github" "$GITHUB_BASE" 8 25 || return 1
			;;
		jsdelivr)
			try_fetch_manifest "jsdelivr" "$JSDELIVR_BASE" 8 25 || \
				try_fetch_manifest "jsdelivr" "$JSDELIVR_FALLBACK_BASE" 8 25 || return 1
			;;
		custom)
			if [ -z "$OTA_CUSTOM_URL" ]; then
				return 2
			fi
			try_fetch_manifest "custom" "$OTA_CUSTOM_URL" 8 25 || return 1
			;;
		auto)
			if ! try_fetch_manifest "github" "$GITHUB_BASE" 5 12; then
				try_fetch_manifest "jsdelivr" "$JSDELIVR_BASE" 5 12 || \
					try_fetch_manifest "jsdelivr" "$JSDELIVR_FALLBACK_BASE" 5 12 || return 1
			fi
			;;
		*)
			return 3
			;;
	esac
	return 0
}

emit_check_error() {
	err_escaped="$(json_escape "$1")"
	printf '{"ok":false,"source":"","current_version":"%s","current_commit":"%s","remote_version":"","remote_commit":"","remote_built_at":"","has_update":false,"sha256":"","error":"%s"}\n' \
		"$(json_escape "$CUR_VERSION")" "$(json_escape "$CUR_COMMIT")" "$err_escaped"
}

rc=0
resolve_and_fetch_manifest || rc=$?
if [ "$rc" -ne 0 ]; then
	case "$rc" in
		2) msg="ota_custom_base_url is empty" ;;
		3) msg="Unsupported ota_source: ${OTA_SOURCE}" ;;
		*) msg="Failed to download manifest.json from source (${OTA_SOURCE})" ;;
	esac
	if [ "$CMD" = "check" ]; then
		emit_check_error "$msg"
	else
		echo "ERROR: $msg" >&2
	fi
	exit 1
fi

REM_VERSION="$(json_get "$MANIFEST_FILE" "version")"
REM_COMMIT="$(json_get "$MANIFEST_FILE" "commit")"
REM_BUILT_AT="$(json_get "$MANIFEST_FILE" "built_at")"
REM_TARBALL="$(json_get "$MANIFEST_FILE" "tarball")"
REM_SHA256="$(json_get "$MANIFEST_FILE" "sha256" | tr 'A-F' 'a-f')"

if [ -z "$REM_VERSION" ] || [ -z "$REM_COMMIT" ] || [ -z "$REM_TARBALL" ] || [ -z "$REM_SHA256" ]; then
	msg="Incomplete manifest.json fields from ${ACTIVE_SOURCE}"
	if [ "$CMD" = "check" ]; then
		emit_check_error "$msg"
	else
		echo "ERROR: $msg" >&2
	fi
	exit 1
fi

if ! echo "$REM_SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
	msg="Invalid sha256 format in manifest.json"
	if [ "$CMD" = "check" ]; then
		emit_check_error "$msg"
	else
		echo "ERROR: $msg" >&2
	fi
	exit 1
fi

case "$REM_TARBALL" in
	*/*|*..*)
		msg="Invalid tarball filename in manifest.json: ${REM_TARBALL}"
		if [ "$CMD" = "check" ]; then
			emit_check_error "$msg"
		else
			echo "ERROR: $msg" >&2
		fi
		exit 1
		;;
esac

HAS_UPDATE="true"
if [ "$CUR_COMMIT" != "local" ] && [ "$CUR_COMMIT" = "$REM_COMMIT" ] && [ "$CUR_VERSION" = "$REM_VERSION" ]; then
	HAS_UPDATE="false"
fi

if [ "$CMD" = "check" ]; then
	printf '{"ok":true,"source":"%s","current_version":"%s","current_commit":"%s","remote_version":"%s","remote_commit":"%s","remote_built_at":"%s","has_update":%s,"sha256":"%s","error":""}\n' \
		"$(json_escape "$ACTIVE_SOURCE")" \
		"$(json_escape "$CUR_VERSION")" \
		"$(json_escape "$CUR_COMMIT")" \
		"$(json_escape "$REM_VERSION")" \
		"$(json_escape "$REM_COMMIT")" \
		"$(json_escape "$REM_BUILT_AT")" \
		"$HAS_UPDATE" \
		"$(json_escape "$REM_SHA256")"
	exit 0
fi

if [ "$CMD" != "update" ]; then
	echo "ERROR: Unknown command: $CMD" >&2
	exit 1
fi

if [ "$FORCE_UPDATE" != "1" ] && [ "$HAS_UPDATE" = "false" ]; then
	echo "Already up to date (v${CUR_VERSION}, commit=${CUR_COMMIT})."
	exit 0
fi

TARBALL_FILE="${WORK_DIR}/${REM_TARBALL}"
if ! curl -fsSL --connect-timeout 8 -m 45 -o "$TARBALL_FILE" "${ACTIVE_BASE}/${REM_TARBALL}"; then
	if [ "$OTA_SOURCE" = "auto" ] && [ "$ACTIVE_SOURCE" = "github" ]; then
		if curl -fsSL --connect-timeout 8 -m 45 -o "$TARBALL_FILE" "${JSDELIVR_BASE}/${REM_TARBALL}"; then
			ACTIVE_SOURCE="jsdelivr"
		elif curl -fsSL --connect-timeout 8 -m 45 -o "$TARBALL_FILE" "${JSDELIVR_FALLBACK_BASE}/${REM_TARBALL}"; then
			ACTIVE_SOURCE="jsdelivr"
		else
			echo "ERROR: Failed to download ${REM_TARBALL} from github or jsdelivr fallback" >&2
			exit 1
		fi
	else
		echo "ERROR: Failed to download ${ACTIVE_BASE}/${REM_TARBALL}" >&2
		exit 1
	fi
fi

ACTUAL_SHA256="$(sha256sum "$TARBALL_FILE" | awk '{print tolower($1)}')"
if [ "$ACTUAL_SHA256" != "$REM_SHA256" ]; then
	echo "ERROR: SHA256 mismatch! expected=${REM_SHA256} actual=${ACTUAL_SHA256}" >&2
	exit 1
fi

validate_tarball() {
	tb="$1"
	if ! tar -tzf "$tb" >/dev/null 2>&1; then
		echo "ERROR: Corrupted tarball archive" >&2
		return 1
	fi
	# Reject non-regular/non-directory entries (symlinks, devices, etc.)
	if tar -tvzf "$tb" | grep -Eqv '^[-d]'; then
		echo "ERROR: Tarball contains forbidden non-file/non-dir entry type" >&2
		return 1
	fi

	for raw in $(tar -tzf "$tb"); do
		case "$raw" in
			/*|*../*|*/..|..)
				echo "ERROR: Unsafe path traversal entry in tarball: $raw" >&2
				return 1
				;;
		esac
		p="${raw#./}"
		case "$p" in
			""|".") continue ;;
			etc/config/*|etc/uci-defaults/*|*/etc/config/*|*/etc/uci-defaults/*)
				echo "ERROR: Forbidden config/uci-defaults path in tarball: $p" >&2
				return 1
				;;
			*/)
				case "$p" in
					usr/|usr/libexec/|usr/libexec/nikki-ac2100/|usr/share/|usr/share/nikki-ac2100/|usr/share/luci/|usr/share/luci/menu.d/|usr/share/rpcd/|usr/share/rpcd/acl.d/|usr/share/rpcd/ucode/|etc/|etc/init.d/|www/|www/luci-static/|www/luci-static/resources/|www/luci-static/resources/view/|www/luci-static/resources/view/nikki/)
						;;
					*)
						echo "ERROR: Unexpected directory in tarball: $p" >&2
						return 1
						;;
				esac
				;;
			usr/libexec/nikki-ac2100/*|usr/share/nikki-ac2100/*|usr/share/luci/menu.d/luci-app-nikki-ac2100.json|usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json|usr/share/rpcd/ucode/luci.nikki_ac2100|etc/init.d/nikki-ac2100-watchdog|www/luci-static/resources/view/nikki/ac2100.js)
				;;
			*)
				echo "ERROR: File outside allowlist in tarball: $p" >&2
				return 1
				;;
		esac
	done
	return 0
}

validate_tarball "$TARBALL_FILE"

# Backup existing plugin files for rollback safety
BACKUP_FILE="${WORK_DIR}/backup.tar.gz"
BACKUP_ITEMS=""
for rel in \
	usr/libexec/nikki-ac2100 \
	usr/share/nikki-ac2100 \
	usr/share/luci/menu.d/luci-app-nikki-ac2100.json \
	usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json \
	usr/share/rpcd/ucode/luci.nikki_ac2100 \
	etc/init.d/nikki-ac2100-watchdog \
	www/luci-static/resources/view/nikki/ac2100.js; do
	if [ -e "${TARGET_PREFIX}/${rel}" ]; then
		BACKUP_ITEMS="${BACKUP_ITEMS} ${rel}"
	fi
done

HAS_BACKUP=0
if [ -n "$BACKUP_ITEMS" ]; then
	# shellcheck disable=SC2086
	tar -czf "$BACKUP_FILE" -C "$TARGET_ROOT" $BACKUP_ITEMS
	HAS_BACKUP=1
fi

mkdir -p "$TARGET_ROOT"
if ! tar -xzf "$TARBALL_FILE" -C "$TARGET_ROOT"; then
	echo "ERROR: Extraction failed; rolling back..." >&2
	if [ "$HAS_BACKUP" = "1" ]; then
		tar -xzf "$BACKUP_FILE" -C "$TARGET_ROOT" || true
	fi
	exit 1
fi

chmod 0755 \
	"${TARGET_PREFIX}/usr/libexec/nikki-ac2100/"* \
	"${TARGET_PREFIX}/usr/share/rpcd/ucode/luci.nikki_ac2100" \
	"${TARGET_PREFIX}/etc/init.d/nikki-ac2100-watchdog"
chmod 0644 \
	"${TARGET_PREFIX}/usr/share/nikki-ac2100/version.json" \
	"${TARGET_PREFIX}/usr/share/luci/menu.d/luci-app-nikki-ac2100.json" \
	"${TARGET_PREFIX}/usr/share/rpcd/acl.d/luci-app-nikki-ac2100.json" \
	"${TARGET_PREFIX}/www/luci-static/resources/view/nikki/ac2100.js"

if [ "$AC2100_SKIP_SERVICES" != "1" ]; then
	if [ -x "${TARGET_PREFIX}/usr/libexec/nikki-ac2100/tune-runtime.sh" ]; then
		"${TARGET_PREFIX}/usr/libexec/nikki-ac2100/tune-runtime.sh" >/dev/null 2>&1 || true
	fi
	rm -f /tmp/luci-indexcache*
	rm -rf /tmp/luci-modulecache
	if [ "$ASYNC_RESTART" = "1" ]; then
		(
			sleep 1
			/etc/init.d/rpcd restart >/dev/null 2>&1 || true
			/etc/init.d/nikki-ac2100-watchdog restart >/dev/null 2>&1 || true
		) </dev/null >/dev/null 2>&1 &
	else
		/etc/init.d/rpcd restart >/dev/null 2>&1 || true
		/etc/init.d/nikki-ac2100-watchdog restart >/dev/null 2>&1 || true
	fi
fi

echo "OK: Updated luci-app-nikki-ac2100 to v${REM_VERSION} (${REM_COMMIT}) via ${ACTIVE_SOURCE}."
