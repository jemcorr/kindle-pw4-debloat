#!/bin/sh
# Run this READ-ONLY script on the Kindle PW4 (4.1.15-lab126) to extract the
# exact live __kcrctab CRCs from /dev/mem into Module.symvers.live.
#
# Uses page-aligned 4 KiB reads (PFN = addr >> 12) so 32-bit BusyBox ash
# arithmetic never overflows on 0x80xxxxxx addresses and /dev/mem reads stay
# strictly page-aligned on ARM.
#
# Virtual addresses verified from backups/pw4-stock/kallsyms.txt:
#   PAGE_OFFSET = 0x80000000 (CONFIG_VMSPLIT_2G=y)
#   Cross-check anchors (must match probe/ko/mxc_epdc_v2_fb.ko):
#     module_layout    @ 0x80ad2900 -> 0xd6000be0
#     cpufreq_override @ 0x80ad0a64 -> 0x7e7596ab
#
# Usage on Kindle:
#   sh extract_kcrctab_kindle.sh > /tmp/Module.symvers.live
# Then copy /tmp/Module.symvers.live to:
#   <repo>/kernel/kindle_input_boost/Module.symvers.live
# and re-run ./build_in_podman.sh on the host (~2 s relink).

set -eu

# Read first "System RAM" physical base from /proc/iomem (e.g. "80000000-...")
PHYS_BASE_HEX=$(awk '/System RAM/{sub(/-.*/, "", $1); print $1; exit}' /proc/iomem)
if [ -z "$PHYS_BASE_HEX" ]; then
    echo "ERROR: Could not parse System RAM start from /proc/iomem" >&2
    exit 1
fi
# Shift right by 12 bits in hex (drop last 3 hex nibbles) -> fits comfortably in 32-bit int
PHYS_PFN=$((0x${PHYS_BASE_HEX%???}))

fmt_u32_le() {
    if command -v hexdump >/dev/null 2>&1; then
        hexdump -v -e '1/4 "%08x"'
    else
        od -tx4 | awk 'NR==1{print $2}' | tr -d ' \n'
    fi
}

read_u32() {
    # $1 = page offset from PAGE_OFFSET (hex without 0x, e.g. ad2)
    # $2 = byte offset within 4096-byte page (hex without 0x, e.g. 900)
    off_pfn=$((0x$1))
    page_off=$((0x$2))
    pfn=$((PHYS_PFN + off_pfn))
    dd if=/dev/mem bs=4096 count=1 skip="$pfn" 2>/dev/null \
        | dd bs=1 skip="$page_off" count=4 2>/dev/null \
        | fmt_u32_le
}

# Sanity-check anchors against stock mxc_epdc_v2_fb.ko before trusting output
ML=$(read_u32 ad2 900)
CO=$(read_u32 ad0 a64)
if [ "$ML" != "d6000be0" ] || [ "$CO" != "7e7596ab" ]; then
    echo "ERROR: /dev/mem anchor mismatch! phys_base=0x${PHYS_BASE_HEX} module_layout=0x${ML} (want 0xd6000be0), cpufreq_override=0x${CO} (want 0x7e7596ab)" >&2
    exit 1
fi

# Emit live Module.symvers lines for the 7 symbols not present in mxc_epdc_v2_fb.ko
# (plus the 2 anchor symbols for verification).
# Format: <off_pfn_hex> <page_off_hex> <symbol> <export_type>
while read -r off_pfn page_off sym exp; do
    [ -z "$off_pfn" ] && continue
    crc=$(read_u32 "$off_pfn" "$page_off")
    printf '0x%s\t%s\tvmlinux\t%s\n' "$crc" "$sym" "$exp"
done <<'EOF'
ad2 900 module_layout EXPORT_SYMBOL
ad0 a64 cpufreq_override EXPORT_SYMBOL
ad1 f74 input_register_handler EXPORT_SYMBOL
ad1 f9c input_unregister_handler EXPORT_SYMBOL
ad1 f70 input_register_handle EXPORT_SYMBOL
ad1 f98 input_unregister_handle EXPORT_SYMBOL
ad1 f68 input_open_device EXPORT_SYMBOL
ad1 f18 input_close_device EXPORT_SYMBOL
ad4 c08 cancel_work_sync EXPORT_SYMBOL_GPL
EOF
