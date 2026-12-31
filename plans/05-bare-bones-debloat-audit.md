# Bare-Bones Upstart 0.6.6 Dependency Graph Audit — Kindle Paperwhite 4 (`amzn,imx6sll-rex`, FW `5.18.1`)

**Scope:** Exhaustive static and script-level audit of all **131 stock `/etc/upstart/*.conf` jobs** and **41 helper scripts** extracted from [`backups/pw4-stock/stock-configs.tar.gz`](/home/bazzite/git/kindle/backups/pw4-stock/stock-configs.tar.gz), cross-referenced against [`scripts/phase3_rootfs_debloat.sh`](/home/bazzite/git/kindle/scripts/phase3_rootfs_debloat.sh) and [`plans/02-software-interface-plan.md`](/home/bazzite/git/kindle/plans/02-software-interface-plan.md), plus the custom `recovery-ssh.conf` boot-level SSH job (132 total jobs on a Phase 3 device).  
**Objective:** Strip Amazon services to bare bones while preserving boot, Wi-Fi (`wifid`/`wifim`/`wifis`/`cmd`), `:2223` key-only recovery SSH (`recovery-ssh`), power/sleep (`powerd`), USB storage (`volumd`), stock Home / KUAL / scriptlet launch into KOReader (`--framework_stop`), and the jailbreak bridge (`kmc`).

---

## Executive Accounting Summary

| Tier | Stock `.conf` Count | Custom `.conf` Count | Disposition | Proof / Boundary |
| --- | ---: | ---: | --- | --- |
| **Tier 0 — Already Disabled** | 16 | 0 | Moved to `/etc/upstart.disabled/` in Phase 3 v1 | Verified in `phase3_rootfs_debloat.sh`; zero reverse-dependents outside Tier 0 ∪ Tier 1 |
| **Tier 1 — Proven Safe to Disable Next** | **44** | 0 | Ready to add to `phase3_rootfs_debloat.sh` (Wave 1A: 37, Wave 1B: 7) | Zero `start on` / `stop on` / emitted-event reverse-dependents in Tier 2 ∪ Tier 3; zero watchdog triggers |
| **Tier 2 — Conditional / Moderate Risk** | 15 | 0 | Keep by default; disable only with documented tradeoff | Breaks stock UI/KUAL, serial console, `tinyrot` log rotation, ZRAM, local `.bin` hotfixes, or unverified HAL/cgroup dependency |
| **Tier 3 — Hard Do-Not-Touch Core** | 56 | 1 (`recovery-ssh`) | **Never disable** | Hard boot/mount/IPC/Wi-Fi/power/USBMS/X11/watchdog/counter-cleaner/jailbreak dependency |
| **Total** | **131** | **1** | **60 / 131 stock jobs (45.8%) safe to disable** | 100% partition coverage (0 missing, 0 duplicates) |

---

## Key Audit Findings, Traps & Discrepancies

### 1. Verification of `wifilocker.conf`, `progressivedownloads.conf`, and `juno-acs-helper.conf`
`SAFE_LEAF_OVERRIDES` in [`scripts/phase3_rootfs_debloat.sh`](/home/bazzite/git/kindle/scripts/phase3_rootfs_debloat.sh) lists **17 names**, while `stock-configs.tar.gz` contains **16 matching `.conf` files**:

- **`progressivedownloads.conf`**: **Present and ALREADY disabled in Tier 0** (not missed).
- **`juno-acs-helper.conf`**: **Present and ALREADY disabled in Tier 0** (not missed).
- **`wifilocker.conf`**: **Does NOT exist in stock `/etc/upstart/`.** Zero files in `stock-configs.tar.gz` mention `wifilocker`. `/usr/bin/wifilocker` is spawned on demand outside Upstart (by `wifid`/D-Bus/framework), so `phase3_rootfs_debloat.sh` hits `[ -f "/etc/upstart/wifilocker.conf" ]` -> false and skips it cleanly, yielding the observed 16 disabled `.conf` files. Remove `wifilocker` from `SAFE_LEAF_OVERRIDES` (or track it separately outside Upstart) to avoid count confusion.

### 2. Critical Non-Obvious Traps Discovered by Full-File Inspection
1. **`kmc.conf` is the Jailbreak Bridge (`bridge.conf`) — NEVER DISABLE:** Despite starting on `framework_ready` with zero reverse dependents, `kmc.conf` runs `/mnt/us/emergency.sh` if present and maintains `/var/local/mkk`, `/var/local/kmc`, and SUID root permissions on `gandalf`. Removing it breaks jailbreak/hotfix/KUAL recovery hooks.
2. **`syslog.conf` is a Hard Boot Dependency — NOT Tier 2:** Both `system_cramfs_loopbacks.conf:1` (`start on started system and started syslog`) and `filesystems.conf:3` (`start on started system and loaded_fuse and started syslog`) hard-block on `started syslog`. Disabling `syslog.conf` stalls boot before `modules` and `filesystems` start (soft-brick).
3. **`lab126_gui_setup.conf` and `x_cleanup.conf` Prevent Delayed Lockout / Repair Halt:** Both have zero reverse dependents, yet they are the **only** jobs that clear persistent restart/reboot counters (`/var/local/upstart/lab126_gui.restarts` and `/var/local/upstart/x.restarts`). Disabling either causes unrelated restarts over time to hit `MAX_REBOOTS=2` (`lab126_gui.conf:44` -> Airplane Mode `wirelessEnable=0`) or `REBOOT_LIMIT=1` (`x_monitor.conf:49` -> `SHUTDOWN_MODE_CUST_SERVICE` Repair screen).
4. **`home_wait.conf` and `appmgrd.conf` Control Post-Boot CPU Governor Return to `ondemand`:** `system.conf:60` pins CPU governor to `performance` (`996 MHz`, `-208 mW`, blocking `396 MHz` `fsl,low-power-run`). `home_wait.conf:9,16` waits up to 180 s for `com.lab126.appmgrd appStarted` and writes `ondemand` back to `scaling_governor`. Disabling `home_wait` leaves the CPU pinned at `996 MHz` on stock boot; disabling `appmgrd` stalls `home_wait` for 180 s AND breaks stock Home/KUAL/scriptlet launching.
5. **Compiled-Binary Events (Hidden from `emits` Stanzas):** `devcap-daemon` emits `devcap_ready` internally (`dbus.conf:5` and `zram_setup.conf:1` wait on it), `lipc-daemon` emits `lipcd_started`, `lxinit` emits `lxinit_ready` / `blanket_loaded_langpicker`, and `awesome`/winmgr emits `winmgr_ready`. Never judge `devcap.conf` or `lipcd.conf` solely by `.conf` `emits` lines.
6. **Upstart `0.6.6` Multi-`start on` Overwrite Quirk:** Five stock files (`kfxreader.conf`, `kfxview.conf`, `kppmainapp.conf`, `progressivedownloads.conf`, `whisperstore.conf`) contain **two** `start on` stanzas (`start on started lab126_gui` followed by `start on framework_ready`). In Upstart `0.6.6`, a later `start on` stanza overwrites the earlier one, so all five actually start on `framework_ready` (after `framework_setup` succeeds) and cannot stall `FrameworkStarted`.
7. **Empty/Conditional Gate Jobs That Must Remain Enabled:** `sys_flags.conf` (sources empty `flagfuncs`), `ekart_setup.conf` (skips absent `/usr/bin/ekart-installer`), `bootactions.conf` (skips when `ENABLE_KPP_BOOT` is absent), `n_setup.conf`, and `migrate_db.conf` still emit mandatory boot events (`started sys_flags`, `ekart_ready`, `bootactions_ready`, `n_ready`, `mounted_varLocal`).

### 3. Complete Watchdog & Reboot-Loop Matrix
Every job that can reboot the Kindle, enable Airplane Mode, or halt into Customer Service Repair:

| Watchdog / Guard | Trigger Expression (`file:line`) | Escalation & Failure Mode |
| --- | --- | --- |
| `system_monitor` | `system_monitor.conf:1` — `(stopped modules\|display\|battery\|prereg\|filesystems\|filesystems_var_local\|filesystems_pdata\|filesystems_userstore\|filesystems_keys\|filesystems_setup\|network RESULT!=ok) or (stopped system)` | Logs + `tinyrot`, sleeps 20 s, executes `reboot -f` |
| `x_monitor` | `x_monitor.conf:2` — `(stopped x RESULT!=ok) or (stopped x_setup RESULT!=ok) or (stopped langpicker RESULT!=ok)` | 5 restarts -> 1 `reboot` -> `SHUTDOWN_MODE_CUST_SERVICE` ("Repair" halt). Cleared by `x_cleanup` |
| `lab126_gui_monitor` + `lab126_gui` | `lab126_gui_monitor.conf:2` — `(stopped kb\|framework\|framework_setup RESULT!=ok)` | Restarts `lab126_gui` -> 3 restarts -> `reboot` -> at `MAX_REBOOTS=2` sets `com.lab126.cmd wirelessEnable 0` (**Airplane Mode lockout**, `lab126_gui.conf:44`) -> `SHUTDOWN_MODE_CUST_SERVICE`. Cleared by `lab126_gui_setup` |
| `bootactions_monitor` | `bootactions_monitor.conf:1` — `(stopped bootactions RESULT!=ok)` | 1 restart -> removes `ENABLE_KPP_BOOT` -> `reboot` |
| `langpicker` (inline) | `langpicker.conf:29-34` — `lipc-set-prop com.lab126.powerd flStartup 1` non-zero | Immediately runs `reboot` if `powerd` LIPC fails |
| `wifim` (`reboot_on_hang`) | `wifim.conf:13-33` -> `functions:278` | 120 s timeout loading/unloading Wi-Fi driver -> writes `0` to `mxc_wdt.0/wdog_rst` |
| `stored` (`mesquite_functions`) | `stored.conf:15` -> `mesquite_functions:65` | 5 crashes in <10 s -> `reboot` (eliminated completely by disabling `stored` in Tier 1) |

---

## Verified Boot & Dependency Spine (Tier 3 Core vs Pruned Leaves)

```mermaid
flowchart TD
    S["startup -> system (udevd, /var tmpfs, cpu=performance)"] --> SYSLOG["syslog (syslog-ng)"]
    S --> NET["network (lo, iptables)"]
    S --> LB["system_cramfs_loopbacks (needs syslog)"]
    LB -->|"mounted_fs_loopbacks"| MOD["modules (loaded_fuse, loaded_modules_dependencies)"]
    SYSLOG --> FS["filesystems (needs system + loaded_fuse + syslog)"]
    MOD --> FS
    FS --> FSK["filesystems_keys -> filesystems_pdata -> sys_flags"]
    FSK --> FSVL["filesystems_var_local (-> migrate_db if needed)"]
    FSVL -->|"mounted_varLocal"| DISP["display (emits start_x + display_ready)"]
    FSVL -->|"mounted_varLocal"| TOUCH["touch (loaded_touch) + prereg"]
    FSVL -->|"mounted_varLocal"| FSNH["filesystems_nh -> n_setup (n_ready)"]
    FSNH --> FSUS["filesystems_userstore (mounted_userstore)"]
    DISP --> BATT["battery (battery_ready)"]
    FSUS --> BATT
    FSUS --> FSS["filesystems_setup"]
    BATT --> SYSUP["system_setup -> system_setup_after_shpm"]
    TOUCH --> SYSUP
    FSS --> SYSUP
    SYSUP --> DEVCAP["devcap (emits devcap_ready)"]
    DEVCAP --> DBUS["dbus (emits dbus_ready)"]
    DBUS --> LIPCD["lipcd"]
    DBUS --> DEMD["demd"]
    DBUS --> HW["home_wait (waits appmgrd -> cpu=ondemand)"]
    SYSUP --> LAB["lab126 (needs system_setup_after_shpm + demd)"]
    DEMD --> LAB
    LAB --> CORE["powerd, cmd, wifid (+ wifim/wifis), volumd, dynconfig, appmgrd"]
    CORE -->|"started wifid"| RSSH["recovery-ssh (:2223 key-only Dropbear)"]
    CORE -->|"started dynconfig + start_x"| XPRE["x_prelaunch -> x (Xorg/blanket/awesome) -> x_setup"]
    XPRE --> EK["ekart_setup (ekart_ready) -> bootactions -> langpicker"]
    EK -->|"langpicker_ready"| XCLN["x_cleanup (clears x.restarts)"]
    EK -->|"n_ready + langpicker_ready + ekart_ready"| GUI["lab126_gui"]
    GUI --> CPD["contentpackd + contentpack_fonts_dependency"]
    CPD -->|"contentpack_font_ready"| FW["framework (cvm) -> framework_setup (framework_ready)"]
    FW --> GUICLN["lab126_gui_setup (clears lab126_gui.restarts) + kmc (jailbreak bridge)"]
    LAB -.->|"Zero reverse-deps in Core"| LEAVES["Tier 0 (16) + Tier 1 (44) = 60 Pruned Leaf Jobs"]
    FW -.->|"Zero reverse-deps in Core"| LEAVES
```

---

## Tier 0 — Already Disabled (16 Stock Jobs)

Confirmed disabled by [`scripts/phase3_rootfs_debloat.sh`](/home/bazzite/git/kindle/scripts/phase3_rootfs_debloat.sh). Every reverse dependent of a Tier 0 job lies strictly inside Tier 0 or Tier 1 (zero Tier 2/3 dependents, zero watchdogs):

| # | Job | `start on` | Reverse Dependents (All in Tier 0 / Tier 1) | Role |
| ---: | --- | --- | --- | --- |
| 1 | `ace_eventmgr` | `started lab126` | `ace_messaging_service` (Tier 0) | Amazon Common Event Manager |
| 2 | `ace_messaging_service` | `started ace_eventmgr` | `logmgr` (Tier 1 — already orphaned) | ACE IPC/messaging broker |
| 3 | `acedropboxd` | `started lab126` | None | ACE crash/diagnostic dropbox uploader |
| 4 | `btfd` | `started lab126` | None (`post-stop` stops `xasr`/`asr`/`eink_ttsd`/`audiomgrd`/`btd`) | Bluetooth Framework Daemon |
| 5 | `fastmetrics` | `framework_ready` | None | FastMetrics telemetry collector |
| 6 | `juno-acs-helper` | `framework_ready` | Emits `acs_helper_ready` -> `clickstream_logging` (Tier 1 — already orphaned) | Amazon Client Services (ACS) helper |
| 7 | `minerva_service` | `started lab126` | `minervaproxy` (Tier 1 — already orphaned) | Minerva metrics service |
| 8 | `minervad` | `dbus_ready` | None | Minerva metrics daemon |
| 9 | `perfd` | `dbus_ready` | None (`perfdfuncs` FIFO not sourced by any `.conf`) | Amazon CPU governor/perf override daemon |
| 10 | `playermgr` | `started lab126` | `playermgr_limit` LIPC wait (Tier 0) | Audible/GStreamer media player manager |
| 11 | `playermgr_limit` | `started lab126` | None | Moves `playermgr` PID into TTS memory cgroup |
| 12 | `progressivedownloads` | `framework_ready` *(2nd `start on`)* | None | Kindle progressive content download manager |
| 13 | `stackdumpd` | `started lab126` | None | Writes 125+ MB crash core dumps to `/mnt/us` |
| 14 | `ttsorchestrator` | `started lab126 and ekart_ready` | `functions:551` (`check_voice_files`, called only by Tier 1 `asr_setup`) | Ivona TTS orchestrator daemon |
| 15 | `whisperstore` | `framework_ready` *(2nd `start on`)* | None | WhisperSync local/cloud KV store daemon |
| 16 | `xasr` | `start-xasr` | None (`btfd`/`functions` only `stop xasr`) | X11 accessibility screen reader bridge |

*(Note: `wifilocker` is listed in `SAFE_LEAF_OVERRIDES` as a 17th string, but `/etc/upstart/wifilocker.conf` does not exist on stock FW `5.18.1`.)*

---

## Tier 1 — Proven Safe to Disable Next (44 Stock Jobs)

Every job below is mathematically verified to have **zero** `start on`, `stop on`, or emitted-event reverse dependents in Tier 2 or Tier 3, **zero** watchdog references (`system_monitor`, `x_monitor`, `lab126_gui_monitor`, `bootactions_monitor`), and **zero** impact on `wifid`/`wifim`/`wifis`/`cmd`, `recovery-ssh` (`:2223`), `powerd`, `volumd`, `kmc`, or KOReader (`--framework_stop`).

For operational caution (no micro-USB data cable), Tier 1 is tagged into two rollout waves:
- **Wave 1A (37 jobs):** Already orphaned by Tier 0, dead/uninstalled binaries, hardware-absent peripherals, post-`framework_ready` jobs, VoiceView/BT/audio jobs, or one-shot boot diagnostic/OOBE scripts. Zero possibility of stalling `framework_setup`.
- **Wave 1B (7 jobs):** Live resident Amazon cloud/store/policy/reader daemons starting on `started lab126`, `started cmd`, or `contentpack_font_ready` (`archive`, `dpmd`, `phd`, `rcm`, `tmd`, `todo`, `webreader`). Zero Upstart/LIPC reverse dependencies in `/etc/upstart/*`; deploy in a second reboot-verified pass so any unexpected Java `cvm` LIPC quirk is isolated while `:2223` SSH remains guaranteed up.

| # | Job | Wave | Category | `start on` | Reverse-Dependents Proof | Role & Notes |
| ---: | --- | :---: | --- | --- | --- | --- |
| 1 | `archive` | 1B | Cloud / Sync | `started lab126` | **0** (`system_monitor.conf:18` is only a comment mentioning `/var/local/log` archive dir) | Amazon cloud archive/content sync daemon (`respawn`) |
| 2 | `asr` | 1A | Speech / ASR | `start-asr` | **0 in T2/T3** (`eink_ttsd` T1 stops on it; `btfd`/`xasr`/`functions` only check/stop it) | VoiceView screen reader (`asrd`) |
| 3 | `asr_bt_reboot` | 1A | Speech / BT | `started lab126_gui and winmgr_ready or trigger_asr_bt_reboot` | **0** | Restarts VoiceView over BT after reboot if `/var/local/ASR_ON` exists |
| 4 | `asr_bt_userstore` | 1A | Speech / BT | `user_store_available` | **0 in T2/T3** (emits `trigger_asr_bt_reboot` -> only `asr_bt_reboot` T1) | Triggers `asr_bt_reboot` on USBMS disconnect |
| 5 | `asr_setup` | 1A | Speech / ASR | `blanket_loaded_langpicker or audio_device_detected or langpicker_load_complete or user_store_available` | **0 in T2/T3** (emits `start-asr` -> only `asr` T1, `eink_ttsd` T1) | Checks `/var/local/IN_ASR_MODE` on every boot/USB eject |
| 6 | `audiomgrd` | 1A | Audio | *(none — on-demand via `btfd`)* | **0 in T2/T3** (only T1 `asr`/`asr_setup`/`eink_ttsd` and T0 `btfd`) | Audio routing manager (`respawn`) |
| 7 | `btd` | 1A | Bluetooth | *(none — on-demand via `btfd`)* | **0 in T2/T3** (only T0 `btfd` stops it) | Bluetooth stack daemon (`respawn`); re-enable with `btfd` only if using BT page-turner |
| 8 | `chk_enc_errors` | 1A | Telemetry / DL | `started lab126_gui and started pillow` | **0** | Logs `ereader_enc_diagnostic_metric` fastmetric & triggers DL wrong-key factory-reset alert |
| 9 | `chroot` | 1A | Browser | `framework_ready` | **0** (`syslog.conf:18` and `filesystems_var_local.conf:378` guard `/chroot` ops with `\|\| true`) | Creates ~30 bind mounts in `/chroot` for Amazon Chromium browser; disabling also avoids `/chroot/mnt/us` USBMS mount holds |
| 10 | `clickstream_logging` | 1A | Telemetry | `acs_helper_ready` | **0** (already orphaned by T0 `juno-acs-helper`) | Records `POWER_ON` clickstream metric + DEM heartbeat metrics |
| 11 | `dpmd` | 1B | Policy / Cloud | `started lab126` | **0** | Device Policy Manager Daemon (FreeTime / Kids / enterprise policies; `respawn`) |
| 12 | `eink_ttsd` | 1A | Speech / TTS | `start-asr or start-ttsd` | **0 in T2/T3** (only T0 `btfd` and `functions` stop it) | E-Ink Ivona TTS daemon (`einkttsdaemon`, `respawn`) |
| 13 | `ffsd` | 1A | OOBE / Reg | `langpicker_ready` | **0** (`framework_setup.conf:53` checks `com.lab126.ffsd ffsdStatus` with `\|\|` and takes instant 0-delay `else` path when empty) | Amazon Frustration-Free Setup (`ZTS` mode already exits immediately post-shipmode) |
| 14 | `iohwlogs` | 1A | Diagnostics | `started filesystems_var_local` | **0** | One-shot dump of `/proc/iohwlog` into syslog at boot |
| 15 | `kfxreader` | 1A | Stock Reader | `framework_ready` *(2nd `start on`)* | **0** | Amazon KFX book/notebook reader daemon (`respawn`); KOReader does not use it |
| 16 | `kfxview` | 1A | Stock Reader | `framework_ready` *(2nd `start on`)* | **0** | Amazon KFX viewer daemon (`respawn`); KOReader does not use it |
| 17 | `last_debug_info` | 1A | Diagnostics | `started filesystems_var_local` | **0** | One-shot hex dump of `/proc/last_debug_info` to syslog after FIQ crash |
| 18 | `logmgr` | 1A | Telemetry | `started ace_messaging_service` | **0** (already orphaned by T0 `ace_messaging_service`; `shutdown.conf:48` uses `\|\| true` on `CUST_SERVICE` only) | ACS crash/log uploader daemon (`respawn`) |
| 19 | `maruinstall` | 1A | Content | *(none — manual)* | **0** | On-demand `/usr/bin/maruinstall` content installer |
| 20 | `minervaproxy` | 1A | Telemetry | `started minerva_service` | **0** (already orphaned by T0 `minerva_service`) | Minerva telemetry proxy |
| 21 | `monitor_wand_threads` | 1A | WAN / Debug | `started wand` | **0** | Runs internal `/usr/local/bin/pmond_test` only if `/mnt/us/WAN_START_SCRIPT` exists |
| 22 | `otaupd` | 1A | OTA | `started lab126` | **0** | Stock OTA daemon (binary already renamed by `renameotabin`; stops respawn churn + belt-and-suspenders OTA block) |
| 23 | `otav3` | 1A | OTA | `started lab126 and ekart_ready` | **0** | Stock OTAv3 daemon (binary already renamed by `renameotabin`; stops respawn churn + belt-and-suspenders OTA block) |
| 24 | `phd` | 1B | Telemetry / Cloud | `started cmd` | **0** | Amazon Phone Home Daemon (`respawn`) |
| 25 | `printklogs` | 1A | Diagnostics | `started filesystems_var_local` | **0** (`filesystems_var_local.conf:303` only `rm -rf`s `/var/local/printklogs \|\| true` on low space) | Rotates 20 boot logs in `/var/local/printklogs` on eMMC. *(Optional: re-enable only if debugging custom `.ko` kernel panics.)* |
| 26 | `rcm` | 1B | Cloud / Config | `started lab126` | **0** | Amazon Remote Configuration Manager (`respawn`) |
| 27 | `recevent` | 1A | Debug / Wi-Fi | `started system` | **0** | Internal-only Atheros `/opt/ar6k/host/recEvent` logger (already bails on `internal_features_enabled`; PW4 is Broadcom) |
| 28 | `register_oobe` | 1A | OOBE / Reg | `bootactions_ready` | **0** | Registers `/app/KPPOOBEMainApp/oobe.install` into `appreg.db` on every boot |
| 29 | `scanner` | 1A | Indexing | `framework_ready` | **0** | Indexes `/mnt/us/documents` into `cc.db` (`respawn`). **Note:** Existing indexed `koreader.sh`/KUAL stay launchable from stock Home and KOReader scans `/mnt/us` directly, but newly added `/mnt/us/documents/*` scriptlets/books will not appear in stock Home until `scanner` is run |
| 30 | `sshd` | 1A | Dead Debug | `started system` | **0** (`shutdown.conf:55` skips `UP_JOB_STS_NOEXIST` cleanly per `upstart_functions:52`) | Dead internal job referencing absent `/usr/local/sbin/dropbear` (stops boot respawn errors; zero impact on `:2223` `recovery-ssh` or `:2222` KOReader SSH) |
| 31 | `stored` | 1A | Store | `framework_ready` | **0** | Amazon Kindle Store Mesquite WebKit app (`respawn` + `mesquite_functions` self-reboot loop) |
| 32 | `stylus` | 1A | Hardware-Absent | `mounted_varLocal and loaded_modules_dependencies` | **0** (emits `loaded_stylus` -> **0 listeners** in `/etc/upstart/*`) | Kindle Scribe EMR stylus init (already no-op on PW4) |
| 33 | `tmd` | 1B | Cloud / Sync | `started cmd` | **0** | Transfer Manager Daemon — Amazon Whispernet download queue (`respawn`) |
| 34 | `todo` | 1B | Cloud / Sync | `started lab126` | **0** | Amazon To-Do server polling daemon (`respawn`) |
| 35 | `usb_audio_setup` | 1A | Audio | `started deviced and lipcd_started` | **0** | Sends `usbaudioSendEvent 1` to `deviced` for USB OTG VoiceView dongles |
| 36 | `usbnet-autostart` | 1A | Dead Debug | `(started volumd and started usbnetd)` | **0** | Internal factory FQC / `ENABLE_USBNET` helper for absent `/usr/local/sbin/usbnetd` |
| 37 | `usbnetd` | 1A | Dead Debug | `started lab126` | **0 in T2/T3** (only T1 `usbnet-autostart` starts on it; `shutdown.conf:55` skips `NOEXIST`) | Dead internal job referencing absent `/usr/local/sbin/usbnetd` (not used by `volumd` USBMS or NiLuJe USBNetwork) |
| 38 | `vnc` | 1A | Dead Debug | `lxinit_ready` | **0** | Internal factory `x11vnc` server (binary absent on production FW) |
| 39 | `wand` | 1A | WAN | *(none — started by `wandwrapper`)* | **0 in T2/T3** (only T1 `monitor_wand_threads` starts on it) | Cellular WAN modem daemon (`respawn`) |
| 40 | `wandwrapper` | 1A | WAN | `started lab126` | **0** | Cellular WAN launcher (already no-op via `f_wan` on Wi-Fi-only PW4) |
| 41 | `webreader` | 1B | Stock Reader | `contentpack_font_ready` | **0** | Amazon HTML/WebKit book reader daemon (`respawn`); KOReader does not use it |
| 42 | `wfmdelete` | 1A | Waveform Tool | *(none — manual)* | **0** | On-demand LIPC waveform deletion helper (never auto-runs; protects stock `wfm` partition) |
| 43 | `wfmupdate` | 1A | Waveform Tool | *(none — manual)* | **0** | On-demand LIPC waveform flasher (never auto-runs; protects stock `wfm` partition) |
| 44 | `xbath` | 1A | Test Tool | *(none — manual)* | **0** | Internal X11 soak-test tool (`respawn` when manually started) |

### Ready-to-Paste Job Lists for `scripts/phase3_rootfs_debloat.sh`

```sh
# Tier 0 (16 existing stock .conf jobs — 'wifilocker' removed because wifilocker.conf does not exist)
TIER0_LEAF_JOBS="ace_eventmgr ace_messaging_service acedropboxd btfd fastmetrics juno-acs-helper minerva_service minervad perfd playermgr playermgr_limit progressivedownloads stackdumpd ttsorchestrator whisperstore xasr"

# Tier 1 Wave 1A (37 jobs — zero live-framework risk; apply and reboot-verify first)
TIER1_WAVE_A="asr asr_bt_reboot asr_bt_userstore asr_setup audiomgrd btd chk_enc_errors chroot clickstream_logging eink_ttsd ffsd iohwlogs kfxreader kfxview last_debug_info logmgr maruinstall minervaproxy monitor_wand_threads otaupd otav3 printklogs recevent register_oobe scanner sshd stored stylus usb_audio_setup usbnet-autostart usbnetd vnc wand wandwrapper wfmdelete wfmupdate xbath"

# Tier 1 Wave 1B (7 jobs — live resident Amazon lab126/cmd/pre-framework_ready daemons; apply and reboot-verify second)
TIER1_WAVE_B="archive dpmd phd rcm tmd todo webreader"

# Full combined list (60 stock .conf jobs)
SAFE_LEAF_OVERRIDES="$TIER0_LEAF_JOBS $TIER1_WAVE_A $TIER1_WAVE_B"
```

---

## Tier 2 — Conditional / Moderate Risk (15 Stock Jobs)

Disable any job below **only** after accepting its exact documented side effect or satisfying its verification condition:

| # | Job | `start on` | Reverse Dependents / Consumers | Documented Side Effect / Risk | Condition to Disable Safely |
| ---: | --- | --- | --- | --- | --- |
| 1 | `cgroups` | `started system_setup` | `/sys/fs/cgroup/memory/tts` used by Tier 0 `playermgr_limit` | 0 idle RAM (mounts cgroup tmpfs at boot and exits); unknown whether any stock binary (`pmond`/`cvm`) reads `/sys/fs/cgroup/memory` | Verify no stock binary requires `/sys/fs/cgroup/memory` (negligible gain) |
| 2 | `console` | `started system` | None (`getty` on `/dev/ttymxc0`) | Kills hardware 1.8V serial UART unbrick console and skips `uart_clk_state=0` gate setup (`console.conf:18`) for ~0.5 MB RSS | Only if you permanently forfeit serial UART recovery |
| 3 | `cron` | `started system` | `shutdown.conf:59` (`f_upstart_job_stop_timeout`, skips `NOEXIST`) | Stops `*/15 * * * * /usr/sbin/tinyrot`; `/var/log/messages` on 64 MB `/var` tmpfs will fill up over multi-week uptimes and crash D-Bus/SSH | Keep `cron` and prune telemetry entries in `/etc/crontab/root` instead (keep `tinyrot`) |
| 4 | `deviced` | `started powerd` | `usb_audio_setup` (T1); `shutdown_showimage:47` (`com.lab126.deviced`) | May break USB charging state events (`bd71827_ac`), USB-plug wake, or `volumd` USB drive-mode triggers | Test live (`stop deviced`) with USB charger & data/KOReader battery icon before persisting |
| 5 | `fuelgauge` | `started filesystems` | None | One-shot boot script (0 idle RAM); skips `JTWELVE-1573` fuel-gauge `dev_flags` bit-1 fix | No benefit to disabling |
| 6 | `ipcservicemanager` | `started system_setup` | `/dev/binder` IPC for KPP C++/React Native stack (`KPPMainApp`, `JunoStatusBarDriver`, `BootActionsApplication`) | Breaks stock KPP UI / statusbar and risks crashing `bootactions` -> `bootactions_monitor` reboot loop if `ENABLE_KPP_BOOT` is ever set | Only if entire KPP/stock GUI stack (`lab126_gui`, `kppmainapp`, `statusbar`, `bootactions`) is bypassed |
| 7 | `kindle` | `started poll_daemons and started kb and started pillow and started cmd` | None | Empty 4-line Upstart milestone target (0 processes, 0 RAM/CPU); external scripts checking `status kindle` fail | No benefit to disabling |
| 8 | `kppmainapp` | `framework_ready` *(2nd `start on`)* | None | **Breaks stock Kindle Home / Library UI** — cannot tap `koreader.sh` or KUAL from screen (already stopped live by `--framework_stop`) | Only if booting directly into KOReader via a verified boot launcher / `:2223` SSH |
| 9 | `ota-update` | *(none — manual)* | `dbus.conf:25` & `lab126_gui.conf:25` check status (safe on `NOEXIST`); emits `ota-update` | 0 idle RAM (never auto-starts); disabling blocks manual "Update Your Kindle" `.bin` installs (including jailbreak hotfixes!) | Keep enabled; `otaupd`/`otav3` (Tier 1) + `renameotabin` already block automatic Amazon OTAs |
| 10 | `poll_daemons` | `framework_ready` | `kindle.conf:4` (`start on started poll_daemons ...`) | Disables `pmond` RAM-pressure daemon in stock UI (already stopped live by `--framework_stop`) and leaves `kindle` milestone unreached | Safe if stock UI is only used transiently to tap KOReader |
| 11 | `splash` | `start_splash` | None | Removes animated boot progress bar during `framework` startup (0 idle RAM after boot; makes boot appear frozen for ~15–20 s) | Cosmetic only; safe if headless/minimal boot desired |
| 12 | `statusbar` | `started lab126_gui or started langpicker` | None | **Breaks stock Kindle top status bar & Quick Settings shade** (Wi-Fi/Airplane/Settings/Frontlight in stock UI; already stopped live by `--framework_stop`) | Only if never configuring Wi-Fi/Settings from stock Kindle UI |
| 13 | `tmpfs_scan` | `tmpfs_scan` | Triggered by `cron` | 0 idle RAM; removes safety valve that truncates `/tmp/*.err` if `/tmp` exceeds 80% full | Keep enabled (protects 64 MB `/var` tmpfs) |
| 14 | `wi` | `started dynconfig and started dbus` | `emits x_should_start` -> `x.conf:2`; `shutdown.conf:55` | Conditional WetInk stylus emitter for `x_should_start` (`SHOULD_SKIP_X_PRELAUNCH=true`); exits immediately in `pre-start` on non-stylus boards (0 idle RAM), but `/etc/sysconfig/board_variables` is not in `stock-configs.tar.gz` | Verify `SHOULD_SKIP_X_PRELAUNCH != true` in `/etc/sysconfig/board_variables` on-device first (0 runtime gain) |
| 15 | `zram_setup` | `devcap_ready` | None | Removes 128 MB `/dev/zram0` swap; stock Kindle UI uses ~15 MB active swap and large PDFs/CBZs in KOReader risk OOM kill | Only if staying exclusively in `--framework_stop` KOReader with light EPUBs (not recommended; `vm.swappiness=20` keeps ZRAM idle) |

---

## Tier 3 — Hard Do-Not-Touch Core (56 Stock Jobs + `recovery-ssh`)

Disabling any job in this table stalls boot, breaks Wi-Fi / `:2223` recovery SSH / power / USBMS, trips a hard-reboot or Airplane Mode watchdog, or removes jailbreak recovery.

### 3A. Boot, Storage, Hardware, IPC & Shutdown Spine (27 Stock Jobs)

| # | Job | Exact Dependency / Proof Line | Consequence if Disabled |
| ---: | --- | --- | --- |
| 1 | `system` | `system.conf:3` (`start on startup`); `filesystems.conf:3`, `syslog.conf:1`, `network.conf:3`, `system_cramfs_loopbacks.conf:1` (`started system`); `system_monitor.conf:1` (`stopped system`) | Mounts `/dev`, `/var` tmpfs, starts `udevd`, emits `skip_tee_supplicant` (`system.conf:26`); hard brick |
| 2 | `system_monitor` | `system_monitor.conf:1` (`stopped modules\|display\|... RESULT!=ok or stopped system`) | Core early-boot crash recovery watchdog |
| 3 | `syslog` | `filesystems.conf:3` (`and started syslog`); `system_cramfs_loopbacks.conf:1` (`and started syslog`) | Hard boot stall before `modules` and `filesystems` start |
| 4 | `system_cramfs_loopbacks` | `system_cramfs_loopbacks.conf:42` (`f_emit mounted_fs_loopbacks`) -> `modules.conf:1` (`start on mounted_fs_loopbacks`) | Mounts squashfs system loopbacks; `modules` and `filesystems` never start |
| 5 | `modules` | `modules.conf:25` (`loaded_modules_dependencies`), `loaded_fuse`, `loaded_ppp_async`/`loaded_cdc_ncm`, `loaded_fakekey` -> `filesystems.conf:3`, `display.conf:3`, `touch.conf:1`, `system_setup.conf:1`; `system_monitor.conf:1` | Kernel modules never load; `filesystems`, `display`, `touch`, `system_setup` never start |
| 6 | `filesystems` | `filesystems_keys.conf:3` (`start on started filesystems`); `system_monitor.conf:1` | Root barrier for all persistent mounts and clean `shutdown.conf:86` unmount |
| 7 | `filesystems_keys` | `filesystems_pdata.conf:1` (`start on started filesystems_keys`); `system_monitor.conf:1` | Stalls `filesystems_pdata`, `sys_flags`, `filesystems_var_local`, and entire boot |
| 8 | `filesystems_pdata` | `sys_flags.conf:1` & `filesystems_nh.conf:2` (`started filesystems_pdata`); `system_monitor.conf:1` | Stalls `/var/local` and `/mnt/us` mount chains |
| 9 | `sys_flags` | `filesystems_var_local.conf:4` (`start on started sys_flags and ...`) | Even with empty `flagfuncs`, disabling stalls `filesystems_var_local` forever |
| 10 | `filesystems_var_local` | `filesystems_var_local.conf:136,367,373` (`session_keeper_skipped`, `migrate_DB`, `mounted_varLocal`) -> `dbus.conf:5`, `display.conf:3`, `touch.conf:1`, `filesystems_nh.conf:2`, `filesystems_setup.conf:3`; `system_monitor.conf:1` | `/var/local` never mounts; `dbus`, `display`, `touch`, `userstore` never start |
| 11 | `migrate_db` | `migrate_db.conf:1,51` (`start on migrate_DB` -> `f_emit mounted_varLocal`) | If `LOCALVAR_DBUPGRADE` is absent (reset/restore), `filesystems_var_local` delegates `mounted_varLocal` to `migrate_db` |
| 12 | `filesystems_nh` | `filesystems_userstore.conf:4` (`started filesystems_nh`); `filesystems_nh.conf:94` (`mounted_nh`) -> `n_setup.conf:1` | Stalls `/mnt/us` mount and `n_ready` (`lab126_gui`) |
| 13 | `n_setup` | `n_setup.conf:23` (`f_emit n_ready`) -> `lab126_gui.conf:1` (`start on n_ready and ...`) | `lab126_gui` never starts |
| 14 | `filesystems_userstore` | `filesystems_setup.conf:3` (`started filesystems_userstore`); `filesystems_userstore.conf:86` (`mounted_userstore`) -> `battery.conf:4`, `ekart_setup.conf:1`; `system_monitor.conf:1` | `/mnt/us` (KOReader, SSH keys, books) never mounts; `system_setup` never starts |
| 15 | `filesystems_setup` | `system_setup.conf:1` (`and started filesystems_setup`); `system_monitor.conf:1` | Stalls `system_setup` -> `devcap` -> `dbus` -> `lab126` |
| 16 | `prereg` | `system_monitor.conf:1` (`stopped prereg RESULT!=ok`); `prereg.conf:1` | Maintains `/var/local/appreg.db` integrity and `framework:javausers` ownership |
| 17 | `network` | `system_monitor.conf:1` (`stopped network RESULT!=ok`); `network.conf:3` | Brings up `lo 127.0.0.1`, hostname, and base `/etc/sysconfig/iptables` |
| 18 | `display` | `display:5` (`initctl emit --no-wait start_x`) -> `x_prelaunch.conf:4`; `display.conf:19` (`display_ready`) -> `battery.conf:4`; `system_monitor.conf:1` | Loads EPDC drivers; without it `battery`, `system_setup`, and `x` never start |
| 19 | `touch` | `touch.conf:10` (`f_emit loaded_touch`) -> `system_setup.conf:1` (`and loaded_touch`) | Loads `goodix-ts` touchscreen (`/dev/input/event2`) and unblocks `system_setup` |
| 20 | `battery` | `battery.conf:15` (`f_emit battery_ready`) -> `system_setup.conf:1` (`start on battery_ready and ...`); `system_monitor.conf:1` | Stalls `system_setup` -> `dbus` -> `lab126` |
| 21 | `system_setup` | `devcap.conf:1` & `system_setup_after_shpm.conf:2` (`start on started system_setup`) | Gate to `devcap`, `dbus`, and `lab126`; clears `system` reboot counter |
| 22 | `system_setup_after_shpm` | `lab126.conf:3` (`start on started system_setup_after_shpm and started demd`) | `lab126` (`powerd`, `wifid`, `cmd`, `volumd`) never starts |
| 23 | `devcap` | `devcap-daemon` emits `devcap_ready` -> `dbus.conf:5` (`start on devcap_ready and ...`), `zram_setup.conf:1` | `dbus` never starts; kills all LIPC, Wi-Fi, power, and X11 |
| 24 | `dbus` | `dbus.conf:31` (`f_emit dbus_ready`) -> `demd.conf:1`, `home_wait.conf:1`; `lipcd.conf:1` & `x_prelaunch.conf:4` (`started dbus`) | System bus required by LIPC, `demd`, `lab126`, `wifid`, `powerd`, `x` |
| 25 | `lipcd` | `lipcd.conf:1` (`start on started dbus`); `lipc-daemon` hosts core LIPC props/events | Core IPC daemon used by `powerd`, `wifid`, `cmd`, `volumd`, KOReader |
| 26 | `demd` | `lab126.conf:3` (`start on started system_setup_after_shpm and started demd`) | **Gate 3 trap:** kills `lab126`, `powerd`, `wifid`, `volumd`, `recovery-ssh` |
| 27 | `shutdown` | `shutdown.conf:3` (`start on runlevel [06]`) | Cleanly stops services, rotates logs, syncs/unmounts `/var/local` and `/mnt/us`, remounts root RO before `reboot -f`/`poweroff -f` |

### 3B. `lab126` Core Runtime & Custom Recovery SSH (10 Stock Jobs + 1 Custom)

| # | Job | Exact Dependency / Proof Line | Consequence if Disabled |
| ---: | --- | --- | --- |
| 28 | `lab126` | `powerd.conf:4`, `cmd.conf:1`, `wifid.conf:1`, `volumd.conf:1`, `dynconfig.conf:1`, `appmgrd.conf:1` (`start on started lab126`) | Collapse point for all core non-GUI daemons; kills Wi-Fi, power, USBMS, SSH |
| 29 | `powerd` | `ekart_setup.conf:1` (`and started powerd`); `langpicker.conf:29` (reboots if `powerd` LIPC fails!); `deviced.conf:4` | Manages sleep/suspend, hall cover wake, frontlight (`flIntensity`), battery telemetry; `langpicker` reboots if missing |
| 30 | `cmd` | `cmd.conf:1` (`start on started lab126`); `lab126_gui.conf:42` & `framework_setup.conf:88` (`com.lab126.cmd wirelessEnable`) | Connection Manager Daemon; required for Wi-Fi radio control (`wirelessEnable`) and KOReader Wi-Fi toggle |
| 31 | `wifid` | `wifid.conf:1` (`start on started lab126`); `recovery-ssh.conf` (`start on started wifid`) | Wi-Fi manager daemon; spawns `wifim` & `wifis`; disabling kills Wi-Fi and `:2223` recovery SSH |
| 32 | `wifim` | `wifim.conf:3` (started programmatically by `wifid`) | Loads `bcmdhd` Wi-Fi kernel driver; disabling kills `wlan0` |
| 33 | `wifis` | `wifis.conf:3` (started programmatically by `wifid`); `shutdown.conf:55` | Runs `wpa_supplicant` on `wlan0`; disabling kills Wi-Fi association |
| 34 | `volumd` | `volumd.conf:1` (`start on started lab126`); `userstore_common_utils:159` (`com.lab126.volumd driveModeState`) | USB mass-storage volume manager; KOReader `SIGSTOP`s/resumes it cleanly |
| 35 | `dynconfig` | `x_prelaunch.conf:4` (`and started dynconfig`); `wi.conf:3` (`start on started dynconfig and started dbus`) | **Gate 3 trap:** `x_prelaunch` never emits `x_should_start`, stalling X11 and stock UI |
| 36 | `home_wait` | `home_wait.conf:9,16` (`lipc-wait-event -s 180 com.lab126.appmgrd appStarted` -> `echo "ondemand" > .../scaling_governor`) | Undoes boot-time `performance` (`996 MHz`) set in `system.conf:60`; disabling leaves CPU pinned at `996 MHz` (`-208 mW`) on stock boot |
| 37 | `appmgrd` | `home_wait.conf:9` (`com.lab126.appmgrd appStarted`); `appmgrd.conf:1` (`start on started lab126`) | Manages stock Home / KUAL / scriptlet app launches and triggers `home_wait` return to `ondemand` |
| *C1* | **`recovery-ssh`** *(custom)* | `scripts/phase3_rootfs_debloat.sh:33` (`start on started wifid`, key-only Dropbear on `:2223`) | **Gate 4 lifeline:** sole wireless recovery shell if stock GUI/KOReader ever fails to start; must always survive rollbacks |

### 3C. X11, Stock GUI Boot Chain, Watchdogs, Counter-Cleaners & Jailbreak Bridge (19 Stock Jobs)

| # | Job | Exact Dependency / Proof Line | Consequence if Disabled |
| ---: | --- | --- | --- |
| 38 | `x_prelaunch` | `x_prelaunch.conf:9,17` (`emits x_should_start`) -> `x.conf:2` (`start on x_should_start`) | X11 never starts; blocks `ekart_setup`, `langpicker`, `lab126_gui`, KOReader launch |
| 39 | `x` | `x.conf:5-6` (`emits blanket_loaded_langpicker`, `lxinit_ready`) -> `x_setup.conf:3`, `langpicker.conf:4`; `x_monitor.conf:2` | Runs `lxinit` (`Xorg`, `blanket`, `awesome`); required for screensaver/blanket ioctls and clean stock UI return from KOReader |
| 40 | `x_setup` | `x_setup.conf:6,17` (`emits x_setup_ready`) -> `bootactions.conf:1`, `ekart_setup.conf:1`, `langpicker.conf:4`; `x_monitor.conf:2` | Stalls `ekart_setup`, `bootactions`, `langpicker`, `lab126_gui` |
| 41 | `x_monitor` | `x_monitor.conf:2` (`stopped x\|x_setup\|langpicker RESULT!=ok`) | Core X11 crash supervisor (0 idle RAM unless X crashes) |
| 42 | `x_cleanup` | `x_cleanup.conf:12-13` (`f_monitor_persist_clear_count x`) | Only job clearing persistent `x.restarts`; disabling risks eventual `SHUTDOWN_MODE_CUST_SERVICE` Repair halt |
| 43 | `ekart_setup` | `ekart_setup.conf:4,19` (`f_emit ekart_ready`) -> `bootactions.conf:1`, `lab126_gui.conf:1` | Even when `ekart-installer` is absent, `ekart_ready` is mandatory for `bootactions` and `lab126_gui` |
| 44 | `bootactions` | `bootactions.conf:4,34` (`f_emit bootactions_ready`) -> `langpicker.conf:4`; `bootactions_monitor.conf:1` | Even when `ENABLE_KPP_BOOT` is absent, `post-start` emits `bootactions_ready` required by `langpicker` |
| 45 | `bootactions_monitor` | `bootactions_monitor.conf:1` (`stopped bootactions RESULT!=ok`) | Supervises `bootactions` (0 idle RAM unless `bootactions` fails) |
| 46 | `langpicker` | `langpicker.conf:7,56` (`f_emit langpicker_ready`) -> `lab126_gui.conf:1`, `x_cleanup.conf:2`; `langpicker.conf:29` (`flStartup 1`); `x_monitor.conf:2` | Initializes frontlight (`flStartup 1`) and emits `langpicker_ready` required by `lab126_gui` and `x_cleanup` |
| 47 | `lab126_gui` | `contentpackd.conf:1`, `contentpack_fonts_dependency.conf:1`, `kb.conf:3`, `pillow.conf:1` (`started lab126_gui`) | GUI collapse point cleanly stopped/restarted by KOReader `--framework_stop` |
| 48 | `lab126_gui_monitor` | `lab126_gui_monitor.conf:2` (`stopped kb\|framework\|framework_setup RESULT!=ok`) | **Gate 3 trap:** GUI crash supervisor (0 idle RAM; tied to `lab126_gui` recovery state machine) |
| 49 | `lab126_gui_setup` | `lab126_gui_setup.conf:1,10-11` (`f_monitor_persist_clear_count lab126_gui`) | Only job clearing persistent `lab126_gui.restarts`; disabling risks eventual **Airplane Mode lockout (`wirelessEnable=0`)** |
| 50 | `contentpackd` | `contentpack_fonts_dependency.conf:11-21` polls `com.lab126.contentpackd fontsMountedState` / `fontsMounted` | **Gate 3 trap:** disabling causes a 10-second boot stall on every `lab126_gui` start (already stopped live by `--framework_stop`) |
| 51 | `contentpack_fonts_dependency` | `contentpack_fonts_dependency.conf:4,23` (`f_emit contentpack_font_ready`) -> `framework.conf:1` | Without `contentpack_font_ready`, `framework` never starts |
| 52 | `framework` | `framework_setup.conf:5` (`start on started framework`); `lab126_gui_monitor.conf:2` (`stopped framework RESULT!=ok`) | Hosts stock Kindle KAF/scriptlet/KUAL booklet runtime; cleanly stopped by KOReader `--framework_stop` |
| 53 | `framework_setup` | `framework_setup.conf:13,173` (`f_emit framework_ready`) -> `lab126_gui_setup.conf:1`, `kmc.conf:7`, `kppmainapp.conf:4`; `lab126_gui_monitor.conf:2` | Loads `usb` blanket module, cleans up boot splash, emits `framework_ready` for `kmc` and `lab126_gui_setup` |
| 54 | `kb` | `lab126_gui_setup.conf:1` (`and started kb`); `lab126_gui_monitor.conf:2` (`stopped kb RESULT!=ok`); `kindle.conf:4` | Required for `lab126_gui_setup` counter reset and stock UI input (already stopped live by `--framework_stop`) |
| 55 | `pillow` | `lab126_gui_setup.conf:1` (`and started pillow`); `langpicker.conf:93,109`; `kindle.conf:4` | Required for `lab126_gui_setup` counter reset and system dialogs (already stopped live by `--framework_stop`) |
| 56 | `kmc` | `kmc.conf:7,18` (`start on framework_ready`; runs `/mnt/us/emergency.sh`, fixes `/var/local/mkk`, `/var/local/kmc`, SUID `gandalf`) | **NiLuJe / KMC Jailbreak Bridge**; disabling breaks emergency recovery script and jailbreak/hotfix/KUAL permissions |

---

## `/etc/hosts` Telemetry Sinkhole Audit

### 1. Findings from `stock-configs.tar.gz` (`/etc/upstart/*`, `/etc/hosts`, `/etc/pmond/pmond_system.conf`)
- **Stock `/etc/hosts`** contains only:
  - `127.0.0.1 localhost.localdomain localhost kindle`
  - `192.168.15.200 usbnet-host-gw`
- **Hardcoded runtime Amazon endpoints in `/etc/upstart/*`: Zero.** The only external domains appearing in `/etc/upstart/*` are comments (`upstart.ubuntu.com/cookbook/#normal-exit` in `asr.conf:9` and `stored.conf:9`, internal Amazon doc links `https://quip-amazon.com/...` in `filesystems_var_local.conf:13,151`, and author email `nawad@lab126.com` in `makexconfig:2`).
- **Where runtime endpoints actually live:** `prereg.conf:19` loads `/opt/var/local/reg/ServerConfig.db` into `/var/local/appreg.db` (not included in `stock-configs.tar.gz`).

### 2. Missing Domains Already Documented in Repo (`plans/02-software-interface-plan.md` §3.4 vs `scripts/phase3_rootfs_debloat.sh`)
`scripts/phase3_rootfs_debloat.sh` currently sinkholes 9 domains (`device-metrics-us.amazon.com`, `device-metrics-us-2.amazon.com`, `unagi-na.amazon.com`, `msh.amazon.com`, `fls-na.amazon.com`, `dp-gw-na.amazon.com`, `fints-g7g.amazon.com`, `firs-ta-g7g.amazon.com`, `todo-ta-g7g.amazon.com`), but **omits 3 domains** already specified in [`plans/02-software-interface-plan.md`](/home/bazzite/git/kindle/plans/02-software-interface-plan.md) §3.4:

```text
0.0.0.0 det-ta-g7g.amazon.com
0.0.0.0 softwareupdates.amazon.com
0.0.0.0 kindlesoftwareupdates.amazon.com
```

### 3. On-Device Follow-Up to Extract Remaining `ServerConfig.db` Endpoints (Read-Only)
When SSH access is next used on the Kindle, extract the device's exact remaining Amazon endpoint hostnames from `/var/local/appreg.db` / `/opt/var/local/reg/ServerConfig.db` before adding any further entries:

```sh
sqlite3 /var/local/appreg.db \
  "SELECT DISTINCT value FROM properties WHERE value LIKE '%.amazon.%' OR value LIKE '%.amazonaws.%' OR value LIKE '%.a2z.%' OR value LIKE '%.cloudfront.%';" \
  | grep -Eo '[a-zA-Z0-9.-]+\.(amazon\.com|amazonaws\.com|a2z\.com|cloudfront\.net)' \
  | sort -u
```

**Do-Not-Sinkhole Guardrails (per `02-software-interface-plan.md` §3.4):** Never sinkhole `github.com`, `objects.githubusercontent.com`, or broad `s3.amazonaws.com` (needed by KOReader OTA/dictionary downloads); captive-portal probing is already neutralized cleanly via `/mnt/us/WIFI_NO_NET_PROBE` (`wifid.conf:39`).
