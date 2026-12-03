#!/bin/sh

LOG_FILE="/var/log/nikki/ac2100-watchdog.log"
PID_FILE="/var/run/nikki/nikki.pid"
MAX_LOG_BYTES=65536

mkdir -p /var/log/nikki

log_msg() {
	local line
	line="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
	echo "$line" >> "$LOG_FILE"
	if [ -f "$LOG_FILE" ]; then
		local sz
		sz=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
		if [ "$sz" -gt "$MAX_LOG_BYTES" ]; then
			tail -n 100 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv -f "${LOG_FILE}.tmp" "$LOG_FILE"
		fi
	fi
}

get_mihomo_pid() {
	local pid=""
	if [ -f "$PID_FILE" ]; then
		pid=$(cat "$PID_FILE" 2>/dev/null | tr -cd '0-9')
		if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
			echo "$pid"
			return 0
		fi
	fi
	pid=$(pidof mihomo 2>/dev/null | awk '{print $1}')
	if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
		echo "$pid"
		return 0
	fi
	return 1
}

apply_job_active() {
	if [ -f /tmp/ac2100-apply.pid ]; then
		local apid=""
		apid=$(cat /tmp/ac2100-apply.pid 2>/dev/null | tr -cd '0-9')
		if [ -n "$apid" ] && [ -r "/proc/$apid/cmdline" ]; then
			return 0
		fi
	fi
	return 1
}

get_uptime_sec() {
	cut -d. -f1 /proc/uptime 2>/dev/null || echo 0
}

breach_count=0
last_restart_up=0

log_msg "Watchdog started."

while true; do
	enabled="$(uci -q get nikki_ac2100.general.watchdog_enabled || echo '1')"
	if [ "$enabled" != "1" ]; then
		log_msg "Watchdog disabled in UCI; exiting."
		exit 0
	fi

	interval="$(uci -q get nikki_ac2100.general.watchdog_interval || echo '60')"
	rss_limit_mb="$(uci -q get nikki_ac2100.general.watchdog_rss_limit_mb || echo '68')"
	min_avail_mb="$(uci -q get nikki_ac2100.general.watchdog_min_avail_mb || echo '14')"
	cooldown_sec="$(uci -q get nikki_ac2100.general.watchdog_cooldown_sec || echo '300')"

	case "$interval" in ''|*[!0-9]*) interval=60 ;; esac
	case "$rss_limit_mb" in ''|*[!0-9]*) rss_limit_mb=68 ;; esac
	case "$min_avail_mb" in ''|*[!0-9]*) min_avail_mb=14 ;; esac
	case "$cooldown_sec" in ''|*[!0-9]*) cooldown_sec=300 ;; esac
	[ "$interval" -lt 10 ] && interval=10

	nikki_enabled="$(uci -q get nikki.config.enabled || echo '0')"
	if [ "$nikki_enabled" = "1" ]; then
		if apply_job_active; then
			breach_count=0
			sleep "$interval"
			continue
		fi

		pid="$(get_mihomo_pid || true)"
		if [ -n "$pid" ]; then
			avail_kb="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
			rss_kb="$(awk '/^VmRSS:/ {print $2}' "/proc/${pid}/status" 2>/dev/null || echo 0)"
			case "$avail_kb" in ''|*[!0-9]*) avail_kb=0 ;; esac
			case "$rss_kb" in ''|*[!0-9]*) rss_kb=0 ;; esac
			avail_mb=$((avail_kb / 1024))
			rss_mb=$((rss_kb / 1024))

			breached=0
			reason=""
			if [ "$rss_mb" -ge "$rss_limit_mb" ]; then
				breached=1
				reason="VmRSS=${rss_mb}MB >= limit ${rss_limit_mb}MB"
			elif [ "$avail_kb" -gt 0 ] && [ "$avail_mb" -le "$min_avail_mb" ]; then
				breached=1
				reason="MemAvailable=${avail_mb}MB <= min ${min_avail_mb}MB"
			fi

			if [ "$breached" = "1" ]; then
				breach_count=$((breach_count + 1))
				log_msg "Memory threshold warning (${breach_count}/2): ${reason}, MemAvail=${avail_mb}MB, RSS=${rss_mb}MB."
				if [ "$breach_count" -ge 2 ]; then
					now_up="$(get_uptime_sec)"
					case "$now_up" in ''|*[!0-9]*) now_up=0 ;; esac
					elapsed=$((now_up - last_restart_up))
					if [ "$last_restart_up" -eq 0 ] || [ "$elapsed" -ge "$cooldown_sec" ]; then
						log_msg "Triggering Nikki restart due to sustained memory pressure (${reason})."
						/etc/init.d/nikki restart >/dev/null 2>&1 || true
						last_restart_up="$now_up"
						breach_count=0
					else
						log_msg "Restart skipped (cooldown active: ${elapsed}s < ${cooldown_sec}s)."
					fi
				fi
			else
				breach_count=0
			fi
		else
			breach_count=0
			now_up="$(get_uptime_sec)"
			case "$now_up" in ''|*[!0-9]*) now_up=0 ;; esac
			elapsed=$((now_up - last_restart_up))
			if [ "$last_restart_up" -eq 0 ] || [ "$elapsed" -ge "$cooldown_sec" ]; then
				log_msg "Mihomo process not running while nikki is enabled; triggering Nikki restart."
				/etc/init.d/nikki restart >/dev/null 2>&1 || true
				last_restart_up="$now_up"
			fi
		fi
	else
		breach_count=0
	fi

	sleep "$interval"
done
