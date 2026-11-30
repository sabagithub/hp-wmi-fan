#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# install.sh - install hp-wmi-fan on Debian, Ubuntu or Proxmox VE.
#
# Run ./install.sh --help for usage and for what lands where.

set -euo pipefail

VERSION=1.0.0

usage() {
	cat <<-'EOF'
	hp-wmi-fan - keep the fan target of an HP desktop in its normal band.

	  ./install.sh                    install the module (through DKMS when it
	                                  is available) and the hp-fan-quiet service
	  ./install.sh --no-dkms          build the module for the running kernel only
	  ./install.sh --without-module   user space only, no tachometer
	  ./uninstall.sh                  undo all of it (--purge also removes the
	                                  settings file)

	What install.sh puts where:
	  module          hp_wmi_fan.ko   (DKMS, or /lib/modules/$(uname -r)/local/)
	  load at boot    /etc/modules-load.d/hp-wmi-fan.conf
	  module options  /etc/modprobe.d/hp-wmi-fan.conf
	  daemon          /usr/local/sbin/hp-fan-quiet
	  checker         /usr/local/sbin/hp-fan-check
	  settings        /etc/default/hp-fan-quiet        (kept if it exists)
	  service         /etc/systemd/system/hp-fan-quiet.service
	  docs            /usr/share/doc/hp-fan-quiet/

	README.md explains what it does and why, and which settings you can tune.
	EOF
}

SRC=$(cd "$(dirname "$0")" && pwd)
KREL=$(uname -r)
USE_DKMS=auto
WITH_MODULE=yes

while [ $# -gt 0 ]; do
	case "$1" in
	--no-dkms) USE_DKMS=no ;;
	--without-module) WITH_MODULE=no ;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "install.sh: unknown option $1 (try --help)" >&2
		exit 2
		;;
	esac
	shift
done

if [ "$(id -u)" != 0 ]; then
	echo "install.sh must be run as root (sudo ./install.sh)" >&2
	exit 1
fi

have_pve() { command -v pve-manager >/dev/null 2>&1 || [ -d /etc/pve ]; }
headers_pkg="linux-headers-${KREL}"
have_pve && headers_pkg="pve-headers-${KREL}"

if [ "$WITH_MODULE" = yes ] && [ ! -e "/lib/modules/${KREL}/build/Makefile" ]; then
	echo "No kernel build tree for ${KREL}." >&2
	echo "Install the headers first, then run this again:" >&2
	echo "    apt install build-essential ${headers_pkg}" >&2
	echo "or install without the module:  ./install.sh --without-module" >&2
	exit 1
fi

# ---------------------------------------------------------------- module
if [ "$WITH_MODULE" = yes ]; then
	if [ "$USE_DKMS" != no ] && command -v dkms >/dev/null 2>&1; then
		if dkms status 2>/dev/null | grep '^hp-wmi-fan'; then
			echo "hp-wmi-fan is already registered with DKMS." >&2
			echo "Run ./uninstall.sh first, or use --no-dkms." >&2
			exit 1
		fi
		echo "Installing the module through DKMS (it will be rebuilt on kernel updates)."
		install -d /usr/src/hp-wmi-fan-${VERSION}
		install -m 0644 "$SRC/module/Makefile" \
			"$SRC/module/dkms.conf" \
			"$SRC/module/hp_wmi_fan.c" \
			/usr/src/hp-wmi-fan-${VERSION}/
		dkms add -m hp-wmi-fan -v ${VERSION}
		dkms build -m hp-wmi-fan -v ${VERSION}
		dkms install -m hp-wmi-fan -v ${VERSION}
		DKMS_INSTALLED=yes
	else
		if [ "$USE_DKMS" = auto ]; then
			echo "Note: the dkms package is not installed, so the module is built for"
			echo "the running kernel (${KREL}) only. If this machine takes unattended"
			echo "kernel updates, install dkms and run this again, or rebuild the module"
			echo "with 'make && sudo make install' after each kernel update."
		fi
		echo "Building the module for ${KREL}."
		make -C "$SRC/module" KDIR="/lib/modules/${KREL}/build" clean >/dev/null 2>&1 || true
		make -C "$SRC/module" KDIR="/lib/modules/${KREL}/build"
		install -d "/lib/modules/${KREL}/local"
		install -m 0644 "$SRC/module/hp_wmi_fan.ko" "/lib/modules/${KREL}/local/"
		depmod -a
	fi

	printf 'hp_wmi_fan\n' >/etc/modules-load.d/hp-wmi-fan.conf
	printf 'options hp_wmi_fan poll_interval_ms=5000\n' >/etc/modprobe.d/hp-wmi-fan.conf

	if modprobe hp_wmi_fan; then
		echo "Module loaded. Fan speed now:"
		sed -nE 's/^fan_speed_rpm: .*/  &/p;/^fan_name:/p' \
			/sys/kernel/debug/hp_wmi_fan/state 2>/dev/null | head -2
	else
		echo "Warning: the module did not load. If this machine has no HP sensor block"
		echo "it is not an affected model, or debugfs may be mounted read-only."
	fi
fi

# ------------------------------------------------------------- user space
install -m 0755 "$SRC/sbin/hp-fan-quiet.sh" /usr/local/sbin/hp-fan-quiet
install -m 0755 "$SRC/sbin/hp-fan-check.sh" /usr/local/sbin/hp-fan-check

if [ ! -e /etc/default/hp-fan-quiet ]; then
	install -m 0644 "$SRC/etc/hp-fan-quiet" /etc/default/hp-fan-quiet
	echo "Wrote /etc/default/hp-fan-quiet (edit it, then restart the service)."
else
	echo "Keeping the existing /etc/default/hp-fan-quiet."
fi

install -m 0644 "$SRC/systemd/hp-fan-quiet.service" /etc/systemd/system/hp-fan-quiet.service

install -d /usr/share/doc/hp-fan-quiet
install -m 0644 "$SRC/README.md" "$SRC/LICENSE" /usr/share/doc/hp-fan-quiet/
[ -f "$SRC/CHANGELOG.md" ] && install -m 0644 "$SRC/CHANGELOG.md" /usr/share/doc/hp-fan-quiet/

if command -v systemctl >/dev/null 2>&1; then
	systemctl daemon-reload
	systemctl enable --now hp-fan-quiet
	echo "Service started. Watch it with: journalctl -t hp-fan-quiet -f"
else
	echo "No systemd here: start /usr/local/sbin/hp-fan-quiet from your own init script."
fi

echo
if [ -x /usr/local/sbin/hp-fan-check ]; then
	/usr/local/sbin/hp-fan-check
fi
