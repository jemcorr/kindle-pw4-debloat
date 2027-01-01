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
# Usage: sh phase3_rootfs_debloat.sh <install-recovery|apply-debloat|install-boot-hook|remove-boot-hook|install-direct-boot|remove-direct-boot|revert|status>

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

write_boot_hook_conf() {
  cat << 'EOF' > "$1"
description "Auto-apply PW4 performance optimizations and optional KOReader launch on boot (kindle-pw4-debloat)"
start on started recovery-ssh
task

script
  # Yield to opt-in direct-boot when active so hw-tune.sh and KOReader never race
  if [ -f /etc/upstart/pw4-direct-boot.conf ] && [ -f /mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER ] && [ ! -f /mnt/us/DISABLE_DIRECT_BOOT ]; then
    exit 0
  fi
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
}

install_boot_hook() {
  if [ ! -f /etc/upstart/recovery-ssh.conf ]; then
    echo "[!] Refusing to install boot hook without /etc/upstart/recovery-ssh.conf!" >&2
    exit 1
  fi
  mntroot rw
  write_boot_hook_conf /etc/upstart/pw4-perf.conf
  mntroot ro
  echo "[+] Installed /etc/upstart/pw4-perf.conf (active when /mnt/us/extensions/hw-tune/PERSIST_ON_BOOT exists)."
}

remove_boot_hook() {
  mntroot rw
  rm -f /etc/upstart/pw4-perf.conf
  mntroot ro
  echo "[+] Removed /etc/upstart/pw4-perf.conf."
}

install_direct_boot() {
  if [ ! -f /etc/upstart/recovery-ssh.conf ]; then
    echo "[!] Refusing to install direct-boot without /etc/upstart/recovery-ssh.conf!" >&2
    exit 1
  fi

  STOCK_BAK_DIR="/etc/upstart.pw4stock.bak"
  STOCK_GUI="$STOCK_BAK_DIR/lab126_gui.conf"
  SRC_GUI="/etc/upstart/lab126_gui.conf"
  if [ -f "$STOCK_GUI" ]; then
    SRC_GUI="$STOCK_GUI"
  elif grep -q "pw4_direct_boot" /etc/upstart/lab126_gui.conf 2>/dev/null; then
    echo "[!] /etc/upstart/lab126_gui.conf is already patched but $STOCK_GUI is missing — aborting." >&2
    exit 1
  fi

  # Preflight exact anchors before mounting rootfs rw
  if ! grep -q '^emits start_splash$' "$SRC_GUI" || ! grep -Fq 'ret=$(f_upstart_job_status ota-update)' "$SRC_GUI"; then
    echo "[!] Unexpected $SRC_GUI format (firmware mismatch?) — refusing to patch." >&2
    exit 1
  fi

  TMP_GUI="/tmp/pw4_lab126_gui.conf.new"
  TMP_DIRECT="/tmp/pw4_direct_boot.conf.new"
  TMP_CHECK="/tmp/pw4_syntax_check.sh"
  rm -f "$TMP_GUI" "$TMP_DIRECT" "$TMP_CHECK"

  # 1. Generate patched lab126_gui.conf in /tmp from pristine stock source
  awk '
    /^emits start_splash$/ {
      print
      print "emits pw4_direct_boot"
      emits_done = 1
      next
    }
    index($0, "ret=$(f_upstart_job_status ota-update)") { in_ota = 1 }
    in_ota && /^    fi$/ {
      print
      print ""
      print "    # kindle-pw4-debloat: do not restart lab126_gui during shutdown/reboot"
      print "    if [ -f /tmp/shutdown_in_progress ]; then"
      print "        f_log I $UPSTART_JOB \"shutdown_in_progress=true\" \"skipping lab126_gui during shutdown\""
      print "        stop"
      print "        exit 0"
      print "    fi"
      print ""
      print "    # kindle-pw4-debloat: opt-in direct-boot KOReader gate (once per boot)"
      print "    if [ -f /mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER ] && [ ! -f /mnt/us/DISABLE_DIRECT_BOOT ] && [ ! -f /tmp/pw4_direct_boot_done ] && [ -f /mnt/us/koreader/koreader.sh ] && [ -f /mnt/us/koreader/reader.lua ]; then"
      print "        touch /tmp/pw4_direct_boot_done"
      print "        f_log I $UPSTART_JOB \"direct_boot=true\" \"deferring lab126_gui for direct-boot KOReader\""
      print "        f_emit pw4_direct_boot"
      print "        stop"
      print "        exit 0"
      print "    fi"
      in_ota = 0
      gate_done = 1
      next
    }
    { print }
    END {
      if (!emits_done || !gate_done) exit 1
    }
  ' "$SRC_GUI" > "$TMP_GUI"

  [ "$(grep -c '^emits pw4_direct_boot$' "$TMP_GUI")" -eq 1 ]
  [ "$(grep -c 'f_emit pw4_direct_boot' "$TMP_GUI")" -eq 1 ]
  awk '/^pre-start script$/{flag=1;next}/^end script$/{flag=0}flag' "$TMP_GUI" > "$TMP_CHECK"
  sh -n "$TMP_CHECK"

  # 2. Generate standalone pw4-direct-boot.conf in /tmp
  cat << 'EOF' > "$TMP_DIRECT"
description "Opt-in Direct-Boot KOReader (bypasses lab126_gui/cvm on PW4 FW 5.18.x)"
start on pw4_direct_boot
stop on stopping x or runlevel [06] or ota-update

export LANG LC_ALL

script
  set +e
  export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  [ -f /etc/upstart/env ] && . /etc/upstart/env
  [ -f /etc/upstart/functions ] && . /etc/upstart/functions
  [ -f /etc/upstart/blanket_functions ] && . /etc/upstart/blanket_functions
  [ -f /etc/upstart/splash ] && . /etc/upstart/splash

  # 1. Wait briefly (<=5s, non-fatal) for independent :2223 recovery SSH to finish pre-start (iptables)
  i=0
  while [ "$i" -lt 25 ]; do
    if initctl status recovery-ssh 2>/dev/null | grep -q 'start/running'; then
      break
    fi
    usleep 200000
    i=$((i + 1))
  done

  # 2. Honor /mnt/us/emergency.sh (normally run by kmc.conf on framework_ready)
  if [ -f /mnt/us/emergency.sh ]; then
    f_log I pw4-direct-boot emergency "" "running /mnt/us/emergency.sh"
    [ -x /mnt/us/emergency.sh ] || chmod +x /mnt/us/emergency.sh 2>/dev/null || true
    /bin/sh /mnt/us/emergency.sh >/tmp/pw4-emergency.log 2>&1 || true
    # If emergency.sh disabled direct-boot, hand straight back to stock Kindle Home
    if [ -f /mnt/us/DISABLE_DIRECT_BOOT ] || [ ! -f /mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER ]; then
      start lab126_gui >/dev/null 2>&1 || true
      exit 0
    fi
  fi

  # 3. Stop langpicker-launched GUI helpers and home_wait (180s performance trap)
  stop kb >/dev/null 2>&1 || true
  stop statusbar >/dev/null 2>&1 || true
  stop home_wait >/dev/null 2>&1 || true

  # 4. Clean splash teardown, powerd bootSplashCleanup handoff, and blanket usb load
  if [ -e /var/local/decanter/ENABLE_KPP_BOOT ]; then
    lipc-set-prop com.lab126.bootactions stop 1 >/dev/null 2>&1 || true
    rm -f /var/local/decanter/KPP_SPLASH_STARTED 2>/dev/null || true
  else
    splash_cleanup >/dev/null 2>&1 || true
    f_blanket_unload_module splash >/dev/null 2>&1 || true
  fi
  lipc-send-event -r 5 com.lab126.hal bootSplashCleanup >/dev/null 2>&1 || true
  f_blanket_load_module usb >/dev/null 2>&1 || true
  usleep 250000

  # 5. Exit boot performance governor (-208 mW) immediately via hw-tune.sh active + hard ondemand floor
  if [ -x /mnt/us/extensions/hw-tune/hw-tune.sh ]; then
    /mnt/us/extensions/hw-tune/hw-tune.sh active >/tmp/pw4-perf-boot.log 2>&1 || true
  fi
  echo ondemand > /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true
  # One-shot 1.5s boost pulse for fast KOReader startup; auto-drops to 396 MHz low-power-run
  echo 1 > /sys/devices/system/cpu/cpufreq/ondemand/override 2>/dev/null || true

  # 6. Mount tmpfs cache & launch KOReader in foreground (exit resumes volumd & calls start lab126_gui)
  if [ -x /mnt/us/extensions/hw-tune/koreader_tmpfs_cache.sh ]; then
    /mnt/us/extensions/hw-tune/koreader_tmpfs_cache.sh mount >/dev/null 2>&1 || true
  fi
  if ! pidof luajit >/dev/null 2>&1; then
    nice -n -10 /bin/sh /mnt/us/koreader/koreader.sh --framework_stop >/tmp/pw4-direct-boot-koreader.log 2>&1 || true
  fi
  if [ -x /mnt/us/extensions/hw-tune/koreader_tmpfs_cache.sh ]; then
    /mnt/us/extensions/hw-tune/koreader_tmpfs_cache.sh unmount >/dev/null 2>&1 || true
  fi
end script

post-stop script
  set +e
  killall -CONT volumd >/dev/null 2>&1 || true
end script
EOF

  awk '/^script$/{flag=1;next}/^end script$/{flag=0}flag' "$TMP_DIRECT" > "$TMP_CHECK"
  sh -n "$TMP_CHECK"
  awk '/^post-stop script$/{flag=1;next}/^end script$/{flag=0}flag' "$TMP_DIRECT" > "$TMP_CHECK"
  sh -n "$TMP_CHECK"

  # 3. Atomic rootfs install with guaranteed mntroot ro
  mntroot rw
  trap 'rm -f "$TMP_GUI" "$TMP_DIRECT" "$TMP_CHECK"; mntroot ro 2>/dev/null || true' EXIT
  mkdir -p "$STOCK_BAK_DIR"
  if [ ! -f "$STOCK_GUI" ]; then
    cp -p /etc/upstart/lab126_gui.conf "$STOCK_GUI"
  fi
  cp "$TMP_GUI" "$STOCK_BAK_DIR/.lab126_gui.conf.new"
  chmod 0644 "$STOCK_BAK_DIR/.lab126_gui.conf.new"
  mv -f "$STOCK_BAK_DIR/.lab126_gui.conf.new" /etc/upstart/lab126_gui.conf
  cp "$TMP_DIRECT" "$STOCK_BAK_DIR/.pw4-direct-boot.conf.new"
  chmod 0644 "$STOCK_BAK_DIR/.pw4-direct-boot.conf.new"
  mv -f "$STOCK_BAK_DIR/.pw4-direct-boot.conf.new" /etc/upstart/pw4-direct-boot.conf
  # Refresh pw4-perf.conf if already installed so it yields when direct-boot is active
  if [ -f /etc/upstart/pw4-perf.conf ]; then
    write_boot_hook_conf "$STOCK_BAK_DIR/.pw4-perf.conf.new"
    chmod 0644 "$STOCK_BAK_DIR/.pw4-perf.conf.new"
    mv -f "$STOCK_BAK_DIR/.pw4-perf.conf.new" /etc/upstart/pw4-perf.conf
  fi
  rm -f "$TMP_GUI" "$TMP_DIRECT" "$TMP_CHECK"
  mntroot ro
  trap - EXIT
  echo "[+] Installed direct-boot KOReader support (opt-in)."
  echo "    Enable:  touch /mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER"
  echo "    Bypass:  touch /mnt/us/DISABLE_DIRECT_BOOT (or delete DIRECT_BOOT_KOREADER over USB)"
}

remove_direct_boot() {
  mntroot rw
  trap 'mntroot ro 2>/dev/null || true' EXIT
  if [ -f /etc/upstart.pw4stock.bak/lab126_gui.conf ]; then
    cp -p /etc/upstart.pw4stock.bak/lab126_gui.conf /etc/upstart.pw4stock.bak/.lab126_gui.conf.restore
    mv -f /etc/upstart.pw4stock.bak/.lab126_gui.conf.restore /etc/upstart/lab126_gui.conf
    rm -f /etc/upstart.pw4stock.bak/lab126_gui.conf
    rmdir /etc/upstart.pw4stock.bak 2>/dev/null || true
  fi
  rm -f /etc/upstart/pw4-direct-boot.conf
  mntroot ro
  trap - EXIT
  echo "[+] Removed direct-boot KOReader support and restored stock /etc/upstart/lab126_gui.conf (recovery-ssh.conf preserved)."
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
  rm -f /etc/upstart/pw4-perf.conf /etc/upstart/pw4-direct-boot.conf
  if [ -f /etc/upstart.pw4stock.bak/lab126_gui.conf ]; then
    cp -p /etc/upstart.pw4stock.bak/lab126_gui.conf /etc/upstart.pw4stock.bak/.lab126_gui.conf.restore
    mv -f /etc/upstart.pw4stock.bak/.lab126_gui.conf.restore /etc/upstart/lab126_gui.conf
    rm -f /etc/upstart.pw4stock.bak/lab126_gui.conf
    rmdir /etc/upstart.pw4stock.bak 2>/dev/null || true
  fi
  if [ -f /etc/hosts.pw4stock.bak ]; then
    mv /etc/hosts.pw4stock.bak /etc/hosts
  fi
  mntroot ro
  echo "[+] Reverted disabled jobs, pw4-perf.conf, direct-boot, and /etc/hosts (recovery-ssh.conf preserved for safety)."
}

show_status() {
  echo "recovery-ssh.conf: $([ -f /etc/upstart/recovery-ssh.conf ] && echo installed || echo missing)"
  echo "pw4-perf.conf: $([ -f /etc/upstart/pw4-perf.conf ] && echo installed || echo missing)"
  echo "pw4-direct-boot.conf: $([ -f /etc/upstart/pw4-direct-boot.conf ] && echo installed || echo missing)"
  echo "lab126_gui.conf direct-boot gate: $(grep -q 'pw4_direct_boot' /etc/upstart/lab126_gui.conf 2>/dev/null && echo installed || echo stock)"
  echo "direct-boot flag: $([ -f /mnt/us/extensions/hw-tune/DIRECT_BOOT_KOREADER ] && [ ! -f /mnt/us/DISABLE_DIRECT_BOOT ] && echo enabled || echo disabled)"
  echo "disabled jobs: $(ls /etc/upstart.disabled/*.conf 2>/dev/null | wc -l)"
  echo "hosts sinkhole: $(grep -c 'kindle-pw4-debloat' /etc/hosts 2>/dev/null || true)"
}

case "$ACTION" in
  install-recovery) install_recovery ;;
  apply-debloat) apply_debloat ;;
  install-boot-hook) install_boot_hook ;;
  remove-boot-hook) remove_boot_hook ;;
  install-direct-boot) install_direct_boot ;;
  remove-direct-boot) remove_direct_boot ;;
  revert) revert_all ;;
  status) show_status ;;
  *) echo "Usage: $0 <install-recovery|apply-debloat|install-boot-hook|remove-boot-hook|install-direct-boot|remove-direct-boot|revert|status>" >&2; exit 2 ;;
esac
