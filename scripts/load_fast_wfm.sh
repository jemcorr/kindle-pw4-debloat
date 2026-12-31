#!/usr/bin/env sh
# Phase 4A — RAM-Only Live Custom Waveform Hot-Reload for Kindle PW4 (imx6sll-rex)
# NEVER writes to /dev/mmcblk1p2 (wfm). Reboot always restores factory stock waveform.
# Usage: load_fast_wfm.sh <load|revert|status> [wfm_path]

set -e

ACTION="${1:-status}"
WFM_SRC="${2:-/mnt/us/waveforms/fast_wfm.wrf}"
STOCK_SIZE=3261316

load_wfm() {
  if [ ! -f "$WFM_SRC" ]; then
    echo "[!] Missing waveform file: $WFM_SRC" >&2
    exit 1
  fi
  SZ=$(stat -c %s "$WFM_SRC")
  if [ "$SZ" -ne "$STOCK_SIZE" ]; then
    echo "[!] Refusing to load: size=$SZ != stock $STOCK_SIZE (exact size prevents CMA leak on revert)" >&2
    exit 1
  fi
  # Ensure EPDC is quiescent (pwrdown_delay=0 and >=3s idle)
  if [ -f /mnt/us/extensions/hw-tune/set_epdc_pwrdown.lua ] && [ -x /mnt/us/koreader/luajit ]; then
    /mnt/us/koreader/luajit /mnt/us/extensions/hw-tune/set_epdc_pwrdown.lua 0 >/dev/null 2>&1 || true
  fi
  umount /mnt/wfm 2>/dev/null || true
  rm -rf /tmp/wfm_root && mkdir -p /tmp/wfm_root/waveform_to_use
  # MUST copy regular file (never symlink — read_mnt_wfm_v2 lacks IS_ERR check on filp_open)
  cp "$WFM_SRC" /tmp/wfm_root/waveform_to_use/fast_wfm.wrf
  mount --bind /tmp/wfm_root /mnt/wfm
  sleep 3
  printf 'reload\n' > /proc/eink/waveform/source
  sleep 2
  show_status
}

revert_wfm() {
  if [ -f /mnt/us/extensions/hw-tune/set_epdc_pwrdown.lua ] && [ -x /mnt/us/koreader/luajit ]; then
    /mnt/us/koreader/luajit /mnt/us/extensions/hw-tune/set_epdc_pwrdown.lua 0 >/dev/null 2>&1 || true
  fi
  umount /mnt/wfm 2>/dev/null || true
  rm -rf /tmp/wfm_root
  sleep 3
  printf 'reload\n' > /proc/eink/waveform/source
  sleep 2
  show_status
}

show_status() {
  echo "source=$(cat /proc/eink/waveform/source 2>/dev/null || true)"
  echo "human_version=$(cat /proc/eink/waveform/human_version 2>/dev/null || true)"
  echo "temperature=$(cat /proc/eink/waveform/temperature 2>/dev/null || true)"
}

case "$ACTION" in
  load) load_wfm ;;
  revert) revert_wfm ;;
  status) show_status ;;
  *) echo "Usage: $0 <load|revert|status> [wfm_path]" >&2; exit 2 ;;
esac
