#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# uninstall.sh - remove hp-wmi-fan completely.
#
# Stops and removes the service and the module. Leaves /etc/default/hp-fan-quiet
# alone if you have edited it, so your settings survive a reinstall; pass
# --purge to remove it too.

set -euo pipefail

VERSION=1.0.0
KREL=$(uname -r)
PURGE=no
[ "${1:-}" = --purge ] && PURGE=yes

if [ "$(id -u)" != 0 ]; then
	echo "uninstall.sh must be run as root (sudo ./uninstall.sh)" >&2
	exit 1
fi

if command -v systemctl >/dev/null 2>&1; then
	systemctl disable --now hp-fan-quiet 2>/dev/null || true
	rm -f /etc/systemd/system/hp-fan-quiet.service
	systemctl daemon-reload
fi

rm -f /usr/local/sbin/hp-fan-quiet /usr/local/sbin/hp-fan-check
rm -rf /usr/share/doc/hp-fan-quiet

rm -f /etc/modules-load.d/hp-wmi-fan.conf /etc/modprobe.d/hp-wmi-fan.conf

# The module has no state worth keeping; unloading it just stops the sensor
# reads. The fan returns to whatever the firmware is doing on its own. rmmod is
# run unconditionally: failing because it was never loaded is fine, and piping
# lsmod through grep under "pipefail" would silently skip this.
rmmod hp_wmi_fan 2>/dev/null || true

dkms_state=$(dkms status 2>/dev/null | grep '^hp-wmi-fan' || true)
if [ -n "$dkms_state" ]; then
	dkms remove -m hp-wmi-fan -v ${VERSION} --all || true
	rm -rf /usr/src/hp-wmi-fan-${VERSION}
	echo "Removed the DKMS package."
fi

if [ -e "/lib/modules/${KREL}/local/hp_wmi_fan.ko" ]; then
	rm -f "/lib/modules/${KREL}/local/hp_wmi_fan.ko"
	depmod -a
fi
# A module built with "make install" lands in /extra or /updates; clean those too.
find "/lib/modules/${KREL}" -name 'hp_wmi_fan.ko' -delete 2>/dev/null || true
depmod -a || true

if [ "$PURGE" = yes ]; then
	rm -f /etc/default/hp-fan-quiet
	echo "Removed /etc/default/hp-fan-quiet."
elif [ -e /etc/default/hp-fan-quiet ]; then
	echo "Left /etc/default/hp-fan-quiet in place (use --purge to remove it)."
fi

echo "hp-wmi-fan removed. The fan is now controlled by firmware alone."
