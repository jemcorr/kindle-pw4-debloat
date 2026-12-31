#!/usr/bin/env bash
set -euo pipefail

# Benchmark Suite v2 Host Orchestrator
# Usage: ./bench/run_bench.sh <stage> [--core|--screen|--power-wifi-on|--power-wifi-off|--all] [--workload <label>] [--force]

STAGE="${1:-}"
if [[ -z "$STAGE" || "$STAGE" == --* ]]; then
  echo "Usage: $0 <stage> [--core|--screen|--power-wifi-on|--power-wifi-off|--all] [--workload <label>] [--force]" >&2
  exit 2
fi
shift

MODE="core"
WORKLOAD="koreader_asap"
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --core) MODE="core"; shift ;;
    --screen) MODE="screen"; shift ;;
    --power-wifi-on) MODE="power_wifi_on"; shift ;;
    --power-wifi-off) MODE="power_wifi_off"; shift ;;
    --all) MODE="all"; shift ;;
    --workload) WORKLOAD="${2:-koreader_asap}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

HOST="${KINDLE_HOST:-}"
if [[ -z "$HOST" ]]; then
  echo "error: set KINDLE_HOST=<kindle-ip> (e.g. KINDLE_HOST=192.168.1.50 $0 $STAGE --all)" >&2
  exit 2
fi

KEY="${KINDLE_KEY:-}"
if [[ -z "$KEY" ]]; then
  for cand in "$HOME/.ssh/id_ed25519_kindle" "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    if [[ -r "$cand" ]]; then KEY="$cand"; break; fi
  done
fi
if [[ -z "$KEY" || ! -r "$KEY" ]]; then
  echo "error: no readable SSH key found (set KINDLE_KEY=/path/to/key)" >&2
  exit 1
fi

PORT="${KINDLE_PORT:-}"
if [[ -z "$PORT" ]]; then
  for p in 2223 2222; do
    if ssh -i "$KEY" -p "$p" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o LogLevel=ERROR "root@$HOST" true >/dev/null 2>&1; then
      PORT="$p"
      break
    fi
  done
  PORT="${PORT:-2222}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$SCRIPT_DIR/results"
mkdir -p "$OUT_DIR"

SSH_OPTS=(-i "$KEY" -p "$PORT" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)

preflight() {
  echo "[*] Preflight check on $HOST:$PORT..."
  local pf
  pf="$(ssh "${SSH_OPTS[@]}" "root@$HOST" '
    bat_status=$(awk -F= "/^POWER_SUPPLY_STATUS=/{print \$2}" /sys/class/power_supply/bd71827_bat/uevent)
    bat_cap=$(awk -F= "/^POWER_SUPPLY_CAPACITY=/{print \$2}" /sys/class/power_supply/bd71827_bat/uevent)
    load1=$(awk "{print \$1}" /proc/loadavg)
    echo "$bat_status $bat_cap $load1"
  ')"
  read -r bat_status bat_cap load1 <<< "$pf"
  echo "    status=$bat_status capacity=${bat_cap}% load1=$load1"

  local fail=0
  if [[ "$bat_status" != "Discharging" ]]; then
    echo "[!] Preflight failed: battery is '$bat_status' (must be Discharging)" >&2
    fail=1
  fi
  if (( bat_cap < 30 || bat_cap > 80 )); then
    echo "[!] Preflight failed: battery ${bat_cap}% outside 30-80% band" >&2
    fail=1
  fi
  if ! python3 -c "import sys; sys.exit(0 if float('$load1') <= 0.60 else 1)"; then
    echo "[!] Preflight failed: 1m loadavg $load1 > 0.60 (device not settled)" >&2
    fail=1
  fi
  if (( fail == 1 && FORCE == 0 )); then
    echo "[!] Aborting (pass --force to override)." >&2
    exit 1
  fi
}

validate_and_save() {
  local tmp_file="$1"
  local submode="$2"
  local harness_file="$3"
  local ts
  ts="$(date +%Y%m%d-%H%M%S)"
  local out_file="$OUT_DIR/${STAGE}-${submode}-${ts}.json"
  local sha
  sha="$(sha256sum "$harness_file" | awk '{print $1}')"

  python3 - "$tmp_file" "$out_file" "$STAGE" "$submode" "$WORKLOAD" "$sha" << 'PYEOF'
import json, sys, os
tmp_file, out_file, stage, submode, workload, sha = sys.argv[1:]
raw = open(tmp_file).read().strip()
if not raw:
    raise SystemExit("[!] Empty JSON output from Kindle")
data = json.loads(raw)
data["meta"] = {
    "stage": stage,
    "mode": submode,
    "workload_mode": workload,
    "harness_sha256": sha,
}
with open(out_file + ".tmp", "w") as f:
    json.dump(data, f, indent=2)
os.replace(out_file + ".tmp", out_file)
print(f"[+] Validated & saved: {out_file}")
PYEOF
  rm -f "$tmp_file"
  echo "$out_file"
}

run_core() {
  local tmp="/tmp/kindle_core_$$.json"
  echo "[*] Pushing kindle_bench.lua..."
  ssh "${SSH_OPTS[@]}" "root@$HOST" 'cat > /tmp/kindle_bench.lua' < "$SCRIPT_DIR/kindle_bench.lua"
  echo "[*] Running core hardware/OS benchmark (~65s)..."
  set +e
  ssh "${SSH_OPTS[@]}" "root@$HOST" "/mnt/us/koreader/luajit /tmp/kindle_bench.lua '$STAGE' '$WORKLOAD'; rc=\$?; rm -f /tmp/kindle_bench.lua; exit \$rc" > "$tmp"
  local rc=$?
  set -e
  if (( rc != 0 )); then
    echo "[!] Remote kindle_bench.lua exited with code $rc" >&2
    head -c 500 "$tmp" >&2 || true
    rm -f "$tmp"
    exit "$rc"
  fi
  local saved
  saved="$(validate_and_save "$tmp" "core" "$SCRIPT_DIR/kindle_bench.lua" | tail -n 1)"
  python3 - "$saved" << 'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
s, c, e, st = d["system"], d["cpu"], d["epdc"], d["storage"]
print(f"\n=== CORE SUMMARY: {d['stage']} ({s['workload_mode']}) ===")
print(f"RAM MemAvailable: {s['mem_available_kb']/1024:.1f} MB | Swap: {s['swap_used_kb']/1024:.1f} MB | Procs: {s['proc_count']} | Upstart: {s['upstart_running']}")
print(f"Gov: {s['governor']} | BusFreq: {s['busfreq']} | EPD temp: {s['epdc_temp_c']}C (bin {s['epdc_temp_index']}) | SoC: {s['soc_temp_mc']/1000:.1f}C")
cb = c["cold_burst_wall_ms"]
ddr = c["ddr_8mb_wall_ms"]
print(f"CPU cold burst (N={cb['n']}): p50={cb['p50']:.1f}ms p95={cb['p95']:.1f}ms sd={cb['stddev']:.1f}ms (preempted={c['preempted_count']}) | sustained={c['sustained_wall_ms']:.1f}ms")
print(f"DDR 8MB burst  (N={ddr['n']}): p50={ddr['p50']:.1f}ms p95={ddr['p95']:.1f}ms sd={ddr['stddev']:.1f}ms")
print("EPDC (p50 / p95 total ms):")
for k in ["A2_300","DU_300","GL16_300","GLR16_300","A2_full","DU_full","GLR16_full","GC16_full"]:
    if k in e["modes"]:
        m = e["modes"][k]["total_ms"]
        sm = e["modes"][k]["send_ms"]
        if m.get("n", 0) > 0:
            print(f"  {k:12s}: send_p50={sm['p50']:5.1f}ms | total_p50={m['p50']:6.1f}ms p95={m['p95']:6.1f}ms sd={m['stddev']:4.1f}ms")
        else:
            print(f"  {k:12s}: ERROR (errors={e['modes'][k]['errors']})")
print(f"EPDC overlap collisions: {e['collision_overlap']['collision_hits']} | p50={e['collision_overlap']['total_ms']['p50']:.1f}ms")
print(f"EPDC PMIC cold(6s)={e['pmic_powerup']['cold_6s_ms']['p50']:.1f}ms vs warm(1.5s)={e['pmic_powerup']['warm_1_5s_ms']['p50']:.1f}ms")
if e["sw_mitigation"]["ms"]["n"] > 0:
    print(f"EPDC sw_mitigation: p50={e['sw_mitigation']['ms']['p50']:.1f}ms")
print("Storage (p50 ms):")
for lbl, grp in [("Seq cold 16MB", st["seq_cold_ms"]), ("Rand 4K 500ops", st["rand4k_500ops_cold_ms"]), ("Sync 64x4K", st["sync_write_64x4k_ms"]), ("Bulk 2MB fsync", st["bulk_write_2mb_fsync_ms"])]:
    parts = [f"{k}={v['p50']:.1f}" for k, v in grp.items() if isinstance(v, dict) and v.get("p50") is not None]
    print(f"  {lbl:15s}: " + " | ".join(parts))
PYEOF
}

run_screen() {
  local tmp="/tmp/kindle_screen_$$.json"
  echo "[*] Pushing bench_screen_events.lua..."
  ssh "${SSH_OPTS[@]}" "root@$HOST" 'cat > /tmp/bench_screen_events.lua' < "$SCRIPT_DIR/bench_screen_events.lua"
  echo "[*] Running reader-agnostic Touch-to-Screen-Event benchmark (~45s; keep reader open on a book!)..."
  set +e
  ssh "${SSH_OPTS[@]}" "root@$HOST" "/mnt/us/koreader/luajit /tmp/bench_screen_events.lua '$STAGE' '$WORKLOAD'; rc=\$?; rm -f /tmp/bench_screen_events.lua; exit \$rc" > "$tmp"
  local rc=$?
  set -e
  if (( rc != 0 )); then
    echo "[!] Remote bench_screen_events.lua exited with code $rc" >&2
    rm -f "$tmp"
    exit "$rc"
  fi
  local saved
  saved="$(validate_and_save "$tmp" "screen" "$SCRIPT_DIR/bench_screen_events.lua" | tail -n 1)"
  python3 - "$saved" << 'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
print(f"\n=== SCREEN EVENTS SUMMARY: {d['stage']} ({d['workload_mode']}) ===")
for k in ["page_turns", "menu_taps", "highlight_drags"]:
    if k in d:
        disp = d[k]["touch_to_dispatch_ms"]
        comp = d[k]["touch_to_complete_ms"]
        dp = f"p50={disp['p50']:.1f}ms p95={disp['p95']:.1f}ms (n={disp['n']})" if disp["n"] else "n=0"
        cp = f"p50={comp['p50']:.1f}ms p95={comp['p95']:.1f}ms (n={comp['n']})" if comp["n"] else "n=0"
        print(f"  {k:16s}: dispatch {dp} | complete {cp}")
PYEOF
}

run_power() {
  local pmode="$1" # wifi_on or wifi_off
  local settle=30
  local dur=$([[ "$pmode" == "wifi_off" ]] && echo 90 || echo 60)
  local rpath="/tmp/bench_power_${pmode}.json"
  local tmp="/tmp/kindle_power_${pmode}_$$.json"

  echo "[*] Pushing bench_power.lua ($pmode: settle=${settle}s, dur=${dur}s)..."
  ssh "${SSH_OPTS[@]}" "root@$HOST" 'cat > /tmp/bench_power.lua' < "$SCRIPT_DIR/bench_power.lua"
  echo "[*] Starting detached power logger and disconnecting SSH..."
  ssh "${SSH_OPTS[@]}" "root@$HOST" "rm -f '$rpath' '${rpath}.tmp'; nohup /mnt/us/koreader/luajit /tmp/bench_power.lua '$pmode' '$rpath' '$settle' '$dur' >/dev/null 2>&1 &"

  local wait_s=$((settle + dur + 10))
  echo "[*] Sleeping ${wait_s}s locally while Kindle samples detached..."
  sleep "$wait_s"

  echo "[*] Reconnecting to fetch $rpath..."
  local tries=0
  while (( tries < 15 )); do
    if ssh "${SSH_OPTS[@]}" "root@$HOST" "[ -f '$rpath' ] && cat '$rpath' && rm -f '$rpath' /tmp/bench_power.lua" > "$tmp" 2>/dev/null; then
      if [[ -s "$tmp" ]]; then break; fi
    fi
    tries=$((tries + 1))
    sleep 3
  done

  if [[ ! -s "$tmp" ]]; then
    echo "[!] Failed to retrieve $rpath after retries" >&2
    rm -f "$tmp"
    exit 1
  fi
  local saved
  saved="$(validate_and_save "$tmp" "power_${pmode}" "$SCRIPT_DIR/bench_power.lua" | tail -n 1)"
  python3 - "$saved" << 'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
print(f"\n=== POWER SUMMARY ({d['mode']}): {d['meta']['stage']} ===")
print(f"Power: p50={d['power_mw']['p50']:.1f}mW (mean={d['power_mw']['mean']:.1f}mW) | Current: p50={d['current_ma']['p50']:.1f}mA | V={d['voltage_mv']['p50']:.0f}mV")
print(f"Wakeups: ctxt={d['ctxt_per_s']:.0f}/s | intr={d['intr_per_s']:.0f}/s | SoC={d['soc_temp_c']['mean']:.1f}C | Frontlight={d['frontlight_raw']}")
PYEOF
}

preflight

case "$MODE" in
  core) run_core ;;
  screen) run_screen ;;
  power_wifi_on) run_power wifi_on ;;
  power_wifi_off) run_power wifi_off ;;
  all)
    run_core
    run_screen
    run_power wifi_on
    run_power wifi_off
    ;;
esac
