/*
 * kindle_input_boost.c - Minimal Ring-0 touch-to-cpufreq boost LKM for
 * Kindle Paperwhite 4 (amzn,imx6sll-rex, Linux 4.1.15-lab126).
 *
 * Hooks the Goodix touchscreen input device ("goodix-ts") via the standard
 * Linux input_handler interface. On touch-down (BTN_TOUCH press, or
 * ABS_MT_TRACKING_ID >= 0 fallback if BTN_TOUCH is not advertised), schedules
 * a work item on system_wq that calls Lab126's exported cpufreq_override(1)
 * in safe process context.
 *
 * Unload safety:
 *   module_exit disables boosting, calls input_unregister_handler() (which
 *   closes/unregisters every handle and synchronize_rcu()s so no event()
 *   callback can still be running or start afterward), then runs
 *   cancel_work_sync() before returning.
 */

#include <linux/atomic.h>
#include <linux/init.h>
#include <linux/input.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/workqueue.h>

#define MOD_TAG "kindle_input_boost"

/* Exported by Lab126's drivers/cpufreq/cpufreq.c (CONFIG_CPU_FREQ_OVERRIDE_LAB126). */
extern int cpufreq_override(int override);

static bool enabled = true;
module_param(enabled, bool, 0644);
MODULE_PARM_DESC(enabled, "Enable touch-triggered cpufreq_override(1) boost (default: 1)");

static char *match_name = "goodix-ts";
module_param(match_name, charp, 0444);
MODULE_PARM_DESC(match_name, "Substring filter on input_dev->name (default: goodix-ts; empty matches any)");

static atomic_t boost_count = ATOMIC_INIT(0);

static int boost_count_get(char *buf, const struct kernel_param *kp)
{
	return snprintf(buf, PAGE_SIZE, "%u\n", (unsigned int)atomic_read(&boost_count));
}

static const struct kernel_param_ops boost_count_ops = {
	.get = boost_count_get,
};
module_param_cb(boost_count, &boost_count_ops, NULL, 0444);
MODULE_PARM_DESC(boost_count, "Read-only count of cpufreq_override(1) boosts executed");

static struct work_struct boost_work;

struct boost_handle {
	struct input_handle handle;
	bool use_mt_tracking;
};

static void boost_work_fn(struct work_struct *work)
{
	if (!READ_ONCE(enabled))
		return;

	cpufreq_override(1);
	atomic_inc(&boost_count);
}

static void boost_event(struct input_handle *handle,
			unsigned int type, unsigned int code, int value)
{
	struct boost_handle *bh = container_of(handle, struct boost_handle, handle);
	bool trigger = false;

	if (!READ_ONCE(enabled))
		return;

	if (!bh->use_mt_tracking) {
		if (type == EV_KEY && code == BTN_TOUCH && value == 1)
			trigger = true;
	} else {
		if (type == EV_ABS && code == ABS_MT_TRACKING_ID && value >= 0)
			trigger = true;
	}

	if (trigger)
		queue_work(system_wq, &boost_work);
}

static int boost_connect(struct input_handler *handler,
			 struct input_dev *dev,
			 const struct input_device_id *id)
{
	struct boost_handle *bh;
	int err;

	if (!dev->name)
		return -ENODEV;

	if (match_name && match_name[0] != '\0' && !strstr(dev->name, match_name))
		return -ENODEV;

	bh = kzalloc(sizeof(*bh), GFP_KERNEL);
	if (!bh)
		return -ENOMEM;

	bh->handle.dev = dev;
	bh->handle.handler = handler;
	bh->handle.name = MOD_TAG;
	bh->use_mt_tracking = !test_bit(BTN_TOUCH, dev->keybit);

	err = input_register_handle(&bh->handle);
	if (err) {
		kfree(bh);
		return err;
	}

	err = input_open_device(&bh->handle);
	if (err) {
		input_unregister_handle(&bh->handle);
		kfree(bh);
		return err;
	}

	printk(KERN_INFO MOD_TAG ": connected to '%s' (trigger=%s)\n",
	       dev->name, bh->use_mt_tracking ? "ABS_MT_TRACKING_ID" : "BTN_TOUCH");
	return 0;
}

static void boost_disconnect(struct input_handle *handle)
{
	struct boost_handle *bh = container_of(handle, struct boost_handle, handle);
	const char *name = (handle->dev && handle->dev->name) ? handle->dev->name : "<unknown>";

	printk(KERN_INFO MOD_TAG ": disconnecting from '%s'\n", name);
	input_close_device(handle);
	input_unregister_handle(handle);
	kfree(bh);
}

static const struct input_device_id boost_ids[] = {
	{
		.flags = INPUT_DEVICE_ID_MATCH_EVBIT | INPUT_DEVICE_ID_MATCH_KEYBIT,
		.evbit = { BIT_MASK(EV_KEY) },
		.keybit = { [BIT_WORD(BTN_TOUCH)] = BIT_MASK(BTN_TOUCH) },
	},
	{
		.flags = INPUT_DEVICE_ID_MATCH_EVBIT | INPUT_DEVICE_ID_MATCH_ABSBIT,
		.evbit = { BIT_MASK(EV_ABS) },
		.absbit = { [BIT_WORD(ABS_MT_TRACKING_ID)] = BIT_MASK(ABS_MT_TRACKING_ID) },
	},
	{ },
};

static struct input_handler boost_handler = {
	.event      = boost_event,
	.connect    = boost_connect,
	.disconnect = boost_disconnect,
	.name       = MOD_TAG,
	.id_table   = boost_ids,
};

static int __init kindle_input_boost_init(void)
{
	int err;

	INIT_WORK(&boost_work, boost_work_fn);

	err = input_register_handler(&boost_handler);
	if (err) {
		printk(KERN_ERR MOD_TAG ": input_register_handler failed (%d)\n", err);
		return err;
	}

	printk(KERN_INFO MOD_TAG ": loaded (match_name='%s', enabled=%d)\n",
	       match_name ? match_name : "", enabled ? 1 : 0);
	return 0;
}

static void __exit kindle_input_boost_exit(void)
{
	WRITE_ONCE(enabled, false);
	input_unregister_handler(&boost_handler);
	cancel_work_sync(&boost_work);
	printk(KERN_INFO MOD_TAG ": unloaded (boost_count=%u)\n",
	       (unsigned int)atomic_read(&boost_count));
}

module_init(kindle_input_boost_init);
module_exit(kindle_input_boost_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("kindle-pw4-debloat");
MODULE_DESCRIPTION("Minimal touch-to-cpufreq_override(1) boost module for Kindle PW4 (4.1.15-lab126)");
