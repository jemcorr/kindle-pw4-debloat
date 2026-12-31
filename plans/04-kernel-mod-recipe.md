# Phase 3B Recipe — `mxc_epdc_v2_fb.ko`, Custom `.wrf` Hot-Reload & `kindle_input_boost.ko`

**Target**: Kindle Paperwhite 4 (`amzn,imx6sll-rex`), FW `5.18.1`, `Linux 4.1.15-lab126 #1 SMP PREEMPT armv7l`  
**Verified Local Artifacts**:
- [`mxc_epdc_v2_fb.ko`](file:///home/bazzite/git/kindle/probe/ko/mxc_epdc_v2_fb.ko) (SHA-256: `8d5a6913d106182f2f282caf46bbf5f0f1513dc96dd3a6096c6e7d173c3c23dd`)
- [`config.gz`](file:///home/bazzite/git/kindle/backups/pw4-stock/config.gz)
- [`kallsyms.txt`](file:///home/bazzite/git/kindle/backups/pw4-stock/kallsyms.txt)

---

## 1. Exact `mxc_epdc_v2_fb.ko` Internals & Kernel Constraints

### 1.1 ELF, Toolchain & Kernel Configuration Facts
- **Binary format**: ELF 32-bit LSB relocatable, ARM EABI5 (`Tag_CPU_name: "7-A"`, `v7`), **not stripped**, **100% ARM32** (`0` Thumb `$t` mapping symbols).
- **Stock compiler**: `.comment` = `GCC: (GNU) 4.9.1`.
- **Exact `vermagic`**: `4.1.15-lab126 SMP preempt mod_unload modversions ARMv7 p2v8 ` *(note trailing space in `.modinfo`)*.
- **Stock `srcversion`**: `3660AC6522C5BB12FF6BFB2` (informational only; not enforced on `insmod`).
- **Active vs built-in EPDC drivers**: `CONFIG_FB_MXC_EINK_PANEL=y` (`0x80329ed0` in `kallsyms.txt`) is the legacy v1 driver; the active PW4 driver is `CONFIG_FB_MXC_EINK_V2_PANEL=m`, loaded at virtual base **`0x7f000000`** (`.text` maps 1:1 to `0x7f000000 + offset`; e.g., `proc_wfm_embedded_checksum_read` is `.text+0x00000` -> `0x7f000000`, `epdc_working_buffer_update` is `.text+0x08854` -> `0x7f008854`, `g_fb_data` is `0x7f014cd0`).
- **Kernel hooking / protection flags** (verified from `config.gz`):
  - `CONFIG_MODULES=y`, `CONFIG_MODULE_UNLOAD=y`, `CONFIG_MODVERSIONS=y`, `CONFIG_DYNAMIC_DEBUG=y`, `CONFIG_KALLSYMS_ALL=y`, `CONFIG_DEVMEM=y`, `CONFIG_HZ=100`, `CONFIG_CPU_FREQ_OVERRIDE_LAB126=y`.
  - `# CONFIG_MODULE_SIG is not set` (unsigned `.ko` accepted).
  - `# CONFIG_MODULE_FORCE_LOAD is not set` (every imported symbol CRC in `__versions` **must** match live kernel).
  - `# CONFIG_KPROBES is not set`, `# CONFIG_FTRACE is not set` (**kprobes and ftrace hooks are unavailable**).
  - `# CONFIG_DEBUG_SET_MODULE_RONX is not set` (**loaded module `.text` at `0x7f000000` is mapped RWX**).
  - `# CONFIG_STRICT_DEVMEM is not set` (read-only `/dev/mem` can dump the live kernel CRC tables).

### 1.2 `__versions` Symbol CRC Table & Exact `Module.symvers` Strategy
`mxc_epdc_v2_fb.ko` imports **167 versioned symbols** (`__versions`, 64 bytes per `struct modversion_info`: `u32 crc` + `char name[60]`). Key CRCs already extracted directly from `mxc_epdc_v2_fb.ko`:

| Symbol | Exact Live CRC | Used By |
| --- | --- | --- |
| `module_layout` | `0xd6000be0` | Every `.ko` |
| `printk` | `0x27e1a049` | Every `.ko` |
| `cpufreq_override` | `0x7e7596ab` | `kindle_input_boost.ko` |
| `request_bus_freq` | `0x3f59d6dd` | `kindle_input_boost.ko` |
| `release_bus_freq` | `0x13bec41d` | `kindle_input_boost.ko` |
| `queue_delayed_work_on` | `0x9963a089` | `kindle_input_boost.ko` |
| `cancel_delayed_work` | `0x83130f62` | `kindle_input_boost.ko` |
| `delayed_work_timer_fn` | `0x6b06fdce` | `kindle_input_boost.ko` |
| `init_timer_key` | `0xfa2bcf10` | `kindle_input_boost.ko` |
| `msecs_to_jiffies` | `0x3bd1b1f6` | `kindle_input_boost.ko` |
| `system_wq` | `0x2d3385d3` | `kindle_input_boost.ko` |
| `kmalloc_caches` | `0x470f7223` | `kindle_input_boost.ko` |
| `kmem_cache_alloc` | `0xa1e113ae` | `kindle_input_boost.ko` |
| `kfree` | `0x037a0cba` | `kindle_input_boost.ko` |
| `param_ops_bool` | `0x60ee9172` | `kindle_input_boost.ko` / `epdc_reagl_ctl.ko` |
| `__aeabi_unwind_cpp_pr0` / `pr1` | `0xefd6cf06` / `0x2e5810c6` | ARM unwind |
| `do_pixel_line` | `0x00000000` | ASM symbol (zero CRC) |

**Missing CRCs needed by `kindle_input_boost.ko`** (`input_register_handler`, `input_unregister_handler`, `input_register_handle`, `input_unregister_handle`, `input_open_device`, `input_close_device`, `cancel_delayed_work_sync`, `mod_delayed_work_on`, `param_ops_uint`):
- Either build `vmlinux` from Amazon's exact 5.18.1 GPL kernel source + `config.gz` and verify overlapping symbols against the table above, **OR** extract 100% guaranteed-exact live CRCs directly from the running kernel's `ksymtab`/`kcrctab` via read-only `/dev/mem` using the verified `kallsyms.txt` bounds:
  - Normal exports (`(0x80ac8828 - 0x80abf8b8) / 8 = 4,590` symbols):
    - `__start___ksymtab` = `0x80abf8b8`, `__stop___ksymtab` = `0x80ac8828` (each entry: `{u32 value, u32 name_ptr}`)
    - `__start___kcrctab` = `0x80acfcd8`, `__stop___kcrctab` = `0x80ad4490` (parallel `u32 crc[]`)
  - GPL exports (`(0x80acfcd8 - 0x80ac8828) / 8 = 3,734` symbols):
    - `__start___ksymtab_gpl` = `0x80ac8828`, `__stop___ksymtab_gpl` = `0x80acfcd8`
    - `__start___kcrctab_gpl` = `0x80ad4490`, `__stop___kcrctab_gpl` = `0x80ad7ee8`
  - Physical address mapping on i.MX6SLL (`PAGE_OFFSET = 0x80000000`, `PHYS_OFFSET = 0x80000000` — verify `System RAM` start in `/proc/iomem` before reading `/dev/mem`, and cross-check `module_layout == 0xd6000be0`). Writing the resulting `<crc>\t<sym>\tvmlinux\tEXPORT_SYMBOL[_GPL]` lines into `Module.symvers` eliminates all `CONFIG_MODVERSIONS` mismatch errors regardless of compiler version.

---

### 1.3 Exact Locations of REAGL (`18.3 ms`), SW Mitigation, Collision Retry, and `pwrdown_delay`

Disassembly of `mxc_epdc_v2_fb.ko` resolves an important distinction from earlier dmesg analysis: **`Algorithm processing needed 1` (the ~18.5 ms overhead) and `SW mitigation` are two completely separate paths.**

#### A. REAGL / REAGL-D / REAGL4 Pre-Process (`Algorithm processing needed %d` — the ~18.5 ms tax)
- **Location**: `epdc_working_buffer_update` (`.text+0x08854`, live `0x7f008854`, `.text` file offset `0x000034`).
- **Exact control flow**:
  ```arm
  ; Check if waveform has parsed Advanced Waveform (AWF) table:
  08888: ldr   r3, [r4, #1380]     ; r3 = fb_data->adv_wfm_buf
  0888c: cmp   r3, #0
  08890: beq   0x0905c             ; word=0x0a0001f1 (file+0x088c4) -> vendor "no AWF" fast path!
  ...
  ; Lookup algo_type in AWF table for (waveform_mode, temp_index):
  08ce0: ldrh  r3, [r1, +r3]       ; r3 = algo_type
  08cf8: cmp   r2, #6              ; REAGL4?
  08cfc: cmpne r3, #1              ; or REAGL (1) / REAGL-D (2)?
  08d00: movls r3, #1              ; need_algo = 1
  08d04: movhi r3, #0              ; need_algo = 0
  08d08: str   r3, [sp, #32]
  08d0c: bhi   0x088e4             ; word=0x8afffef4 (file+0x08d40) -> skip REAGL
  08d10: _dev_info("Algorithm processing needed %d\n", algo_type)
  08d2c: strb  #1, [r4, #2915]     ; fb_data->reagl_en = 1
  08d34: strb  (algo==2), [r4, #2916] ; fb_data->reagld
  08d38: b     0x088f4             ; run PxP WFE_A ...
  ...
  ; After PxP WFE_A completes (0x08dd8):
  08f44: ldr   r3, [sp, #32]       ; need_algo
  08f48: cmp   r3, #0
  08f4c: bne   0x09114             ; -> runs second PxP pass ("Starting PxP WFE_B process.")
  08f54: b     0x08e28             ; return 0 (single-pass complete!)
  ```
- **Target at `0x0905c`** (when `08890` branches): sets `[sp, #56] = -4`, `[sp, #36] = 0`, branches to `0x088e4` which zeros `fb_data->reagl_en` (`[r4, #2915]`), `need_algo` (`[sp, #32]`), and `fb_data->reagld` (`[r4, #2916]`), then executes the single fast PxP WFE_A working-buffer pass and returns immediately at `0x08f54` without invoking `PxP WFE_B`.

#### B. `SW mitigation` (`mxc_epdc_pixel_pre_process` + NEON `do_pixel_line`)
- **Location**: `mxc_epdc_fb_send_single_update` (`.text+0x09b60..0x09bd4`) calling `mxc_epdc_pixel_pre_process` (`.text+0x06670`).
- **Trigger condition** (verified at `0x09b6c..0x09b8c`): calls `bd71827_get_battery_soc()`, then checks **`temp <= 15 C` AND `battery_soc <= 50%`**. At normal room temperature (28 C), **this path never runs**.
- **Zero-patch runtime control**: `/proc/eink/waveform/algo` (`proc_wfm_algo_ops`) **already wires `.write = proc_wfm_algo_write`** (`.text+0x00600`). Although `wfm_proc_entries` registers mode `0444`, `root` (`CAP_DAC_OVERRIDE`) can write to it. Exact `sscanf` format (must match all 7 ints or returns `-EINVAL`):
  ```sh
  # Disable SW mitigation cleanly even in cold rooms (sets fb_data+3540 = scan = 0 -> immediate return at 0x06698):
  printf 'scan=0 count=0 thres=0 stren=0 scale=0 width=0 height=0\n' > /proc/eink/waveform/algo
  ```
  *(Bounds enforced in `proc_wfm_algo_write`: `scan <= 32`, `count <= scan`, `thres <= 50`.)*

#### C. Collision Retry Delay (`HZ=100` 10–20 ms Quantization)
- **`epdc_intr_work_func` (`.text+0x0ba88`)**: Re-dispatches collision-ready updates **immediately** via `queue_work_on` (`+0xd08`, no timer). Its two `msecs_to_jiffies` + `queue_delayed_work_on` sites (`+0x578/+0x594` and `+0xc94/+0xcb0`) are **both** `epdc_powerdown` deferral using `fb_data->pwrdown_delay`.
- **Actual `HZ=100` collision/busy-LUT stall**: **`epdc_choose_next_lut+0x454`** (`.text+0x08500..0x0851c`):
  ```arm
  084fc: bl   mutex_unlock       ; releases queue_mutex when all LUTs busy / colliding (upd_scheme != 1)
  08500: mov  r0, #1             ; file+0x08534 (0xe3a00001)
  08504: bl   msleep             ; file+0x08538 (0xebfffffe) -> at HZ=100 sleeps 2 jiffies = 10-20 ms!
  08508: bl   mutex_lock
  0851c: cmp  r3, #3             ; retries up to 3x -> up to 30-60 ms stall!
  ```
  **Do not binary-NOP `bl msleep`** (spinning without a delay holds CPU/mutex contention). Fixing this cleanly requires a source rebuild replacing `msleep(1)` with `usleep_range(500, 1000)` or `udelay(500)`.

#### D. FP9929 E-Ink PMIC Keep-Warm (`pwrdown_delay`) — Already Exposed to Userspace!
- `mxc_epdc_fb_probe` (`.text+0x051a8`) initializes `fb_data->pwrdown_delay` (`[fb_data + 1728]`) to **`0` ms**, causing immediate PMIC powerdown after every single update.
- `mxc_epdc_fb_ioctl` (`.text+0x0e664`, `0x0eb60`) **already implements**:
  - `MXCFB_SET_PWRDOWN_DELAY` = `0x40044630` (`_IOW('F', 0x30, int32_t)`)
  - `MXCFB_GET_PWRDOWN_DELAY` = `0x80044631` (`_IOR('F', 0x31, int32_t)`)
- **Zero kernel mod needed**: a 15-line userspace helper (or KOReader ioctl) can set `pwrdown_delay = 2000` (2 s) while reading and `0` before suspend (never leave `-1` / infinite energized).

---

### 1.4 Custom `.wrf` Waveform Loading WITHOUT Flashing `mmcblk1p2`

**Confirmed YES — three built-in mechanisms exist in stock `mxc_epdc_v2_fb.ko`**, and the best one requires **zero module unload and zero writes to `mmcblk1p2`**:

1. **Live Hot-Reload via `/proc/eink/waveform/source` (`proc_wfm_source_write`, `.text+0x0ac2c`) — Recommended**:
   - `proc_wfm_source_ops` wires `.write = proc_wfm_source_write` (mode `0444`, writable by `root`).
   - Writing any string containing `"reload"` triggers `read_mnt_wfm_v2(g_fb_data, &size)` -> parses header, TRT, AWF (`epdc_parse_awf_data`), VDC (`fetch_epdc_vdc_04_data`) -> reallocates DMA waveform buffer if the new waveform is larger -> calls `mxc_epdc_hw_init(g_fb_data)` live.
   - `read_mnt_wfm_v2` (`.text+0x058e8`) reads `/mnt/wfm/waveform_to_use/<filename>.wrf[.gz]` (scanning the directory via `iterate_dir` if `waveform=` param is empty).
   - **100% RAM-only, `mmcblk1p2`-untouched workflow**:
     ```sh
     # On Kindle (Phase 4A, after DC-balance validation on host):
     mkdir -p /tmp/custom_wfm
     cp /mnt/us/waveforms/custom_fast.wrf.gz /tmp/custom_wfm/
     mount --bind /tmp/custom_wfm /mnt/wfm/waveform_to_use
     echo reload > /proc/eink/waveform/source
     # Verify active waveform version/checksum:
     cat /proc/eink/waveform/human_version /proc/eink/waveform/computed_checksum
     # Instant revert without reboot:
     umount /mnt/wfm/waveform_to_use
     echo reload > /proc/eink/waveform/source
     ```
2. **Module Parameter `waveform=<file.wrf|.wrf.gz>`** (`__param_waveform`, `.data+0x424`):
   - `read_mnt_wfm_v2` checks whether `waveform` contains `.wrf.gz` or `.wrf`; if so, opens `/mnt/wfm/waveform_to_use/<waveform>` directly. Useful if keeping multiple files in a bind-mounted dir or passing on `insmod mxc_epdc_v2_fb.ko waveform=custom.wrf`.
3. **Standard Firmware Path `/lib/firmware/imx/epdc/`** (`mxc_epdc_fb_set_par` / `mxc_epdc_fb_fw_handler` / `request_builtin_firmware`):
   - `mxc_epdc_fb_fw_handler` always tries `read_mnt_wfm_v2` first, falling back to `imx/epdc/epdc_<panel>.fw` / `imx/epdc/epdc.fw` only if `/mnt/wfm/waveform_to_use/` fails.
   - Passing `insmod mxc_epdc_v2_fb.ko builtin_firmware=1` skips `/mnt/wfm` and loads `/lib/firmware/imx/epdc/epdc_builtin.fw.gz` directly.

---

### 1.5 Clean LKM Hook vs. Surgical Binary Patch (`mxc_epdc_v2_fb.ko`)

| Approach | How It Works | Pros | Cons |
| --- | --- | --- | --- |
| **A. Surgical 1-byte `.ko` Patch** *(Fastest & Safest)* | Copy stock `mxc_epdc_v2_fb.ko`, flip 1 byte at file offset `0x0088c7` (`0x0a -> 0xea`: `beq 0x0905c` -> `b 0x0905c`), load from `/mnt/us/modules/` after stopping `/dev/fb0` users (`rmmod` + `insmod`). | Zero compiler, zero GPL source, zero `MODVERSIONS` risk, 100% RAM-testable, uses vendor's exact non-AWF code path. | Requires stopping `/dev/fb0` users (`Xorg`/framework) to swap module; static (no live on/off toggle without swapping `.ko`). |
| **B. Live-Toggle LKM (`epdc_reagl_ctl.ko`)** *(Cleanest UX once toolchain exists)* | Out-of-tree `.ko` exposing `/sys/module/epdc_reagl_ctl/parameters/bypass`. Because `DEBUG_SET_MODULE_RONX` is unset, uses `stop_machine()` to patch `*(u32*)0x7f008890` (`0x0a0001f1` <-> `0xea0001f1`) + `v7_coherent_kern_range(0x7f008890, 0x7f008894)`. | Toggles REAGL bypass live at runtime without stopping Xorg/KOReader or unloading `mxc_epdc_v2_fb.ko`; restores original opcode on `rmmod`. | Requires cross-build container + exact `vermagic`/`Module.symvers` (same setup needed for `kindle_input_boost.ko`). |
| **C. Full `mxc_epdc_v2_fb.ko` Source Rebuild** | Compile `mxc_epdc_v2_fb.c` from Amazon 5.18.1 GPL source with sysfs REAGL switch + `usleep_range` replacing `msleep(1)` in `epdc_choose_next_lut`. | Fixes `msleep(1)` collision quantization cleanly; clean C source maintainability. | Highest effort; requires exact 5.18.1 GPL source archive + GCC 4.9 container + `Module.symvers` verification. |

*(Note: Kprobe/ftrace LKMs are **ruled out** because both `CONFIG_KPROBES` and `CONFIG_FTRACE` are disabled in `config.gz`.)*

---

## 2. Host Build Environment & GPL Source Archive

### 2.1 Local Host Audit (Bazzite 45 Kinoite)
- **Available**: `podman` (`/usr/bin/podman`), `distrobox`, `python3`, `make`, `flex`, `bison`, `bc`, `readelf`, `objdump` (x86_64 only), cached image `docker.io/library/ubuntu:24.04`.
- **Missing on host**: `arm-linux-gnueabihf-gcc`, `clang`, `lld`, `docker`, `ccache`.

### 2.2 Recommended Reproducible Cross-Build Container (Matches Stock `GCC 4.9.1`)
Do **not** compile Linux `4.1.15` modules with Ubuntu 24.04's GCC 13/14 (breaks old inline asm, `asm-offsets`, and `-Werror` flags). Use `podman` with the official **Linaro GCC 4.9.4** binary toolchain (ABI- and flag-identical to Amazon's `GCC 4.9.1`):

```bash
# 1. Fetch Linaro GCC 4.9.4 ARMv7 toolchain (once, cached in ~/git/kindle/toolchain/)
mkdir -p ~/git/kindle/toolchain
curl -L -o ~/git/kindle/toolchain/gcc-linaro-4.9.4.tar.xz \
  https://releases.linaro.org/components/toolchain/binaries/4.9-2017.01/arm-linux-gnueabihf/gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf.tar.xz
tar -xf ~/git/kindle/toolchain/gcc-linaro-4.9.4.tar.xz -C ~/git/kindle/toolchain/

# 2. Launch build shell in already-cached ubuntu:24.04 podman container
podman run --rm -it \
  -v ~/git/kindle:/work:Z \
  -w /work \
  docker.io/library/ubuntu:24.04 bash -c '
    apt-get update && apt-get install -y --no-install-recommends \
      build-essential bc bison flex libssl-dev libelf-dev kmod cpio python3 &&
    export ARCH=arm
    export CROSS_COMPILE=/work/toolchain/gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf/bin/arm-linux-gnueabihf-
    ${CROSS_COMPILE}gcc --version
    exec bash
  '
```

### 2.3 Amazon Kindle Paperwhite 4 (`5.18.1` / `4.1.15-lab126`) GPL Source Archive
- **Official portal**: Amazon Source Code Notice page — `https://www.amazon.com/gp/help/customer/display.html?nodeId=200203720` (also linked under **Kindle Paperwhite (10th Generation)** on Software Updates `nodeId=200529680`).
- **S3 archive naming convention**: Amazon hosts GPL tarballs on S3 as `Kindle_src_5.18.1_<build_id>.tar.gz` (buckets `kindle.s3.amazonaws.com` / `fireos-eink-src.s3.amazonaws.com`; public bucket listing is disabled so grab the exact link from `nodeId=200203720` in a browser, matching `<build_id>` against `/etc/prettyversion.txt` on the Kindle).
- **Community fallback / reference**: MobileRead's `kindle-kmod-factory` (Docker/Podman build pipeline for `4.1.15-lab126` PW4/KT4/KOA2/KOA3 modules).
- **Kernel prep inside container** (for building out-of-tree `.ko` such as `kindle_input_boost.ko` or `epdc_reagl_ctl.ko`):
  ```bash
  # Extract kernel tree from Kindle_src_5.18.1_*.tar.gz into /work/src/linux-4.1.15-lab126
  zcat /work/backups/pw4-stock/config.gz > .config
  make ARCH=arm CROSS_COMPILE=$CROSS_COMPILE olddefconfig
  make ARCH=arm CROSS_COMPILE=$CROSS_COMPILE modules_prepare
  # Build full Module.symvers OR replace with live /dev/mem-extracted Module.symvers:
  make -j$(nproc) ARCH=arm CROSS_COMPILE=$CROSS_COMPILE vmlinux modules
  # Cross-check key CRCs against stock mxc_epdc_v2_fb.ko:
  grep -E '\b(module_layout|cpufreq_override|request_bus_freq|release_bus_freq|printk)\b' Module.symvers
  # MUST match:
  #   0xd6000be0  module_layout
  #   0x7e7596ab  cpufreq_override
  #   0x3f59d6dd  request_bus_freq
  #   0x13bec41d  release_bus_freq
  #   0x27e1a049  printk
  ```

---

## 3. Ready-to-Execute Recipes

### Recipe 1 — 1-Byte REAGL Bypass Patch on `mxc_epdc_v2_fb.ko` (Run Locally on Host, Zero Toolchain)

```bash
python3 - <<'EOF'
import hashlib, pathlib

src = pathlib.Path('/home/bazzite/git/kindle/probe/ko/mxc_epdc_v2_fb.ko')
dst = pathlib.Path('/home/bazzite/git/kindle/probe/ko/mxc_epdc_v2_fb_noreagl.ko')

raw = bytearray(src.read_bytes())
assert hashlib.sha256(raw).hexdigest() == '8d5a6913d106182f2f282caf46bbf5f0f1513dc96dd3a6096c6e7d173c3c23dd', 'Stock KO hash mismatch!'

# File offset 0x0088c4 = .text (0x34) + 0x08890 (epdc_working_buffer_update: beq 0x0905c)
off = 0x0088c4
assert raw[off:off+4] == bytes.fromhex('f101000a'), f'Unexpected bytes: {raw[off:off+4].hex()}'
raw[off+3] = 0xea  # 0x0a0001f1 (beq 0x0905c) -> 0xea0001f1 (b 0x0905c)

dst.write_bytes(raw)
print('Wrote', dst, 'sha256=', hashlib.sha256(raw).hexdigest())
EOF
```

**RAM-only test procedure on Kindle (after Phase 0 backups; reversible via reboot)**:
1. Copy `mxc_epdc_v2_fb_noreagl.ko` to `/mnt/us/modules/mxc_epdc_v2_fb_noreagl.ko`.
2. Stop `/dev/fb0` holders (`stop framework` / stop `x` / check `fuser -v /dev/fb0` or `lsmod | grep mxc_epdc_v2_fb` shows `Used by 0`).
3. Swap module strictly in RAM:
   ```sh
   rmmod mxc_epdc_v2_fb && insmod /mnt/us/modules/mxc_epdc_v2_fb_noreagl.ko
   ```
4. Launch KOReader (`--framework_stop`) or restart X, verify `dmesg` no longer emits `Algorithm processing needed 1`, and measure `MXCFB_SEND_UPDATE` -> `MXCFB_WAIT_FOR_UPDATE_COMPLETE` delta (expected **~18–19 ms saved per update**).

### Recipe 2 — Minimal `kindle_input_boost.ko` Skeleton (Out-of-Tree LKM)
- **Hook**: Register `struct input_handler` matching `EV_KEY` (`BTN_TOUCH`) / `EV_ABS` (`ABS_MT_TRACKING_ID`) on `goodix-ts` (`event2`).
- **On touch event (IRQ/softirq-safe)**:
  1. Call `cpufreq_override(1)` (exported, CRC `0x7e7596ab`) -> instant `996 MHz` in `<0.2 ms`.
  2. Queue `boost_work` (if not already boosted) to call `request_bus_freq(BUS_FREQ_HIGH)` (CRC `0x3f59d6dd`, must run in process context).
  3. Arm/reset `delayed_work` (`release_work`, default `boost_ms=400`, tunable via `module_param(boost_ms, uint, 0644)`) to call `cpufreq_override(0)` and `release_bus_freq(BUS_FREQ_HIGH)` (CRC `0x13bec41d`).
- **Unload safety (`module_exit`)**: `input_unregister_handler()`, `cancel_delayed_work_sync()`, and if `boosted` is set, explicitly call `cpufreq_override(0)` + `release_bus_freq(BUS_FREQ_HIGH)` so suspend is never blocked.
- **Deployment**: `insmod /mnt/us/modules/kindle_input_boost.ko` — zero rootfs writes, zero `/dev/fb0` disruption.

### Recipe 3 — Live `pwrdown_delay` Keep-Warm (Userspace Only, Zero Kernel Mod)
- Use a tiny static ARM binary (compiled in the same container) calling `ioctl(fd, 0x40044630, &ms)` on `/dev/fb0`:
  - `reading-active`: `ms = 2000` (keeps FP9929 VPOS/VNEG rails warm across rapid consecutive page flips, skipping ~15–30 ms `epdc_powerup` ramp).
  - `suspend` / `revert`: `ms = 0` (**mandatory** so FP9929 never remains energized in standby).

---

## 4. Go / No-Go Recommendation (Ranked by ROI vs. Effort/Risk)

| Priority | Item | Verdict | Effort | Risk | Expected Latency Win |
| --- | --- | --- | --- | --- | --- |
| **1** | **Userspace `MXCFB_SET_PWRDOWN_DELAY` (`2000 ms` active / `0 ms` suspend)** | **GO IMMEDIATELY** | 15 min (no kernel mod) | Very Low | ~15–30 ms saved on consecutive page flips |
| **2** | **1-Byte REAGL Bypass (`mxc_epdc_v2_fb_noreagl.ko` in RAM)** | **GO IMMEDIATELY** | 10 min (no compiler/source) | Low (RAM-only swap) | **~18.5 ms saved per flagged update** |
| **3** | **Live Custom `.wrf` Hot-Reload (`mount --bind` + `echo reload > /proc/eink/waveform/source`)** | **GO (Phase 4A, DC-balanced `.wrf` only)** | 30 min (no kernel mod, no `mmcblk1p2` flash) | Low if DC-balanced; instant revert | **50–150+ ms** (physical glass frame count floor) |
| **4** | **`kindle_input_boost.ko` (Linaro 4.9.4 + Podman + `Module.symvers`)** | **GO (after Phase 1/2 governor baseline)** | ~2–3 hr (first container + GPL source setup) | Low (standalone `/mnt/us` `.ko`) | Eliminates CPU+DDR wake lag (<0.2 ms ramp) with optimal battery |
| **5** | **`epdc_reagl_ctl.ko` (runtime RWX `stop_machine` toggle for `0x7f008890`)** | **OPTIONAL GO** (piggybacks on #4 container) | 30 min once #4 builds | Low-Medium | Live REAGL on/off toggle without restarting Xorg/KOReader |
| **6** | **Full `mxc_epdc_v2_fb.ko` source rebuild (`epdc_choose_next_lut` `msleep(1)` -> `usleep_range`)** | **CONDITIONAL GO** | ~1–2 hr once #4 builds | Medium | 10–60 ms only when back-to-back overlapping updates exhaust free LUTs |

**Bottom Line**: Do **not** block REAGL bypass, FP9929 keep-warm, or custom `.wrf` testing on downloading Amazon's GPL source tarball or setting up a cross-compiler. You can harvest **~35–50 ms of kernel/PMIC latency immediately** via the 1-byte `mxc_epdc_v2_fb_noreagl.ko` RAM swap + userspace `MXCFB_SET_PWRDOWN_DELAY` ioctl, hot-swap custom DC-balanced `.wrf` waveforms via bind-mount + `/proc/eink/waveform/source`, and stand up the Podman + Linaro GCC 4.9.4 container specifically when you are ready to build `kindle_input_boost.ko` (and optionally `epdc_reagl_ctl.ko` / full `mxc_epdc_v2_fb.ko`).
