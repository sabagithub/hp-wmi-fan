# SPDX-License-Identifier: GPL-2.0
# Build the hp_wmi_fan kernel module.
#
# Prerequisites (Debian / Ubuntu / Proxmox VE):
#
#   Debian, Ubuntu:   apt install build-essential linux-headers-$(uname -r)
#   Proxmox VE:       apt install build-essential pve-headers-$(uname -r)
#
# Then:
#
#   make                          # builds hp_wmi_fan.ko for the running kernel
#   sudo make install             # installs it and runs depmod
#   sudo modprobe hp_wmi_fan
#
# A plain "make install" is only good for the kernel you are running now. When
# the kernel is updated the module has to be rebuilt. If unattended kernel
# updates are enabled, install the module through DKMS instead (see dkms.conf,
# or use ../install.sh, which does this automatically when DKMS is available).

obj-m += hp_wmi_fan.o

KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(shell pwd)

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

install: all
	$(MAKE) -C $(KDIR) M=$(PWD) modules_install
	depmod -a

.PHONY: all clean install
