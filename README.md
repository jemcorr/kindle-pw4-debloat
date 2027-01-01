# kindle-pw4-debloat

Two-track (**Safe / Reversible** vs. **Dangerous / High-Risk**) hardware, OS, Ring-0 kernel module, and custom DC-balanced E-Ink waveform optimization toolkit + reproducible LuaJIT benchmark suite for a **jailbroken Kindle Paperwhite 4 (`amzn,imx6sll-rex`, Firmware `5.18.x`, Linux `4.1.15-lab126`)**.

---

## Prerequisites (Jailbreak Required)

This repository is strictly for **jailbroken** Kindle Paperwhite 4 devices. Without root shell access, you cannot tune `/sys`/`/proc` (CPU governor override, eMMC queues, VM/zram), disable Amazon Upstart daemons, load Ring-0 `.ko` modules, run KOReader, or hot-reload custom E-Ink waveforms in RAM.

If your Kindle is not jailbroken yet, check the community forums and wiki first to see the current jailbreak method for your firmware:
- **[MobileRead — Kindle Developer's Corner](https://www.mobileread.com/forums/forumdisplay.php?f=150)** (primary forum for Kindle jailbreaks, KUAL, and tooling)
- **[KindleModding Wiki](https://kindlemodding.org/)** (step-by-step guides for *WinterBreak* / *AdBreak*, Hotfix, KUAL, `renameotabin`, and KOReader)

Before running anything here, make sure you have:
1. A jailbroken **Kindle Paperwhite 4** (`amzn,imx6sll-rex`, FW `5.18.x`) with `renameotabin` enabled (blocks silent Amazon OTAs).
2. **KOReader** installed with its SSH server enabled and your SSH public key in `/mnt/us/koreader/settings/SSH/authorized_keys`.

### Verified Hardware & Firmware Profile (`rev 1.1`)
- **Cold boot:** HAB fused closed (`HW_OCOTP_CFG5=0x16`), `CONFIG_KEXEC` off (never flash bootloader or kernel partitions).
- **Post-boot Ring 0:** `CONFIG_MODULES=y`, `# CONFIG_MODULE_SIG is not set`, `CONFIG_DEVMEM=y`, `# CONFIG_STRICT_DEVMEM is not set`, unmasked `/proc/kallsyms`, loadable `mxc_epdc_v2_fb.ko` with live RAM waveform hot-reload (`/proc/eink/waveform/source`).
- **Rootfs (`/dev/mmcblk1p8`, ext3):** No `dm-verity`, ~30 MB free on stock. Runs **Upstart `0.6.6`**, which **silently ignores `.override` files** (persistent disables must move `.conf` files to `/etc/upstart.disabled/`).

---

## Other Kindle Models (Untested)

> **As-is notice:** Everything in this repository was developed and verified on **one single Kindle Paperwhite 4** (`amzn,imx6sll-rex`, rev 1.1, FW `5.18.1`). Nothing here has been tested on any other Kindle model. `scripts/verify_device.sh` intentionally stops on non-PW4 devices—if you adapt any step to another model, verify every sysfs path, Upstart dependency, and panel/kernel detail first (or instruct your coding agent to audit your device read-only before running anything destructive).

Amazon changed both SoC vendors and Linux kernel trees across Kindle generations:

| Kindle Family | SoC | Linux Kernel | EPDC Driver | Init |
| --- | --- | --- | --- | --- |
| **PW4 (10th Gen, 2018) & Basic 10th Gen (`KT4`)** | NXP `i.MX6SLL` | `4.1.15-lab126` | `mxc_epdc_v2_fb` | Upstart `0.6.6` |
| **Oasis 2 / Oasis 3 (9th–10th Gen)** | NXP `i.MX7S` / `i.MX7D` | `4.14.x-lab126` | `mxc_epdc_v2_fb` | Upstart `0.6.6` |
| **PW5 (11th), PW6 (12th), Scribe, Basic 11th (`KT5`)** | MediaTek `MT8110` / `MT8113` | `4.9.77-lab126` | MediaTek EPDC (different) | Upstart `0.6.6` |

What **might** transfer vs. what requires per-device work:
- **Likely portable across jailbroken Kindles (NXP & MediaTek):** Upstart `0.6.6` debloat methodology & `:2223` recovery SSH (audit your model's `/etc/upstart/` first—do not blindly copy PW4's 60-job list), `/etc/hosts` sinkhole, `/mnt/us/WIFI_NO_NET_PROBE`, KOReader `--framework_stop`, `koreader_tmpfs_cache.sh`, `sync_books.sh`, and eMMC/VM queue tuning (verify `mmcblk0` vs `mmcblk1`).
- **Likely portable across NXP Kindles (`KT4`, `Oasis 2/3`) with edits:** `touch_boost.lua`, `set_epdc_pwrdown.lua`, `2-pw4-fast-refresh.lua` (adapt `Device.model`, `/dev/input/event*`, and EPDC sysfs paths), and RAM `.wrf` hot-reload via `/proc/eink/waveform/source`. **Never load PW4's `.wrf` onto another model**—always generate from that device's own `/proc/eink/waveform/data`.
- **PW4 `4.1.15-lab126` specific:** `kindle_input_boost.ko` is tied to `4.1.15-lab126` `vermagic`, live `CONFIG_MODVERSIONS` CRCs, and `goodix-ts`; it must be rebuilt against your device's kernel headers and live CRCs.

---

## Quick Start

> **Using an AI coding agent?** Point your agent at [AGENTS.md](./AGENTS.md)—it contains the complete step-by-step runbook, safety gates, and rollback rules.

### 0. Preflight & Mandatory Off-Device Backup
```bash
export KINDLE_HOST=<kindle-ip>
export KINDLE_KEY=~/.ssh/id_ed25519_kindle   # optional; auto-detects ~/.ssh/id_ed25519*

# Read-only hardware, firmware, OTA-block, and free-space check
./scripts/verify_device.sh "$KINDLE_HOST"

# Pull irreplaceable stock panel & firmware backups off-device before changing anything
mkdir -p backups/pw4-stock
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'cat /proc/eink/waveform/data' > backups/pw4-stock/waveform_data.bin
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'cat /dev/mmcblk1p2' > backups/pw4-stock/mmcblk1p2-wfm.img
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'cat /proc/config.gz' > backups/pw4-stock/config.gz
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'cat /proc/kallsyms' > backups/pw4-stock/kallsyms.txt
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'tar czf - /etc/upstart /mnt/us/koreader/settings.reader.lua /mnt/us/documents/koreader.sh 2>/dev/null' > backups/pw4-stock/stock-configs.tar.gz

# Optional: record your stock baseline before applying changes
./bench/run_bench.sh 00-stock --all
```

### Track A — Safe / Reversible (Zero rootfs writes, 100% `/mnt/us`)
Deploys the state-machine tuner (`hw-tune.sh`), zero-idle userspace `touch_boost.lua`, EPDC PMIC keep-warm helper, KOReader UI responsiveness config (`apply_koreader_ui_tune.sh`), and the KOReader patches (**PW4 Speed Mode** + **PW4 Snappy UI**):
```bash
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'mkdir -p /mnt/us/extensions/hw-tune /mnt/us/koreader/patches'
scp -O -i "$KINDLE_KEY" -P 2222 \
  scripts/hw-tune.sh scripts/touch_boost.lua scripts/load_fast_wfm.sh \
  scripts/set_epdc_pwrdown.lua scripts/koreader_tmpfs_cache.sh \
  scripts/apply_koreader_ui_tune.sh \
  "root@$KINDLE_HOST:/mnt/us/extensions/hw-tune/"
scp -O -i "$KINDLE_KEY" -P 2222 \
  scripts/patches/2-pw4-fast-refresh.lua \
  scripts/patches/2-pw4-snappy-ui.lua \
  "root@$KINDLE_HOST:/mnt/us/koreader/patches/"

# Activate Track A (reverts cleanly with `hw-tune.sh revert` or reboot)
ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'chmod +x /mnt/us/extensions/hw-tune/*.sh && /mnt/us/extensions/hw-tune/hw-tune.sh active'

# Apply KOReader UI settings (close KOReader first so it does not overwrite settings.reader.lua on exit)
ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'sh /mnt/us/extensions/hw-tune/apply_koreader_ui_tune.sh apply'
```

### Track B — Dangerous / High-Risk (Rootfs Debloat, RAM Custom Waveforms, Ring-0 LKM)
1. **Boot-level `:2223` recovery SSH (mandatory gate before ANY rootfs write):**
   ```bash
   scp -O -i "$KINDLE_KEY" -P 2222 scripts/phase3_rootfs_debloat.sh "root@$KINDLE_HOST:/mnt/us/extensions/hw-tune/"
   ssh -i "$KINDLE_KEY" -p 2222 "root@$KINDLE_HOST" 'sh /mnt/us/extensions/hw-tune/phase3_rootfs_debloat.sh install-recovery && reboot'
   # Wait ~60s, then VERIFY port 2223 works before proceeding:
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'uname -a'
   ```
2. **Bare-bones Amazon debloat (60 / 131 verified safe jobs) + boot auto-apply hook:**
   ```bash
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'sh /mnt/us/extensions/hw-tune/phase3_rootfs_debloat.sh apply-debloat && sh /mnt/us/extensions/hw-tune/phase3_rootfs_debloat.sh install-boot-hook && touch /mnt/us/extensions/hw-tune/PERSIST_ON_BOOT && reboot'
   ```
3. **RAM-only DC-balanced custom waveform (`fast_wfm_ultra.wrf` / `fast_wfm.wrf`) — NEVER flashes `mmcblk1p2`:**
   ```bash
   python3 tools/wfm_tool.py --profile ultra --generate-fast tools/fast_wfm_ultra.wrf
   python3 tools/wfm_tool.py --profile fast  --generate-fast tools/fast_wfm.wrf
   python3 tools/wfm_tool.py verify tools/fast_wfm_ultra.wrf
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'mkdir -p /mnt/us/waveforms'
   scp -O -i "$KINDLE_KEY" -P 2223 tools/fast_wfm_ultra.wrf tools/fast_wfm.wrf "root@$KINDLE_HOST:/mnt/us/waveforms/"
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" '/mnt/us/extensions/hw-tune/hw-tune.sh active'
   ```
4. **Optional Ring-0 touch-boost LKM (`kindle_input_boost.ko`):**
   ```bash
   # Extract live kernel symbol CRCs (read-only /dev/mem) and cross-compile in Podman (Linaro GCC 4.9.4)
   scp -O -i "$KINDLE_KEY" -P 2223 kernel/kindle_input_boost/extract_kcrctab_kindle.sh "root@$KINDLE_HOST:/tmp/"
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'sh /tmp/extract_kcrctab_kindle.sh' > kernel/kindle_input_boost/Module.symvers.live
   ./kernel/kindle_input_boost/build_in_podman.sh --live-symvers kernel/kindle_input_boost/Module.symvers.live
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" 'mkdir -p /mnt/us/modules'
   scp -O -i "$KINDLE_KEY" -P 2223 kernel/kindle_input_boost/kindle_input_boost.ko "root@$KINDLE_HOST:/mnt/us/modules/"
   ssh -i "$KINDLE_KEY" -p 2223 "root@$KINDLE_HOST" '/mnt/us/extensions/hw-tune/hw-tune.sh active'
   ```

Inside KOReader, toggle everything live (including **Persist on boot** and **Ultra / Fast** waveform profiles) under **Settings → Device → PW4 Speed Mode**.

---

## Measured Benchmarks (All at `28°C` / Bin 9, Fixed Conditions)

### 1. Hardware, Storage, RAM & Real Touch-to-Ink (`00-stock` → `04b-phase4-ultra`)

| Metric | Stock (`00-stock`) | Track A Safe (`02-safe-final`) | Track B Bare-Bones (`03-phase3`) | **Phase 4A Ultra (`04b-phase4-ultra`)** | Total Gain |
| --- | ---: | ---: | ---: | ---: | --- |
| **RAM `MemAvailable`** | `221.7 MB` (stock UI) / `341.8 MB` (`--asap`) | `343.4 MB` | `349.7 MB` | **`371.5 MB`** | **+150 MB** vs stock UI |
| **Running Upstart jobs** | `54–63` | `42` | `43` (16 disabled) | **`33` (60/131 disabled)** | **-48% jobs** |
| **CPU cold burst (`p50`)** | `137.5 ms` | **`59.3 ms`** | `996 MHz` on touch | **`996 MHz` in Ring 0** (`kindle_input_boost.ko`) | **2.3×–2.5× faster** |
| **Raw eMMC seq 16 MB** | `742.9 ms` | **`325.7 ms`** | **`321.3 ms`** | **`322.3 ms`** | **2.31× faster** |
| **`ext3` seq 16 MB** | `1,381.8 ms` | **`396.0 ms`** | **`402.0 ms`** | **`402.7 ms`** | **3.49× faster** |
| **FUSE rand 4K (500×)** | `1,167.8 ms` | **`642.9 ms`** | **`636.4 ms`** | **`638.4 ms`** | **1.83× faster** |
| **EPDC `GLR16_full` (16-gray)** | `493.7 ms` | `496.5 ms` | `493.4 ms` | **`265.8 ms`** (`sd 0.1`) | **`-227.9 ms` (1.86× faster)** |
| **EPDC `GLR16_300` (menus)** | `451.7 ms` | `452.6 ms` | `452.0 ms` | **`239.0 ms`** (`sd 0.1`) | **`-212.7 ms` (1.89× faster)** |
| **EPDC `DU_full` (1-bit text)** | `256.2 ms` | `259.3 ms` | `254.1 ms` | **`171.7 ms`** (`sd 0.0`) | **`-84.5 ms` (1.49× faster)** |
| **EPDC `A2_full` / `A2_300`** | `150.4` / `121.9 ms` | `152.6` / `122.4 ms` | `148.3` / `121.4 ms` | **`124.7` / `97.9 ms`** | **Sub-100 ms / 8–10 FPS** |
| **EPDC overlap (2× `GL16_300`)** | `910.0 ms` | `911.2 ms` | `909.5 ms` | **`486.2 ms`** | **`-423.8 ms` (1.87× faster)** |
| **REAGL PxP pre-process tax** | `18.4 ms` | `18.7 ms` | `18.3 ms` | **`0.0 ms`** (zeroed ACD) | **Eliminated (zero `.ko`)** |
| **Touch → Ink: Page turn (`p50`)** | `514.6 ms` | `512.6 ms` | — | **`203.0 ms`** (`dispatch 24.7 ms`, `p95 241.7 ms`, `n=12`) | **2.54× faster end-to-end** |
| **Touch → Ink: Menu tap (`p50`)** | `685.4 ms` | `685.2 ms` | — | **`200.0 ms`** (`dispatch 38.0 ms`, `p95 237.8 ms`, `n=6`) | **`-485.4 ms` (3.43× faster)** |
| **Touch → Ink: Highlight drag (`p50`)** | — | — | — | **`208.0 ms`** (`dispatch 28.5 ms`, `p95 210.5 ms`, `n=3`) | **Sub-210 ms** |

### 2. Unplugged Idle Power & the `fsl,low-power-run` `396 MHz` Rule (`38%` SoC, `3.79V`, `frontlight=95`)

| Profile | CPU Burst (`p50`) | DDR 8 MB (`p50`) | Wi-Fi ON Idle | Wi-Fi OFF Idle | `intr/s` (Wi-Fi OFF) |
| --- | ---: | ---: | ---: | ---: | ---: |
| **Stock `ondemand`** (`up=95%`, `77 ms`) | `137.5 ms` | `33.0 ms` | **`-112.6 mW`** | **`-55.7 mW`** | `203/s` |
| **Tuned `ondemand`** (`up=35%`, `20 ms`) | `136.1 ms` | `278.2 ms` (stall) | — | **`-65.7 mW`** | `223/s` |
| **`interactive`** (`timer_rate=10 ms`) | **`59.3 ms`** | **`32.1 ms`** | `-204.9 mW` | `-190.9 mW` | `1,458/s` |
| **`performance`** (`996 MHz` fixed) | **`54.6 ms`** | **`29.9 ms`** | — | `-208.0 mW` | **`97/s`** |
| **Track A + `touch_boost.lua`** | `996 MHz` in `<5 ms` | `32.1 ms` | — | **`-84.6 mW`** | `218/s` |
| **Track B Phase 3** (`--framework_stop` + debloat) | `996 MHz` on touch | `32.1 ms` | — | **`-61.6 mW`** | **`208/s`** |

*Key silicon finding:* The i.MX6SLL only enters `fsl,low-power-run` / `cpuidle state2` (`-55.7 mW`) when clocked at **`396 MHz`**. Event-driven touch-boost (`touch_boost.lua` in Track A or `kindle_input_boost.ko` in Track B) keeps `-61.6 mW` idle while reading and boosts to `996 MHz` instantly on touch.

---

## Repository Layout

### Track A — Safe / Reversible (Zero rootfs writes, zero `.ko`s, 100% `/mnt/us`)
- [scripts/hw-tune.sh](./scripts/hw-tune.sh) — master state-machine controller (`active|idle|suspend|revert|status|is-active`): `noop`/`rotational=0`/`read_ahead_kb=128` eMMC & `loop0`, VM/zram/`fault_around_bytes`/`laptop_mode`, Broadcom `wl` Wi-Fi power-save (`pm2_sleep_ret 50`, `roam_off 1`), `touch_boost.lua` or Ring-0 `kindle_input_boost.ko`, RAM waveform load/revert, EPDC `pwrdown_delay`, leaf daemon stop.
- [scripts/touch_boost.lua](./scripts/touch_boost.lua) — zero-idle blocking `/dev/input/event2` listener pulsing Lab126's built-in `ondemand/override`.
- [scripts/patches/2-pw4-fast-refresh.lua](./scripts/patches/2-pw4-fast-refresh.lua) — KOReader patch adding **Settings → Device → PW4 Speed Mode** (master enable/disable toggle, Persist on boot, Ultra/Fast waveform selector, Balanced / Fast Text `DU` / Turbo `A2` refresh modes for both reading and non-dithered UI with 16-update periodic clean refresh, and auto-reverting `34°C` bin 11 toggle).
- [scripts/patches/2-pw4-snappy-ui.lua](./scripts/patches/2-pw4-snappy-ui.lua) — KOReader UI responsiveness patch: touch-down EPDC HV/VCOM pre-warm (`EPDC_FLAG_TEST_COLLISION`), debounced idle LuaJIT GC steps, region-bound popout closes (`TouchMenu`/`Menu`/`ReaderHighlight`), fast regional `DU` highlight dragging with clean `ui` release, `Input:inhibitInputUntil` rapid-tap lockout capping, 20 s `KindlePowerD` LIPC battery cache, and `mtime`-memoized `FileChooser` folder counts.
- [scripts/apply_koreader_ui_tune.sh](./scripts/apply_koreader_ui_tune.sh) — reversible `apply|revert|status` script updating `settings.reader.lua` (`flash_ui=false`, `avoid_flashing_ui=true`, `anti_alias_ui=false`, `cre_header_auto_refresh=0`, `ges_hold_interval_ms=320`, unused PW4 plugins disabled, passwordless `:2222` SSH closed) and `defaults.custom.lua`.
- [scripts/koreader_tmpfs_cache.sh](./scripts/koreader_tmpfs_cache.sh) — binds `/mnt/us/koreader/cache` onto `tmpfs` (bypasses FUSE overhead; `.sdr` and `statistics.sqlite3` stay safely on flash).
- [scripts/set_epdc_pwrdown.lua](./scripts/set_epdc_pwrdown.lua) — userspace `MXCFB_SET_PWRDOWN_DELAY` helper.
- [scripts/sync_books.sh](./scripts/sync_books.sh) — wireless `tar`-over-SSH book push & KOReader stats/SDR backup (no micro-USB needed).

### Track B — Dangerous / High-Risk (Rootfs, Ring-0 LKM, RAM-Only Custom Waveforms)
- [scripts/phase3_rootfs_debloat.sh](./scripts/phase3_rootfs_debloat.sh) — installs boot-level key-only `:2223` recovery SSH (`install-recovery`, **must reboot-verify first**), disables **60 / 131 verified safe Amazon Upstart jobs** via `/etc/upstart.disabled/` + `/etc/hosts` telemetry sinkhole (`apply-debloat`), manages `/etc/upstart/pw4-perf.conf` (`install-boot-hook` / `remove-boot-hook`), and cleanly restores stock (`revert`).
- [tools/wfm_tool.py](./tools/wfm_tool.py) + [scripts/load_fast_wfm.sh](./scripts/load_fast_wfm.sh) — reverse-engineered Lab126 `.wrf` parser/verifier/generator (`--profile balanced|fast|ultra`, exact `3,261,316` B stock DMA padding for zero CMA leak on revert, exact `0/0` intra- & cross-mode DC balance including dark mode, zeroed ACD REAGL bypass) + RAM-only hot-reload (`mmcblk1p2` untouched; reboot restores stock).
- [kernel/kindle_input_boost/](./kernel/kindle_input_boost/) — reproducible Podman + Linaro GCC 4.9.4 out-of-tree ARMv7 Ring-0 LKM (`kindle_input_boost.ko`, 20/20 live `CONFIG_MODVERSIONS` CRCs verified, `rmmod`-safe).

### Agent Runbook, Architecture & Benchmarks
- **[AGENTS.md](./AGENTS.md)** — operational runbook & hard safety gates for AI coding agents running on another PW4.
- **[scripts/verify_device.sh](./scripts/verify_device.sh)** — read-only hardware/firmware compatibility preflight.
- **[bench/run_bench.sh](./bench/run_bench.sh)** — standardized LuaJIT FFI benchmark suite (`--core`, `--screen`, `--power-wifi-on`, `--power-wifi-off`, `--all`) with 23 archived JSON/CSV runs in `bench/results/`.
- **[plans/](./plans/)** — full hardware, software, benchmark, kernel disassembly, and 131-job Upstart dependency audit reports.
- **[docs/adr/0001-two-track-reversibility-phased-optimization.md](./docs/adr/0001-two-track-reversibility-phased-optimization.md)** — architecture decision record.
