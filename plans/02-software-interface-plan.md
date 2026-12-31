# Software & Interface Layer Plan — Kindle Paperwhite 4 (`amzn,imx6sll-rex`)

**Scope:** Init/Upstart -> OS services -> networking & power -> reader engine -> UI, wireless workflow, and optional plugins.  
**Target Device:** Kindle Paperwhite 4 (10th Gen, `amzn,imx6sll-rex`, i.MX6SLL, 512 MB RAM / 490 MB usable + 128 MB `zram0`), Firmware `5.18.1`, KOReader `v2026.03`.  
**Guiding Principle:** Strictly phased by reversibility, anchored to the **no micro-USB data cable** constraint (all current cables are charge-only, making Wi-Fi + SSH the sole recovery lifeline).

---

## Verified Baseline State

Facts verified directly from [`probe/sysprobe.txt`](/home/bazzite/git/kindle/probe/sysprobe.txt), [`probe/full_map.txt`](/home/bazzite/git/kindle/probe/full_map.txt), and read-only inspection of the live device:

- **Storage:**
  - Rootfs `/dev/root` (`/dev/mmcblk1p8`, 493.6 MB): **453.1 MB used, 30.2 MB free (94% full)**. Never store backups on `/`.
  - Userstore `/mnt/us` (FUSE `fsp` over vFAT `/dev/mmcblk1p10`, 6.1 GB): **785 MB used, 5.3 GB free**. Contains two dead Java crash dumps (`cvm_2418_*.core` 126.0 MB + `cvm_32204_*.core` 122.3 MB = **248.3 MB junk**), two 0-byte `Indexer_Dump_*.txt` files, and `Filler.ps1` (2.5 KB jailbreak leftover).
  - `/var/local` (`/dev/mmcblk1p9`, 231.9 MB): 46.4 MB used, 172.7 MB free.
- **Memory & Draw (Current Idle with KOReader + Wi-Fi + SSH):**
  - RAM: **285–294 MB used / 196–205 MB free**, plus **14–15 MB active `zram0` swap**.
  - Battery draw: **~211 mA average / ~244 mA instantaneous** (`bd71827_bat`), with daily **`02:45 AM` RTC wakeups** (`bd71827_rtc_set_alarm`) staying awake ~114 s each night.
- **Current Launch Path (Why ~60 Upstart Jobs Remain Alive):**
  - KOReader is launched via the scriptlet `/mnt/us/documents/koreader.sh`, which runs `/mnt/us/koreader/koreader.sh --kual --asap`.
  - `--asap` keeps `lab126_gui` running (stopping only `TOGGLED_SERVICES` and `SIGSTOP`ing `awesome` and `volumd`). Consequently, Java `cvm` (`-Xmx45m -Xms45m`), `KPPMainApp`, `pillow`, `statusbar`, `kb` (9.6 MB), `Xorg` (4.9 MB), `blanket` (4.3 MB), `contentpackd` (3.4 MB), `whisperstore`, `progressivedownloads`, `fastmetrics` (6.1 MB), `juno-acs-helper`, and `poll_daemons` (`pmond`, 3.3 MB) all remain resident alongside base telemetry/cloud/audio/TTS daemons (`minervad`, `minerva_service`, `ace_eventmgr`, `ace_messaging_service`, `acedropboxd`, `btfd`, `dpmd`, `playermgr`, `ttsorchestrator`/`IvonaEinkOrchestratorDaemon`, `xasr`, `perfd`, `stackdumpd`, `deviced`, `wifilocker`, `cron`).
- **Critical SSH Finding (Security & Recovery Gap):**
  - Stock `/etc/upstart/sshd.conf` references `/usr/local/sbin/dropbear`, which **does not exist**; NiLuJe's `USBNetwork` is **not** installed (only `MRInstaller`, `koreader`, `kterm`, and `renameotabin` exist in `/mnt/us/extensions/`).
  - The **only** listening SSH daemon is KOReader's `SSH.koplugin` (`/mnt/us/koreader/dropbear -E -R -p2222 -P /tmp/dropbear_koreader.pid -n`).
  - Two immediate consequences:
    1. **Security:** `SSH_allow_no_password = true` (`-n`) currently allows passwordless root login from any LAN host on port 2222.
    2. **Recovery:** SSH only runs *after* stock UI boots and the user manually opens KOReader. If a rootfs edit ever prevents the UI from launching KOReader, there is **no SSH and no USB data cable**.
- **OTA Protection:** `renameotabin` is already active (`/usr/bin/otaupd.bck` and `/usr/bin/otav3.bck` exist).
- **Available Transfer Binaries:** `/usr/bin/curl`, `/usr/bin/wget`, `/bin/tar`, `/bin/gzip`, `/bin/busybox`, `/mnt/us/koreader/dropbear`. Neither `rsync` nor `sftp-server` is currently installed.

```mermaid
flowchart TD
    BOOT["Kernel + Upstart (system -> filesystems -> dbus -> demd)"] --> LAB["lab126 (powerd, wifid/wifim/wifis, cmd, volumd, lipcd)"]
    BOOT --> X["x (Xorg, blanket, awesome) <- requires dynconfig"]
    LAB --> BLOAT1["Base Telemetry / Audio / Cloud (minerva*, ace_*, ttsorchestrator, btfd, playermgr, dpmd, perfd, stackdumpd)"]
    X --> GUI["lab126_gui (framework/cvm, kppmainapp, pillow, statusbar, kb, fastmetrics, pmond, contentpackd)"]
    GUI -->|"Current: --asap (keeps GUI alive)"| KO["KOReader LuaJIT + CREngine + SSH.koplugin (:2222)"]
    GUI -.->|"Phase 1/2: --framework_stop (stops lab126_gui)"| KO
    LAB -.->|"Phase 0/3 Gate: Independent Recovery Dropbear (:2223)"| SSHREC["Boot-Level Key-Only SSH"]
```

---

## Phase 0 — Safety Net & Wireless-First Workflow

**Reversibility:** 100% safe, zero rootfs edits.  
**Goal:** Eliminate passwordless root exposure, establish reliable wireless access and backups, reclaim 248 MB of dead dumps, and capture clean before-metrics.

### 0.1 Lock Down KOReader SSH to Pubkey-Only
Verified in `/mnt/us/koreader/plugins/SSH.koplugin/main.lua`: KOReader's patched Dropbear reads `/mnt/us/koreader/settings/SSH/authorized_keys`, and setting `SSH_key_only_auth = true` switches the launch flag from `-n` (allow blank password) to `-s` (disable password logins).

1. **Install workstation public key** (e.g. `~/.ssh/id_ed25519.pub`) into `/mnt/us/koreader/settings/SSH/authorized_keys` (ensure clean Unix LF endings, `chmod 600` if on POSIX path; on FUSE `/mnt/us` permissions are emulated `777`, which KOReader's patched Dropbear accepts).
2. **Test pubkey authentication FIRST** while passwordless fallback is still active:
   `ssh -p 2222 -i ~/.ssh/id_ed25519 -o PasswordAuthentication=no root@192.168.100.32 id`
3. **Disable passwordless root login** in KOReader UI (`Network -> SSH server -> Login with key only`) or in `/mnt/us/koreader/settings.reader.lua`:
   - `["SSH_key_only_auth"] = true`
   - `["SSH_allow_no_password"] = false`
4. **Restart SSH server** inside KOReader and verify that `ssh -p 2222 -o PubkeyAuthentication=no root@192.168.100.32` is rejected.
5. **Pin LAN address & SSH client config:** Add a DHCP reservation for the Kindle's MAC at `192.168.100.32` on the router, and add a `Host kindle` stanza in `~/.ssh/config` (`HostName 192.168.100.32`, `Port 2222`, `User root`, `IdentityFile ~/.ssh/id_ed25519`, `ServerAliveInterval 15`).

### 0.2 Clean `/mnt/us` Junk & Suppress Amazon Wi-Fi Connectivity Probes
1. Remove dead Java core dumps and empty indexer logs:
   - `/mnt/us/cvm_2418_025-juno_1801_moonshine_rex-441761.core` (126.0 MB)
   - `/mnt/us/cvm_32204_025-juno_1801_moonshine_rex-441761.core` (122.3 MB)
   - `/mnt/us/Indexer_Dump_1778551708119.txt`, `/mnt/us/Indexer_Dump_1778552040693.txt`
   - Archive or delete `/mnt/us/Filler.ps1` (2.5 KB jailbreak artifact).
2. Create `/mnt/us/WIFI_NO_NET_PROBE` (empty file):
   - Verified directly in `/etc/upstart/wifid.conf`: `[ -e /mnt/us/WIFI_NO_NET_PROBE ] && PARAMS="$PARAMS -n"`.
   - Stops `wifid` from probing Amazon's captive-portal/connectivity endpoint on every Wi-Fi associate. Instant rollback: delete the file.
3. Verify OTA neutralization remains intact: confirm `/usr/bin/otaupd` and `/usr/bin/otav3` are absent while `.bck` backups exist.

### 0.3 Off-Device Backup (Mandatory Before Phase 2/3)
Pull a timestamped snapshot over SSH to the workstation (`/home/bazzite/git/kindle/backups/baseline/`):
- `/etc/upstart/` (all stock `.conf` files and scripts)
- `/etc/hosts`, `/etc/crontab/root`, `/etc/sysconfig/iptables`, `/etc/pmond/pmond_system.conf`
- `/mnt/us/koreader/settings.reader.lua`, `/mnt/us/documents/koreader.sh`

### 0.4 Baseline Metrics Capture Protocol
Run one consistent, read-only measurement snapshot before any tuning and after every phase:
- **Memory:** `free -m`, `/proc/swaps`, and top 15 processes by `VmRSS` (`/proc/[0-9]*/status`).
- **Active Current Draw:** Read `/sys/class/power_supply/bd71827_bat/uevent` (`CURRENT_NOW`, `CURRENT_AVG`, `CAPACITY`, `VOLTAGE_NOW`) in two controlled states after 60 s settle:
  1. Active reading screen, frontlight fixed at level 3 (`flRawIntensity=95`), **Wi-Fi ON + SSH idle**.
  2. Active reading screen, frontlight fixed at level 3, **Wi-Fi OFF** (logged locally to `/tmp/batt_log.txt` over 5 min, read back later via SSH).
- **Overnight Sleep Drain & Wakeups:** Sleep for 8+ hours with Wi-Fi OFF; record battery `%` delta and `dmesg | grep -E 'bd71827_rtc_set_alarm|falcon_blk_resume'`.
- **UX Latency:** Cold KOReader launch (tap to rendered page), EPUB book open (`The Elephant in the Brain`), 20 consecutive page turns (timed + subjective ghosting/input lag), and top menu open.

### 0.5 Boot-Level Recovery SSH Gate (Required Before Phase 3, Optional for Phases 1–2)
Phases 1 and 2 never modify `/dev/mmcblk1p8`, so a hard reboot always restores stock Kindle UI and KOReader SSH. **Before entering Phase 3**, establish an SSH server that starts at boot independently of `x`, `lab126_gui`, `framework`, and KOReader:
- **Option A (Recommended — Minimal Native Recovery Job):** Add a lightweight Upstart job `/etc/upstart/recovery-ssh.conf` (`start on started wifid`, `stop on stopping wifid`, `respawn`) that:
  1. Copies `/mnt/us/koreader/dropbear` to `/var/tmp/dropbear-recovery` (avoiding FUSE/vFAT issues),
  2. Opens `iptables -I INPUT 1 -i wlan0 -p tcp --dport 2223 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT`,
  3. Runs `/var/tmp/dropbear-recovery -F -E -s -p 2223 -r /mnt/us/koreader/settings/SSH/dropbear_ed25519_host_key` with `HOME` / relative working dir `/mnt/us/koreader` so it reads `settings/SSH/authorized_keys` (key-only `-s`, zero password auth).
- **Option B (Alternative — NiLuJe USBNetwork KUAL Package):** Install USBNetwork via `MRInstaller`, configure `WIFI_SSH=true`, `USE_OPENSSH=false`, `SSH_ONLY=true`. Bonus: bundles ARMv7 `rsync` and `sftp-server`. Tradeoff: heavier footprint and adds another third-party daemon layer.
- **Verification Gate:** Reboot the Kindle, do **not** open KOReader, and verify `ssh -p 2223 root@192.168.100.32` connects cleanly from the stock Home screen.

---

## Phase 1 — 100% Runtime-Reversible Experiments

**Reversibility:** 100% runtime-only (zero persistent rootfs edits). A reboot—or `start lab126_gui`—restores stock behavior immediately.  
**Goal:** Quantify RAM, current draw, and snappiness gains live before making anything persistent, and validate watchdog safety and the `02:45 AM` RTC wakeup culprit.

### 1.1 Test No-Framework KOReader (`--framework_stop`)
Verified in `/mnt/us/koreader/koreader.sh`: launching with `--kual --framework_stop` traps `SIGTERM`, executes `stop lab126_gui`, waits 1.25 s, launches `./reader.lua`, and calls `start lab126_gui` on exit.

- **Jobs torn down automatically by `stop lab126_gui` (verified from `/etc/upstart/*.conf`):**
  `framework` (Java `cvm`, 45 MB+ heap/native), `framework_setup`, `kppmainapp`, `pillow`, `statusbar`, `kb` (9.6 MB), `contentpackd` (3.4 MB), `whisperstore`, `progressivedownloads`, `poll_daemons` (`pmond`, 3.3 MB), `fastmetrics` (6.1 MB), `juno-acs-helper`, `clickstream_logging`, `scanner`, `stored`, `webreader`, `kfxreader`, `kfxview`, `kmc`, `chk_enc_errors`, `chroot`.
- **Jobs that stay alive:** `x` (`Xorg` + `blanket`, keeping fb/screensaver ioctls and clean return to stock UI), `powerd`, `wifid`/`wifim`/`wifis`, `lipcd`, `dbus`, `cmd`, `volumd` (`SIGSTOP`ped while KOReader runs), and KOReader's `SSH.koplugin`.
- **How to test:** Exit KOReader, open KUAL -> `KOReader` -> `Start KOReader (no framework)`.
- **Mandatory in-session checks:**
  1. Power button sleep/wake and magnetic cover hall sensor (`rex_hall`) sleep/wake.
  2. Frontlight slider (`flIntensity` via `powerd`).
  3. Wi-Fi toggle OFF -> ON inside KOReader (`com.lab126.cmd wirelessEnable` + `wifid`).
  4. Exit KOReader -> verify `start lab126_gui` cleanly restores stock Home screen.

### 1.2 Watchdog Verification & Live Stop of Base Telemetry / Audio / Cloud Daemons
**Verified Watchdog Architecture (FW 5.18.1):**
- **`pmond` is NOT a process watchdog:** `/etc/pmond/pmond_system.conf` confirms `pmond` only polls free RAM every 20 s (`low_memory=30720`, `very_low_memory=23552`, `critical_memory=18432` KB) and already stops with `framework` (`poll_daemons`).
- **Real reboot/repair watchdogs:**
  - `system_monitor`: triggers on `RESULT!=ok` for `modules`, `display`, `battery`, `prereg`, `filesystems*`, `network`, `system`.
  - `x_monitor`: triggers on `RESULT!=ok` for `x`, `x_setup`, `langpicker` -> after 5 restarts / 1 reboot, enters `SHUTDOWN_MODE_CUST_SERVICE` ("Repair" screen).
  - `lab126_gui_monitor`: triggers on `RESULT!=ok` for `kb`, `framework`, `framework_setup` -> restarts `lab126_gui`; after `MAX_REBOOTS=2`, **`lab126_gui.conf` enables Airplane Mode (`wirelessEnable=0`)**.
  - `bootactions_monitor`: triggers on `RESULT!=ok` for `bootactions`.
- Clean `initctl stop <job>` produces `RESULT=ok` and does **not** trip `RESULT!=ok` monitors.

**Tiered Live Stop Test (while inside `--framework_stop` KOReader):**
1. **Wave 1A (Telemetry & Cloud — lowest risk):**
   `stop minerva_service; stop minervad; stop ace_messaging_service; stop ace_eventmgr; stop acedropboxd; stop logmgr; stop perfd; stop stackdumpd`
2. **Wave 1B (Audio, Bluetooth & TTS — zero reading impact):**
   `stop ttsorchestrator; stop xasr; stop btfd; stop playermgr; stop playermgr_limit; stop dpmd`
3. **Wave 1C (Cautious live checks — observe before deciding for Phase 3):**
   - `killall wifilocker` (spawned on-demand as `/usr/bin/wifilocker`; observe whether `wifid` re-spawns it on next Wi-Fi reconnect).
   - `stop deviced` (test whether plugging a charge-only USB cable still triggers `bd71827_ac` charging state & KOReader charging icon; if it breaks charging state events, keep `deviced`).
   - `stop phd` (observe whether Wi-Fi/SSH stays stable).
4. **Do NOT stop in Phase 1:** `powerd`, `lipcd`, `dbus`, `wifid`, `wifim`, `wifis`, `cmd`, `volumd`, `syslog`, `x`, `demd`, `dynconfig`.

### 1.3 Isolate the `02:45 AM` RTC Wakeup Culprit
In `sysprobe.txt`, `bd71827_rtc_set_alarm` fires nightly around `02:45:XX` with ~32 s jitter and stays awake ~114 s before `falcon_blk_suspend`.
1. Leave the Kindle asleep overnight **inside `--framework_stop` mode** (with Wave 1A+1B stopped, Wi-Fi OFF).
2. Next morning, turn Wi-Fi ON and inspect `dmesg | grep -E 'bd71827_rtc|falcon_blk'` and `/sys/class/rtc/rtc0/wakealarm`.
3. **Decision fork:**
   - **If no `02:45` wake occurred:** The scheduler lives inside Amazon's Java `framework`/`cvm` (WhisperSync/metrics/OTA timer) -> Phase 2 `--framework_stop` eliminates it automatically with zero rootfs edits!
   - **If `02:45` wake still occurred:** Check `cron` (`/etc/crontab/root` has `0 0 * * * /etc/dem_heartbeat/record_dem_heartbeat_cronjob.sh` and 15/30/60 min `loginfo`/`tmpfs_scan` jobs; timezone offset UTC-3 / UTC may map `00:00` or `02:45` via `powerd` / `demd` / `cmd`) and trace callers of `lipc-set-prop com.lab126.powerd rtcWakeup` in Phase 3.

### 1.4 Expected Phase 1 Deltas (Go/No-Go Check for Phase 2/3)
- **RAM:** Expect **~100–140 MB reclaimed** (`used` drops from ~294 MB to ~155–185 MB; **0 MB `zram0` swap**).
- **Battery (Active):** With Wi-Fi OFF + `--framework_stop`, active draw should drop sharply from ~211 mA (dominated by active Broadcom Wi-Fi + SSH + Java GC) into the tens of mA range during static reading.
- **Stability:** Verify zero unexpected reboots, zero `x_monitor`/`lab126_gui_monitor` log entries in `/var/log/messages`, and instant resume from sleep.

---

## Phase 2 — Persistent & Easily Reversible (`/mnt/us` Only)

**Reversibility:** 100% userstore-only (`/mnt/us`). No rootfs changes. Worst-case recovery is a reboot back to stock Kindle UI.  
**Goal:** Lock in No-Framework mode, eliminate artificial KOReader input/refresh/plugin overhead, establish a frictionless wireless book pipeline, evaluate Rust reader alternatives honestly, and add zero-idle-cost QoL plugins.

### 2.1 Make No-Framework Mode the One-Tap Default
- Edit `/mnt/us/documents/koreader.sh` (currently calls `--kual --asap`) to launch:
  `/mnt/us/koreader/koreader.sh --kual --framework_stop`
- Keep a backup scriptlet (or KUAL menu entry) for standard `--kual --asap` in case quick switching back to Kindle UI is ever wanted.
- Optional `/mnt/us` wrapper: If Phase 1.2 confirms Waves 1A+1B are rock-solid, a tiny wrapper script `/mnt/us/koreader/koreader-fast.sh` can stop those extra daemons right after `stop lab126_gui` and restart them on exit—capturing most of Phase 3's RAM savings **without touching rootfs**.

### 2.2 Deep KOReader Speed & Snappiness Tuning
Tailored directly to the user's current `/mnt/us/koreader/settings.reader.lua` and PW4 (`KindlePaperWhite4`: `isRex = yes`, `isREAGL = yes`, `canHWDither = no`, `ed060kc4` panel):

1. **Eliminate Artificial Page-Turn Input Delay (Biggest Perceived Snappiness Win):**
   - By default, tap zones with double-tap enabled wait ~250–300 ms on every single tap to disambiguate single vs double tap.
   - Disable double-tap on forward/backward page-turn zones (Settings -> Taps and gestures -> Page turns -> disable double-tap / set `DTAP_INTERVAL_MS` low only where needed). Page turns fire immediately on touch-up instead of stalling 250+ ms.
2. **EPDC Waveform & Refresh Policy (Rex / REAGL Tuning):**
   - PW4's `mxc_epdc_v2_fb` with REAGL handles crisp partial updates with minimal ghosting on prose.
   - Increase full-refresh interval (`dr_full_refresh_count` / "Refresh every N pages") from default `6` to **`12–20` pages** (or **`once per chapter`** with `flash_on_chapter = true`) for EPUB text; keep full refresh on images/covers only when needed.
   - Disable `cre_header_auto_refresh` (currently `1` in `settings.reader.lua`!) so background clock/battery ticks never trigger unnecessary EPDC updates.
   - Keep `dev_no_c_blitter = false` (native C blitter active) and `screensaver_delay = "disable"`.
   - Use fast/non-flashing UI refresh for menus and keyboard (`ges_tap_interval_on_keyboard_ms = 0` is already optimal).
3. **Disable Unused Stock Plugins (Currently Loading All 36!):**
   Your `settings.reader.lua` has no `plugins_disabled` table, so KOReader loads and initializes all 36 plugins at every startup. Disable via `Tools -> More tools -> Plugin management` (writes `plugins_disabled` cleanly):
   - **Definitely disable (hardware-absent or demo):** `autowarmth` (PW4 has no warm LEDs), `externalkeyboard`, `hello`.
   - **Recommended disable unless actively used:** `autoturn`, `autodim`, `batterystat`, `bookshortcuts`, `httpinspector`, `japanese`, `keepalive`, `movetoarchive`, `newsdownloader`, `perceptionexpander`, `qrclipboard`, `readtimer`, `systemstat`, `texteditor`, `timesync`, `vocabbuilder` (already off), `wallabag`, `archiveviewer`.
   - **Evaluate:** `calibre` (currently has stale IP `192.168.0.103:9090` — disable unless using Calibre wireless), `coverbrowser` (switching File Manager from Mosaic Cover view to Classic List view avoids FUSE thumbnail I/O and noticeably speeds folder browsing), `statistics` (keep if you value reading stats; note it writes SQLite on FUSE `/mnt/us` on page/close events).
   - **Keep:** `SSH`, `autosuspend`, `autostandby`, `docsettingtweak`, `exporter`, `gestures`, `hotkeys`, `kosync` (if syncing), `opds`, `profiles`, `terminal` (valuable local emergency shell).
4. **CREngine Cache, Fonts & Reduced FUSE Writes (via `/mnt/us/koreader/defaults.persistent.lua`):**
   Use `defaults.persistent.lua` (not `defaults.lua`) so KOReader OTA updates never overwrite your settings:
   - **Raise CREngine RAM cache:** With 250–300+ MB free RAM after `--framework_stop`, raise `DCREREADER_CACHE_MAX_SIZE` (e.g., from default ~16–32 MB to **64–96 MB**) and `DCACHE_MAX_MEMSIZE` so EPUB chapter jumps, TOC lookups, and back/forward flips stay in RAM instead of re-reading ZIP streams over FUSE+vFAT `/mnt/us`.
   - **Reduce background timers & writes:**
     - Increase `auto_save_settings_interval_minutes` from `15` to `60` (settings still save on suspend/close).
     - Disable or lengthen `device_status_battery_interval_minutes` (currently `10`) and `device_status_memory_interval_minutes` (currently `5`)—these wake LuaJIT periodically for no benefit if you don't use low-battery/memory popups.
   - **Font list hygiene:** `koreader.sh` sets `EXT_FONT_DIR` to 4 directories including stock CJK/Indic/Arabic fonts; keeping preferred reading fonts (`Libron` / `Bookerly`) in `/mnt/us/fonts/` and avoiding unnecessary fallback chains trims font scan overhead.
5. **Wi-Fi & Power Discipline (Massive Battery Win):**
   - Change `["auto_restore_wifi"] = true` -> **`false`** in `settings.reader.lua`! Currently KOReader re-enables Broadcom Wi-Fi on every wake, keeping draw near ~200 mA.
   - Set `"Automatically turn Wi-Fi off"` when idle (e.g., 5–10 min after sync) and map a single gesture (e.g., swipe top-left or QuickMenu entry) to toggle **Wi-Fi + SSH** on demand.
   - Lower `auto_suspend_timeout_seconds` from `900` (15 min) to **`300–600`** (5–10 min).

### 2.3 Wireless Book & File Pipeline (Eliminating the Micro-USB Pain)
Since all cables are charge-only, design two complementary zero-idle-overhead workflows:

| Workflow | Source Device | Mechanism on Kindle | Idle Overhead | Verdict |
| :--- | :--- | :--- | :--- | :--- |
| **SSH Push (`scp -O` / `tar`-over-SSH)** | Bazzite Linux PC | Existing `SSH.koplugin` (key-only) | **0** (toggle on demand) | **Best immediate option** — works today with zero installs (`tar cf - *.epub \| ssh kindle 'tar xf - -C /mnt/us/books/'`). |
| **Static ARMv7 `rsync` over SSH** | Bazzite Linux PC | Drop a single static `armhf` `rsync` binary into `/mnt/us/koreader/bin/` | **0** | **Best long-term PC sync** — incremental bidirectional sync of `/mnt/us/books` + `.sdr` notes/highlights. |
| **OPDS / WebDAV Pull** | Home LAN server (Calibre-Web / Komga / `rclone serve webdav`) | Native KOReader `opds.koplugin` / built-in Cloud Storage (WebDAV) | **0** (client-initiated pull) | **Best browsable library** — pull books directly from KOReader over LAN whenever Wi-Fi is toggled ON. |
| **Phone-to-Kindle Push (Web Upload / LocalSend)** | Phone (Android/iOS) | On-demand KOReader HTTP upload plugin (e.g. `filebrowser`/upload plugin) or community `localsend.koplugin` | **0** when stopped | **Best ad-hoc phone drop** — note there is no official native LocalSend GUI for Kindle e-ink; an on-demand KOReader HTTP drop receiver or `localsend.koplugin` (using LAN HTTP/HTTPS protocol) lets you send EPUBs from a phone without a PC. |

*Recommended combo:* **SSH + static `rsync`** from your Bazzite workstation (one shell alias `kindle-sync`) + **OPDS/WebDAV** (or an on-demand phone upload plugin) for phone transfers.

### 2.4 Honest Comparison: Tuned KOReader vs Plato / Aristotle (Rust) on PW4
| Dimension | Tuned KOReader (`v2026.03`, `--framework_stop`) | Plato / Aristotle (Rust) on PW4 |
| :--- | :--- | :--- |
| **EPUB/PDF Page-Turn Speed** | Native C++ (`CREngine`) & C (`MuPDF`/`DjVuLibre`) + C blitter + LuaJIT. **EPDC-bound (~120–250 ms)** once double-tap delay is removed. | Native Rust + MuPDF. Also **EPDC-bound** (~120–250 ms); practically indistinguishable during continuous reading. |
| **Cold Launch Time** | ~2–4 s (drops closer to ~1.5–2.5 s after trimming plugins). | **~0.5–1.0 s** (faster binary startup, no Lua VM init). |
| **RAM Footprint** | ~35–40 MB RSS (trivial with 300+ MB free RAM). | **~15–25 MB RSS**. |
| **PW4 Hardware Integration** | **Battle-tested** (`isRex`, REAGL waveforms, `goodix-ts`, `powerd` lipc suspend/resume, `rex_hall`, frontlight). | **Weak/experimental on Kindle.** Plato was built for Kobo (`nickel`/Kobo fbdev); Kindle ports/forks (`aristotle`/community builds) lag on FW 5.18.1 `powerd` suspend handshakes, frontlight quirks, and Rex EPDC ioctls. |
| **Wireless & Plugin Ecosystem** | Native SSH, OPDS, WebDAV, Calibre, gestures, custom Lua plugins (`assistant`, smart-home triggers). | Minimal/none; no comparable plugin architecture. |

**Verdict:** **Stay on heavily tuned KOReader.** Rust readers are genuinely faster at *cold boot* and leaner in base RAM, but on a Kindle that sleeps for weeks between cold launches and has 300+ MB free RAM after `--framework_stop`, physical EPDC refresh time dominates every page turn. Switching to a Kobo-first Rust reader on PW4 sacrifices rock-solid `powerd`/Rex EPDC support and your entire wireless/plugin workflow for ~1.5 s faster cold boot.

### 2.5 Optional High-Value QoL Plugins (Zero Overhead When Idle)
Both plugins live purely in `/mnt/us/koreader/plugins/` and run **zero background loops**:
1. **`assistant.koplugin` (LLM Reading Companion):**
   - Triggered only from the text-highlight menu (explain passage, translate, look up historical context, summarize chapter) via REST calls to OpenAI / Anthropic / Gemini / local LAN Ollama.
   - Idle RAM/CPU cost: negligible (loaded only as menu hook; network used strictly on tap).
2. **Lightweight Tuya / Smart-Home Trigger Plugin (`smarthome.koplugin`):**
   - **Design rule:** Do **not** run a persistent MQTT/WebSocket client or local Tuya polling loop on the Kindle (that blocks deep sleep and burns Wi-Fi power).
   - Instead, write a ~80-line KOReader plugin (or `profiles` + `Dispatcher` gestures) that sends a single fire-and-forget HTTP POST via LuaSocket or `/usr/bin/curl -s --max-time 3` to your existing local Tuya dashboard / LAN bridge API (e.g., `Reading Light`, `Night Dim`, `All Off`, `AC Toggle`).
   - Can optionally auto-enable Wi-Fi, fire the scene webhook, and leave Wi-Fi to auto-disable—zero idle RAM, zero wakeups, zero battery tax.

---

## Phase 3 — Persistent Rootfs Debloat (`mntroot rw` on `/dev/mmcblk1p8`)

**Reversibility:** Reversible via off-device backups + removing `.override` files, **but touches `/dev/mmcblk1p8`**.  
**Hard Entry Gate (ALL required before running `mntroot rw`):**
1. Phase 0 off-device backup verified readable on workstation.
2. **Boot-level independent recovery SSH (Section 0.5) tested across a full reboot** (connecting on port `2223` *without* opening KOReader).
3. Phase 1 live tests completed with zero regressions.
4. Keep `/dev/root` free space >= 25 MB (currently 30.2 MB free — never write backups or large binaries to `/`).

### 3.1 Mandatory Failsafe Design (No Data Micro-USB Cable)
Because a broken boot chain cannot be rescued over USB without a data cable—and because `lab126_gui.conf` **automatically enables Airplane Mode (`wirelessEnable=0`) after `MAX_REBOOTS=2`**—Phase 3 enforces three guardrails:
1. **Use Upstart `.override` files (`manual`), NEVER delete or rewrite stock `.conf` files.** Rollback is literally `rm /etc/upstart/*.override`.
2. **Automatic Self-Rollback Guard (Dead-Man's Switch):** Before applying each wave of `.override`s, install a tiny one-shot Upstart safety job (`/etc/upstart/debloat-guard.conf`, `start on started wifid`) that checks for a confirmation stamp `/var/local/debloat_confirmed`. If the Kindle reboots and you do **not** touch `/var/local/debloat_confirmed` over SSH within 3 minutes (or if `debloat_boot_attempts >= 2`), the guard automatically removes all custom `/etc/upstart/*.override` files, restores `/etc/hosts.stock`, runs `mntroot ro`, and reboots clean!
3. **Never touch any job in the boot-critical or GUI-monitor chains** (verified below).

### 3.2 Verified Upstart Dependency Map & `.override` (`manual`) Matrix
Derived directly from inspecting every `/etc/upstart/*.conf` on this exact PW4 (FW 5.18.1):

| Category | Upstart Job(s) | Verified Dependencies / Risk | Action |
| :--- | :--- | :--- | :--- |
| **Wave A — Telemetry & Cloud (SAFE)** | `minerva_service`, `minervad`, `minervaproxy`, `ace_eventmgr`, `ace_messaging_service`, `acedropboxd`, `logmgr`, `fastmetrics`, `juno-acs-helper`, `clickstream_logging`, `perfd`, `stackdumpd` | Leaf jobs (`logmgr` depends on `ace_messaging_service`; `clickstream_logging` on `juno-acs-helper`). None emit boot-blocking events or trigger monitors. Stopping `stackdumpd` also stops future 130 MB core dumps. | **`manual` `.override`** |
| **Wave B — Audio / TTS / BT (SAFE if unused)** | `ttsorchestrator`, `xasr`, `asr`, `asr_setup`, `eink_ttsd`, `btfd`, `btd`, `audiomgrd`, `playermgr`, `playermgr_limit`, `usb_audio_setup`, `dpmd` | Leaf jobs for VoiceView TTS and Bluetooth/Audible audio. Skip `btfd`/`btd` ONLY if you plan to use a Bluetooth page-turner. | **`manual` `.override`** |
| **Wave C — Amazon Store / Cloud Sync (SAFE)** | `whisperstore`, `progressivedownloads`, `stored`, `todo`, `tmd`, `phd`, `rcm`, `archive`, `otaupd`, `otav3` | Leaf store/sync/OTA jobs (`phd` and `tmd` start on `cmd`, nothing depends on them). Belt-and-suspenders alongside `renameotabin`. | **`manual` `.override`** |
| **DO NOT DISABLE — Boot Traps!** | **`demd`** | **`lab126.conf` has `start on started system_setup_after_shpm and started demd`!** Disabling `demd` prevents `lab126`, `powerd`, `wifid`, `volumd`, and `cmd` from EVER starting -> **instant wireless lockout!** | **KEEP** |
| **DO NOT DISABLE — Boot Traps!** | **`dynconfig`** | **`x_prelaunch.conf` and `wi.conf` require `started dynconfig` to emit `x_should_start`!** Disabling stalls `x` and stock UI boot. | **KEEP** |
| **DO NOT DISABLE — Boot Delay Trap** | **`contentpackd`** | `contentpack_fonts_dependency.conf` polls `com.lab126.contentpackd` for 10 s on every `lab126_gui` start before timing out. Already stopped live by `--framework_stop`. | **KEEP** |
| **DO NOT DISABLE — Core Runtime** | `powerd`, `lipcd`, `dbus`, `wifid`, `wifim`, `wifis`, `cmd`, `volumd`, `syslog`, `deviced` (unless Wave 1C proved safe), `system*`, `filesystems*`, `x`, `x_setup`, `langpicker`, `bootactions`, `lab126`, `lab126_gui`, `framework`, `kb`, `pillow`, `statusbar`, `kppmainapp` | Core hardware/power/Wi-Fi/UI services or watched by `system_monitor` / `x_monitor` / `lab126_gui_monitor` (`wirelessEnable=0` risk on `lab126_gui` crash loop). | **KEEP** |

### 3.3 `cron` & `02:45 AM` RTC Wakeup Cleanup
Verified `/etc/crontab/root` currently runs:
- `*/15 * * * * /usr/sbin/tinyrot` (log rotation — **KEEP** so `/var/log` tmpfs cannot fill up over multi-week uptimes!)
- `*/15` & `*/60` `/usr/sbin/loginfo` x6 (`tmpfs`, `localVars`, `userstore`, `memusedump`, `lightintensity`, `powerdcheck`) — comment out noisy telemetry loggers (`memusedump`, `lightintensity`, `localVars`, `userstore`), keeping `tinyrot` and optionally `tmpfs_scan`.
- `0 0 * * * /etc/dem_heartbeat/record_dem_heartbeat_cronjob.sh` — comment out (daily DEM telemetry heartbeat).
- **RTC `02:45 AM` wakeup:** Apply the targeted fix determined by Phase 1.3 (already eliminated if it lived in `framework`/`cvm`; otherwise neutralize the verified `rtcWakeup` caller without breaking `powerd` suspend).

### 3.4 `/etc/hosts` Telemetry Sinkhole
Keep `127.0.0.1 localhost.localdomain localhost kindle` and `192.168.15.200 usbnet-host-gw`. Append `0.0.0.0` sinkholes strictly for Amazon telemetry, metrics, OTA, and WhisperSync hosts (`device-metrics-us.amazon.com`, `device-metrics-us-2.amazon.com`, `unagi-na.amazon.com`, `fls-na.amazon.com`, `firs-ta-g7g.amazon.com`, `todo-ta-g7g.amazon.com`, `det-ta-g7g.amazon.com`, `dp-gw-na.amazon.com`, `softwareupdates.amazon.com`, `kindlesoftwareupdates.amazon.com`).
- **Do NOT sinkhole** `github.com`, `objects.githubusercontent.com`, `s3.amazonaws.com` (may break KOReader OTA/dictionary downloads), or any LLM/LAN endpoints.
- Always execute `mntroot ro` immediately after every edit wave and reboot-verify one wave at a time (Wave A -> verify -> confirm -> Wave B -> verify -> confirm -> Wave C + `/etc/hosts` + crontab -> verify).

---

## Phase 4 — Gated High-Risk / Irreversible-Adjacent Frontier

**Reversibility:** Hard to recover if broken — **soft-brick risk without a micro-USB data cable or teardown serial UART**.

### 4.1 What Exists Beyond Phase 3
1. **Variant 4A — Boot-Direct-to-KOReader (Bypassing `lab126_gui`, `framework`, and `Xorg` at Boot):**
   - Leverages Amazon's own check in `/etc/upstart/framework.conf` (`if [ -f /mnt/us/DONT_START_FRAMEWORK ]`) or replaces `lab126_gui` + `x` with a minimal bare-framebuffer Upstart supervisor launching KOReader directly on `/dev/fb0` after `powerd`, `wifid`, `lipcd`, and recovery SSH are up.
   - **Technical hazards verified in Upstart configs:**
     - `powerd.conf` explicitly warns: `# there is a latent dependency on /dev/fb ioctl for powerd`.
     - Stopping `x` without neutralizing `x_monitor` can trip `SHUTDOWN_MODE_CUST_SERVICE` ("Your Kindle Needs Repair").
     - Stopping `framework` abnormally trips `lab126_gui_monitor` -> `BOOT_WITH_AIRPLANE_MODE` (`wirelessEnable=0`).
     - Returning to stock Kindle UI / KUAL requires manually stopping KOReader and starting `x` + `lab126_gui`.
2. **Variant 4B — Alpine Linux Chroot / Custom Userspace Swap:**
   - Pivoting userspace to an ARMv7 Alpine rootfs while keeping Amazon's signed kernel (`HAB` verified boot is present in U-Boot!), `powerd`, and `bcmdhd` Wi-Fi firmware blobs.
   - High maintenance burden: loses native `lipc`/`powerd` integration unless shimmed, and provides zero e-ink refresh speedup over KOReader running natively on Amazon's minimal kernel+Upstart base.

### 4.2 Hard Go / No-Go Gate
**Current Recommendation: NO-GO (Stop after Phase 3).**

Do **not** enter Phase 4 unless **both** conditions are satisfied:
1. **Physical Recovery Unlocked:** You own and have tested a **data-capable micro-USB cable** (so USBMS / USBNet / fastboot recovery is available if Wi-Fi fails to come up).
2. **Measured Deficit After Phase 3:** Post-Phase-3 metrics still show a concrete user-visible bottleneck (e.g., cold boot frequency is high enough that 15 s boot time matters, or RAM is still swapping).

### 4.3 Diminishing-Returns Accounting (Why Phases 2 + 3 Capture ~90–95% of Total Gain)
- **Already eliminated by Phase 2 + Phase 3:** `cvm` (45 MB+), `kppmainapp`, `pillow`, `statusbar`, `kb` (9.6 MB), `fastmetrics` (6.1 MB), `pmond` (3.3 MB), `contentpackd` (3.4 MB), `minerva*`, `ace_*`, `ttsorchestrator`, `btfd`, `playermgr`, `dpmd`, `perfd`, `stackdumpd`, `whisperstore`, `progressivedownloads`, `auto_restore_wifi` radio burn, double-tap input lag, and 20+ unused KOReader plugins.
- **What remains in RAM during reading after Phase 3:** Only `Xorg` (~4.9 MB), `blanket` (~4.3 MB), and `SIGSTOP`ped `awesome` (~5.5 MB) — **~15 MB of completely idle RAM (~0% CPU)** out of ~330+ MB free.
- **What Phase 4 buys:** ~15 MB idle RAM and ~10–15 s faster cold boot (on a device that sleeps for weeks between reboots), in exchange for high lockout risk and losing seamless fallback to stock Kindle UI / KUAL.

---

## Handoff Contracts with the Hardware & Firmware Layer

Exact boundaries and hooks so the Software/Interface Layer and Hardware/Firmware Layer (`01-hardware-firmware-plan.md`) compose cleanly without fighting over sysfs or init state:

### Contract 1 — CPU Governor & Touch-Boost Trigger
- **Hardware layer owns:** `/sys/devices/system/cpu/cpufreq/ondemand/*` tuning (`up_threshold` currently `95`, `sampling_rate` `77000`, `io_is_busy` `0`, plus Amazon's built-in kernel knobs `override`, `override_delay=2000`, `override_up_threshold=30`).
- **Software layer guarantees:**
  - Disables `perfd` in Phase 3 so no Amazon daemon overwrites tuned `cpufreq` parameters.
  - Exposes exact interaction sources if hardware deploys an input-boost helper: capacitive touch `/dev/input/event2` (`goodix-ts`) and KOReader page-turn/launch lifecycle hooks.

### Contract 2 — EPDC Waveform, Temperature Override & Refresh Modes
- **Hardware layer owns:** `mxc_epdc_v2_fb` (`/sys/devices/soc0/soc/2000000.aips-bus/20f4000.epdc`), waveform selection (`320_R251_AI2B02_ED060KC4C3_TC.wrf.gz`), `temperature_override`, `vcom_mv`, and EPDC/PXP clock scaling (`epdc_aclk=264 MHz`, `epdc_pix=80 MHz`).
- **Software layer guarantees:**
  - KOReader drives `/dev/fb0` via native Rex `mxcfb` ioctls (`isRex = yes`, `isREAGL = yes`, C blitter active, full-refresh interval 12–20 pages).
  - If hardware changes waveform files or `temperature_override` live, software must trigger a full-screen refresh (`UIManager:setDirty("all", "full")`) or restart KOReader to prevent ghosting artifacts.

### Contract 3 — Storage I/O Scheduler, Read-Ahead & Zram
- **Hardware layer owns:** `/sys/block/mmcblk1/queue/scheduler` (currently `cfq`), `read_ahead_kb` (currently `4`), `nr_requests` (`128`), `vm.swappiness`, and `zram0` sizing.
- **Software layer guarantees:**
  - Cuts userstore FUSE write/read amplification (removes `stackdumpd` core dumps, prunes `cron` `loginfo` spam, raises `auto_save_settings_interval_minutes` to 60, and keeps EPUB assets hot in CREngine RAM cache).
  - With ~300+ MB free RAM post-Phase 2/3, software does not require aggressive zram swapping—hardware can safely lower `vm.swappiness` (e.g., `10`).

### Contract 4 — Suspend/Resume, Radio PM & Hook Directory
- **Hardware layer owns:** `bd71827` PMIC/RTC/battery telemetry, `rex_hall` cover wake, `bcmdhd_wlan` power-save/WoWLAN tunables, and `lm3695` backlight behavior.
- **Software layer guarantees:**
  - Keeps `powerd`, `lipcd`, `dbus`, `wifid`/`wifim`/`wifis`, and `cmd` intact so standard `com.lab126.powerd` suspend/resume events (`goingToScreenSaver`, `readyToSuspend`, `wakeupFromSuspend`, `outOfScreenSaver`) work cleanly.
  - Defaults Wi-Fi to OFF (`auto_restore_wifi = false`) and eliminates background telemetry/cloud daemons that hold `deferSuspend` locks or trigger `02:45 AM` RTC wakes.
  - Provides a single convention for applying volatile hardware sysfs tweaks across reboots and KOReader sessions:
    - `/mnt/us/local/hooks/boot.d/*.sh` (invoked once after `wifid`/`lab126` up in Phase 3)
    - `/mnt/us/local/hooks/koreader-start.d/*.sh` and `koreader-exit.d/*.sh` (invoked by the `/mnt/us` KOReader launcher wrapper in Phase 2)
    - Hardware scripts must be idempotent, fail-open (`|| true`), and complete in `< 200 ms`.

### Contract 5 — Shared Verification & Isolation Discipline
- Both layers run changes in separate test cycles against the same Phase 0 baseline harness (`free -m`, `bd71827_bat/uevent`, overnight `dmesg` RTC check, page-turn timing) so every RAM, battery, or latency delta is unambiguously attributed to either software or hardware tuning.
