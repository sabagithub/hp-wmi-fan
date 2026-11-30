# hp-wmi-fan

From Saba (human): Hi. My HP Elite Desk 800 G6 mini pc ran quiet at first, but once I added an old CX500 SSD and a 2nd M.2 drive (a SM951 256GB) and installed Proxmox (replacing Windows 11), it started ramping up its fans after the first two minutes after boot for no apparent reason. I asked my local AI agent (Qwen 3.8 Flash Next) to help me diagnose the problem. After a few million tokens, it found the solution to keep it quiet. 

The core fix is when `hdparm -C` is called on the drive by the OS, the bios drops the CPU fan target by about 200 RPM. I and the AI have no idea why the bios does this, as hdparm -C is just to (from the man pages) 'Check the current IDE power mode status'. The drop fades after a minute or so, so the OS has to keep asking about once every 10-15 seconds. 

I had no part in the writing of this, I only verified that it works. I suggest you have your own AI agent verify this against your own hardware before installing. 

AI writing is from here on down:

---

Why some HP business desktops run their fan at full speed for no visible
reason, what actually causes it, and how to stop it — on Linux, without
touching the firmware.

If you bought a used HP EliteDesk or ProDesk mini, dropped an inexpensive M.2
SSD into the second M.2 slot, and now the box sounds like a small airplane at
idle while the CPU sits at 30 °C: this is that problem, and this is the fix.

```
before   fan pinned at its POST target, ignoring temperature   ~2570-2630 RPM
after    fan back in its normal idle band                      ~1510-1530 RPM
```

Numbers from one EliteDesk 800 G6 Desktop Mini (i3-10100T, BIOS S21 02.28.01).

---

## The cause

These machines have a second M.2 slot wired for **PCIe**, and the older M.2
drives made for that slot — the Samsung **XP941** and **SM951**, and close
equivalents — are not NVMe. They speak **AHCI over PCIe**: a small SATA
controller sits on the card itself, so the drive appears on the PCI bus as a
third-party AHCI controller (Samsung's is `144d:a801`) and the disk shows up as
an ordinary `/dev/sdX`.

During POST, HP firmware looks for exactly that kind of device. When it finds
one, it hands the embedded controller a **fixed, high fan target** and then lets
go of it. From there:

- the fan runs at that target **regardless of temperature**, and does not come
  back down on its own;
- no BIOS Setup page affects it — there is nothing to turn off;
- no OS fan control reaches it — there is no `hwmon` fan input for this header
  and no thermal governor attached to it, which is why `sensors` shows no fan at
  all;
- the fan itself is fine. It is a normal 4-pin blower and responds normally to
  the embedded controller. It is the *target* that is pinned, not the fan.

What does move the target is **activity on that drive's own link**. A plain ATA
"report your power state" query — `hdparm -C /dev/sdX`, a read-only request — is
enough to bring the target back into the normal band, where it stays for a
while. Traffic from the chipset side (the SATA ports on the motherboard) does
not do it, and neither does CPU load. Repeating the query on a timer holds the
fan at a normal speed, which is all `hp-fan-quiet` does.

Two things follow from that, and both are built in deliberately:

- while the machine is **actually working**, the daemon stops polling, so the
  fan rises with the work again and stays a useful indicator of what the box is
  doing;
- if the CPU package gets warm, the daemon stops immediately, whatever the
  load. Heat always wins over quiet.

## Is this my machine?

```
sudo apt install pciutils        # for lspci
lspci -nn | grep -Ei 'sata|raid|nvme|non-volatile'
```

A third-party AHCI controller — vendor other than Intel/AMD and a SATA/AHCI
class — is the trigger. On a Samsung XP941 or SM951 you will see `144d:a801`.
Then check that the machine exposes HP's fan interface (it is the same on every
model that has it):

```
ls /sys/bus/wmi/devices | grep -i 5fb7f034
```

If that prints something, this software applies to your machine. Or run the
checker in this tree, which looks at all of it and gives a verdict:

```
sudo ./sbin/hp-fan-check.sh
```

One more sign, if your machine has a drive activity LED for that slot: while the
fan is pinned, that LED sits **on continuously** instead of blinking. Once the
hold is running it goes back to blinking for real IO only. It is the same latch
you can hear, but this way you can see it.

## Fix A — the hardware fix

Take the AHCI-over-PCIe card out. Use an NVMe drive in that slot, or keep the
SATA drive on the motherboard's own M.2/SATA ports. If the device is not present
at POST, the firmware never pins the fan target and there is nothing to fix —
the fan behaves normally, controlled by firmware, with no software running.

That is the clean fix. If the card is the reason you bought the machine, or you
already own it and it works fine apart from the noise, use Fix B.

## Fix B — this software

Two parts, and they are independent:

| part | what it is | needed for |
|---|---|---|
| `hp_wmi_fan` | a small read-only kernel module that reads HP's WMI sensor block: the fan tachometer and two temperature sensors | seeing the fan speed at all: the daemon uses it to bring the fan down quickly at boot and to know when to stand aside. Reading these sensors changes nothing about the fan |
| `hp-fan-quiet` | a daemon that queries the drive's link on a timer | actually lowering the fan's pinned RPM target |

The daemon is what brings the fan down; the module is only what lets it see what
it is doing.

You can run `hp-fan-quiet` without the module — it just cannot see the fan, so
it polls at a fixed rate instead of quickly at first and then slowly.

### Install

Requirements: Debian, Ubuntu or Proxmox VE; `hdparm`; root. For the module also
kernel headers and a compiler.

```
sudo apt install build-essential hdparm linux-headers-$(uname -r)
# Proxmox VE instead: apt install build-essential hdparm pve-headers-$(uname -r)

sudo ./install.sh          # run from inside this folder
```

`install.sh` uses DKMS when the `dkms` package is present, so the module is
rebuilt automatically after kernel updates. Without DKMS it builds the module
for the running kernel only and tells you so; in that case rebuild it
(`cd module && make && sudo make install`) after each kernel update, or install
`dkms` and run the installer again.

What goes where:

```
hp_wmi_fan.ko                        via DKMS, or /lib/modules/$(uname -r)/local/
/etc/modules-load.d/hp-wmi-fan.conf  load the module at boot
/etc/modprobe.d/hp-wmi-fan.conf      module options
/usr/local/sbin/hp-fan-quiet         the daemon
/usr/local/sbin/hp-fan-check         the checker
/etc/default/hp-fan-quiet            settings (kept if already present)
/etc/systemd/system/hp-fan-quiet.service
/usr/share/doc/hp-fan-quiet/         this README, the licence
```

### Check it

```
hp-fan-check                 # verdict: affected? installed? working?
journalctl -t hp-fan-quiet -f
grep fan_speed_rpm /sys/kernel/debug/hp_wmi_fan/state
```

The fan should come down within a minute or two. Watch it while it works: run
something load-heavy and the fan will rise, because the daemon steps aside.

It logs to the journal and nowhere else: the startup line with the settings it is
using, every state change, and one status line every five minutes
(`STATUS_INTERVAL`; `0` logs only the state changes). A quiet day is a few
hundred short lines, journald keeps that bounded, and nothing is ever written to
the drive.

To watch the fan speed itself, this one-liner prints just the number:

```
sed -nE 's/^fan_speed_rpm: ([0-9]+).*/\1/p' /sys/kernel/debug/hp_wmi_fan/state
```

### Settings

Everything is in `/etc/default/hp-fan-quiet`, with defaults in the comments:
which drive to query (`TRIGGER_MODELS` by model, or `TRIGGER_DEV` by path), how
often (`POLL_INTERVAL`, and the faster `PRIME_INTERVAL` while the fan is still
high), when to stand aside (`LOAD_STOP_CPU`/`LOAD_STOP_SECS`), the hard thermal
limits (`TEMP_RELEASE`, `TEMP_RESUME`), and how often to log. After editing:
`sudo systemctl restart hp-fan-quiet`.

If the fan does not come down, the drive is almost certainly not matched by
`TRIGGER_MODELS`. `hp-fan-check` prints the disk models it sees; set
`TRIGGER_DEV` to the right device and restart.

`POLL_INTERVAL` deserves a word. Once the drive-side queries stop, the firmware
starts drifting its fan target back up again within about twenty seconds, and the
fan climbs in steps you can hear, so the interval has to stay well inside that
window. Measured on an EliteDesk 800 G6 Desktop Mini with an SM951: 10 s and 15 s
hold the fan flat near 1520 RPM, 18 s already drifts to 1850, and 30 s climbs all
the way back to the pinned target. The default is therefore 10 s. The query is a
read-only ATA "check power mode" command - no IO, no spin-up, nothing written to
the drive - so asking often costs the drive nothing.

### Uninstall

```
sudo ./uninstall.sh          # leaves your settings file in place
sudo ./uninstall.sh --purge  # and removes it
```

Afterwards the fan is controlled by firmware alone, exactly as it was before.

## Safety

- The module **contains no code path that can set a fan target, a fan speed or
  an embedded-controller value**, and it does not bind to the WMI block that
  would allow it. It reads, it drains the firmware's fan event queue, and that
  is all.
- The daemon's only action is `hdparm -C`, an ATA query that changes nothing.
- Nothing here writes firmware, EC registers, or ACPI tables, and nothing here
  needs you to. Do not be tempted by the tools that do: on this hardware a
  stray write to the embedded controller can brick the fan control entirely.
- Because the fan header has no `hwmon` interface, this software cannot speed
  the fan up either. Cooling stays exactly as the firmware manages it. The
  daemon additionally gives up entirely at `TEMP_RELEASE`.
- One real side effect: querying the drive's link wakes it. If you deliberately
  spin that drive down, this daemon will wake it up again.

## Compatibility

Measured on an HP EliteDesk 800 G6 Desktop Mini (model 8711, Quanta F93 board,
BIOS S21 02.28.01) with a Samsung SM951 in the PCIe-wired M.2 slot, running
Proxmox VE 8.4 on kernel 6.14. The same WMI blocks are present on other HP
business desktops, which is why the checker looks for them by GUID.

The module uses the bus-based WMI driver API the kernel documents for new WMI
drivers (`struct wmi_driver` plus `wmidev_block_query`), not the deprecated
GUID-based calls. It was built, tested and `checkpatch --strict`-cleaned against
6.14 (Proxmox VE 8.4). On a tree that predates this API, only the single
`sensor_read()` call needs adapting to that kernel's WMI interface; nothing else
in the module is API dependent.

HP's sensor block on this board has six instances. Each is a package whose
element 0 is the sensor name, element 10 a status string and element 13 the
value:

| instance | what it holds |
|---|---|
| 0 | fan tachometer, RPM (`CPU Fan Speed`) |
| 4 | CPU temperature, °C |
| 5 | chassis temperature, °C |
| 1, 2, 3 | further HP thermal inputs, counted but not reported |

The third fan-related WMI block on these machines, GUID
`5FB7F034-2C63-45E9-BE91-3D44E2C707E4`, is the one that can change fan
behaviour. This driver deliberately never binds to it.

## Layout

```
hp-wmi-fan/            this folder, on its own as a git repository
  README.md            this file
  LICENSE              GPL-2.0-only
  CHANGELOG.md
  install.sh           install module + daemon + service
  uninstall.sh         remove all of it
  module/
    hp_wmi_fan.c       the read-only sensor driver
    Makefile
    dkms.conf          rebuild on kernel updates
  sbin/
    hp-fan-quiet.sh    the hold daemon  (installed as /usr/local/sbin/hp-fan-quiet)
    hp-fan-check.sh    the checker      (installed as /usr/local/sbin/hp-fan-check)
  etc/hp-fan-quiet     the shipped default settings
  systemd/hp-fan-quiet.service
```

## Licence and disclaimer

GPL-2.0-only, see `LICENSE`. The module is GPL because it links against the
Linux kernel; the scripts and documentation are offered under the same licence
for simplicity.

Written by **Qwen 3.8 Flash Next** (the module, the scripts and the wording);
the machine, the measurements and the bug reports come from its owner.

This is not HP software and HP has nothing to do with it. It comes with no
warranty of any kind. It reads what your machine already reports and asks a
drive one harmless question; if that does not suit your machine, `uninstall.sh`
leaves the system the way it found it.
