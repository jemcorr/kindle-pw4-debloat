#!/usr/bin/env bash
# Read-only host-side preflight verifier for Kindle Paperwhite 4 (amzn,imx6sll-rex).
# Auto-probes SSH on :2223 (boot-level recovery) then :2222 (KOReader/USBNet) and
# prints a PASS/WARN/FAIL compatibility report without modifying the device.

set -euo pipefail

KINDLE_USER="${KINDLE_USER:-root}"
KINDLE_PORT="${KINDLE_PORT:-}"
KINDLE_SSH_KEY="${KINDLE_SSH_KEY:-}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-5}"
USE_COLOR=1
[ -t 1 ] || USE_COLOR=0

usage() {
  cat <<'EOF'
Usage: verify_device.sh [options] [kindle-host]

Read-only compatibility preflight for kindle-pw4-debloat.
Auto-tries SSH port 2223 (recovery SSH) then 2222 unless -p is specified.

Options:
  -u, --user <user>      SSH username (default: root or $KINDLE_USER)
  -p, --port <port>      Force a single SSH port instead of trying 2223 -> 2222
  -i, --identity <file>  SSH private key path (or $KINDLE_SSH_KEY)
  -t, --timeout <sec>    SSH connect timeout in seconds (default: 5)
  --no-color             Disable ANSI colors
  -h, --help             Show this help message

Environment:
  KINDLE_HOST            Default host if positional argument is omitted
  KINDLE_USER            Default SSH user (root)
  KINDLE_PORT            Optional forced SSH port
  KINDLE_SSH_KEY         Optional SSH private key path
EOF
}

HOST="${KINDLE_HOST:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    -u|--user)
      [ $# -ge 2 ] || { echo "Error: $1 requires an argument" >&2; exit 2; }
      KINDLE_USER="$2"; shift 2 ;;
    -p|--port)
      [ $# -ge 2 ] || { echo "Error: $1 requires an argument" >&2; exit 2; }
      KINDLE_PORT="$2"; shift 2 ;;
    -i|--identity)
      [ $# -ge 2 ] || { echo "Error: $1 requires an argument" >&2; exit 2; }
      KINDLE_SSH_KEY="$2"; shift 2 ;;
    -t|--timeout)
      [ $# -ge 2 ] || { echo "Error: $1 requires an argument" >&2; exit 2; }
      SSH_CONNECT_TIMEOUT="$2"; shift 2 ;;
    --no-color)
      USE_COLOR=0; shift ;;
    -h|--help)
      usage; exit 0 ;;
    -*)
      echo "Error: unknown option '$1'" >&2
      usage >&2
      exit 2 ;;
    *)
      if [ -n "$HOST" ] && [ "$HOST" != "${KINDLE_HOST:-}" ]; then
        echo "Error: unexpected extra argument '$1'" >&2
        exit 2
      fi
      HOST="$1"; shift ;;
  esac
done

if [ -z "$HOST" ]; then
  echo "Error: missing Kindle host/IP." >&2
  usage >&2
  exit 2
fi

if [ "$USE_COLOR" -eq 1 ]; then
  C_GREEN=$'\033[0;32m'
  C_YELLOW=$'\033[0;33m'
  C_RED=$'\033[0;31m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RESET=$'\033[0m'
else
  C_GREEN="" C_YELLOW="" C_RED="" C_BOLD="" C_DIM="" C_RESET=""
fi

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

report_pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf "  %s[PASS]%s %-24s %s\n" "$C_GREEN" "$C_RESET" "$1" "$2"
}

report_warn() {
  WARN_COUNT=$((WARN_COUNT + 1))
  printf "  %s[WARN]%s %-24s %s\n" "$C_YELLOW" "$C_RESET" "$1" "$2"
}

report_fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf "  %s[FAIL]%s %-24s %s\n" "$C_RED" "$C_RESET" "$1" "$2"
}

# Strictly read-only remote POSIX sh probe executed in a single SSH round-trip.
read -r -d '' REMOTE_PROBE <<'EOS' || true
echo "DT_COMPAT=$(tr '\0' ',' < /proc/device-tree/compatible 2>/dev/null || echo 'missing')"
echo "KERNEL=$(uname -r 2>/dev/null || echo 'unknown')"
FW_PRETTY=""
if [ -r /etc/prettyversion.txt ]; then
  FW_PRETTY=$(head -n 1 /etc/prettyversion.txt 2>/dev/null | tr '\r\n' '  ')
elif [ -r /etc/version.txt ]; then
  FW_PRETTY=$(head -n 1 /etc/version.txt 2>/dev/null | tr '\r\n' '  ')
fi
echo "FW_VERSION=${FW_PRETTY:-unknown}"
echo "UPSTART_VER=$(initctl --version 2>/dev/null | head -n 1 || echo 'missing')"

# Filesystem free space (1K blocks: total|used|avail|pct)
echo "ROOT_DF=$(df -Pk / 2>/dev/null | awk 'END { if (NR>=2) print $2 "|" $3 "|" $4 "|" $5 }')"
echo "ROOT_MOUNT=$(mount 2>/dev/null | awk '$3 == "/" { print $1 "|" $5 "|" $6; exit }')"
echo "MNT_US_DF=$(df -Pk /mnt/us 2>/dev/null | awk 'END { if (NR>=2) print $2 "|" $3 "|" $4 "|" $5 }')"

# renameotabin / OTA binary status
OTA_ACTIVE=""
for bin in /usr/bin/otaupd /usr/bin/otav3 /usr/sbin/otaupd; do
  [ -e "$bin" ] && OTA_ACTIVE="${OTA_ACTIVE:+$OTA_ACTIVE,}$bin"
done
OTA_RENAMED=""
for f in /usr/bin/otaupd.* /usr/bin/otav3.* /usr/sbin/otaupd.*; do
  [ -e "$f" ] && OTA_RENAMED="${OTA_RENAMED:+$OTA_RENAMED,}$f"
done
echo "OTA_ACTIVE=${OTA_ACTIVE:-none}"
echo "OTA_RENAMED=${OTA_RENAMED:-none}"
echo "RENAMEOTABIN_EXT=$([ -d /mnt/us/extensions/renameotabin ] && echo 'yes' || echo 'no')"

# Battery sysfs (prefer bd71827_bat on PW4, fallback to any Battery supply)
BAT_DIR=""
if [ -d /sys/class/power_supply/bd71827_bat ]; then
  BAT_DIR="/sys/class/power_supply/bd71827_bat"
else
  for d in /sys/class/power_supply/*; do
    if [ -r "$d/type" ] && [ "$(cat "$d/type" 2>/dev/null)" = "Battery" ]; then
      BAT_DIR="$d"
      break
    fi
  done
fi
echo "BAT_DIR=${BAT_DIR:-missing}"
if [ -n "$BAT_DIR" ]; then
  for k in capacity status health voltage_now current_now current_avg temp charge_full charge_full_design cycle_count; do
    v=""
    [ -r "$BAT_DIR/$k" ] && v=$(head -n 1 "$BAT_DIR/$k" 2>/dev/null | tr -d '\r\n')
    echo "BAT_${k}=${v}"
  done
fi

# Safety-gate & readiness indicators (read-only)
echo "RECOVERY_SSH_CONF=$([ -f /etc/upstart/recovery-ssh.conf ] && echo 'yes' || echo 'no')"
echo "AUTH_KEYS=$([ -s /mnt/us/koreader/settings/SSH/authorized_keys ] && echo 'yes' || echo 'no')"
echo "DROPBEAR_BIN=$([ -x /mnt/us/koreader/dropbear ] && echo 'yes' || echo 'no')"
echo "LUAJIT_BIN=$([ -x /mnt/us/koreader/luajit ] && echo 'yes' || echo 'no')"
echo "DISABLED_JOBS=$(ls -1 /etc/upstart.disabled/*.conf 2>/dev/null | wc -l | tr -d ' ')"
echo "CVM_CORES=$(ls -1 /mnt/us/cvm_*.core 2>/dev/null | wc -l | tr -d ' ')"
echo "EPDC_TEMP=$(head -n 1 /proc/eink/waveform/temperature 2>/dev/null | tr -d '\r\n' || echo 'missing')"
echo "EPDC_WFM_SRC=$([ -e /proc/eink/waveform/source ] && echo 'yes' || echo 'no')"
MISSING_CRIT=""
for job in demd dynconfig contentpackd; do
  [ -f "/etc/upstart/${job}.conf" ] || MISSING_CRIT="${MISSING_CRIT:+$MISSING_CRIT,}$job"
done
for job in demd dynconfig contentpackd lab126_gui_monitor; do
  if [ -f "/etc/upstart.disabled/${job}.conf" ]; then
    MISSING_CRIT="${MISSING_CRIT:+$MISSING_CRIT,}${job}(disabled)"
  fi
done
echo "MISSING_CRIT_JOBS=${MISSING_CRIT:-none}"
EOS

run_ssh_probe() {
  local port="$1"
  local batch="$2"
  local -a opts=(
    -p "$port"
    -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT}"
    -o "NumberOfPasswordPrompts=1"
  )
  if [ "$batch" = "yes" ]; then
    opts+=(-o "BatchMode=yes")
  fi
  if [ -n "$KINDLE_SSH_KEY" ]; then
    opts+=(-i "$KINDLE_SSH_KEY")
  fi
  ssh "${opts[@]}" "${KINDLE_USER}@${HOST}" "sh -s" <<< "$REMOTE_PROBE"
}

PROBE_OUTPUT=""
CONNECTED_PORT=""
SSH_ERR_2223=""
SSH_ERR_2222=""
TMP_ERR_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_ERR_DIR"' EXIT

if [ -n "$KINDLE_PORT" ]; then
  if PROBE_OUTPUT=$(run_ssh_probe "$KINDLE_PORT" "no"); then
    CONNECTED_PORT="$KINDLE_PORT"
  else
    echo "Error: failed to connect to ${KINDLE_USER}@${HOST}:${KINDLE_PORT}." >&2
    exit 2
  fi
else
  if PROBE_OUTPUT=$(run_ssh_probe 2223 "yes" 2>"$TMP_ERR_DIR/2223.err"); then
    CONNECTED_PORT="2223"
  else
    SSH_ERR_2223=$(cat "$TMP_ERR_DIR/2223.err" 2>/dev/null || true)
    if PROBE_OUTPUT=$(run_ssh_probe 2222 "no" 2>"$TMP_ERR_DIR/2222.err"); then
      CONNECTED_PORT="2222"
    else
      SSH_ERR_2222=$(cat "$TMP_ERR_DIR/2222.err" 2>/dev/null || true)
    fi
  fi
fi

if [ -z "$CONNECTED_PORT" ]; then
  echo "Error: could not connect via SSH to ${KINDLE_USER}@${HOST} on port 2223 or 2222." >&2
  [ -n "$SSH_ERR_2223" ] && echo "  :2223 -> $SSH_ERR_2223" >&2
  [ -n "$SSH_ERR_2222" ] && echo "  :2222 -> $SSH_ERR_2222" >&2
  exit 2
fi

get_kv() {
  local want="$1"
  local line key
  while IFS= read -r line; do
    case "$line" in
      *=*)
        key="${line%%=*}"
        if [ "$key" = "$want" ]; then
          printf '%s' "${line#*=}"
          return 0
        fi
        ;;
    esac
  done <<< "$PROBE_OUTPUT"
}

printf "%sKindle PW4 Read-Only Preflight Report%s\n" "$C_BOLD" "$C_RESET"
printf "%sTarget: %s@%s:%s%s\n\n" "$C_DIM" "$KINDLE_USER" "$HOST" "$CONNECTED_PORT" "$C_RESET"

# 1. Hardware / Device Tree
dt_compat="$(get_kv DT_COMPAT)"
if [[ "$dt_compat" == *"amzn,imx6sll-rex"* ]]; then
  report_pass "Hardware (DT)" "amzn,imx6sll-rex matched (${dt_compat%,})"
else
  report_fail "Hardware (DT)" "Expected amzn,imx6sll-rex; got '${dt_compat:-missing}' — DO NOT RUN PW4 SCRIPTS"
fi

# 2. Kernel version
kernel_ver="$(get_kv KERNEL)"
if [ "$kernel_ver" = "4.1.15-lab126" ]; then
  report_pass "Kernel" "$kernel_ver"
elif [[ "$kernel_ver" == 4.1.15* ]]; then
  report_warn "Kernel" "$kernel_ver (expected 4.1.15-lab126; verify sysfs/EPDC paths)"
else
  report_fail "Kernel" "$kernel_ver (expected 4.1.15-lab126)"
fi

# 3. Firmware version
fw_ver="$(get_kv FW_VERSION)"
if [[ "$fw_ver" == *"5.18."* ]]; then
  report_pass "Firmware" "$fw_ver"
elif [ -n "$fw_ver" ] && [ "$fw_ver" != "unknown" ]; then
  report_warn "Firmware" "$fw_ver (Upstart jobs and traps verified on 5.18.x)"
else
  report_warn "Firmware" "Could not detect firmware version"
fi

# 4. Upstart version
upstart_ver="$(get_kv UPSTART_VER)"
if [[ "$upstart_ver" == *"0.6.6"* ]]; then
  report_pass "Upstart" "${upstart_ver} (ignores .override files; Track B must use /etc/upstart.disabled/)"
elif [ -n "$upstart_ver" ] && [ "$upstart_ver" != "missing" ]; then
  report_warn "Upstart" "${upstart_ver} (expected 0.6.6; verify override behavior before Track B)"
else
  report_fail "Upstart" "initctl missing or unreadable"
fi

# 5. /dev/root free space
root_df="$(get_kv ROOT_DF)"
root_mount="$(get_kv ROOT_MOUNT)"
if [ -n "$root_df" ]; then
  IFS='|' read -r r_total r_used r_avail r_pct <<< "$root_df"
  r_avail_mb=$(( r_avail / 1024 ))
  r_total_mb=$(( r_total / 1024 ))
  if [ "$r_avail_mb" -ge 20 ]; then
    report_pass "/dev/root space" "${r_avail_mb} MB free / ${r_total_mb} MB (${r_pct} used; stock ~30 MB free — keep payloads off /)"
  elif [ "$r_avail_mb" -ge 10 ]; then
    report_warn "/dev/root space" "${r_avail_mb} MB free / ${r_total_mb} MB (${r_pct} used; tight — avoid rootfs writes)"
  else
    report_fail "/dev/root space" "${r_avail_mb} MB free / ${r_total_mb} MB (${r_pct} used; critically low)"
  fi
else
  report_fail "/dev/root space" "Could not read df -Pk /"
fi

# 6. /mnt/us free space
mnt_us_df="$(get_kv MNT_US_DF)"
cvm_cores="$(get_kv CVM_CORES)"
if [ -n "$mnt_us_df" ]; then
  IFS='|' read -r u_total u_used u_avail u_pct <<< "$mnt_us_df"
  u_avail_mb=$(( u_avail / 1024 ))
  u_total_mb=$(( u_total / 1024 ))
  core_note=""
  if [ -n "$cvm_cores" ] && [ "$cvm_cores" -gt 0 ] 2>/dev/null; then
    core_note="; ${cvm_cores} cvm_*.core dump(s) present"
  fi
  if [ "$u_avail_mb" -ge 200 ]; then
    report_pass "/mnt/us space" "${u_avail_mb} MB free / ${u_total_mb} MB (${u_pct} used${core_note})"
  elif [ "$u_avail_mb" -ge 50 ]; then
    report_warn "/mnt/us space" "${u_avail_mb} MB free / ${u_total_mb} MB (${u_pct} used${core_note})"
  else
    report_fail "/mnt/us space" "${u_avail_mb} MB free / ${u_total_mb} MB (${u_pct} used; too low for benchmarks/logs${core_note})"
  fi
else
  report_fail "/mnt/us space" "Could not read df -Pk /mnt/us"
fi

# 7. renameotabin / OTA protection
ota_active="$(get_kv OTA_ACTIVE)"
ota_renamed="$(get_kv OTA_RENAMED)"
rename_ext="$(get_kv RENAMEOTABIN_EXT)"
if [ "$ota_active" = "none" ] && [ "$ota_renamed" != "none" ]; then
  report_pass "OTA block (renameotabin)" "Active OTA binaries absent; renamed copies found (${ota_renamed})"
elif [ "$ota_active" = "none" ]; then
  report_pass "OTA block (renameotabin)" "No active otaupd/otav3 binaries found (extension present: ${rename_ext})"
else
  report_warn "OTA block (renameotabin)" "Active OTA binaries present (${ota_active}) — run renameotabin before modifying"
fi

# 8. Battery health & benchmark readiness
bat_dir="$(get_kv BAT_DIR)"
if [ -z "$bat_dir" ] || [ "$bat_dir" = "missing" ]; then
  report_warn "Battery health" "No battery sysfs found under /sys/class/power_supply"
else
  bat_cap="$(get_kv BAT_capacity)"
  bat_status="$(get_kv BAT_status)"
  bat_health="$(get_kv BAT_health)"
  bat_v_raw="$(get_kv BAT_voltage_now)"
  bat_i_raw="$(get_kv BAT_current_now)"
  bat_t_raw="$(get_kv BAT_temp)"

  bat_v_mv=""
  if [[ "$bat_v_raw" =~ ^-?[0-9]+$ ]]; then
    if [ "${bat_v_raw#-}" -gt 10000 ]; then
      bat_v_mv=$(( bat_v_raw / 1000 ))
    else
      bat_v_mv="$bat_v_raw"
    fi
  fi

  bat_i_ma=""
  if [[ "$bat_i_raw" =~ ^-?[0-9]+$ ]]; then
    if [ "${bat_i_raw#-}" -gt 5000 ]; then
      bat_i_ma=$(( bat_i_raw / 1000 ))
    else
      bat_i_ma="$bat_i_raw"
    fi
  fi

  bat_t_c=""
  if [[ "$bat_t_raw" =~ ^-?[0-9]+$ ]]; then
    if [ "${bat_t_raw#-}" -ge 100 ]; then
      bat_t_c="$(( bat_t_raw / 10 )).$(( (${bat_t_raw#-}) % 10 ))C"
    else
      bat_t_c="${bat_t_raw}C"
    fi
  fi

  bat_summary="${bat_cap:-?}% (${bat_status:-?}, health=${bat_health:-unknown}"
  [ -n "$bat_v_mv" ] && bat_summary+=", ${bat_v_mv} mV"
  [ -n "$bat_i_ma" ] && bat_summary+=", ${bat_i_ma} mA"
  [ -n "$bat_t_c" ] && bat_summary+=", ${bat_t_c}"
  bat_summary+=")"

  if [ -n "$bat_health" ] && [ "$bat_health" != "Good" ] && [ "$bat_health" != "Unknown" ]; then
    report_fail "Battery health" "${bat_summary} — abnormal battery health"
  elif [[ "$bat_cap" =~ ^[0-9]+$ ]] && [ "$bat_cap" -lt 15 ]; then
    report_fail "Battery health" "${bat_summary} — critically low battery (<15%)"
  elif [ "$bat_status" = "Charging" ]; then
    report_warn "Battery health" "${bat_summary} — unplug before power/baseline benchmarks"
  elif [[ "$bat_cap" =~ ^[0-9]+$ ]] && { [ "$bat_cap" -lt 30 ] || [ "$bat_cap" -gt 80 ]; }; then
    report_warn "Battery health" "${bat_summary} — healthy, but benchmarks expect 30-80% SoC"
  else
    report_pass "Battery health" "${bat_summary}"
  fi
fi

# 9. Critical Upstart jobs & Track B recovery gate
missing_crit="$(get_kv MISSING_CRIT_JOBS)"
if [ "$missing_crit" = "none" ]; then
  report_pass "Critical Upstart jobs" "demd, dynconfig, contentpackd active; lab126_gui_monitor not disabled"
else
  report_fail "Critical Upstart jobs" "Missing or disabled critical jobs: ${missing_crit} — DO NOT REBOOT until restored"
fi

rec_conf="$(get_kv RECOVERY_SSH_CONF)"
auth_keys="$(get_kv AUTH_KEYS)"
dropbear_bin="$(get_kv DROPBEAR_BIN)"
if [ "$CONNECTED_PORT" = "2223" ] && [ "$rec_conf" = "yes" ]; then
  report_pass "Recovery SSH (:2223)" "Connected on :2223 and /etc/upstart/recovery-ssh.conf installed (Track B gate met)"
elif [ "$rec_conf" = "yes" ]; then
  report_warn "Recovery SSH (:2223)" "recovery-ssh.conf installed, but connected on :${CONNECTED_PORT} — reboot and verify :2223 before Track B"
else
  report_warn "Recovery SSH (:2223)" "Not installed yet (OK for Track A; mandatory before any Track B rootfs write; auth_keys=${auth_keys}, dropbear=${dropbear_bin})"
fi

# 10. KOReader / EPDC / state summary
luajit_bin="$(get_kv LUAJIT_BIN)"
epdc_wfm_src="$(get_kv EPDC_WFM_SRC)"
epdc_temp="$(get_kv EPDC_TEMP)"
disabled_jobs="$(get_kv DISABLED_JOBS)"
if [ "$luajit_bin" = "yes" ] && [ "$epdc_wfm_src" = "yes" ]; then
  report_pass "Runtime & EPDC" "KOReader luajit ready, /proc/eink/waveform/source present (epdc_temp='${epdc_temp}', disabled_jobs=${disabled_jobs:-0})"
else
  report_warn "Runtime & EPDC" "luajit=${luajit_bin}, waveform_source=${epdc_wfm_src}, epdc_temp='${epdc_temp}', disabled_jobs=${disabled_jobs:-0}"
fi

if [ -n "$root_mount" ]; then
  printf "\n%sRoot mount: %s%s\n" "$C_DIM" "$root_mount" "$C_RESET"
fi

printf "\n%sSummary:%s %s%d PASS%s, %s%d WARN%s, %s%d FAIL%s\n" \
  "$C_BOLD" "$C_RESET" \
  "$C_GREEN" "$PASS_COUNT" "$C_RESET" \
  "$C_YELLOW" "$WARN_COUNT" "$C_RESET" \
  "$C_RED" "$FAIL_COUNT" "$C_RESET"

if [ "$FAIL_COUNT" -gt 0 ]; then
  printf "%sResult: INCOMPATIBLE or UNSAFE TO PROCEED — resolve FAIL items first.%s\n" "$C_RED" "$C_RESET"
  exit 1
elif [ "$WARN_COUNT" -gt 0 ]; then
  printf "%sResult: COMPATIBLE WITH WARNINGS — review WARN items before Track A/B.%s\n" "$C_YELLOW" "$C_RESET"
  exit 0
else
  printf "%sResult: READY — device passed all preflight checks.%s\n" "$C_GREEN" "$C_RESET"
  exit 0
fi
