#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# hp-fan-quiet 1.0.0
#
# Keeps the fan target of an HP desktop in its normal band by periodically waking
# the link of the drive that caused the firmware to pin it.
#
# The short version of why this is needed
# ---------------------------------------
# When one of the older "AHCI over PCIe" M.2 SSDs (the Samsung XP941 / SM951
# family, and a few equivalents) is present while the machine boots, HP firmware
# hands the embedded controller a fixed, high fan target. The fan then runs at
# that target whatever the temperature is, and no BIOS Setup page and no Linux
# fan control changes it.
#
# Activity on that drive's own link does change it: a plain ATA "what is your
# power state" query (hdparm -C) brings the target back down into the normal
# band, and it stays there for a while. Repeating the query on a timer therefore
# holds the fan at a normal speed. Nothing here writes to the embedded
# controller, to a fan register, or to the firmware: the machine's own thermal
# control stays completely in charge of the fan, this only changes the one value
# the firmware pinned at POST.
#
# Two deliberate escape hatches
# -----------------------------
#   1. While the machine is genuinely busy the daemon stops polling, so the fan
#      rises with the work. That is useful on its own: the fan becomes an honest
#      indicator of activity again.
#   2. If the CPU package reaches TEMP_RELEASE degrees, the daemon stops
#      immediately, whatever the load. Heat always wins over quiet.
#
# Configuration lives in /etc/default/hp-fan-quiet; every setting below is the
# built-in default and is used when the configuration file does not set it.
#
# Requires: hdparm. Recommends the hp_wmi_fan module, which provides the
# tachometer reading used for priming and for the status log; the daemon still
# works without it, it just cannot see the fan speed.

set -u

CONF=${HP_FAN_QUIET_CONF:-/etc/default/hp-fan-quiet}
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"

# Drives known to trigger the firmware behaviour, matched as a substring of the
# ATA model string. MZ-HPV/MZ-HPU = SM951, MZ-VPM/MZ-VPV = XP941. Set
# TRIGGER_DEV to a device path to name the drive explicitly instead.
TRIGGER_MODELS=${TRIGGER_MODELS:-"MZHPV MZHPU MZVPV MZVPM"}
TRIGGER_DEV=${TRIGGER_DEV:-}

POLL_INTERVAL=${POLL_INTERVAL:-10}	# seconds between queries in steady state
PRIME_INTERVAL=${PRIME_INTERVAL:-5}	# seconds between queries while bringing the fan down
PRIME_TARGET_RPM=${PRIME_TARGET_RPM:-1700}  # query quickly until the fan is below this

TEMP_RELEASE=${TEMP_RELEASE:-55}	# stop holding at this package temperature
TEMP_RESUME=${TEMP_RESUME:-45}		# may resume once it is back below this
LOAD_STOP_CPU=${LOAD_STOP_CPU:-50}	# busy threshold, percent of all cores
LOAD_STOP_SECS=${LOAD_STOP_SECS:-10}	# ... sustained for this long
LOAD_RESUME_CPU=${LOAD_RESUME_CPU:-10}	# idle threshold
LOAD_RESUME_SECS=${LOAD_RESUME_SECS:-180}  # ... sustained for this long

STATUS_INTERVAL=${STATUS_INTERVAL:-300}	# seconds between status lines (0 = state changes only)
TACH=${TACH:-/sys/kernel/debug/hp_wmi_fan/state}
TICK=${TICK:-5}				# main loop period, seconds

die() {
	echo "hp-fan-quiet: $*" >&2
	exit 1
}

command -v hdparm >/dev/null 2>&1 || die "hdparm is required (apt install hdparm)"

# --------------------------------------------------------------------
# Sensors
# --------------------------------------------------------------------

# Fan tachometer, as reported by the hp_wmi_fan module. Empty if the module is
# not loaded, which the rest of the script copes with.
fan_rpm() {
	sed -nE 's/^fan_speed_rpm: ?([0-9]+).*/\1/p' "$TACH" 2>/dev/null | head -1
}

# CPU package temperature in degrees C, from the kernel thermal sensor. Falls
# back to the temperature HP firmware reports through the WMI sensor block.
pkg_temp() {
	local z
	for z in /sys/class/thermal/thermal_zone*; do
		[ -r "$z/type" ] || continue
		if grep -qx x86_pkg_temp "$z/type" 2>/dev/null; then
			echo $(( $(cat "$z/temp" 2>/dev/null || echo 0) / 1000 ))
			return 0
		fi
	done
	sed -nE 's/^cpu_temp_c: ?([0-9]+).*/\1/p' "$TACH" 2>/dev/null | head -1
}

# Whole-machine CPU utilisation, measured over the time since the previous call.
# No sampling delay: /proc/stat is cumulative, so the loop period is the window.
# The result goes into the global CPU_PCT rather than being echoed, because the
# previous reading has to survive between calls and a command substitution
# would run this in a subshell and lose it.
cpu_percent() {
	local u n s i io irq sirq st total idle pct=0
	read -r _ u n s i io irq sirq st _ < /proc/stat
	total=$(( u + n + s + i + io + irq + sirq + st ))
	idle=$(( i + io ))
	if [ -n "${STAT_TOTAL:-}" ] && [ "$total" -gt "$STAT_TOTAL" ]; then
		local dt=$(( total - STAT_TOTAL )) di=$(( idle - STAT_IDLE ))
		pct=$(( (100 * (dt - di)) / dt ))
	fi
	STAT_TOTAL=$total
	STAT_IDLE=$idle
	CPU_PCT=$pct
}

# --------------------------------------------------------------------
# The drive whose link has to be kept busy
# --------------------------------------------------------------------

find_drive() {
	local d m w name
	if [ -n "$TRIGGER_DEV" ]; then
		if [ -b "$TRIGGER_DEV" ]; then
			DRIVE=$TRIGGER_DEV
			return 0
		fi
		DRIVE=""
		return 1
	fi
	for d in /sys/block/sd*; do
		[ -e "$d" ] || continue
		m=$(cat "$d/device/model" 2>/dev/null)
		[ -n "$m" ] || continue
		for w in $TRIGGER_MODELS; do
			case "$m" in
			*"$w"*)
				name=${d#/sys/block/}
				# Skip partitions; the whole device is what hdparm wants.
				case "$name" in
				*[0-9]) continue ;;
				esac
				DRIVE=/dev/$name
				return 0
				;;
			esac
		done
	done
	DRIVE=""
	return 1
}

# --------------------------------------------------------------------
# Main loop
# --------------------------------------------------------------------

find_drive || true
echo "hp-fan-quiet 1.0.0 starting: trigger=${DRIVE:-none} steady=${POLL_INTERVAL}s prime=${PRIME_INTERVAL}s until below ${PRIME_TARGET_RPM} RPM, pause at cpu>=${LOAD_STOP_CPU}% for ${LOAD_STOP_SECS}s or pkg>=${TEMP_RELEASE}C"

# systemd stops us with SIGTERM; leave cleanly rather than mid-loop.
trap 'exit 0' TERM INT

state=hold
busy_secs=0
idle_secs=0
next_poll=0
last_status=0

while :; do
	# The drive may have been removed or may simply not be there yet during
	# boot. Stand down rather than exit: it can come back.
	if [ ! -b "${DRIVE:-}" ]; then
		if ! find_drive; then
			if [ "$state" != no_drive ]; then
				state=no_drive
				echo "no trigger drive present (models: $TRIGGER_MODELS) - standing down, firmware controls the fan"
			fi
			sleep "$POLL_INTERVAL"
			continue
		fi
		echo "trigger drive found again at $DRIVE"
		state=hold
	fi

	cpu_percent
	cpu=$CPU_PCT
	rpm=$(fan_rpm)
	temp=$(pkg_temp)

	# Heat always wins.
	if [ -n "$temp" ] && [ "$temp" -ge "$TEMP_RELEASE" ]; then
		if [ "$state" != pause_temp ]; then
			state=pause_temp
			echo "paused: package at $temp C - firmware control resumed"
		fi
	elif [ "$state" = pause_temp ] && [ -n "$temp" ] && [ "$temp" -le "$TEMP_RESUME" ]; then
		state=pause_load	# cooled down; let the load rule decide
	fi

	# The fan is the activity indicator: stop nudging while the machine works.
	if [ -n "$cpu" ] && [ "$cpu" -ge "$LOAD_STOP_CPU" ]; then
		busy_secs=$(( busy_secs + TICK ))
		idle_secs=0
	elif [ -n "$cpu" ] && [ "$cpu" -le "$LOAD_RESUME_CPU" ]; then
		busy_secs=0
		idle_secs=$(( idle_secs + TICK ))
	else
		busy_secs=0
		idle_secs=0
	fi

	if [ "$state" = hold ] && [ "$busy_secs" -ge "$LOAD_STOP_SECS" ]; then
		state=pause_load
		echo "paused: cpu at $cpu% for ${LOAD_STOP_SECS}s - the fan will follow the work"
	elif [ "$state" != hold ] && [ "$state" != no_drive ] &&
		[ "$idle_secs" -ge "$LOAD_RESUME_SECS" ] &&
		[ -n "$temp" ] && [ "$temp" -le "$TEMP_RESUME" ]; then
		state=hold
		next_poll=0
		echo "resumed: idle for ${LOAD_RESUME_SECS}s at $temp C"
	fi

	now=$(date +%s)
	if [ "$state" = hold ] && [ "$now" -ge "$next_poll" ]; then
		# The wake-up itself: an ATA power-state query, which is a read-only
		# request, but it puts traffic on the drive's link.
		hdparm -C "$DRIVE" >/dev/null 2>&1
		if [ -n "$rpm" ] && [ "$rpm" -gt "$PRIME_TARGET_RPM" ]; then
			next_poll=$(( now + PRIME_INTERVAL ))
		else
			next_poll=$(( now + POLL_INTERVAL ))
		fi
	fi

	if [ "$STATUS_INTERVAL" -gt 0 ] && [ $(( now - last_status )) -ge "$STATUS_INTERVAL" ]; then
		last_status=$now
		echo "state=$state fan=${rpm:-unknown} pkg=${temp:-unknown}C cpu=${cpu}%"
	fi

	sleep "$TICK"
done
