// SPDX-License-Identifier: GPL-2.0
/*
 * hp_wmi_fan - read the fan and thermal sensors that HP firmware exposes through
 *              ACPI WMI, and keep that interface warm.
 *
 * Copyright (C) 2026 Qwen 3.8 Flash Next
 *
 * Version 1.0.0
 *
 * Why this module exists
 * ----------------------
 * Several HP desktops - the EliteDesk and ProDesk minis among them - hand the
 * embedded controller a fixed, high fan target during POST whenever an M.2 or
 * PCIe device that speaks AHCI over PCIe (the pre-NVMe "PCIe SSD" cards, such
 * as the Samsung XP941 / SM951 family) is enumerated. From that point the fan
 * runs at that fixed target whatever the temperature is, and it does not come
 * back down by itself:
 *
 *   - it is not a BIOS Setup setting; none of the Setup pages affect it,
 *   - it is not reachable from the usual OS fan controls: there is no hwmon fan
 *     input for it and no thermal governor hook for it,
 *   - the fan itself is an ordinary 4-pin blower and responds normally to the
 *     embedded controller - it is the *target* that is pinned, not the fan.
 *
 * What does move the target is link activity on that very device: a plain ATA
 * "report your power state" query (hdparm -C) is enough. Repeating it on a timer
 * holds the fan in its normal band. That part lives in user space, in the
 * companion hp-fan-quiet service - not in this module.
 *
 * What this module does, and does not, do
 * ---------------------------------------
 * This module never writes a fan target, a fan speed or an embedded-controller
 * register. It contains no code path that can do so, and it does not bind to the
 * WMI block that would allow it. It provides:
 *
 *   1. Read access to HP's sensor block. This is the only tachometer these
 *      machines offer, so it is how hp-fan-quiet can react to what the fan is
 *      actually doing, and how a person can confirm the fix is working.
 *   2. Periodic reads of that block, so the values in debugfs are always current
 *      and hp-fan-quiet can sample the fan without asking the firmware each time.
 *      These reads are inert for the fan: they neither lower the target nor keep
 *      it from drifting back up. Only the drive-side queries in hp-fan-quiet move
 *      it.
 *   3. Draining of the firmware's fan event stream into a ring buffer, so the
 *      two-slot event FIFO is emptied rather than left full.
 *
 * Firmware interface (DSDT of a Quanta F93 board, BIOS S21 02.28.01)
 * ------------------------------------------------------------------
 * Sensor data block, GUID 8F1F6435-9F42-42C8-BADC-0E9424F20C9A: six instances,
 * each a package of at least 15 elements, where element 0 is the sensor name,
 * element 10 a status string and element 13 the value. The instances used here
 * are 0 = fan tachometer (RPM), 4 = CPU temperature (degC), 5 = chassis
 * temperature (degC). The other instances are further HP thermal inputs; they
 * are counted but not reported.
 *
 * Fan event block, GUID 95F24279-4D7B-4334-9387-ACCDC67EF61C: sends WMI
 * notification 0x81 with an 8-byte payload (EVID, EVDA). Binding a driver that
 * declares a notify handler makes the WMI core run _WED and take the data.
 *
 * The third fan-related WMI block on these machines, GUID
 * 5FB7F034-2C63-45E9-BE91-3D44E2C707E4, is the one that can change fan
 * behaviour. This driver deliberately never binds to it.
 *
 * Reading the tachometer once this module is loaded:
 *
 *   grep -m1 '^fan_speed_rpm:' /sys/kernel/debug/hp_wmi_fan/state
 *
 * That file also carries the CPU and chassis temperatures and the sensor names
 * as HP reports them.
 */

#define pr_fmt(fmt) "hp_wmi_fan: " fmt

#include <linux/acpi.h>
#include <linux/debugfs.h>
#include <linux/jiffies.h>
#include <linux/kernel.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/unaligned.h>
#include <linux/workqueue.h>
#include <linux/wmi.h>

#define DRV_VERSION	"1.0.0"

/* HP firmware WMI blocks (see the header comment). */
#define SENSORS_GUID	"8F1F6435-9F42-42C8-BADC-0E9424F20C9A"
#define EVENTS_GUID	"95F24279-4D7B-4334-9387-ACCDC67EF61C"

/* Sensor instances this driver reports. */
#define INST_FAN	0
#define INST_CPU	4
#define INST_CHASSIS	5

/* Element indexes within one sensor instance. */
#define EL_NAME		0
#define EL_STATUS	10
#define EL_VALUE	13
#define MIN_ELEMENTS	14

/*
 * A sensor query is an SMI round trip through firmware. Sub-second polling is
 * neither needed nor wise, so anything below this is clamped.
 */
#define POLL_INTERVAL_DEFAULT_MS	5000
#define POLL_INTERVAL_MIN_MS		1000

static unsigned int poll_interval_ms = POLL_INTERVAL_DEFAULT_MS;
module_param(poll_interval_ms, uint, 0444);
MODULE_PARM_DESC(poll_interval_ms,
		 "milliseconds between sensor polls (0 = read on demand only, values below 1000 are clamped)");

struct sensor_value {
	char name[48];
	char status[24];
	u32 value;
	bool valid;
};

/* Last good readings. A failed query leaves the previous value in place. */
static struct sensor_value sens_fan, sens_cpu, sens_chassis;
static unsigned long read_count;
static u64 last_change_ms;
static u32 sensor_instances;

/* The sensor WMI device, set by sensors_probe() and cleared on removal. */
static struct wmi_device *sensors_wdev;

static struct dentry *dbgfs_dir;

/* ------------------------------------------------------------------ */
/* One sensor instance                                                 */
/* ------------------------------------------------------------------ */

static int sensor_read(struct wmi_device *wdev, u8 inst,
		       struct sensor_value *out)
{
	union acpi_object *obj, *el;

	memset(out, 0, sizeof(*out));

	obj = wmidev_block_query(wdev, inst);
	if (!obj)
		return -EIO;

	if (obj->type != ACPI_TYPE_PACKAGE ||
	    obj->package.count < MIN_ELEMENTS) {
		kfree(obj);
		return -EIO;
	}

	el = obj->package.elements;
	if (el[EL_NAME].type == ACPI_TYPE_STRING && el[EL_NAME].string.pointer) {
		size_t n = min_t(size_t, el[EL_NAME].string.length,
				 sizeof(out->name) - 1);
		memcpy(out->name, el[EL_NAME].string.pointer, n);
	}
	if (el[EL_STATUS].type == ACPI_TYPE_STRING &&
	    el[EL_STATUS].string.pointer) {
		size_t n = min_t(size_t, el[EL_STATUS].string.length,
				 sizeof(out->status) - 1);
		memcpy(out->status, el[EL_STATUS].string.pointer, n);
	}
	if (el[EL_VALUE].type == ACPI_TYPE_INTEGER)
		out->value = (u32)el[EL_VALUE].integer.value;

	out->valid = true;
	kfree(obj);
	return 0;
}

/*
 * Refresh the three reported values and log only genuine changes, so a healthy
 * machine does not fill the kernel log every few seconds.
 */
static void sensors_update(void)
{
	struct wmi_device *wdev = READ_ONCE(sensors_wdev);
	struct sensor_value v;
	bool changed = false;

	if (!wdev)
		return;

	if (sensor_read(wdev, INST_FAN, &v) == 0 &&
	    (!sens_fan.valid || v.value != sens_fan.value)) {
		sens_fan = v;
		changed = true;
	}
	if (sensor_read(wdev, INST_CPU, &v) == 0 &&
	    (!sens_cpu.valid || v.value != sens_cpu.value)) {
		sens_cpu = v;
		changed = true;
	}
	if (sensor_read(wdev, INST_CHASSIS, &v) == 0 &&
	    (!sens_chassis.valid || v.value != sens_chassis.value)) {
		sens_chassis = v;
		changed = true;
	}

	read_count++;

	if (changed) {
		last_change_ms = ktime_to_ms(ktime_get_boottime());
		pr_info("fan=%u RPM  cpu=%u C  chassis=%u C\n",
			sens_fan.value, sens_cpu.value, sens_chassis.value);
	}
}

/* ------------------------------------------------------------------ */
/* Poll loop                                                           */
/* ------------------------------------------------------------------ */

/*
 * Kept on a workqueue rather than a timer because each poll is a blocking SMI
 * round trip. system_long_wq is used because firmware methods can be slow.
 */
static void poll_work_fn(struct work_struct *ws);
static DECLARE_DELAYED_WORK(poll_work, poll_work_fn);

static void poll_work_fn(struct work_struct *ws)
{
	if (!READ_ONCE(sensors_wdev))
		return;		/* sensor block went away: stop the loop */

	sensors_update();

	if (poll_interval_ms)
		queue_delayed_work(system_long_wq, &poll_work,
				   msecs_to_jiffies(poll_interval_ms));
}

/* ------------------------------------------------------------------ */
/* Sensor block driver                                                 */
/* ------------------------------------------------------------------ */

static int sensors_probe(struct wmi_device *wdev, const void *context)
{
	u8 count = wmidev_instance_count(wdev);

	if (count <= INST_CHASSIS) {
		pr_warn("sensor block has only %u instances, expected at least %u\n",
			count, INST_CHASSIS + 1);
		return -ENODEV;
	}

	sensor_instances = count;
	WRITE_ONCE(sensors_wdev, wdev);
	sensors_update();

	if (!sens_fan.valid) {
		pr_warn("sensor block bound but no tachometer could be read\n");
		WRITE_ONCE(sensors_wdev, NULL);
		return -EIO;
	}

	pr_info("sensor block bound (%s): %u instances, fan=%u RPM cpu=%u C chassis=%u C\n",
		dev_name(&wdev->dev), sensor_instances,
		sens_fan.value, sens_cpu.value, sens_chassis.value);
	return 0;
}

static void sensors_remove(struct wmi_device *wdev)
{
	WRITE_ONCE(sensors_wdev, NULL);
	cancel_delayed_work_sync(&poll_work);
}

static const struct wmi_device_id sensors_ids[] = {
	{ .guid_string = SENSORS_GUID },
	{ }
};

/* So udev can load this module automatically on a machine that has the block. */
MODULE_DEVICE_TABLE(wmi, sensors_ids);

/*
 * no_singleton is required of current WMI drivers. The probe is deliberately
 * synchronous (no PROBE_PREFER_ASYNCHRONOUS) because hp_wmi_fan_init() checks
 * right after registering whether a sensor block was found, and reports a clean
 * "not a supported model" if it was not.
 */
static struct wmi_driver sensors_driver = {
	.driver = {
		.name = "hp_wmi_fan_sensors",
	},
	.id_table = sensors_ids,
	.no_singleton = true,
	.probe = sensors_probe,
	.remove = sensors_remove,
};

/* ------------------------------------------------------------------ */
/* Fan event block driver                                              */
/* ------------------------------------------------------------------ */

struct evt_rec {
	u64 uptime_ms;
	u32 evid;
	u32 evda;
};

#define EVT_RING	32
static struct evt_rec evt_ring[EVT_RING];
static u32 evt_head;			/* next write slot */
static unsigned long evt_count;
static DEFINE_SPINLOCK(evt_lock);

static void event_notify(struct wmi_device *wdev, union acpi_object *data)
{
	struct evt_rec rec;
	unsigned long flags;

	rec.uptime_ms = ktime_to_ms(ktime_get_boottime());
	rec.evid = 0;
	rec.evda = 0;
	if (data && data->type == ACPI_TYPE_BUFFER && data->buffer.length >= 8) {
		rec.evid = get_unaligned_le32(data->buffer.pointer);
		rec.evda = get_unaligned_le32(data->buffer.pointer + 4);
	}

	spin_lock_irqsave(&evt_lock, flags);
	evt_ring[evt_head] = rec;
	evt_head = (evt_head + 1) % EVT_RING;
	evt_count++;
	spin_unlock_irqrestore(&evt_lock, flags);

	pr_info("fan event: EVID=0x%08X EVDA=0x%08X\n", rec.evid, rec.evda);
}

static int event_probe(struct wmi_device *wdev, const void *context)
{
	pr_info("fan event block bound (%s)\n", dev_name(&wdev->dev));
	return 0;
}

static const struct wmi_device_id event_ids[] = {
	{ .guid_string = EVENTS_GUID },
	{ }
};

MODULE_DEVICE_TABLE(wmi, event_ids);

static struct wmi_driver event_driver = {
	.driver = {
		.name = "hp_wmi_fan_events",
	},
	.id_table = event_ids,
	.no_singleton = true,
	.probe = event_probe,
	.notify = event_notify,
};

/* ------------------------------------------------------------------ */
/* debugfs                                                             */
/* ------------------------------------------------------------------ */

/*
 * Reading this file also takes a fresh sample, so `cat state` always shows the
 * current fan speed even when polling has been disabled with
 * poll_interval_ms=0. Every read here is also useful traffic in itself.
 */
static int state_show(struct seq_file *f, void *unused)
{
	sensors_update();

	seq_printf(f, "hp_wmi_fan %s\n", DRV_VERSION);
	seq_printf(f, "sensors_bound: %s\n", READ_ONCE(sensors_wdev) ? "yes" : "no");
	seq_printf(f, "sensor_instances: %u\n", sensor_instances);
	seq_printf(f, "fan_speed_rpm: %u\n", sens_fan.value);
	seq_printf(f, "fan_name: %s\n", sens_fan.name[0] ? sens_fan.name : "-");
	seq_printf(f, "cpu_temp_c: %u\n", sens_cpu.value);
	seq_printf(f, "chassis_temp_c: %u\n", sens_chassis.value);
	seq_printf(f, "poll_interval_ms: %u\n", poll_interval_ms);
	seq_printf(f, "sensor_reads: %lu\n", read_count);
	seq_printf(f, "last_change_ms: %llu\n", last_change_ms);
	seq_printf(f, "fan_events: %lu\n", evt_count);

	return 0;
}
DEFINE_SHOW_ATTRIBUTE(state);

static int events_show(struct seq_file *f, void *unused)
{
	struct evt_rec snapshot[EVT_RING];
	unsigned long flags;
	unsigned long total;
	u32 shown, first_seq, first_slot, i;

	spin_lock_irqsave(&evt_lock, flags);
	memcpy(snapshot, evt_ring, sizeof(snapshot));
	total = evt_count;
	shown = (u32)min_t(unsigned long, total, EVT_RING);
	/*
	 * evt_head points at the next write slot, so the oldest kept record is
	 * evt_head - shown, and its sequence number is total - shown.
	 */
	first_slot = (evt_head + EVT_RING - shown) % EVT_RING;
	first_seq = (u32)(total - shown);
	spin_unlock_irqrestore(&evt_lock, flags);

	seq_printf(f, "%lu fan events total, showing the last %u\n", total, shown);
	for (i = 0; i < shown; i++) {
		struct evt_rec *rec = &snapshot[(first_slot + i) % EVT_RING];

		seq_printf(f, "#%u  t=%llu ms  EVID=0x%08X EVDA=0x%08X\n",
			   first_seq + i, rec->uptime_ms, rec->evid, rec->evda);
	}

	return 0;
}
DEFINE_SHOW_ATTRIBUTE(events);

/* ------------------------------------------------------------------ */
/* Module init / exit                                                  */
/* ------------------------------------------------------------------ */

static int __init hp_wmi_fan_init(void)
{
	int ret;

	if (poll_interval_ms && poll_interval_ms < POLL_INTERVAL_MIN_MS) {
		pr_info("poll_interval_ms %u is below the minimum, using %u\n",
			poll_interval_ms, POLL_INTERVAL_MIN_MS);
		poll_interval_ms = POLL_INTERVAL_MIN_MS;
	}

	ret = wmi_driver_register(&sensors_driver);
	if (ret) {
		pr_info("could not register the sensor driver: %d\n", ret);
		return ret;
	}

	/*
	 * The WMI core matches existing devices during registration, so if no HP
	 * sensor block exists on this machine sensors_probe() never ran. Fail
	 * cleanly rather than sitting loaded with nothing to read.
	 */
	if (!READ_ONCE(sensors_wdev)) {
		wmi_driver_unregister(&sensors_driver);
		pr_info("no HP sensor block (GUID %s) on this machine; not a supported model\n",
			SENSORS_GUID);
		return -ENODEV;
	}

	ret = wmi_driver_register(&event_driver);
	if (ret)
		pr_info("fan event block not bound: %d (the event FIFO will not be drained by this driver)\n",
			ret);

	dbgfs_dir = debugfs_create_dir("hp_wmi_fan", NULL);
	debugfs_create_file("state", 0444, dbgfs_dir, NULL, &state_fops);
	debugfs_create_file("events", 0444, dbgfs_dir, NULL, &events_fops);

	if (poll_interval_ms)
		queue_delayed_work(system_long_wq, &poll_work,
				   msecs_to_jiffies(poll_interval_ms));

	pr_info("version %s loaded: fan=%u RPM, sensor reads every %u ms\n",
		DRV_VERSION, sens_fan.value, poll_interval_ms);
	return 0;
}

static void __exit hp_wmi_fan_exit(void)
{
	debugfs_remove_recursive(dbgfs_dir);
	wmi_driver_unregister(&event_driver);
	wmi_driver_unregister(&sensors_driver);
	cancel_delayed_work_sync(&poll_work);
	pr_info("unloaded\n");
}

module_init(hp_wmi_fan_init);
module_exit(hp_wmi_fan_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("Qwen 3.8 Flash Next");
MODULE_DESCRIPTION("Read-only HP WMI fan and thermal sensor driver for the fan-target fix");
MODULE_VERSION(DRV_VERSION);
