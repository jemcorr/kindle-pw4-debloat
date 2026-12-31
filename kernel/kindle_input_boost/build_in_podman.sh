#!/usr/bin/env bash
# Reproducible local Podman build & ELF/CRC verification for kindle_input_boost.ko
# Target: Kindle Paperwhite 4 (amzn,imx6sll-rex), Linux 4.1.15-lab126 SMP preempt ARMv7
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CACHE_DIR="$SCRIPT_DIR/.cache"

IMAGE_NAME="localhost/kindle-pw4-kbuild:ubuntu24"
STOCK_CONFIG="$REPO_ROOT/backups/pw4-stock/config.gz"
STOCK_KO="$REPO_ROOT/probe/ko/mxc_epdc_v2_fb.ko"
LIVE_SYMVERS="$SCRIPT_DIR/Module.symvers.live"

GCC_VER="gcc-linaro-4.9.4-2017.01-x86_64_arm-linux-gnueabihf"
GCC_TAR="$GCC_VER.tar.xz"
GCC_SHA256="22914118fd963f953824b58107015c6953b5bbdccbdcf25ad9fd9a2f9f11ac07"
GCC_URLS=(
    "https://dl.armbian.com/_toolchain/$GCC_TAR"
    "https://armbian.hosthatch.com/dl/_toolchain/$GCC_TAR"
    "https://mirrors.tuna.tsinghua.edu.cn/armbian-releases/_toolchain/$GCC_TAR"
)

LINUX_VER="linux-4.1.15"
LINUX_TAR="$LINUX_VER.tar.xz"
LINUX_SHA256="472288cc966188c5d7c511c6be0f78682843c9ca2d5d6c4d67d77455680359a3"
LINUX_URL="https://cdn.kernel.org/pub/linux/kernel/v4.x/$LINUX_TAR"

usage() {
    echo "Usage: $0 [--clean] [--rebuild-image]"
}

DO_CLEAN=0
REBUILD_IMAGE=0
for arg in "$@"; do
    case "$arg" in
        --clean) DO_CLEAN=1 ;;
        --rebuild-image) REBUILD_IMAGE=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown arg: $arg" >&2; usage; exit 2 ;;
    esac
done

for req in "$STOCK_CONFIG" "$STOCK_KO"; do
    if [[ ! -f "$req" ]]; then
        echo "ERROR: Required local artifact not found: $req" >&2
        exit 1
    fi
done

mkdir -p "$CACHE_DIR"

verify_sha256() {
    local file="$1" expected="$2"
    local actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "ERROR: SHA-256 mismatch for $file (got $actual, expected $expected)" >&2
        return 1
    fi
}

# 1. Fetch & verify Linaro GCC 4.9.4
if [[ ! -f "$CACHE_DIR/$GCC_TAR" ]]; then
    echo "==> Downloading $GCC_TAR..."
    dl_ok=0
    for url in "${GCC_URLS[@]}"; do
        if curl -fL --retry 2 -o "$CACHE_DIR/$GCC_TAR.tmp" "$url"; then
            mv "$CACHE_DIR/$GCC_TAR.tmp" "$CACHE_DIR/$GCC_TAR"
            dl_ok=1
            break
        fi
    done
    [[ "$dl_ok" -eq 1 ]] || { echo "ERROR: Failed to download $GCC_TAR from all mirrors" >&2; exit 1; }
fi
verify_sha256 "$CACHE_DIR/$GCC_TAR" "$GCC_SHA256"
if [[ ! -d "$CACHE_DIR/$GCC_VER" ]]; then
    echo "==> Extracting $GCC_TAR..."
    tar -xf "$CACHE_DIR/$GCC_TAR" -C "$CACHE_DIR"
fi

# 2. Fetch & verify Linux 4.1.15 source tree (for kbuild headers, genksyms, modpost)
if [[ ! -f "$CACHE_DIR/$LINUX_TAR" ]]; then
    echo "==> Downloading $LINUX_TAR..."
    curl -fL --retry 3 -o "$CACHE_DIR/$LINUX_TAR.tmp" "$LINUX_URL"
    mv "$CACHE_DIR/$LINUX_TAR.tmp" "$CACHE_DIR/$LINUX_TAR"
fi
verify_sha256 "$CACHE_DIR/$LINUX_TAR" "$LINUX_SHA256"
if [[ ! -d "$CACHE_DIR/$LINUX_VER" ]]; then
    echo "==> Extracting $LINUX_TAR..."
    tar -xf "$CACHE_DIR/$LINUX_TAR" -C "$CACHE_DIR"
fi

# 3. Build cached Podman kbuild image if needed
if [[ "$REBUILD_IMAGE" -eq 1 ]] || ! podman image exists "$IMAGE_NAME"; then
    echo "==> Building Podman image $IMAGE_NAME..."
    podman build -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Containerfile" "$SCRIPT_DIR"
fi

# 4. Run kbuild prepare, Module.symvers assembly, and out-of-tree module build inside Podman
echo "==> Building kindle_input_boost.ko inside Podman ($IMAGE_NAME)..."
podman run --rm \
    -v "$SCRIPT_DIR:/work:Z" \
    -v "$STOCK_CONFIG:/stock-config.gz:ro,Z" \
    -w /work \
    "$IMAGE_NAME" bash -euo pipefail -c '
        export ARCH=arm
        export CROSS_COMPILE=/work/.cache/'"$GCC_VER"'/bin/arm-linux-gnueabihf-
        export KBUILD_BUILD_HOST=lab126
        export KBUILD_BUILD_USER=kindle
        KDIR=/work/.cache/'"$LINUX_VER"'

        ${CROSS_COMPILE}gcc --version | head -n 1

        # Prepare kernel header tree and baseline genksyms symvers once using stock config.gz
        if [[ ! -f "$KDIR/.pw4_prepared" || ! -f "$KDIR/.pw4_genksyms.symvers" ]]; then
            zcat /stock-config.gz > "$KDIR/.config"
            make -C "$KDIR" HOSTCFLAGS="-fcommon" olddefconfig
            make -C "$KDIR" HOSTCFLAGS="-fcommon" -j"$(nproc)" modules_prepare
            # Build minimal core objects to extract baseline genksyms CRCs
            make -C "$KDIR" HOSTCFLAGS="-fcommon" -j"$(nproc)" \
                kernel/workqueue.o \
                kernel/params.o \
                kernel/printk/printk.o \
                drivers/input/input.o \
                lib/string.o \
                lib/vsprintf.o \
                arch/arm/kernel/unwind.o
            python3 - << "PYGEN"
import pathlib, subprocess

kdir = pathlib.Path("/work/.cache/'"$LINUX_VER"'")
objs = [
    "kernel/workqueue.o",
    "kernel/params.o",
    "kernel/printk/printk.o",
    "drivers/input/input.o",
    "lib/string.o",
    "lib/vsprintf.o",
    "arch/arm/kernel/unwind.o",
]
gpl_syms = {"cancel_work_sync", "flush_workqueue", "flush_scheduled_work", "system_wq"}
symvers = {}
for rel in objs:
    obj = kdir / rel
    out = subprocess.check_output(["nm", str(obj)], text=True)
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[1] == "A" and parts[2].startswith("__crc_"):
            sym = parts[2][6:]
            crc = int(parts[0], 16)
            exp = "EXPORT_SYMBOL_GPL" if sym in gpl_syms else "EXPORT_SYMBOL"
            symvers[sym] = (crc, "vmlinux", exp)

lines = [f"0x{crc:08x}\t{sym}\t{mod}\t{exp}\n" for sym, (crc, mod, exp) in sorted(symvers.items())]
(kdir / ".pw4_genksyms.symvers").write_text("".join(lines))
print(f"Cached {len(lines)} baseline genksyms CRCs in .pw4_genksyms.symvers")
PYGEN
            touch "$KDIR/.pw4_prepared"
        fi

        # Assemble authoritative Module.symvers:
        #   Priority (lowest -> highest):
        #     1. .pw4_genksyms.symvers (genksyms baseline from Linux 4.1.15 core .o files)
        #     2. Module.symvers.stock  (167 live CRCs from probe/ko/mxc_epdc_v2_fb.ko)
        #     3. Module.symvers.live   (optional live /dev/mem CRCs from Kindle)
        python3 - << "PYEOF"
import pathlib

kdir = pathlib.Path("/work/.cache/'"$LINUX_VER"'")
work = pathlib.Path("/work")

symvers = {}

def overlay(path: pathlib.Path, label: str):
    if not path.exists():
        return 0
    n = 0
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) >= 2:
            crc = int(parts[0], 16)
            sym = parts[1]
            mod = parts[2] if len(parts) >= 3 else "vmlinux"
            exp = parts[3] if len(parts) >= 4 else "EXPORT_SYMBOL"
            symvers[sym] = (crc, mod, exp)
            n += 1
    print(f"  loaded {n} CRCs from {label}")
    return n

print("Assembling Module.symvers:")
overlay(kdir / ".pw4_genksyms.symvers", ".pw4_genksyms.symvers (Linux 4.1.15 genksyms)")
overlay(work / "Module.symvers.stock", "Module.symvers.stock (mxc_epdc_v2_fb.ko)")
live_n = overlay(work / "Module.symvers.live", "Module.symvers.live (/dev/mem)")
if live_n == 0:
    print("  NOTE: Module.symvers.live not present; using genksyms fallback for input_* + cancel_work_sync")

lines = [
    f"0x{crc:08x}\t{sym}\t{mod}\t{exp}\n"
    for sym, (crc, mod, exp) in sorted(symvers.items())
]
(kdir / "Module.symvers").write_text("".join(lines))
PYEOF

        if [[ '"$DO_CLEAN"' -eq 1 ]]; then
            make KDIR="$KDIR" clean
        fi
        make KDIR="$KDIR" all
        ${CROSS_COMPILE}strip --strip-debug /work/kindle_input_boost.ko
    '

# 5. Host-side ELF / vermagic / struct-module / CRC verification
echo ""
echo "==> Verifying kindle_input_boost.ko against stock mxc_epdc_v2_fb.ko..."
if [[ -f "$LIVE_SYMVERS" ]]; then
    python3 "$SCRIPT_DIR/verify_ko.py" "$SCRIPT_DIR/kindle_input_boost.ko" "$STOCK_KO" "$LIVE_SYMVERS"
else
    python3 "$SCRIPT_DIR/verify_ko.py" "$SCRIPT_DIR/kindle_input_boost.ko" "$STOCK_KO"
fi

echo ""
echo "==> readelf -h kindle_input_boost.ko:"
readelf -h "$SCRIPT_DIR/kindle_input_boost.ko"
echo ""
echo "==> .modinfo strings:"
strings "$SCRIPT_DIR/kindle_input_boost.ko" | grep -E '^(vermagic|license|description|author|parm|parmtype|depends|srcversion)='
