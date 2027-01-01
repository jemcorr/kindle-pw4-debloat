#!/usr/bin/env sh
# Track B (Dangerous / Rootfs) Debloat, Recovery SSH & Boot Auto-Apply for Kindle PW4 (FW 5.18.x)
#
# Safety gates enforced:
#   1. Installs boot-level key-only Dropbear on :2223 (started on wifid) FIRST.
#   2. Never disables demd, dynconfig, contentpackd, lab126_gui_monitor, kmc, syslog,
#      home_wait, appmgrd, lab126_gui_setup, x_cleanup, cmd, powerd, wifid*, volumd, lipcd.
#   3. Upstart 0.6.6 ignores .override files; moves safe leaf .conf files to /etc/upstart.disabled/.
#   4. Full `revert` restores disabled jobs, /etc/hosts, and removes pw4-perf.conf while keeping recovery-ssh.conf.
#
# Usage: sh phase3_rootfs_debloat.sh <install-recovery|apply-debloat|install-boot-hook|remove-boot-hook|revert|status>

set -e

ACTION="${1:-status}"
AUTH_KEYS="/mnt/us/koreader/settings/SSH/authorized_keys"
DROPBEAR_BIN="/mnt/us/koreader/dropbear"
HOST_KEY="/mnt/us/koreader/settings/SSH/dropbear_ed25519_host_key"

# Verified safe leaf Upstart jobs on PW4 FW 5.18.1 (60 / 131 total — see plans/05-bare-bones-debloat-audit.md)
# Tier 0 (16 jobs) + Tier 1 Wave 1A (37 jobs) + Tier 1 Wave 1B (7 jobs)
SAFE_LEAF_JOBS="fastmetrics minervad minerva_service acedropboxd ace_messaging_service ace_eventmgr progressivedownloads juno-acs-helper stackdumpd perfd ttsorchestrator playermgr playermgr_limit xasr btfd whisperstore asr asr_bt_reboot asr_bt_userstore asr_setup audiomgrd btd chk_enc_errors chroot clickstream_logging eink_ttsd ffsd iohwlogs kfxreader kfxview last_debug_info logmgr maruinstall minervaproxy monitor_wand_threads otaupd otav3 printklogs recevent register_oobe scanner sshd stored stylus usb_audio_setup usbnet-autostart usbnetd vnc wand wandwrapper wfmdelete wfmupdate xbath archive dpmd phd rcm tmd todo webreader"

install_recovery() {
  if [ ! -s "$AUTH_KEYS" ]; then
    echo "[!] Missing $AUTH_KEYS — install SSH pubkey before installing recovery SSH." >&2
    exit 1
  fi
  if [ ! -x "$DROPBEAR_BIN" ]; then
    echo "[!] Missing Dropbear binary at $DROPBEAR_BIN." >&2
    exit 1
  fi
  if [ ! -s "$HOST_KEY" ]; then
    echo "[!] Missing Dropbear host key at $HOST_KEY (start KOReader SSH once to generate it)." >&2
    exit 1
  fi

  mntroot rw
  cat << EOF > /etc/upstart/recovery-ssh.conf
description "Boot-level key-only recovery SSH on port 2223 (kindle-pw4-debloat)"
start on started wifid
stop on stopping wifid
respawn

pre-start script
  iptables -C INPUT -p tcp --dport 2223 -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport 2223 -j ACCEPT
  iptables -C OUTPUT -p tcp --sport 2223 -j ACCEPT 2>/dev/null || iptables -I OUTPUT -p tcp --sport 2223 -j ACCEPT
end script

exec "$DROPBEAR_BIN" -F -E -s -g -p 2223 -r "$HOST_KEY" -D /mnt/us/koreader/settings/SSH
EOF
  mntroot ro
  echo "[+] Installed /etc/upstart/recovery-ssh.conf. Reboot and VERIFY ssh -p 2223 BEFORE running apply-debloat!"
}

apply_debloat() {
  if [ ! -f /etc/upstart/recovery-ssh.conf ]; then
    echo "[!] Refusing to apply rootfs debloat without /etc/upstart/recovery-ssh.conf!" >&2
    exit 1
  fi

  mntroot rw
  mkdir -p /etc/upstart.disabled
  # Upstart 0.6.6 ignores .override files; move safe leaf .conf files to /etc/upstart.disabled/
  for svc in $SAFE_LEAF_JOBS; do
    rm -f "/etc/upstart/${svc}.override"
    if [ -f "/etc/upstart/${svc}.conf" ]; then
      mv "/etc/upstart/${svc}.conf" "/etc/upstart.disabled/${svc}.conf"
    fi
  done

  # Telemetry & OTA hosts sinkhole (with one-time backup)
  if [ ! -f /etc/hosts.pw4stock.bak ]; then
    cp /etc/hosts /etc/hosts.pw4stock.bak
  fi
  if ! grep -q "kindle-pw4-debloat" /etc/hosts; then
    cat << 'EOF' >> /etc/hosts

# kindle-pw4-debloat telemetry sinkhole
0.0.0.0 device-metrics-us.amazon.com
0.0.0.0 device-metrics-us-2.amazon.com
0.0.0.0 unagi-na.amazon.com
0.0.0.0 msh.amazon.com
0.0.0.0 fls-na.amazon.com
0.0.0.0 dp-gw-na.amazon.com
0.0.0.0 fints-g7g.amazon.com
0.0.0.0 firs-ta-g7g.amazon.com
0.0.0.0 todo-ta-g7g.amazon.com
0.0.0.0 det-ta-g7g.amazon.com
0.0.0.0 device-messaging-na.amazon.com
0.0.0.0 softwareupdates.amazon.com
0.0.0.0 kindlesoftwareupdates.amazon.com
EOF
  fi
  mntroot ro
  echo "[+] Disabled safe leaf Upstart jobs in /etc/upstart.disabled/ and applied /etc/hosts sinkhole. Reboot to verify."
}

install_boot_hook() {
  if [ ! -f /etc/upstart/recovery-ssh.conf ]; then
    echo "[!] Refusing to install boot hook without /etc/upstart/recovery-ssh.conf!" >&2
    exit 1
  fi
  mntroot rw
  cat << 'EOF' > /etc/upstart/pw4-perf.conf
description "Auto-apply PW4 performance optimizations and optional KOReader launch on boot (kindle-pw4-debloat)"
start on started recovery-ssh
task

script
  sleep 8
  if [ -f /mnt/us/extensions/hw-tune/PERSIST_ON_BOOT ] && [ -x /mnt/us/extensions/hw-tune/hw-tune.sh ]; then
    /mnt/us/extensions/hw-tune/hw-tune.sh active >/tmp/pw4-perf-boot.log 2>&1 || true
  fi
  if [ -f /mnt/us/extensions/hw-tune/AUTO_LAUNCH_KOREADER ] && [ -f /mnt/us/documents/koreader.sh ]; then
    # Wait safely for framework/home_wait to settle (clears Upstart restart counters) before launching KOReader
    i=0
    while [ "$i" -lt 35 ]; do
      if [ -f /var/local/upstart/lab126_gui.restarts ] && [ "$(cat /var/local/upstart/lab126_gui.restarts 2>/dev/null)" = "0" ]; then
        break
      fi
      pidof cvm >/dev/null 2>&1 && [ "$i" -ge 10 ] && break
      sleep 1
      i=$((i + 1))
    done
    if ! pidof luajit >/dev/null 2>&1; then
      nohup /bin/sh /mnt/us/documents/koreader.sh >/tmp/pw4-autolaunch.log 2>&1 </dev/null &
    fi
  fi
end script
EOF
  mntroot ro
  echo "[+] Installed /etc/upstart/pw4-perf.conf (active when /mnt/us/extensions/hw-tune/PERSIST_ON_BOOT exists)."
}

remove_boot_hook() {
  mntroot rw
  rm -f /etc/upstart/pw4-perf.conf
  mntroot ro
  echo "[+] Removed /etc/upstart/pw4-perf.conf."
}

revert_all() {
  mntroot rw
  for svc in $SAFE_LEAF_JOBS; do
    rm -f "/etc/upstart/${svc}.override"
    if [ -f "/etc/upstart.disabled/${svc}.conf" ]; then
      mv "/etc/upstart.disabled/${svc}.conf" "/etc/upstart/${svc}.conf"
    fi
  done
  rmdir /etc/upstart.disabled 2>/dev/null || true
  rm -f /etc/upstart/pw4-perf.conf
  if [ -f /etc/hosts.pw4stock.bak ]; then
    mv /etc/hosts.pw4stock.bak /etc/hosts
  fi
  mntroot ro
  echo "[+] Reverted disabled jobs, pw4-perf.conf, and /etc/hosts (recovery-ssh.conf preserved for safety)."
}

show_status() {
  echo "recovery-ssh.conf: $([ -f /etc/upstart/recovery-ssh.conf ] && echo installed || echo missing)"
  echo "pw4-perf.conf: $([ -f /etc/upstart/pw4-perf.conf ] && echo installed || echo missing)"
  echo "disabled jobs: $(ls /etc/upstart.disabled/*.conf 2>/dev/null | wc -l)"
  echo "hosts sinkhole: $(grep -c 'kindle-pw4-debloat' /etc/hosts 2>/dev/null || true)"
}

case "$ACTION" in
  install-recovery) install_recovery ;;
  apply-debloat) apply_debloat ;;
  install-boot-hook) install_boot_hook ;;
  remove-boot-hook) remove_boot_hook ;;
  revert) revert_all ;;
  status) show_status ;;
  *) echo "Usage: $0 <install-recovery|apply-debloat|install-boot-hook|remove-boot-hook|revert|status>" >&2; exit 2 ;;
esac
