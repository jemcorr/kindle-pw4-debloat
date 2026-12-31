# Master Tracks & Benchmark Plan — Kindle Paperwhite 4 (`imx6sll-rex`)

This plan sits above [01-hardware-firmware-plan.md](./01-hardware-firmware-plan.md) and [02-software-interface-plan.md](./02-software-interface-plan.md). Its purpose is to **freeze the complete lever inventory and benchmark protocol before mutating the Kindle**, so our **Stock → Safe → Dangerous** comparisons are clean, repeatable, and publishable as an agent-operable repo (e.g. `kindle-pw4-debloat`).

---

## 1. Pre-Benchmark Completeness Audit (Things Still to Verify Read-Only)

Before freezing Stock, run one last read-only audit on the Kindle for any unmapped levers so nothing is discovered *after* crossing into the Dangerous track:

1. **Cgroups & Process Priority**: Check `/proc/<koreader_pid>/cgroup`, `/sys/fs/cgroup/`, and `nice`/`ionice` defaults. (Is Amazon throttling `reader.lua` or I/O in a cgroup? Can `renice -n -10` / `ionice -c 1` improve responsiveness safely?)
2. **`/mnt/us` (FUSE `fsp`) vs `/mnt/base-us` (`vfat`) overhead**: Measure direct read/write latency on `/mnt/us` vs `/mnt/base-us` vs `/tmp` (tmpfs). Can KOReader's hot cache/SQLite live on tmpfs or `/var/local` (ext4/ext3) instead of traversing `fuse.fsp -> vfat -> loop0`?
3. **Kernel `sysctl` / Scheduler tunables**: Dump current `vm.*` (`swappiness`, `dirty_ratio`, `dirty_background_ratio`, `page-cluster`, `vfs_cache_pressure`) and `kernel.sched_*` values.
4. **Wi-Fi (`bcmdhd`) & Bluetooth (`btfd`) power draw**: Check idle mA with Wi-Fi on vs off, and whether `bcmdhd` PM/DTIM knobs exist.
5. **Frontlight (`lm3695`) & Wake latency**: Check if wake-from-sleep has artificial fade/delay timers.
6. **Waveform modes in `/proc/eink/waveform/data`**: Confirm exact frame counts (at 85 Hz = 11.76 ms/frame) for `DU`, `A2`, `GLR16`, `GC16` across temperature bins.

---

## 2. Two-Track Boundary (Safe vs. Dangerous)

### Track A — Safe / Reversible (Phases 0–2)
*Zero rootfs writes, zero custom kernel modules, zero partition flashing. Fully reversible by rebooting (Phase 1) or deleting/reverting files in `/mnt/us` (Phase 2).*

- **Phase 0 (Safety Net):** SSH pubkey lockdown (`:2222`), off-device backups (`mmcblk1p1/p2/p3/p6/p8`, `boot0/1`, `config.gz`, `kallsyms`, `vcom_mv`, KOReader settings), remove 248 MB `cvm_*.core` dumps, create `/mnt/us/WIFI_NO_NET_PROBE`.
- **Phase 1 (RAM-only A/B experiments):**
  - CPU governor: `interactive` vs tuned `ondemand` (`up_threshold=35`, `sampling_rate=10000`, `io_is_busy=1`) vs `performance` (`996 MHz`)
  - Block queue: `mmcblk1` → `noop`, `rotational=0`, `read_ahead_kb=128`, `add_random=0`, `iostats=0`; `loop0` → `read_ahead_kb=128`
  - VM/ZRAM: `vm.page-cluster=0`, `vm.vfs_cache_pressure=50`, `vm.swappiness` A/B
  - Process priority: `renice` / `ionice` on `reader.lua`
  - `soc:busfreq=0` (active-only A/B, gated on mA draw)
  - Live EPDC knobs: `temperature_override` (+1/+2 temp bin), `/proc/eink/waveform/algo` (`sw migitation`) A/B
  - Software: `--framework_stop` + live-stop of safe leaf daemons
- **Phase 2 (Persistent `/mnt/us` only):**
  - `hw-tune.sh` state machine (active boost on reading, full revert on idle/suspend)
  - Default KOReader launch to `--framework_stop`
  - Deep KOReader tuning: disable double-tap delay on page-turn zones (~250–300 ms win), tune REAGL full-refresh cadence, disable `cre_header_auto_refresh`, trim ~20 unused plugins, bump CREngine cache, `auto_restore_wifi = false`, optional tmpfs/fast cache path
  - Wireless workflow: key-only SSH + `scp`/static ARMv7 `rsync` + OPDS/WebDAV/LocalSend
  - Optional zero-idle-overhead plugins (`assistant.koplugin`, Tuya HTTP webhook)

### Track B — Dangerous / High-Risk (Phases 3–4)
*Touches `/dev/mmcblk1p8` (`mntroot rw`), loads unsigned Ring-0 `.ko` modules, or alters EPDC waveforms/clocks. Gated behind Track A completion + verified boot-level recovery SSH (`:2223`) + auto-rollback dead-man's switch.*

- **Phase 3 (Rootfs Debloat + Custom `.ko` Modules):**
  - Boot-level recovery Dropbear (`:2223` on `started wifid`) + `debloat-guard.conf` auto-rollback
  - Upstart `.override` (`manual`) disables for verified leaf telemetry/cloud/audio/TTS/store daemons (strictly preserving `demd`, `dynconfig`, `contentpackd`, `cmd`, `powerd`, `wifid*`) + `/etc/hosts` telemetry sinkhole
  - Custom unsigned `.ko` modules (built against Amazon 5.18.1 GPL source + exact `CONFIG_MODVERSIONS` CRCs):
    1. `kindle_input_boost.ko` (<0.2 ms `goodix-ts` → `cpufreq_override` + timed `BUS_FREQ_HIGH`)
    2. Modded `mxc_epdc_v2_fb.ko` (bypass `18.5 ms` `sw migitation` tax, `hrtimer` collision retries removing 10 ms `CONFIG_HZ=100` jitter, bounded `fp9929` keep-warm)
    3. `gt9xx-ts.ko` (threaded IRQ + verified report-rate tuning)
- **Phase 4 (Irreversible-Adjacent Frontier — Individually Gated):**
  - RAM-loaded DC-balanced custom `.wrf` waveform (never flash `mmcblk1p2` directly)
  - Optional extreme experiments (`epdc_pix` OC, `PLL_ARM` >996 MHz, `Xorg`/`lab126_gui` boot bypass) — each requires explicit Go/No-Go sign-off after Phase 3 numbers are in.

---

## 3. Standardized Benchmark Suite (`bench/`)

Every run executes under **fixed, controlled conditions**:
- Battery unplugged, 30–80% SoC, ambient temp recorded (`thermal_zone0`, `thermal_zone1`, `EPD temp`)
- Frontlight fixed at `95/2047` (or `0` for dark baseline), same test EPUB + same heavy PDF in `/mnt/us/bench/`
- Output saved as timestamped JSON in `bench/results/<stage>-<timestamp>.json` (e.g., `00-stock`, `01-phase1-ram`, `02-safe-final`, `03-phase3-dangerous`, `04-phase4-frontier`)

### Metrics Measured (Automated Script + Reproducible Workload)

| Category | Metric | How Measured |
| --- | --- | --- |
| **CPU / Scheduler** | Single-thread burst latency & throughput; 396→996 MHz ramp lag | Small deterministic C/Lua CPU micro-benchmark + `time_in_state` delta before/after |
| **Storage I/O** | Seq read, random 4K read, FUSE vs raw `vfat` vs `tmpfs` latency | `dd` / Lua/Python file-read benchmark on `/mnt/us`, `/mnt/base-us`, `/tmp` (with `drop_caches` for cold reads) |
| **EPDC / Display** | Raw `MXCFB_SEND_UPDATE` dispatch-to-complete latency (ms) for `A2`, `DU`, `GLR16`, `GC16` + `sw migitation` time | Tiny C/Lua ioctl harness + `mxc_epdc_debug` timing from `dmesg` |
| **Real Reading UX** | 20-page EPUB turn time (avg/p95 ms), heavy PDF zoom/page turn, KOReader cold launch time, book cold-open time | Scripted KOReader / input event (`evemu`/raw `/dev/input/event2` synthetic taps) + KOReader debug timestamps |
| **Memory** | `MemAvailable` / used RSS / `zram0` swap used / running process count | `/proc/meminfo`, `free -m`, `ps`, `initctl list` |
| **Power & Thermals** | Active reading draw (mA), Wi-Fi-on idle draw (mA), Wi-Fi-off idle draw (mA), overnight sleep drain (% & RTC wakeup count), SoC temp (°C) | 60 s sampled `bd71827_bat` `CURRENT_NOW`/`CURRENT_AVG`, `thermal_zone1`, overnight `dmesg` RTC log |
| **Visual Quality** | Ghosting / contrast sanity check after fast modes | Visual inspection / phone photo at fixed test page (text + grayscale gradient) |

---

## 4. Execution Sequence

1. Run the **Pre-Benchmark Completeness Audit** (read-only, ~10 seconds) and fold any newly found levers into Track A or Track B.
2. Execute **Phase 0** (backups + SSH pubkey lockdown + crash-dump cleanup) — note: capture Stock RAM/process/disk snapshot *before* deleting anything if we want pure-stock numbers, then run the **Stock Benchmark (`00-stock`)**.
3. Build & run **Track A (Phase 1 → Phase 2)**, benchmarking after Phase 1 and after Phase 2 (**`02-safe-final`**).
4. Review Stock vs. Safe numbers; confirm zero missed safe levers.
5. Gate check → Execute **Track B (Phase 3 → optional Phase 4)**, benchmarking each step (**`03-phase3-dangerous`**, **`04-phase4-frontier`**).
6. Package final repo (`README.md`, `AGENTS.md` / agent instructions for other PW4 owners, scripts, and benchmark comparison tables).
