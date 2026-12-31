# ADR 0001: Two-Track Reversibility-Phased Optimization and Benchmarking Architecture

## Status

Accepted

## Date

2026-12-30

## Context

The Kindle Paperwhite 4 (`amzn,imx6sll-rex`, Firmware 5.18.1, Linux `4.1.15-lab126`) has a hardware-locked cold-boot chain (`HW_OCOTP_CFG5=0x16`, closed HAB) but an open post-boot Linux environment (`CONFIG_MODULES=y`, `# CONFIG_MODULE_SIG is not set`, `CONFIG_DEVMEM=y`, no `dm-verity` on `/dev/mmcblk1p8`). Direct hardware and OS probing identified major latency and resource bottlenecks across both hardware/firmware layers (constant-voltage `396 MHz` CPU throttling, `18.5 ms` synchronous `mxc_epdc_pixel_pre_process` software overhead, `cfq`/`rotational=1`/`4 KB` read-ahead on `falconblk` eMMC, `fuse.fsp` overhead) and software/interface layers (`--asap` keeping ~60 Amazon Upstart jobs resident, ~250–300 ms KOReader double-tap page-turn delay, 36 loaded plugins).

The project's dual goal is to:
1. Maximize real-world responsiveness on the PW4 while quantifying exact speed, RAM, battery, and thermal tradeoffs at each stage.
2. Publish a reproducible repository (`kindle-pw4-debloat` or similar) containing agent instructions so other PW4 owners can safely apply either a reversible or high-risk optimization profile based on measured evidence.

A critical experimental constraint applies: once a device crosses into irreversible or high-risk rootfs/kernel/waveform modifications, any newly discovered safe optimization can no longer be cleanly attributed to the "Safe" baseline without a full rollback. Furthermore, the test device currently has no data-capable micro-USB cable, making Wi-Fi SSH the sole administrative channel.

## Options Considered

1. **Single aggressive optimization pass (all tweaks at once)**
   - Fastest to reach an optimized state, but conflates safe gains with risky gains, makes attribution impossible, and creates high lockout/brick risk without an intermediate validated baseline.
   - Rejected: defeats the benchmarking and public reproducibility goals.

2. **Two-track, reversibility-phased architecture with a frozen benchmark suite before any mutation**
   - Separates all modifications into **Track A (Safe / Reversible: Phases 0–2)** and **Track B (Dangerous / High-Risk: Phases 3–4)**.
   - Completes an exhaustive map of candidate levers and locks a standardized automated benchmark suite *before* mutating the device.
   - Benchmarks **Stock → Track A (Safe) → Track B (Dangerous)** sequentially, gating Track B behind verified Track A completion and boot-level recovery safeguards.
   - Accepted.

3. **Replace KOReader with a Rust e-reader (Plato / Aristotle)**
   - Lighter base RAM and faster cold start, but once KOReader double-tap lag and Amazon framework bloat are removed, page-turn latency is bounded by the EPDC waveform (~120–250 ms) rather than LuaJIT. Rust ports lack mature PW4 Rex EPDC/`powerd` handling and wireless/plugin ecosystems.
   - Rejected for primary reader interface; retained as an optional future comparison target.

## Decision

Adopt a **two-track, reversibility-phased optimization and benchmarking architecture**:

- **Pre-mutation gate:** Complete the full optimization-lever audit and lock an automated, repeatable benchmark suite before applying any change to the Kindle.
- **Track A — Safe / Reversible (Phases 0–2):**
  - *Phase 0:* Off-device backups, SSH pubkey lockdown, `/mnt/us` crash-dump cleanup, and Stock baseline benchmark.
  - *Phase 1:* 100% RAM/sysfs runtime-reversible experiments (CPU governor, block queue, VM/zram, `busfreq`, live EPDC knobs, `--framework_stop`, live-stopped leaf daemons).
  - *Phase 2:* Persistent `/mnt/us`-only changes (`hw-tune.sh` power-state hooks, `--framework_stop` default, KOReader latency/cache/plugin tuning, wireless sync pipeline).
  - Run full **Safe Track benchmark** and verify no safe levers were missed before crossing to Track B.
- **Track B — Dangerous / High-Risk (Phases 3–4):**
  - *Phase 3:* Persistent rootfs `.override` (`manual`) debloat + `/etc/hosts` sinkhole (strictly gated on boot-level key-only recovery SSH and a dead-man's rollback switch) and custom unsigned `.ko` kernel modules (`kindle_input_boost.ko`, modded `mxc_epdc_v2_fb.ko`, `gt9xx-ts.ko`).
  - *Phase 4:* Gated frontier experiments (RAM-loaded DC-balanced custom `.wrf` waveforms; optional overclock/init-bypass experiments only if explicitly approved and hardware-safe).
  - Run full **Dangerous Track benchmark** and publish comparative tradeoff tables + agent instructions.

## Consequences

- **Positive:** Clean, uncontaminated Stock vs. Safe vs. Dangerous benchmarks; high-confidence attribution of every latency/RAM/mA delta; safe adoption path for public users via agent instructions; minimized lockout risk despite lacking a data USB cable.
- **Negative / Tradeoffs:** Slower initial time-to-first-tweak due to upfront auditing, backup, and benchmark harness construction; requires discipline not to apply ad-hoc tweaks before the Stock baseline is recorded.
