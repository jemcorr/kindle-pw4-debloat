# Kindle Paperwhite 4 (`imx6sll-rex`) — Hardware & Firmware Layer Optimization Plan

**Target Hardware & Baseline Snapshot**
- **Device**: Kindle Paperwhite 4 (`amzn,imx6sll-rex`, i.MX6SLL rev 1.1, `HW_OCOTP_CFG3=0x420002` 1.0 GHz bin)
- **Firmware / Kernel**: FW `5.18.1`, `Linux 4.1.15-lab126 #1 SMP PREEMPT armv7l` (`CONFIG_HZ=100`, `CONFIG_PREEMPT=y`, `CONFIG_NO_HZ_IDLE=y`)
- **Security Posture**: Cold-boot HAB fused closed (`HW_OCOTP_CFG5=0x16`), `CONFIG_KEXEC` unset. Post-boot Ring 0 is open: `CONFIG_MODULES=y`, `# CONFIG_MODULE_SIG is not set`, `CONFIG_DEVMEM=y`, `# CONFIG_STRICT_DEVMEM is not set`, unmasked `/proc/kallsyms` (`CONFIG_KALLSYMS_ALL=y`). Note `CONFIG_MODVERSIONS=y` (`vermagic=4.1.15-lab126 SMP preempt mod_unload modversions ARMv7 p2v8`).
- **Key Verified Bottlenecks & Hardware Realities**:
  1. **CPU Governor Stall at Constant Voltage**: Both stock OPPs (`396 MHz`, `996 MHz`) run at identical `1.275V` (`buck1`/`buck2` = `1275000 uV`). Stock `ondemand` (`up_threshold=95`, `sampling_rate=77000` us, `io_is_busy=0`) keeps the CPU at `396 MHz` for **82% of active runtime** (`5494924` vs `1191077` ticks in `time_in_state`), adding up to 77 ms of governor lag while saving zero static leakage power. Meanwhile, `cpuidle` already keeps the idle CPU in `LOW-POWER-IDLE` (`state2`, 700 us exit latency) for **87.3% of total uptime**.
  2. **Storage Misconfiguration & FUSE Stack**: Internal eMMC (`mmcblk1`) is exposed as a virtual block device (`/sys/devices/virtual/block/mmcblk1`) by Amazon's `falconblk` snapshot/fast-boot driver over `usdhc2` (396 MHz). Its request queue defaults to **`rotational=1`**, **`cfq` scheduler**, **`read_ahead_kb=4`**, `add_random=1`, and `iostats=1`. On top of that, `/mnt/us` sits on `fuse.fsp` -> `vfat` (`/mnt/base-us`) -> `/dev/loop/0` -> `mmcblk1p10`.
  3. **EPDC Software Mitigation Tax (~18.5 ms/update)**: Live `dmesg` confirms `mxc_epdc_v2_fb` spends **18.3–18.8 ms of synchronous CPU time** per flagged update between `Algorithm processing needed 1` (`mxc_epdc_pixel_pre_process` / `sw migitation`) and `epdc_working_buffer_update` before hardware LUT dispatch. Panel `ED060KC4` (`1072x1448`, `8bpp`, `stride=1088`, `rotate=3`) runs at `85 Hz` (`11.76 ms/frame`), `epdc_pix=80 MHz`, `epdc_aclk=264 MHz`, `temp_index=9` at 28 C ambient.
  4. **ZRAM & VM Defaults**: `490 MB` RAM with `128 MB` `/dev/zram0` using **`[lzo]` only** (`CONFIG_ZRAM_LZ4_COMPRESS` is unset despite `CONFIG_CRYPTO_LZ4=y`) and `vm.page-cluster=3` (8-page swap readahead).
  5. **Hardware Blocks Ruled In vs. Out**:
     - **PXP (`20f0000.pxp`, 264 MHz, `/dev/pxp_device`)**: Active and already used internally by `mxc_epdc_v2_fb` (~2,200 PXP IRQs matching ~2,192 EPDC IRQs) for rotation/resampling.
     - **Vivante GPU (`Vivante GCCore`)**: **Hardware dead-end.** i.MX6SLL physically omits the Vivante 2D/3D GPU (no DT node under `aips-bus`, no `/dev/galcore`). Do not allocate effort here.
     - **DCP (`20fc000.dcp`)**: Hardware AES/SHA engine (0 IRQs); irrelevant to reading latency.
  6. **Stock Daemon Ownership (`perfd` / `powerd`)**: `perfd` manages `/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor` via `/tmp/perfdFifo` (`enable_perf_mode` / `disable_perf_mode` / `reserve_perf_mode` in `/etc/upstart/perfdfuncs`), and `powerd` calls `util_set_cpufreq_gov` and enforces suspend/battery-temperature/high-suspend-current limits. Any persistent tuning must cooperate with or explicitly account for these daemons.

---

## Phase 0 — Safety Net & Hardware Baselines

Do not modify any runtime knob, script, or partition until all backups are verified on the host workstation and baseline metrics are recorded.

### 0.1 Mandatory Backups (Pull to Host via SSH)

Create a dated backup directory on the host (e.g., `~/kindle-pw4-backup-5.18.1/`) and pull the following over read-only SSH (`root@192.168.100.32:2222`):

| Target on Kindle | Size | Why It Is Critical | Pull Command (Run on Host) |
| --- | --- | --- | --- |
| `/dev/mmcblk1p2` (`wfm`) | 4 MB | FAT12 partition holding factory panel-calibrated waveform (`320_R251_AI2B02_ED060KC4C3_TC`). Irreplaceable per-panel calibration. | `ssh -p 2222 root@192.168.100.32 'dd if=/dev/mmcblk1p2 bs=64k' > mmcblk1p2_wfm.img` |
| `/proc/eink/waveform/data` | ~3.1 MB | Live active waveform buffer currently loaded by `mxc_epdc_v2_fb`. | `ssh -p 2222 root@192.168.100.32 'cat /proc/eink/waveform/data' > live_waveform.bin` |
| `/lib/firmware/imx/epdc/*` | 4.6 MB | Built-in fallback waveforms (`epdc_ED060KC4.fw`, `epdc_default_wfm.fw`). | `ssh -p 2222 root@192.168.100.32 'tar cf - /lib/firmware/imx/epdc' > firmware_epdc.tar` |
| `/dev/mmcblk1p8` (`system`) | 512 MB | Complete `ext3` rootfs image (no dm-verity). Enables byte-exact recovery before Phase 3. | `ssh -p 2222 root@192.168.100.32 'dd if=/dev/mmcblk1p8 bs=1M \| gzip -1' > mmcblk1p8_system.img.gz` |
| Critical rootfs subset | ~15 MB | Fast rollback archive for `/etc/upstart`, `/lib/modules/4.1.15-lab126`, `/usr/bin/perfd`, `/usr/bin/powerd`. | `ssh -p 2222 root@192.168.100.32 'tar czf - /etc/upstart /lib/modules/4.1.15-lab126 /usr/bin/perfd /usr/bin/powerd' > rootfs_critical.tar.gz` |
| `/dev/mmcblk1p1`, `p3`, `p6`, `boot0`, `boot1` | ~38 MB | Kernel (`p1`), device keys (`p3`), miscdata (`p6`), U-Boot bootloaders (`boot0`/`boot1`). Read-only insurance. | `for p in mmcblk1p1 mmcblk1p3 mmcblk1p6 mmcblk1boot0 mmcblk1boot1; do ssh -p 2222 root@192.168.100.32 "dd if=/dev/$p bs=64k" > "${p}.img"; done` |
| Kernel & HW metadata | <5 MB | `/proc/config.gz`, `/proc/kallsyms`, `/proc/gt9xx_config`, `vcom_mv`, waveform headers, OTP fuse snapshot. | Single SSH capture saving `config.gz`, `kallsyms.txt`, `gt9xx_config.bin`, `vcom_mv.txt` (`vcom_steps:122 (2629mV)`), `wfm_meta.txt`, and `ocotp_fuses.txt`. |

**Verification Gate**: Compute and save `sha256sum * > SHA256SUMS` on host. Verify `mmcblk1p2_wfm.img` mounts read-only via `mount -o loop,ro` on host (FAT12) and `gzip -t mmcblk1p8_system.img.gz` succeeds.

### 0.2 Concrete Measurement Protocol (Before & After Every Phase)

Run all measurements in a controlled state: **Airplane mode ON (Wi-Fi off after starting local script, or fixed Wi-Fi state noted explicitly), frontlight fixed at `0` (or `95` for active reading test), unplugged from USB**, and ambient room temperature logged.

1. **CPU & Governor Ramp Latency**:
   - Record `/sys/devices/system/cpu/cpu0/cpufreq/stats/time_in_state` before and after a bursty workload (20 bursts of 30 ms CPU work separated by 500 ms sleep, simulating page turns).
   - Measure wall-clock time per burst and compute `% time spent at 396 MHz vs 996 MHz`.
   - Measure single-thread compute benchmark (e.g., `dd if=/dev/zero bs=1M count=32 | sha256sum` or KOReader page-render script) 5 times, reporting median and p95.
2. **Storage & Filesystem I/O Latency**:
   - Flush caches (`echo 3 > /proc/sys/vm/drop_caches`) between runs.
   - Sequential read: `dd if=<testfile_32MB> of=/dev/null bs=64k` on three paths separately to isolate `falconblk` vs `loop0+vfat` vs `fuse.fsp`:
     - Raw block (`/dev/mmcblk1p8` read-only)
     - Direct ext3 (`/var/local`)
     - Underlying vfat (`/mnt/base-us`) vs FUSE mount (`/mnt/us`)
   - Random 4 KB read latency (e.g., small C/Lua/shell reader opening 500 random 4 KB offsets across a 32 MB file on `/mnt/us` and `/mnt/base-us`) to measure page-fault / SQLite / EPUB zip seek latency.
3. **EPDC Refresh & Pipeline Latency**:
   - **Kernel software-mitigation overhead**: Read `dmesg` deltas between `Algorithm processing needed 1` and `epdc_working_buffer_update` across 10 page turns (stock baseline: **18.3–18.8 ms**).
   - **End-to-end driver refresh time**: Small C microbenchmark calling `ioctl(fb0, MXCFB_SEND_UPDATE, ...)` followed immediately by `ioctl(fb0, MXCFB_WAIT_FOR_UPDATE_COMPLETE, ...)` with `clock_gettime(CLOCK_MONOTONIC)` across modes: `WAVEFORM_MODE_DU`, `GL16`, `GLR16`, `GC16`, `A2` (both partial `300x300` and full `1072x1448`).
   - **Human-visible tap-to-ink latency (optional gold standard)**: 240 fps smartphone video recording finger contact -> first pixel movement -> final ink settle across 5 page turns.
4. **Power Draw & Idle Residency**:
   - Sample `/sys/class/power_supply/bd71827_bat/current_now`, `current_avg`, `voltage_now`, and `charge_now` every 5 s over a 120 s idle window (screen on, no input, Wi-Fi off, backlight 0) and over a 60 s active page-turn loop (1 turn / 2 s).
   - Record `/sys/devices/system/cpu/cpu0/cpuidle/state*/time` before and after idle window to confirm `state2` (`LOW-POWER-IDLE`) residency remains >90% when idle.
   - Overnight standby check (8 h suspend): record `charge_now` delta and verify `dmesg` / `powerd` logs show zero `HighSuspendCurrent` warnings.
5. **Thermal Baseline**:
   - Record `/sys/class/thermal/thermal_zone1/temp` (`imx_thermal_zone`, stock active baseline `~49.4 C`, passive trip `85 C`, critical `105 C`), `/sys/class/thermal/thermal_zone0/temp` (`bd71827_bat`, `~30–31 C`), and `/proc/eink/waveform/temperature` (`EPD(28 C)`).

---

## Phase 1 — 100% Runtime-Reversible (RAM / sysfs Only, Resets on Reboot)

All changes in Phase 1 live exclusively in RAM/sysfs/procfs and evaporate on reboot. Test each subsystem independently against Phase 0 baselines before combining winners.

### 1A. CPU Governor & Frequency Ramp

Because `396 MHz` and `996 MHz` share an identical `1.275V` rail and idle CPUs clock-gate into `LOW-POWER-IDLE`, slow governor ramping wastes latency without reducing voltage leakage.

**Important Conflict Note**: While stock `perfd` is running, `perfd` switches `scaling_governor` between `performance` and `ondemand` on demand. Test Strategy 1 if keeping stock framework/daemons alive; test Strategy 2 & 3 with `perfd` accounted for (e.g., inside KOReader no-framework mode or after `stop perfd`).

| Strategy | Exact Sysfs Paths & Values | Expected Speedup | Battery / Heat Tradeoff | Verification Check |
| --- | --- | --- | --- | --- |
| **1. Tuned `ondemand` (Safe with `perfd`)** | `/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor` = `ondemand`<br>`/sys/devices/system/cpu/cpufreq/ondemand/sampling_rate` = `10000` (down from `77000` us)<br>`/sys/devices/system/cpu/cpufreq/ondemand/up_threshold` = `30` (down from `95`)<br>`/sys/devices/system/cpu/cpufreq/ondemand/io_is_busy` = `1` (up from `0`)<br>`/sys/devices/system/cpu/cpufreq/ondemand/sampling_down_factor` = `2` | Cuts governor ramp delay from up to 77 ms to <=10 ms; eliminates 396 MHz stall during I/O-bound page loads. **~1.8–2.2x faster UI/render bursts.** | Negligible (<2–4% active draw, ~0 mA idle delta because `cpuidle` still enters `state2`). | `time_in_state` shows burst workload executes >85% at `996000`; `state2` idle residency stays >90%. |
| **1b. Lab126 `ondemand/override` Boost** | `/sys/devices/system/cpu/cpufreq/ondemand/override_up_threshold` = `25`<br>`/sys/devices/system/cpu/cpufreq/ondemand/override_delay` = `500`<br>`/sys/devices/system/cpu/cpufreq/ondemand/override_grace_delay` = `500`<br>Write `1` to `/sys/devices/system/cpu/cpufreq/ondemand/override` to force instant 996 MHz boost (`0` to release). | Instantaneous 996 MHz lock on demand without fighting `perfd` governor swaps. | Zero idle penalty once released back to `0`. | `scaling_cur_freq` immediately reads `996000` when `override=1`, drops to `396000` after `override=0`. |
| **2. `interactive` Governor (Best All-Rounder)** | `/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor` = `interactive`<br>Inspect `/sys/devices/system/cpu/cpufreq/interactive/` after switching, then set:<br>`hispeed_freq` = `996000`<br>`go_hispeed_load` = `40`<br>`above_hispeed_delay` = `0`<br>`timer_rate` = `10000`<br>`min_sample_time` = `40000`<br>`io_is_busy` = `1`<br>`boostpulse_duration` = `80000` (if exposed) | Eliminates `ondemand` timer polling lag on wakeup from idle via `cpufreq_interactive_idle_notifier`; supports instant userspace pulse via `boostpulse`. **~2.0–2.4x faster burst response.** | Minimal (+0–5 mA active, ~0 mA idle); finishes bursts faster and returns to `LOW-POWER-IDLE` sooner. | Confirm `scaling_governor` stays `interactive` (not overwritten by `perfd`); verify burst latency matches `performance` within 5%. |
| **3. Active-Session `performance` Lock** | Either `echo performance > /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor` (no-framework) OR `echo "0:$$:reading" > /tmp/perfdFifo` (with `perfd`; release via `1:$$:reading`). | **Zero governor latency (0 ms ramp).** Full 2.5x clock speed from instruction 0 on every touch/page turn. | Measure exact delta! At constant `1.275V`, idle WFI/LOW-POWER-IDLE gates the CPU clock anyway, so idle delta is typically small (5–15 mA), while active bursts use race-to-idle. **Must release before suspend.** | Compare 120 s idle `current_avg` and `imx_thermal_zone` temp vs `ondemand`. If idle delta <10 mA and temp <55 C, `performance` while reading + `ondemand` on idle/suspend is the cleanest winner. |

### 1B. DDR / AHB Bus Frequency Scaling (`soc:busfreq`)

- **Path**: `/sys/devices/soc0/soc/soc:busfreq/enable` (stock: `Bus frequency scaling is enabled`).
- **Experiment**: `echo 0 > /sys/devices/soc0/soc/soc:busfreq/enable` (pins DDR `mmdc_p0_fast` at `396 MHz` and `ahb` at `132 MHz` instead of scaling down to low-bus / 24 MHz audio-bus mode between touches). Revert with `echo 1 > .../enable`.
- **Expected Speedup**: Eliminates ~2–10 ms DDR/bus ramp jitter when waking from idle on page turns, PDF zooms, and EPDC DMA transfers.
- **Battery / Heat Tradeoff**: **Moderate idle penalty** (DDR self-refresh / PLL stay at high-bus speed, typically +15–40 mA while screen is on and idle, and blocks low-power bus states if forgotten during suspend).
- **Verification Check**: Measure tap-to-render p95 latency and 120 s idle `current_avg` with `enable=0` vs `enable=1`. **Gate**: Only promote to Phase 2 (strictly for active-UI bursts or active reading, NEVER during suspend) if latency gain is >=10 ms and idle power cost is acceptable.

### 1C. Storage (`falconblk` eMMC & Loop Block Queues)

Stock `mmcblk1` is misclassified as a spinning disk (`rotational=1`, `cfq`, `read_ahead_kb=4`).

| Exact Sysfs Path | Stock Value | Phase 1 Value(s) to Test | Rationale & Expected Speedup |
| --- | --- | --- | --- |
| `/sys/block/mmcblk1/queue/scheduler` | `cfq` | `noop` (primary), compare vs `deadline` | Flash behind single-queue `falconblk` gains nothing from CFQ seek-sorting; `noop` removes CPU/lock overhead per BIO. **10–30% lower random-read tail latency.** |
| `/sys/block/mmcblk1/queue/rotational` | `1` | `0` | Disables rotational-disk heuristics across block layer and elevator. |
| `/sys/block/mmcblk1/queue/read_ahead_kb` | `4` | Test `64`, `128`, `256` (expect `128` sweet spot) | Stock 4 KB forces single-page fetches on sequential EPUB/PDF/CBZ, font, and squashfs reads. **2x–4x sequential read speedup.** |
| `/sys/block/mmcblk1/queue/add_random` | `1` | `0` | Stops feeding every eMMC IRQ into the kernel entropy pool (cuts IRQ CPU overhead). |
| `/sys/block/mmcblk1/queue/iostats` | `1` | `0` (set `1` only while profiling) | Eliminates per-I/O timestamp accounting overhead. |
| `/sys/block/loop0/queue/read_ahead_kb` | default | `128` (and `loop2`–`loop11` squashfs -> `64`) | `/mnt/base-us` (user books) is mounted via `/dev/loop/0`; tuning only `mmcblk1` misses loop-level readahead. |

- **Battery / Heat Tradeoff**: Zero negative impact; faster I/O reduces active eMMC and CPU time.
- **Verification Check**: Re-run Phase 0 sequential and 4 KB random read benchmarks on `/var/local`, `/mnt/base-us`, and `/mnt/us` (with `drop_caches=3`). Verify no read regression on small random SQLite lookups when moving from `read_ahead_kb=64` to `256`.

### 1D. Memory, `zram0` & VM Tunables

Stock: `490 MB` RAM, `128 MB` `zram0` (LZO only), `page-cluster=3`, `swappiness=60`, `vfs_cache_pressure=100`.

| Exact Path | Stock | Phase 1 Value | Rationale & Expected Speedup |
| --- | --- | --- | --- |
| `/proc/sys/vm/page-cluster` | `3` (8 pages) | `0` (1 page) | ZRAM is in-RAM random access; reading 7 extra compressed pages per fault wastes CPU and thrashes cache. **Direct reduction in swap-in stall latency.** |
| `/proc/sys/vm/vfs_cache_pressure` | `100` | `50` | Keeps dentry/inode caches warm, avoiding repeated costly metadata traversals through `fuse.fsp` -> `vfat` and `squashfs`. |
| `/proc/sys/vm/dirty_background_ratio` | `10` | `5` | Flushes dirty writes earlier in small bursts instead of large eMMC writeback stalls. |
| `/proc/sys/vm/dirty_ratio` | `20` | `15` | Caps synchronous dirty-write blocking. |
| `/proc/sys/vm/swappiness` | `60` | **Mode-dependent**: `80`–`100` (stock framework active) OR `10` (no-framework KOReader) | With stock framework (297 MB used), higher swappiness pushes idle Java/WebKit pages into fast LZO zram, freeing RAM for book page cache. Without framework, RAM is abundant and low swappiness avoids unnecessary LZO CPU overhead. |

- **Battery / Heat Tradeoff**: Neutral to slightly positive (less CPU wasted on speculative 8-page swap readahead and repeated FUSE/VFS lookups).
- **Verification Check**: Monitor `/proc/vmstat` (`pswpin`, `pswpout`, `pgmajfault`) and `/sys/block/zram0/orig_data_size` during heavy PDF/EPUB flipping; confirm zero OOM kills and lower major fault stalls.

### 1E. Display / EPDC Live Runtime Experiments

1. **Ambient-Relative `temperature_override` (Shorter Factory LUTs without Editing Waveforms)**:
   - **Verified Waveform Temperature Bins** (from `/proc/eink/waveform/data` header `0x30..0x3F`):
     `[0: 0 C, 1: 3 C, 2: 6 C, 3: 9 C, 4: 12 C, 5: 15 C, 6: 18 C, 7: 21 C, 8: 24 C, 9: 27 C, 10: 30 C, 11: 33 C, 12: 38 C, 13: 43 C, 14: 48 C]` (max `96 C`).
   - **Path**: `/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/temperature_override` (verify active bin via `cat /proc/eink/waveform/temperature`).
   - **Test Sequence** (at ~28 C ambient / stock `temp_index=9`):
     - Step +1 bin: `echo 31 > .../temperature_override` -> `temp_index=10` (30–32 C)
     - Step +2 bins: `echo 34 > .../temperature_override` -> `temp_index=11` (33–37 C)
     - Step +3 bins: `echo 39 > .../temperature_override` -> `temp_index=12` (38–42 C)
     - **Reset to auto ambient**: `echo 4096 > .../temperature_override` (confirm readback shows `override=(4096 C)`).
   - **Expected Speedup**: **10–30% shorter E-Ink refresh time** (fewer 11.76 ms frames per DU/GL16/GC16 update) at +1 to +2 bins above true ambient.
   - **Visual / Panel Tradeoff**: Pushing 1–2 bins above true ambient is generally safe for reading with minimal contrast softening; pushing >=3 bins (or overriding high when the room is cold <18 C) under-drives microcapsules, causing faded blacks and accumulated ghosting. **Hard rule**: Never use a static override; always compute `min(40, true_epd_temp + delta)` and revert to `4096` on idle/suspend.
   - **Verification Check**: Run Phase 0 `MXCFB_SEND_UPDATE` -> `MXCFB_WAIT_FOR_UPDATE_COMPLETE` benchmark at stock, +1, +2, +3 bins; visually inspect dense text and 16-step grayscale gradient after 20 consecutive partial turns.

2. **`sw migitation` Algorithm Tuning (`/proc/eink/waveform/algo`)**:
   - **Verified Live State**: `sw migitation: scan=10 count=4 thres=49 stren=10 scale=375 width=0 height=0`.
   - **Verified Cost**: **~18.5 ms of synchronous CPU time** per affected EPDC update (`dmesg` timestamps).
   - **Safety Gate Before Writing**: Although `proc_wfm_algo_write` is compiled into `mxc_epdc_v2_fb`, `/proc/eink/waveform/algo` has mode `0444`. Before writing any string blind, inspect `proc_wfm_algo_write` in the Amazon 5.18.1 GPL source (or disassemble the function from `mxc_epdc_v2_fb.ko` on host) to confirm the exact expected input format and bounds check so a malformed write cannot trigger a kernel fault.
   - **Expected Speedup**: Disabling or relaxing `sw migitation` during rapid navigation/page-turns saves **~18.5 ms per update**.
   - **Visual Tradeoff**: Slightly more Regal/edge ghosting between full GC16 flashes (easily mitigated by periodic full refresh in the reader).
   - **Verification Check**: Confirm `dmesg` no longer logs the 18.5 ms gap between `Algorithm processing needed 1` and `epdc_working_buffer_update`, and check text crispness over 20 page turns.

3. **EPDC Debug Flag (`/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc/mxc_epdc_debug`)**:
   - Keep at `0` in normal operation (`printk` spam adds latency). Use strictly during Phase 0/1 profiling to log exact LUT allocations and collisions.

---

## Phase 2 — Persistent & Easily Reversible (`/mnt/us` Scripts & Hooks)

Zero writes to rootfs (`mmcblk1p8` remains `ro`). All persistence lives under `/mnt/us/extensions/hw-tune/` (a KUAL extension + reusable state script `/mnt/us/extensions/hw-tune/hw-tune.sh`), invoked automatically by KOReader's launcher wrapper and/or power-state hooks.

### 2.1 Profile State Machine

Implement a single idempotent shell controller `hw-tune.sh <profile>` with four states:

| State / Trigger | CPU Governor | `soc:busfreq` | Storage (`mmcblk1` + `loop0`) | VM / `zram0` | EPDC (`temperature_override`) |
| --- | --- | --- | --- | --- | --- |
| **`reading-active`**<br>(KOReader starts / `outOfScreenSaver` / `resuming`) | Winner from Phase 1: `performance` via `perfd` (`enable_perf_mode`) or `interactive` (if framework stopped) or tuned `ondemand` | `0` *only if Phase 1 proved >=10 ms gain & acceptable idle mA*; otherwise keep `1` | `noop`, `rotational=0`, `read_ahead_kb=128`, `add_random=0`, `iostats=0`; `loop0` `read_ahead_kb=128` | `page-cluster=0`, `vfs_cache_pressure=50`, `dirty_background_ratio=5`, `dirty_ratio=15`, mode-matched `swappiness` | Dynamic ambient-relative: `min(38, epd_temp + delta)` (only if Phase 1 validated +1/+2 bin quality) |
| **`reading-idle`**<br>(No touch input for 15–30 s while awake) | Drop `perfd` boost / switch to tuned `ondemand` (`sampling_rate=10000`, `up_threshold=30`, `io_is_busy=1`) or `interactive` | `1` (enabled) | Keep tuned (zero idle power cost) | Keep tuned | Keep or reset to `4096` |
| **`suspend`**<br>(`goingToScreenSaver` / `suspending` / KOReader sleep) | Release `perfd` lease (`disable_perf_mode`) / ensure `ondemand` | **`1` (MANDATORY)** | Keep tuned | Keep tuned | **`4096` (MANDATORY ambient reset)** |
| **`revert`**<br>(KOReader exit / KUAL "Stock Defaults" button) | Release `perfd` lease, restore stock `ondemand` (`sampling_rate=77000`, `up_threshold=95`, `io_is_busy=0`) | `1` | `cfq`, `rotational=1`, `read_ahead_kb=4`, `add_random=1`, `iostats=1` | `page-cluster=3`, `vfs_cache_pressure=100`, `swappiness=60`, `dirty_*` stock | `4096` |

### 2.2 Integration & Event Wiring

- **KOReader Integration**: Wrap `/mnt/us/koreader/koreader.sh` (or use KOReader's `before_suspend` / `after_resume` / exit hooks via the Software Layer) to call `hw-tune.sh reading-active` on launch/resume, `hw-tune.sh suspend` before suspend, and `hw-tune.sh revert` on exit.
- **Stock Framework / `powerd` Event Watcher (Optional Lightweight Daemon)**: When running alongside stock Amazon UI, a single `lipc-wait-event` loop listening to `com.lab126.powerd` (`goingToScreenSaver`, `outOfScreenSaver`, `suspending`, `resuming`) triggers state transitions with near-zero CPU wakeups (blocking on LIPC IPC, no polling).
- **KUAL Menu**: Expose one-tap toggles in `/mnt/us/extensions/hw-tune/menu.json`: `Apply Balanced`, `Apply Max`, `Revert Stock`, `Print Live Telemetry`.
- **Rollback**: Delete `/mnt/us/extensions/hw-tune/` (or tap `Revert Stock` + reboot). Nothing in `/etc`, `/lib`, or rootfs is touched.

---

## Phase 3 — Persistent Rootfs & Custom Kernel Modules (`unsigned .ko` / `mntroot rw`)

Only enter Phase 3 after Phase 1 & 2 baselines are captured and you want sub-millisecond kernel-level responsiveness that userspace scripts cannot reach.

### 3.1 Build Requirements & `CONFIG_MODVERSIONS` Compliance

1. **Kernel Source**: Obtain Amazon's official GPL source archive for Kindle Paperwhite 4 (`PW4` / `rex`) firmware `5.18.1` (`4.1.15-lab126`).
2. **Cross-Toolchain**: `arm-linux-gnueabihf-gcc` (ARMv7 hard-float EABI; use a Linux 4.1-compatible GCC version such as GCC 4.9–8 inside a clean container/chroot so old inline-asm and `-Werror` rules build without patching).
3. **Exact Kernel Config**: Copy Phase 0's `/proc/config.gz` -> `.config` in the kernel source tree. Confirm `CONFIG_LOCALVERSION="-lab126"` and `vermagic` string matches `4.1.15-lab126 SMP preempt mod_unload modversions ARMv7 p2v8`.
4. **Solving `CONFIG_MODVERSIONS=y`**:
   - Because `CONFIG_MODULE_FORCE_LOAD` is NOT enabled, every kernel symbol imported by a custom `.ko` must match the live kernel's exact CRC.
   - Build `vmlinux` and `modules` once from the exact `.config` to generate `Module.symvers`.
   - **Pre-load CRC Verification**: Extract `__versions` from the stock `/lib/modules/4.1.15-lab126/kernel/drivers/video/fbdev/mxc/mxc_epdc_v2_fb.ko` (`readelf -x __versions` or `modprobe --dump-modversions`) and verify overlapping symbols (e.g., `module_layout`, `printk`, `__kmalloc`, `devm_kmalloc`) match our generated `Module.symvers` 100%. If any CRC differs due to toolchain/header drift, extract the exact live CRC table from kernel memory (`__start___ksymtab` / `__start___kcrctab` via read-only `/dev/mem` + `/proc/kallsyms`) to construct a guaranteed-exact `Module.symvers`.

### 3.2 Kernel Module Work Packages (Ranked by ROI vs. Risk)

#### Package 3A: `kindle_input_boost.ko` — Kernel Touch-to-996 MHz + BusFreq Boost *(Highest ROI, Lowest Risk)*
- **Mechanism**: Standalone out-of-tree `.ko` (loaded from `/mnt/us/modules/` — **zero rootfs modification required**).
  - Registers a lightweight `struct input_handler` matching `goodix-ts` (`event2`) and `snvs-powerkey`/`rex_hall`.
  - On `BTN_TOUCH` press (`EV_KEY` / `ABS_MT_TRACKING_ID`), immediately invokes the live exported kernel symbols:
    - `cpufreq_override` (verified in `/proc/kallsyms` at `0x8051df88` from `CONFIG_CPU_FREQ_OVERRIDE_LAB126=y`) or `cpufreq_update_policy` -> instant `996 MHz` boost in **<0.2 ms** from touch IRQ.
    - Optionally calls `request_bus_freq(BUS_FREQ_HIGH)` on touch and schedules a `delayed_work` / `timer_list` (e.g., 400 ms, tunable via `/sys/module/kindle_input_boost/parameters/boost_ms`) to call `release_bus_freq(BUS_FREQ_HIGH)`.
- **Expected Gain**: Eliminates 100% of CPU and DDR ramp latency on first touch without keeping `performance` or `busfreq=0` pinned while reading a static page. **Best possible latency-per-mWh architecture.**
- **Rollback**: `rmmod kindle_input_boost` (or reboot if loaded from `/mnt/us`).

#### Package 3B: Custom `mxc_epdc_v2_fb.ko` — EPDC Pipeline, Collision & PMIC Keep-Warm Tuning
- **Advantage**: `mxc_epdc_v2_fb` is already a loadable `.ko` (`109 KB`). Test strictly in RAM first: stop X/framework (releasing `Used by 4`), `rmmod mxc_epdc_v2_fb`, `insmod /mnt/us/modules/mxc_epdc_v2_fb.ko`.
- **Targeted Driver Improvements**:
  1. **Clean `sw migitation` Bypass Control**: Expose a sysfs switch (or update flag honor) in `mxc_epdc_pixel_pre_process` to skip the ~18.5 ms CPU pass cleanly on fast UI/DU/A2 or opted-in page turns, while keeping it available for high-contrast reading when wanted.
  2. **Collision Retry Quantization Fix (`CONFIG_HZ=100` -> `hrtimer`)**: Because the stock kernel runs at `HZ=100` (10 ms jiffy), timer-based collision retries and workqueue deferrals inside `epdc_process_update` / `mxc_epdc_fb_flush_updates` quantize waits to 10 ms multiples. Switching collision re-dispatch to a 1–2 ms `hrtimer` eliminates up to 10–20 ms of dead air on rapid sequential updates (typing, scrolling, fast page turns).
  3. **FP9929 E-Ink PMIC Keep-Warm Window (`pwrdown_delay`)**: Expose/tune the `epdc_powerdown` idle delay (e.g., `2000–5000 ms` during active reading, `0 ms` on suspend). Keeping VPOS/VNEG rails warm across rapid consecutive page flips skips the ~15–30 ms `epdc_powerup` regulator ramp penalty on every turn while still powering rails completely off during static reading/idle.
  4. **Telemetry Sysfs**: Export per-update counters (LUT active time, PXP time, sw-mitigation time, collision count) for exact verification.
- **Safety Constraint**: **NEVER leave FP9929 rails energized indefinitely** (`pwrdown_delay` must stay bounded <=5 s and force-powerdown on `mxc_epdc_fb_suspend`) to prevent panel DC stress and battery drain.

#### Package 3C: Touchscreen (`gt9xx-ts.ko`) Interrupt & Report-Rate Tuning
- **Current Driver**: Loadable `/lib/modules/4.1.15-lab126/kernel/drivers/input/touchscreen/gt9xx-ts.ko`, edge IRQ (`gpio-mxc 3`) scheduling `goodix_ts_work_func` + periodic `gtp_esd_check_work`, with register table exposed at `/proc/gt9xx_config`.
- **Targeted Improvements**:
  1. Replace standard workqueue dispatch in `goodix_ts_irq_handler` with a high-priority threaded IRQ (`IRQF_ONESHOT`) to reduce touch-to-`evdev` scheduling jitter during heavy rendering.
  2. Read and decode `/proc/gt9xx_config` (backed up in Phase 0) to check the Goodix `Refresh_Rate` register (`0x8056`, period = `5 + N` ms) and touch-filter debounce bytes. If stock period is >5 ms (e.g., 10–15 ms), lowering it toward 5 ms (~150–200 Hz report rate) shaves 5–10 ms off initial tap detection. Always recompute the Goodix config checksum byte before testing.
- **Risk**: Bad `gt9xx_config` checksum or invalid register values disable touch until module reload/reboot. Always test with active SSH session open.

#### Package 3D: PXP (`20f0000.pxp`) Utilization Assessment
- `mxc_epdc_v2_fb` already offloads framebuffer rotation (`rotate=3`) and format conversion to PXP (`pxp_legacy_process_resample` / `pxp-dmaengine`).
- Additional userspace offload via `/dev/pxp_device` is viable **only** for heavy full-screen 2D image scaling/dithering (scanned PDFs / manga in KOReader) where software scaling exceeds ~15 ms; small UI blits are faster on ARMv7 NEON due to DMA/ioctl setup overhead and PXP lock contention with EPDC updates. Treat as an optional Software Layer optimization, not a Phase 3 blocker.

### 3.3 Phase 3 Deployment & Anti-Brick Rollback Protocol

1. **RAM-Only Soak First**: Load every custom `.ko` from `/mnt/us/modules/` manually via SSH for at least several days of real reading + suspend/resume cycles before touching rootfs. A kernel panic recovers cleanly with a 40-second power-button hard reset.
2. **Rootfs Persistence Safety (`mntroot rw`)**:
   - Prefer loading extra modules (`kindle_input_boost.ko`) via an early `/mnt/us` hook rather than modifying rootfs at all.
   - If replacing `/lib/modules/4.1.15-lab126/kernel/drivers/video/fbdev/mxc/mxc_epdc_v2_fb.ko` or `gt9xx-ts.ko` on `mmcblk1p8`:
     1. Preserve `.stock` originals alongside (`mxc_epdc_v2_fb.ko.stock`).
     2. Gate loading with a **fail-safe boot sentinel** on `/mnt/us`: before loading custom `.ko`, touch `/mnt/us/.mod_boot_pending`; clear it 60 seconds after successful boot. If `.mod_boot_pending` already exists on boot (or `/mnt/us/DISABLE_CUSTOM_MODS` exists), automatically load `.stock` instead.
     3. Remount `mntroot ro` immediately after any rootfs edit.
     4. Never modify `mmcblk1p1`, `mmcblk1p2`, `mmcblk1p3`, or `mmcblk1boot0/1`.

---

## Phase 4 — Gated High-Risk / Irreversible-Adjacent Frontier

Each item below carries real hardware, data-integrity, or severe maintenance risk. **Do not start any Phase 4 item unless Phases 1–3 are measured and its explicit Go/No-Go gate is satisfied.**

### 4A. Custom Waveform (`.wbf`/`.wrf`) Frame-Count Shortening
- **Mechanism**: Panel `ED060KC4` runs at 85 Hz (`11.76 ms/frame`). Stock waveforms typically spend ~10–14 frames on DU (~120–165 ms) and ~22–38 frames on GC16/GL16 (~260–450 ms). Trimming redundant hold/settle phases or adding a dedicated 4–6 frame (~50–70 ms) ultra-fast monochrome mode directly lowers the physical glass latency floor.
- **What Could Break**:
  - **Permanent panel damage via DC imbalance**: E-Ink microcapsules require net-zero DC charge integration ($\sum V_i \Delta t_i \approx 0$) over closed black-white-black transitions. Unbalanced waveforms polarize the electrophoretic medium, causing irreversible burn-in, stuck pixels, or permanent contrast loss over weeks/months.
  - Overwriting `mmcblk1p2` without verified backups destroys factory panel-specific calibration.
- **Go/No-Go Gate**:
  1. Phase 0 `mmcblk1p2_wfm.img` + `vcom_mv` backups verified on host.
  2. **NEVER flash `mmcblk1p2`**. Load custom waveforms strictly via `mxc_epdc_v2_fb` module parameter (`waveform=...`) or RAM/rootfs firmware override so rebooting restores stock immediately.
  3. Automated waveform validator verifies zero net DC bias across closed pixel transition cycles for every edited mode and temperature bin.
- **Verdict**: **CONDITIONAL GO (RAM/module-loaded only, DC-balanced)** — Once CPU/IO/sw-mitigation bottlenecks are gone, waveform frame count is the single largest remaining contributor to real-world page-turn time (~150–350 ms). Justified *only* with strict DC-balance verification and without touching `mmcblk1p2`.

### 4B. `epdc_pix` Clock Overclocking (Past 80 MHz / 85 Hz)
- **Mechanism**: Raise `epdc_pix` (`pll3_pfd2_508m` / `epdc_podf`, currently `320 / 4 = 80 MHz` -> `85 Hz`) to ~95–106 MHz (~100–113 Hz) via CCM clock config in custom `mxc_epdc_v2_fb.ko` to shrink frame duration from 11.76 ms to ~9–10 ms across all modes.
- **What Could Break**:
  - Source/gate COF driver timing violations on `ED060KC4` (tearing, horizontal bars, display lockup).
  - Shortened pulse widths reduce total energy per frame, causing under-driven particles, faded contrast, and heavy ghosting (requiring more frequent full flashes, negating the gain).
  - Elevated switching load on `fp9929` E-Ink PMIC charge pumps.
- **Go/No-Go Gate**: Only test if Phase 1 `temperature_override` and Phase 4A fail to meet targets; step clock by <=5% increments in RAM only, abort permanently at first visual artifact or contrast drop.
- **Verdict**: **NO-GO for daily driver** — ~15% theoretical speedup with high contrast/stability risk; DC-balanced waveform tuning (4A) and +1/+2 bin `temperature_override` (1E) deliver comparable gains inside the panel's rated 85 Hz electrical timing.

### 4C. `PLL_ARM` Overclocking Past 996 MHz (`bd71827` Voltage & Thermal Limits)
- **Mechanism**: `HW_OCOTP_CFG3=0x420002` bins this i.MX6SLL at 1.0 GHz (`996 MHz` @ `1.275V`). `CCM_ANALOG_PLL_ARM` (`DIV_SELECT`, 12 MHz steps) can be raised via an LKM (`1080`, `1152`, `1200 MHz`) with `bd71827` `buck1`/`buck2` voltage adjustments.
- **What Could Break**:
  - Instant lockup/panic (recoverable via 40 s reset if RAM-only), or **silent L1/L2/RAM bitflips corrupting `mmcblk1p9` (`/var/local`) or `mmcblk1p10` (`userdata`)**.
  - Thermal throttling or forced shutdown: the sealed waterproof PW4 already idles/runs light loads at `~49.4 C` (passive trip `85 C`, critical `105 C`), and `powerd` enforces hard battery-temperature force-suspend limits.
  - Silicon degradation if `VDD_ARM_IN` exceeds i.MX6SLL operating max (`~1.375V`; never rely on `bd71827`'s `2.0V` regulator ceiling!).
- **Go/No-Go Gate**:
  1. RAM-only LKM test with `userdata` unmounted/read-only during stability search.
  2. Hard limits: `buck1`/`buck2` **<= `1.35V`** (ideally **stock `1.275V` only**, zero overvolt), SoC temp **<= `75 C`**, battery temp **<= `42 C`**.
  3. Must pass 30+ minutes of sustained CPU + memory integrity verification (e.g., repeated `sha256` verification over RAM buffers) with zero errors.
- **Verdict**: **NO-GO for general use (marginal)** — Going from `996 MHz` to `~1.15–1.20 GHz` (+15–20% CPU) saves only ~5–15 ms on typical EPUB page turns (buried under the 150–350 ms E-Ink refresh floor). Compare against Phase 1's **2.5x jump** from 396 MHz -> 996 MHz with zero silicon risk. Only consider stock-voltage (`1.275V`) headroom testing if heavy scanned-PDF rendering in KOReader remains CPU-bound after Phases 1–3.

### 4D. `kexec`-via-LKM Custom Kernel (Post-Boot HAB Bypass)
- **Mechanism**: Load an unsigned ARMv7 LKM that quiesces devices/MMU/caches and soft-boots a newer custom `zImage` + DTB from RAM (bypassing fused HAB `0x16` and absent `CONFIG_KEXEC`).
- **What Could Break**:
  - **EPDC PMIC hang hazard**: If `fp9929` is not cleanly powered down (`epdc_powerdown`) before the kexec jump and the new kernel hangs, DC high-voltage rails can stay biased on the E-Ink panel until battery drain/hard reset.
  - Massive driver-porting burden: proprietary `falconblk`, Lab126 `mxc_epdc_v2_fb` (Regal/ACD/waveform loader), `bd71827` fuel-gauge/RTC/powerd integration, `bcmdhd` Wi-Fi, and `gt9xx` touch must all be forward-ported or replaced.
  - Every cold boot pays a double-boot penalty (+3–8 s).
- **Go/No-Go Gate**: Only pursue if a specific workload strictly requires a newer kernel subsystem (e.g., `zstd`/`lz4` zram, `f2fs`, `HZ=300`) that Phase 1–3 benchmarks prove is a primary bottleneck; must enforce explicit `epdc_powerdown` before jump and never write `mmcblk1p1`.
- **Verdict**: **NO-GO for snappiness** — Huge complexity and regression surface for single-digit percent gains over tuned `4.1.15-lab126` + targeted `.ko` modules.

---

## Handoff Contracts with the Software & Interface Layer

The Software/Interface Layer Plan should design directly against these verified hardware/firmware contracts:

1. **Performance Profile Hook Contract**:
   - Software layer calls `/mnt/us/extensions/hw-tune/hw-tune.sh <reading-active|reading-idle|suspend|revert>` on reader launch, idle timeout, pre-suspend, post-resume, and exit.
   - **Framework-Alive vs. Framework-Stopped Contract**:
     - If stock Amazon framework (`perfd`, `powerd`, `kppmainapp`, Xorg) remains running, the software layer must coordinate CPU boosts through `perfd` (`/tmp/perfdFifo`) or rely on tuned `ondemand` + Phase 3A `kindle_input_boost.ko`, and must budget for ~300 MB baseline RAM usage (`vm.swappiness=80–100`).
     - If the software layer stops the framework (e.g., KOReader `--framework_stop`), it unlocks ~250+ MB RAM (`vm.swappiness=10`), removes `perfd` governor contention, and frees `/mnt/kfxcache` (256 MB tmpfs). **Warning**: Stopping `powerd` removes automatic suspend, battery-temp protection, and frontlight control — keep `powerd` running (or replicate its `bd71827` suspend/thermal handling explicitly).
2. **Display & EPDC Rendering Contract**:
   - Geometry: `1072x1448`, `8bpp`, `stride=1088`, `rotate=3`, `85 Hz` (`11.76 ms/frame`).
   - **Physical Refresh Floor**: Even with zero CPU lag, E-Ink glass takes ~120–160 ms (DU/A2) and ~250–380 ms (GL16/GC16), plus ~18.5 ms kernel CPU time whenever `sw migitation` runs (until disabled/bypassed).
   - **Software Design Imperatives**:
     - Use `A2`/`DU` for interactive UI feedback (menus, keyboard, panning, highlights), `GL16`/`GLR16`/`REAGL` for text page turns, and `GC16` sparingly (images / periodic anti-ghosting every N turns).
     - Coalesce dirty rectangles and avoid firing overlapping partial updates back-to-back (triggers EPDC LUT collisions quantized to `CONFIG_HZ=100` = 10 ms stalls until Phase 3B).
     - Pre-render the next page (`N+1`) asynchronously immediately *after* the current page's EPDC update completes (riding the idle gap before `reading-idle` drops clocks).
   - **No GPU / Shared PXP**: Do not target OpenGL/EGL/Vivante (`Vivante GCCore` has no silicon on i.MX6SLL). Assume PXP (`20f0000.pxp`) is owned by `mxc_epdc_v2_fb` for rotation/blitting; optimize CPU rendering for ARMv7 NEON.
3. **Storage & I/O Path Contract**:
   - `/mnt/us` traverses `fuse.fsp` -> `vfat` (`/mnt/base-us`) -> `loop0` -> `falconblk` (`mmcblk1p10`). Avoid chatty small random writes, `fsync`-heavy SQLite journals, or thumbnail churn on `/mnt/us`.
   - Place ephemeral render/font caches in tmpfs (`/tmp`, 64 MB; or `/mnt/kfxcache`, 256 MB when stock framework is stopped) and small persistent hot metadata/SQLite DBs (with `WAL` mode) on `/var/local` (direct `ext3` on `mmcblk1p9`, 256 MB) or batch writes to `/mnt/us` only on idle/close.
   - Read-heavy book assets on `/mnt/base-us` bypass `fuse.fsp` overhead if read-only access is safe (respecting USB mass-storage export locks when plugged into a host PC).
4. **Input & Power/Suspend Contract**:
   - Input devices: Touch = `/dev/input/event2` (`goodix-ts`, edge IRQ); Power button = `event0`/`event1`; Magnetic cover = `rex_hall` (`gpio-mxc 14`).
   - Hardware layer guarantees `soc:busfreq` returns to `1`, `temperature_override` resets to `4096`, and CPU returns to `ondemand`/`LOW-POWER-IDLE` on `suspend`, provided the software layer reliably signals `suspend` before sleeping (preventing `powerd` `HighSuspendCurrent` battery drain).
