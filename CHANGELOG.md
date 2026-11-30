# Changelog

## 1.0.0 — initial release

First public version.

- `hp_wmi_fan`: read-only kernel module for HP's ACPI WMI sensor block. Reports
  the fan tachometer and the CPU and chassis temperatures that HP firmware
  exposes and that no `hwmon` driver on these machines can see, reads them on a
  timer, drains the firmware's fan event queue, and publishes everything under
  `/sys/kernel/debug/hp_wmi_fan/`. It cannot set a fan target: it never binds to
  the WMI block that could.
- `hp-fan-quiet`: the hold daemon. Keeps the affected drive's link in use so the
  fan target stays in its normal band, stands aside while the machine is busy,
  and stops entirely on heat.
- `hp-fan-check`: read-only checker — is this machine affected, is the fix
  installed, is it working.
- `install.sh` / `uninstall.sh`, DKMS support for kernel updates, a systemd
  unit, and `/etc/default/hp-fan-quiet` settings.
