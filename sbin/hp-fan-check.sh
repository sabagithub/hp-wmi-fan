#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# hp-fan-check 1.0.0
#
# Reports whether this machine is one of the HP systems affected by the pinned
# fan target, and whether the fix is installed and working. Read-only: it
# changes nothing, loads nothing, and writes nothing.
#
# What it looks at:
#   - the machine model and BIOS
#   - the storage controllers on the PCI bus, to find a third-party AHCI
#     controller (the device the firmware reacts to) and which disks hang off it
#   - whether HP's fan interface is present at all
#   - whether the hp_wmi_fan module is loaded and what the tachometer says
#   - whether the hp-fan-quiet service is running

MOD_STATE=${MOD_STATE:-/sys/kernel/debug/hp_wmi_fan/state}
SERVICE=${SERVICE:-hp-fan-quiet}

# Vendors whose SATA controllers are the on-board ports that come with the
# chipset or CPU. Those do not trigger the firmware behaviour.
CHIPSET_VENDORS="0x8086 0x1022 0x10de 0x10b9 0x1b21 0x1166 0x174d 0x1f0c 0x1002 0x15ad"

line() { printf '%-26s %s\n' "$1" "$2"; }

echo "== machine"
for f in product_name sys_vendor bios_vendor bios_version bios_date; do
	[ -r "/sys/class/dmi/id/$f" ] && line "$f" "$(cat "/sys/class/dmi/id/$f")"
done
line kernel "$(uname -r)"

echo
echo "== HP firmware interface (ACPI WMI)"
hp_guid=no
for guid in 5FB7F034-2C63-45E9-BE91-3D44E2C707E4 8F1F6435-9F42-42C8-BADC-0E9424F20C9A 95F24279-4D7B-4334-9387-ACCDC67EF61C; do
	if ls /sys/bus/wmi/devices 2>/dev/null | grep -qi "^${guid}"; then
		hp_guid=yes
		line "GUID ${guid%%-*}..." "present"
	else
		line "GUID ${guid%%-*}..." "not present"
	fi
done

echo
echo "== storage controllers on the PCI bus"
# Only an AHCI (SATA-class) controller counts as a trigger. NVMe drives on the
# same slot are handled normally by the firmware and are listed for context.
trigger=""
for dev in /sys/bus/pci/devices/*; do
	[ -r "$dev/class" ] || continue
	class=$(cat "$dev/class")
	vendor=$(cat "$dev/vendor")
	device=$(cat "$dev/device")
	case "$class" in
	0x0106*) kind="AHCI/SATA controller" ;;
	0x0108*) kind="NVM Express controller" ;;
	0x010[0-4]*) kind="other storage controller" ;;
	*) continue ;;
	esac
	chipset=no
	for v in $CHIPSET_VENDORS; do
		[ "$vendor" = "$v" ] && chipset=yes
	done
	addr=${dev#/sys/bus/pci/devices/}
	if [ "$chipset" = yes ]; then
		printf '  %-14s %-24s %s:%s  on-board, not a trigger\n' "$addr" "$kind" "$vendor" "$device"
	elif [ "$kind" = "AHCI/SATA controller" ]; then
		printf '  %-14s %-24s %s:%s  <-- third-party AHCI: this is the trigger\n' "$addr" "$kind" "$vendor" "$device"
		trigger="$trigger $addr"
	else
		printf '  %-14s %-24s %s:%s  third-party, but not AHCI: not a trigger\n' "$addr" "$kind" "$vendor" "$device"
	fi
done

echo
echo "== disks and how they are reached"
for b in /sys/block/*; do
	name=${b#/sys/block/}
	case "$name" in
	loop*|ram*|zram*|dm-*|sr*|md*) continue ;;
	esac
	path=$(readlink -f "$b/device" 2>/dev/null)
	via=""
	for addr in $trigger; do
		case "$path" in
		*"$addr"*) via="  <-- reached through the third-party AHCI controller" ;;
		esac
	done
	model=$(cat "$b/device/model" 2>/dev/null)
	size=$(($(cat "$b/size" 2>/dev/null || echo 0) / 2097152))
	printf '  %-14s %-26s %5s GiB%s\n' "/dev/$name" "${model:0:26}" "$size" "$via"
done

echo
echo "== fix status"
if [ -r "$MOD_STATE" ]; then
	rpm=$(sed -nE 's/^fan_speed_rpm: ?([0-9]+).*/\1/p' "$MOD_STATE" | head -1)
	line module "loaded"
	line "fan tachometer" "${rpm:-unreadable} RPM"
	line "fan name" "$(sed -nE 's/^fan_name: (.*)/\1/p' "$MOD_STATE" | head -1)"
	line "cpu temp" "$(sed -nE 's/^cpu_temp_c: ?([0-9]+).*/\1/p' "$MOD_STATE" | head -1) C"
	line "chassis temp" "$(sed -nE 's/^chassis_temp_c: ?([0-9]+).*/\1/p' "$MOD_STATE" | head -1) C"
else
	rpm=""
	line module "not loaded"
fi

if command -v systemctl >/dev/null 2>&1; then
	if systemctl list-unit-files "$SERVICE.service" >/dev/null 2>&1 && \
	   [ -n "$(systemctl list-unit-files "$SERVICE.service" 2>/dev/null)" ]; then
		st=$(systemctl is-active "$SERVICE" 2>/dev/null)
		en=$(systemctl is-enabled "$SERVICE" 2>/dev/null)
		if [ "$st" = active ]; then
			line service "running, starts at boot: ${en:-unknown}"
		else
			line service "INSTALLED but not running (${st:-unknown}), \
starts at boot: ${en:-unknown} - try: systemctl restart $SERVICE"
		fi
	else
		line service "not installed"
	fi
else
	line service "no systemd here, cannot report"
fi

echo
echo "== verdict"
if [ "$hp_guid" = no ]; then
	echo "This machine does not expose HP's fan interface, so the mechanism described in the"
	echo "README does not apply to it and this software is not needed here."
elif [ -z "$trigger" ]; then
	echo "No third-party AHCI controller was found, so this machine should not be pinning its"
	echo "fan target. If the fan is still loud at idle, the cause is somewhere else."
elif [ -z "$rpm" ]; then
	echo "A third-party AHCI controller is present, so this machine is very likely affected."
	echo "Install it (this also installs the module that can read the fan):"
	echo "    sudo ./install.sh"
	echo "or build just the module:"
	echo "    cd module && make && sudo make install && sudo modprobe hp_wmi_fan"
elif [ "${rpm:-0}" -lt 1800 ]; then
	echo "The fan reads $rpm RPM, inside the normal band for this hardware: the fix is working."
else
	echo "The fan reads $rpm RPM, which is the pinned high target. Check that the hold service"
	echo "is running (systemctl status $SERVICE) and that it found the trigger drive:"
	echo "    journalctl -t $SERVICE -n 20"
	echo "If the drive model is not in TRIGGER_MODELS, set TRIGGER_DEV in"
	echo "/etc/default/hp-fan-quiet to the device shown above and restart the service."
fi
