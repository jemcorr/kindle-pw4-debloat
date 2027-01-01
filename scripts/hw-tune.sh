#!/usr/bin/env sh
# Master Performance Controller for Kindle PW4 (imx6sll-rex)
# Manages all hardware/OS/Ring-0/RAM-waveform upgrades cleanly and reversibly.
# Usage: hw-tune.sh <active|idle|suspend|revert|status|is-active>

ACTION="${1:-status}"

BASE="/mnt/us/extensions/hw-tune"
EPDC_DIR="/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc"
BUSFREQ="/sys/devices/soc0/soc/soc:busfreq/enable"
CPU_GOV="/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"
LUAJIT="/mnt/us/koreader/luajit"
RING0_KO="/mnt/us/modules/kindle_input_boost.ko"
STATE_FLAG="/tmp/pw4_perf_active"

# Waveform profile: "ultra" (fast_wfm_ultra.wrf) or "fast" (fast_wfm.wrf)
WFM_PROFILE="ultra"
[ -f "$BASE/WFM_PROFILE" ] && WFM_PROFILE="$(cat "$BASE/WFM_PROFILE" 2>/dev/null | tr -d '\r\n ')"
case "$WFM_PROFILE" in
  fast) WFM_FILE="/mnt/us/waveforms/fast_wfm.wrf"; WFM_TAG="_FAST" ;;
  *)    WFM_FILE="/mnt/us/waveforms/fast_wfm_ultra.wrf"; WFM_TAG="_ULTRA" ;;
esac

# Verified safe leaf Upstart jobs
LEAF_DAEMONS="fastmetrics minervad minerva_service acedropboxd ace_messaging_service ace_eventmgr progressivedownloads juno-acs-helper stackdumpd perfd ttsorchestrator playermgr playermgr_limit xasr btfd whisperstore"

apply_active() {
  # 1. Stop perfd + safe leaf daemons
  for svc in $LEAF_DAEMONS; do
    stop "$svc" 2>/dev/null || true
  done

  # 2. Stock ondemand + Lab126 built-in override (keeps 396 MHz -61 mW idle)
  echo ondemand > "$CPU_GOV" 2>/dev/null || true
  if [ -d /sys/devices/system/cpu/cpufreq/ondemand ]; then
    echo 95    > /sys/devices/system/cpu/cpufreq/ondemand/up_threshold 2>/dev/null || true
    echo 77000 > /sys/devices/system/cpu/cpufreq/ondemand/sampling_rate 2>/dev/null || true
    echo 0     > /sys/devices/system/cpu/cpufreq/ondemand/io_is_busy 2>/dev/null || true
    echo 1500  > /sys/devices/system/cpu/cpufreq/ondemand/override_delay 2>/dev/null || true
    echo 500   > /sys/devices/system/cpu/cpufreq/ondemand/override_grace_delay 2>/dev/null || true
  fi

  # 3. Prefer Ring-0 kindle_input_boost.ko; fall back to userspace touch_boost.lua
  RING0_OK=0
  if [ -f "$RING0_KO" ]; then
    if lsmod 2>/dev/null | grep -q "^kindle_input_boost "; then
      RING0_OK=1
    elif insmod "$RING0_KO" 2>/dev/null; then
      RING0_OK=1
    fi
  fi
  if [ "$RING0_OK" -eq 1 ]; then
    if [ -f /tmp/touch_boost.pid ]; then
      kill "$(cat /tmp/touch_boost.pid 2>/dev/null)" 2>/dev/null || true
      rm -f /tmp/touch_boost.pid
    fi
  elif [ -f "$BASE/touch_boost.lua" ] && [ -x "$LUAJIT" ]; then
    if [ ! -f /tmp/touch_boost.pid ] || ! kill -0 "$(cat /tmp/touch_boost.pid 2>/dev/null)" 2>/dev/null; then
      nohup "$LUAJIT" "$BASE/touch_boost.lua" >/dev/null 2>&1 &
      echo $! > /tmp/touch_boost.pid
    fi
  fi

  # 4. Keep soc:busfreq enabled (benchmark proved busfreq=0 only saves 0.9 ms)
  echo 1 > "$BUSFREQ" 2>/dev/null || true

  # 5. Flash-friendly eMMC + loop block queues
  echo noop > /sys/block/mmcblk1/queue/scheduler 2>/dev/null || true
  echo 0    > /sys/block/mmcblk1/queue/rotational 2>/dev/null || true
  echo 128  > /sys/block/mmcblk1/queue/read_ahead_kb 2>/dev/null || true
  echo 0    > /sys/block/mmcblk1/queue/add_random 2>/dev/null || true
  echo 0    > /sys/block/mmcblk1/queue/iostats 2>/dev/null || true
  echo 0    > /sys/block/loop0/queue/rotational 2>/dev/null || true
  echo 0    > /sys/block/loop0/queue/iostats 2>/dev/null || true
  echo 128  > /sys/block/loop0/queue/read_ahead_kb 2>/dev/null || true

  # 6. VM / ZRAM / page-fault tunables
  echo 0     > /proc/sys/vm/page-cluster 2>/dev/null || true
  echo 50    > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
  echo 20    > /proc/sys/vm/swappiness 2>/dev/null || true
  echo 5     > /proc/sys/vm/laptop_mode 2>/dev/null || true
  echo 3000  > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
  [ -w /sys/kernel/debug/fault_around_bytes ] && echo 65536 > /sys/kernel/debug/fault_around_bytes 2>/dev/null || true

  # 6b. Broadcom BCM4343W Wi-Fi power-save tuning (keeps SSH responsive while cutting roam/ret wakeups)
  WL_BIN="$(command -v wl 2>/dev/null || echo /usr/bin/wl)"
  if [ -x "$WL_BIN" ]; then
    "$WL_BIN" pm2_sleep_ret 50 >/dev/null 2>&1 || true
    "$WL_BIN" roam_off 1 >/dev/null 2>&1 || true
  fi

  # 7. Prioritize reader process
  for pid in $(pidof luajit 2>/dev/null); do
    renice -n -10 "$pid" 2>/dev/null || true
  done

  # 8. Hot-reload custom DC-balanced waveform in RAM if not already loaded
  if [ -f "$WFM_FILE" ] && [ -x "$BASE/load_fast_wfm.sh" ]; then
    CUR_WFM="$(cat /proc/eink/waveform/human_version 2>/dev/null || true)"
    case "$CUR_WFM" in
      *"$WFM_TAG"*) ;;
      *) "$BASE/load_fast_wfm.sh" load "$WFM_FILE" >/dev/null 2>&1 || true ;;
    esac
  fi

  # 9. Set active EPDC PMIC keep-warm delay (2000 ms)
  if [ -f "$BASE/set_epdc_pwrdown.lua" ] && [ -x "$LUAJIT" ]; then
    "$LUAJIT" "$BASE/set_epdc_pwrdown.lua" 2000 >/dev/null 2>&1 || true
  fi

  touch "$STATE_FLAG"
}

apply_idle() {
  echo 1 > "$BUSFREQ" 2>/dev/null || true
  echo 4096 > "$EPDC_DIR/temperature_override" 2>/dev/null || true
  if [ -f "$BASE/set_epdc_pwrdown.lua" ] && [ -x "$LUAJIT" ]; then
    "$LUAJIT" "$BASE/set_epdc_pwrdown.lua" 0 >/dev/null 2>&1 || true
  fi
}

apply_revert() {
  # 1. Reset EPDC PMIC keep-warm delay to 0 before waveform revert
  if [ -f "$BASE/set_epdc_pwrdown.lua" ] && [ -x "$LUAJIT" ]; then
    "$LUAJIT" "$BASE/set_epdc_pwrdown.lua" 0 >/dev/null 2>&1 || true
  fi

  # 2. Revert RAM waveform back to factory stock if custom waveform is loaded
  if [ -x "$BASE/load_fast_wfm.sh" ]; then
    CUR_WFM="$(cat /proc/eink/waveform/human_version 2>/dev/null || true)"
    case "$CUR_WFM" in
      *_FAST*|*_ULTRA*) "$BASE/load_fast_wfm.sh" revert >/dev/null 2>&1 || true ;;
    esac
  fi

  # 3. Unload Ring-0 boost module and stop userspace touch_boost.lua
  if lsmod 2>/dev/null | grep -q "^kindle_input_boost "; then
    rmmod kindle_input_boost 2>/dev/null || true
  fi
  if [ -f /tmp/touch_boost.pid ]; then
    kill "$(cat /tmp/touch_boost.pid 2>/dev/null)" 2>/dev/null || true
    rm -f /tmp/touch_boost.pid
  fi

  # 4. Restore stock governor, storage queues, VM, and EPDC temp
  echo ondemand > "$CPU_GOV" 2>/dev/null || true
  if [ -d /sys/devices/system/cpu/cpufreq/ondemand ]; then
    echo 95    > /sys/devices/system/cpu/cpufreq/ondemand/up_threshold 2>/dev/null || true
    echo 77000 > /sys/devices/system/cpu/cpufreq/ondemand/sampling_rate 2>/dev/null || true
    echo 0     > /sys/devices/system/cpu/cpufreq/ondemand/io_is_busy 2>/dev/null || true
  fi
  echo 1   > "$BUSFREQ" 2>/dev/null || true
  echo cfq > /sys/block/mmcblk1/queue/scheduler 2>/dev/null || true
  echo 1   > /sys/block/mmcblk1/queue/rotational 2>/dev/null || true
  echo 4   > /sys/block/mmcblk1/queue/read_ahead_kb 2>/dev/null || true
  echo 1   > /sys/block/mmcblk1/queue/add_random 2>/dev/null || true
  echo 1   > /sys/block/mmcblk1/queue/iostats 2>/dev/null || true
  echo 1   > /sys/block/loop0/queue/rotational 2>/dev/null || true
  echo 1   > /sys/block/loop0/queue/iostats 2>/dev/null || true
  echo 3   > /proc/sys/vm/page-cluster 2>/dev/null || true
  echo 100 > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
  echo 60  > /proc/sys/vm/swappiness 2>/dev/null || true
  echo 0   > /proc/sys/vm/laptop_mode 2>/dev/null || true
  echo 500 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
  WL_BIN="$(command -v wl 2>/dev/null || echo /usr/bin/wl)"
  if [ -x "$WL_BIN" ]; then
    "$WL_BIN" pm2_sleep_ret 200 >/dev/null 2>&1 || true
    "$WL_BIN" bcn_li_dtim 0 >/dev/null 2>&1 || true
    "$WL_BIN" roam_off 0 >/dev/null 2>&1 || true
    "$WL_BIN" ndoe 0 >/dev/null 2>&1 || true
  fi
  echo 4096 > "$EPDC_DIR/temperature_override" 2>/dev/null || true
  rm -f "$STATE_FLAG"
}

show_status() {
  echo "active=$([ -f "$STATE_FLAG" ] && echo 1 || echo 0)"
  echo "persist_on_boot=$([ -f "$BASE/PERSIST_ON_BOOT" ] && echo 1 || echo 0)"
  echo "wfm_profile=$WFM_PROFILE wfm=$(cat /proc/eink/waveform/human_version 2>/dev/null || true)"
  echo "ring0_boost=$(lsmod 2>/dev/null | grep -q '^kindle_input_boost ' && echo 1 || echo 0)"
  echo "gov=$(cat "$CPU_GOV") cur_freq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq)"
  echo "mmc=$(cat /sys/block/mmcblk1/queue/scheduler) rot=$(cat /sys/block/mmcblk1/queue/rotational) ra=$(cat /sys/block/mmcblk1/queue/read_ahead_kb)"
  echo "upstart_running=$(initctl list 2>/dev/null | grep -c 'start/running')"
}

case "$ACTION" in
  active) apply_active; show_status ;;
  idle|suspend) apply_idle; show_status ;;
  revert) apply_revert; show_status ;;
  status) show_status ;;
  is-active) [ -f "$STATE_FLAG" ] && exit 0 || exit 1 ;;
  *) echo "Usage: $0 <active|idle|suspend|revert|status|is-active>" >&2; exit 2 ;;
esac
