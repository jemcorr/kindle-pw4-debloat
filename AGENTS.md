# Agent Instructions — `kindle-pw4-debloat`

Operational runbook for AI coding agents benchmarking and optimizing a **Kindle Paperwhite 4 (`amzn,imx6sll-rex`, Firmware `5.18.x`, Linux `4.1.15-lab126`)**. Follow every gate in order. Do not skip verification steps or mix tracks before recording baselines.

---

## 1. Hard Safety Gates (Stop Immediately on Failure)

### Gate 1 — Hardware & Firmware Verification (Read-Only)
Run the host-side preflight script before touching the device:

```bash
./scripts/verify_device.sh <kindle-ip>
```

Proceed only if all required checks pass:
- **Board:** `/proc/device-tree/compatible` contains `amzn,imx6sll-rex`. Stop on any other Kindle model; sysfs paths, EPDC bins, and Upstart jobs differ.
- **Kernel:** `4.1.15-lab126` (`CONFIG_MODULES=y`, `# CONFIG_MODULE_SIG is not set`, `CONFIG_DEVMEM=y`). Cold boot is HAB-fused closed (`HW_OCOTP_CFG5=0x16`, `CONFIG_KEXEC` off); never flash bootloader or kernel partitions.
- **Firmware:** `5.18.x` (verified on `5.18.1`). Confirm `renameotabin` has disabled `/usr/bin/otaupd` and `/usr/bin/otav3` so silent Amazon OTAs cannot break the jailbreak or overwrite `/etc/upstart`.
- **Upstart `0.6.6` trap:** PW4 runs **Upstart `0.6.6`**, which **silently ignores `*.override` files** (`manual` overrides do nothing). Persistent job disables in Track B MUST move `<job>.conf` from `/etc/upstart/` into `/etc/upstart.disabled/`.
- **Filesystem headroom:** `/dev/root` (`/dev/mmcblk1p8`, `ext3`, no `dm-verity`) has only **~30 MB free on stock**. Never write backups, logs, caches, or large binaries to `/`. Keep all user payloads on `/mnt/us` and all backups off-device.

### Gate 2 — Mandatory Off-Device Backup Checklist
Before mutating anything on the Kindle (including Track A), pull all of these files off-device to the host and verify non-zero sizes:

| Artifact | Source on Kindle | Why It Matters |
| --- | --- | --- |
| Stock waveform partition (`wfm`) | `/dev/mmcblk1p2` + `/proc/eink/waveform/data` | Panel-specific waveform recovery reference |
| Panel VCOM calibration | `vcom_mv` (sysfs / `idme` / factory partition dump) | Per-panel voltage calibration; irreplaceable if lost |
| Running kernel config | `/proc/config.gz` | Required for `.ko` builds and verifying kernel flags |
| Stock Upstart definitions | `/etc/upstart/` (tarball) | Clean reference for every stock daemon and boot dependency |
| KOReader user config | `/mnt/us/koreader/settings.reader.lua` + `/mnt/us/documents/koreader.sh` | Clean rollback of reader settings and launch wrapper |

Also complete Phase 0 hygiene before benchmarking if not already done:
- Install SSH public key in `/mnt/us/koreader/settings/SSH/authorized_keys` (required for `:2223` key-only recovery SSH).
- Create `/mnt/us/WIFI_NO_NET_PROBE` to stop Amazon captive-portal probing.
- Clean stale `/mnt/us/cvm_*.core` crash dumps (if present) after capturing stock disk/RAM state.

### Gate 3 — Boot-Breaking Traps (Never Disable or Stop)
Never disable, move, or stop these critical services on FW `5.18.x`:

| Service | Failure Mode if Disabled / Stopped |
| --- | --- |
| `demd` | Blocks `powerd`, `wifid`, and `volumd` — kills Wi-Fi and power management at boot |
| `dynconfig` | Stalls `Xorg` startup |
| `contentpackd` | Triggers a 10-second boot stall |
| `lab126_gui_monitor` | Causes an **airplane-mode lockout** (drops Wi-Fi and locks out wireless SSH) |
| `kmc` | NiLuJe/KMC jailbreak bridge (`bridge.conf`, runs `/mnt/us/emergency.sh`) |
| `syslog` | Hard boot gate for `system_cramfs_loopbacks` and `filesystems` — stalls early boot |
| `home_wait`, `appmgrd` | `home_wait` drops CPU from boot `performance` (`-208 mW`) back to `ondemand`; `appmgrd` launches Home/KUAL/scriptlets |
| `lab126_gui_setup`, `x_cleanup` | Only jobs that clear persistent restart counters (`/var/local/upstart/*.restarts`); disabling risks delayed airplane-mode lockout |
| `cmd`, `powerd`, `wifid*`, `volumd`, `lipcd` | Core IPC, Wi-Fi, power, and USB mass-storage stack |

**Verified safe leaf Upstart jobs** (60 / 131 total — full dependency audit in `plans/05-bare-bones-debloat-audit.md`, moved by `scripts/phase3_rootfs_debloat.sh`):
```text
Tier 0 (16): fastmetrics minervad minerva_service acedropboxd ace_messaging_service ace_eventmgr
  progressivedownloads juno-acs-helper stackdumpd perfd ttsorchestrator playermgr
  playermgr_limit xasr btfd whisperstore
Tier 1A (37): asr asr_bt_reboot asr_bt_userstore asr_setup audiomgrd btd chk_enc_errors
  chroot clickstream_logging eink_ttsd ffsd iohwlogs kfxreader kfxview last_debug_info
  logmgr maruinstall minervaproxy monitor_wand_threads otaupd otav3 printklogs recevent
  register_oobe scanner sshd stored stylus usb_audio_setup usbnet-autostart usbnetd vnc
  wand wandwrapper wfmdelete wfmupdate xbath
Tier 1B (7): archive dpmd phd rcm tmd todo webreader
```

### Gate 4 — Mandatory `:2223` Boot-Level Recovery SSH (Before ANY Rootfs Write)
Many PW4 owners lack a data-capable micro-USB cable, making Wi-Fi SSH the sole recovery channel. **Never run `mntroot rw` for debloat or any other rootfs edit until `:2223` recovery SSH is verified across a reboot:**

1. Verify `/mnt/us/koreader/settings/SSH/authorized_keys`, `/mnt/us/koreader/dropbear`, and `/mnt/us/koreader/settings/SSH/dropbear_ed25519_host_key` exist.
2. Run `sh scripts/phase3_rootfs_debloat.sh install-recovery` on the Kindle. This installs `/etc/upstart/recovery-ssh.conf` (bound to `start on started wifid`, key-only Dropbear `-s -g` on TCP `:2223`, with `iptables` rules) and immediately remounts `mntroot ro`.
3. **Reboot the Kindle.**
4. **Verify from the host:** `ssh -p 2223 root@<kindle-ip> 'uname -a'` succeeds before running `apply-debloat` or any other rootfs write.
5. Always leave `/etc/upstart/recovery-ssh.conf` intact during rollbacks, and always run `mntroot ro` immediately after any rootfs edit.

---

## 2. Two-Track Optimization Architecture

Do not cross from Track A into Track B until Track A is benchmarked and the user explicitly approves Track B.

### Track A — Safe / Reversible (Recommended Default)
- **Boundary:** Zero rootfs writes, zero custom `.ko` modules, zero partition flashes. 100% reversible by rebooting or deleting/restoring files in `/mnt/us`.
- **Components:**
  1. **`scripts/hw-tune.sh`** (deployed to `/mnt/us/extensions/hw-tune/hw-tune.sh`, invoked with `active|idle|suspend|revert|status`):
     - Stops `perfd` (prevents governor resets) and the 17 verified safe leaf daemons.
     - Configures stock `ondemand` (`up_threshold=95`, `sampling_rate=77000`, `io_is_busy=0`) with Lab126 override windows (`override_delay=1500`, `override_grace_delay=500`) and spawns `touch_boost.lua`.
     - Keeps `soc:busfreq=1` (benchmark-proven: `busfreq=0` only saves `0.9 ms` on 8 MB DDR while raising idle draw).
     - Fixes misconfigured eMMC/loop queues: `mmcblk1` -> `noop`, `rotational=0`, `read_ahead_kb=128`, `add_random=0`, `iostats=0`; `loop0` -> `read_ahead_kb=128`.
     - Sets VM/ZRAM tunables (`vm.page-cluster=0`, `vm.vfs_cache_pressure=50`, `vm.swappiness=20`) and `renice -n -10` on `luajit`.
     - On `idle`/`suspend`, restores `soc:busfreq=1` and resets EPDC `temperature_override=4096` (ambient).
  2. **`touch_boost.lua`** (`/mnt/us/extensions/hw-tune/touch_boost.lua`):
     - Blocks with near-zero idle overhead on `/dev/input/event2` and writes `1` to `/sys/devices/system/cpu/cpufreq/ondemand/override` on touch events.
  3. **`2-pw4-fast-refresh.lua` & `2-pw4-snappy-ui.lua`** (KOReader user patches):
     - `2-pw4-fast-refresh.lua`: PW4 fast-refresh / low-latency page-turn and non-dithered UI tuning (DU/A2 with 16-update periodic clean refresh, `dither=true` pass-through, and Settings → Device → PW4 Speed Mode menu).
     - `2-pw4-snappy-ui.lua`: region-bound popout closes (`TouchMenu`/`Menu`/`ReaderHighlight`), fast regional `DU` highlight dragging + clean release, `Input:inhibitInputUntil` rapid-tap lockout capping, 20 s `KindlePowerD` LIPC cache, and `mtime`-memoized `FileChooser` folder counts.
  4. **`koreader_tmpfs_cache.sh`**:
     - Moves KOReader's hot cache/SQLite workload onto `tmpfs` to bypass `fuse.fsp -> vfat -> loop0` overhead on `/mnt/us`.
  5. **`--framework_stop` launch & KOReader UI tuning (`apply_koreader_ui_tune.sh`)**:
     - Configure `/mnt/us/documents/koreader.sh` (keep a `.bak` copy) to launch KOReader with `--framework_stop` and invoke `hw-tune.sh` + `koreader_tmpfs_cache.sh` hooks. Stopping Amazon's Java `cvm`, `kppmainapp`, `pillow`, and `kb` frees RAM and prevents `cvm_*.core` crash loops and random reboots.
     - Run `apply_koreader_ui_tune.sh apply` while KOReader is closed to set `flash_ui = false`, `avoid_flashing_ui = true`, `anti_alias_ui = false`, `cre_header_auto_refresh = 0`, `ges_hold_interval_ms = 320`, `auto_restore_wifi = false`, and `plugins_disabled` in `/mnt/us/koreader/settings.reader.lua`, plus `FOLLOW_LINK_TIMEOUT = 0` / `DELAY_CLEAR_HIGHLIGHT_S = 0.1` in `/mnt/us/koreader/defaults.custom.lua` (note: KOReader `v2026.03` reads `defaults.custom.lua`, not `defaults.persistent.lua`).
- **Revert Track A:**
  1. Run `/mnt/us/extensions/hw-tune/hw-tune.sh revert` and `apply_koreader_ui_tune.sh revert`.
  2. Remove `2-pw4-fast-refresh.lua`, `2-pw4-snappy-ui.lua`, and `koreader_tmpfs_cache.sh` hooks.
  3. Restore `/mnt/us/documents/koreader.sh.bak` and reboot.

### Track B — Dangerous / High-Risk (Explicit User Sign-Off Required)
- **Boundary:** Modifies `/dev/mmcblk1p8` (`mntroot rw`) and/or hot-reloads custom waveforms or unsigned Ring-0 `.ko` modules.
- **Prerequisites:** Track A benchmarked (`02-safe-final`), off-device backups verified, and `:2223` boot-level recovery SSH verified across a reboot (Gate 4).
- **Phase 3 — Persistent Rootfs Debloat & Boot Auto-Apply (`scripts/phase3_rootfs_debloat.sh`):**
  1. `install-recovery` -> **reboot and verify `ssh -p 2223`**.
  2. `apply-debloat` -> moves the 60 verified safe leaf `.conf` files to `/etc/upstart.disabled/` (never `.override`) and appends the telemetry/OTA sinkhole block to `/etc/hosts` (creating one-time `/etc/hosts.pw4stock.bak`), then remounts `mntroot ro`.
  3. Optional `install-boot-hook` -> installs `/etc/upstart/pw4-perf.conf` (`start on started recovery-ssh`) which auto-runs `hw-tune.sh active` when `/mnt/us/extensions/hw-tune/PERSIST_ON_BOOT` exists (toggled from KOReader **Settings → Device → PW4 Speed Mode**).
  4. Reboot and verify SSH (`:2223`), Wi-Fi, KOReader, and `sh scripts/phase3_rootfs_debloat.sh status`.
  5. **Revert Phase 3:** `sh scripts/phase3_rootfs_debloat.sh revert` (restores `.conf` files, removes `pw4-perf.conf`, and restores `/etc/hosts.pw4stock.bak` while preserving `recovery-ssh.conf`).
- **Phase 4 — Custom Waveform Hot-Reload (RAM-Only) & Ring-0 LKM:**
  - Generate DC-balanced `fast_wfm_ultra.wrf` (`--profile ultra`) or `fast_wfm.wrf` (`--profile fast`) with `tools/wfm_tool.py` (must be padded to exact stock size `3,261,316` B to avoid `dma_free_coherent` CMA leaks on live revert; zeroed ACD table removes the `18.4 ms` REAGL PxP pass with zero kernel patching).
  - Load **in RAM only** via `scripts/load_fast_wfm.sh` (bind-mounts a regular file over `/mnt/wfm/waveform_to_use/fast_wfm.wrf` — never a symlink — and triggers `/proc/eink/waveform/source` while EPDC is quiescent with `pwrdown_delay=0`).
  - **NEVER flash `/dev/mmcblk1p2` (`wfm`).** RAM-only hot-reload guarantees a clean reboot always restores the stock panel waveform.
  - **NEVER `rmmod mxc_epdc_v2_fb`:** disassembly confirmed a UAF after `framebuffer_release` and an uncancelled 30 s `epdc_xon_done_work` delayed timer into freed `.text`.
  - **`kernel/kindle_input_boost/`:** reproducible Podman + Linaro GCC 4.9.4 out-of-tree Ring-0 touch-boost LKM (`kindle_input_boost.ko`, `rmmod`-safe). Extract live CRCs via `extract_kcrctab_kindle.sh` before building so all 20 `CONFIG_MODVERSIONS` CRCs match the running kernel. Any other `.ko` or clock/init experiment requires separate, explicit user sign-off.

---

## 3. Benchmark Protocol & Silicon Power Rules

### Controlled Conditions
Every benchmark stage must run under identical conditions:
- **Unplugged** (on battery; never benchmark power while charging).
- **Battery SoC:** `30%–80%`.
- **Frontlight:** Fixed level (e.g. `95/2047` or `0` for dark baseline).
- **Reader state:** KOReader open on the same test text book; record ambient EPDC temperature bin (`temp_index` from `/proc/eink/waveform/temperature`).

### Mandatory Stage Sequence
Run benchmarks sequentially without mixing uncommitted tweaks between stages:

```bash
# 1. Pure stock baseline (BEFORE any Track A or Track B changes)
./bench/run_bench.sh 00-stock --all

# 2. After completing Track A (hw-tune.sh + touch_boost.lua + KOReader patches + --framework_stop)
./bench/run_bench.sh 02-safe-final --all

# 3. After Track B Phase 3 (ONLY after user reviews 00-stock vs 02-safe-final and approves Track B)
./bench/run_bench.sh 03-phase3 --all
```

### The `fsl,low-power-run` `396 MHz` Idle Power Rule
Do **not** replace `ondemand` + `touch_boost.lua` with `performance`, `interactive`, or aggressively lowered `ondemand` thresholds:
- **Root cause:** Although both i.MX6SLL CPU OPPs (`396 MHz` and `996 MHz`) run at the same `1.275V`, the SoC only enters `fsl,low-power-run` / `cpuidle state2` (`-55.7 mW` Wi-Fi off idle) when clocked at **`396 MHz`**.
- **Why pinned `996 MHz` / `interactive` fail on battery:**
  - `performance` (`996 MHz` fixed): `-208.0 mW` idle (+152 mW penalty while awake reading).
  - `interactive` (`timer_rate=10 ms`): `-190.9 mW` idle (+135 mW penalty, `1,458 intr/s`).
  - Tuned `ondemand` (`up_threshold=35%`, `20 ms`): triggers a `busfreq` stall (`278.2 ms` DDR 8 MB vs `33.0 ms` stock) without fixing CPU cold-burst lag (`136.1 ms`).
- **Why `touch_boost.lua` solves it:** Keeping stock `ondemand` lets the CPU rest in `396 MHz` `low-power-run` while reading (`-61.6 mW` on Phase 3 / `-84.6 mW` on Track A), while `touch_boost.lua` listens on `/dev/input/event2` and triggers `/sys/devices/system/cpu/cpufreq/ondemand/override=1` to hit `996 MHz` in `<5 ms` on touch (`54.6–59.3 ms` bursts vs `137.5 ms` stock).

### EPDC Temperature Bin Note
- `GLR16`, `GC16`, and `A2` waveform durations are flat across bins `9–12` (`28°C–38°C`), while `DU_full` drops **27%** (`257.4 ms -> 188.3 ms`) at `38°C` (bin `12`).
- Always reset `temperature_override` to `4096` (ambient) on idle/suspend (`hw-tune.sh idle`), and never compare benchmark runs captured at different EPDC temperature bins.
