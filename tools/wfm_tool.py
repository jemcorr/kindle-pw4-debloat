#!/usr/bin/env python3
"""
Kindle Paperwhite 4 (imx6sll-rex / ED060KC4C3, 85 Hz) Waveform Reverse-Engineering
and DC-Balanced Acceleration Tool.

Pure Python 3 standard library implementation supporting:
  - Extracting 320_R251_AI2B02_ED060KC4C3_TC.wrf.gz directly from FAT12 wfm images
  - Parsing E-Ink WBF / Lab126 WRF headers, TRT bins, mode tables, LUT blocks, VCD, ACD, XWI
  - Printing exact 85 Hz frame counts & durations (bins 8-13) with hardware timing cross-check
  - Analyzing intra-mode and cross-mode DC balance (sum of +1/-1 voltage phases on closed cycles)
  - Generating strictly DC-balanced accelerated .wrf waveforms (--generate-fast <out.wrf>)
  - Verifying every structural and checksum check performed by mxc_epdc_v2_fb.ko
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import os
import struct
import sys
import zlib
from dataclasses import dataclass
from typing import Dict, List, Optional, Sequence, Tuple

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_WFM_BIN = os.path.join(REPO_ROOT, "backups", "pw4-stock", "waveform_data.bin")
DEFAULT_WFM_IMG = os.path.join(REPO_ROOT, "backups", "pw4-stock", "mmcblk1p2-wfm.img")
DEFAULT_FAST_OUT = os.path.join(REPO_ROOT, "tools", "fast_wfm.wrf")
DEFAULT_ULTRA_OUT = os.path.join(REPO_ROOT, "tools", "fast_wfm_ultra.wrf")

# Empirically measured EPDC fixed overhead on PW4 ED060KC4C3 @ 85 Hz (ACD REAGL bypassed):
# full-screen update overhead ~30.5 ms (A2 30.7, DU 30.6, GLR16 30.5, GC16 30.4 ms);
# 300x300 partial update overhead ~4.0 ms (A2 4.4, DU 3.9, GL16 4.1, GLR16 3.6 ms).
EST_HW_FULL_OVERHEAD_MS = 30.5
EST_HW_PARTIAL_OVERHEAD_MS = 4.0

# Acceleration presets (all strictly 0 intra-mode and cross-mode DC imbalance):
#   balanced: conservative bin-12 phi_12 alignment + 30f GL16/GLR16/GLD16 + DC-clean GCK16/GLKW16
#   fast:     default Phase 4A profile (bin-12 phi_12, 13f DU, 26f GL16/GLR16/GLD16, DC-clean GCK16/GLKW16)
#   ultra:    Phase 4A-Ultra physical speed floor (bin-13 phi_13, 12f DU, 20f GL16/GLR16/GLD16/GLKW16,
#             18f DU4, 8f A2, factory 38f GC16/GCK16 anti-ghosting clears)
PROFILES: Dict[str, Dict[str, object]] = {
    "balanced": {
        "target_bin": 12,
        "du_bins": [9, 10, 11],
        "gl16_frames": 30,
        "glkw16_frames": None,
        "du4_frames": None,
        "a2_frames": None,
        "xwi_tag": "BAL",
    },
    "fast": {
        "target_bin": 12,
        "du_bins": [9, 10, 11],
        "gl16_frames": 26,
        "glkw16_frames": None,
        "du4_frames": None,
        "a2_frames": None,
        "xwi_tag": "FAST",
    },
    "ultra": {
        "target_bin": 13,
        "du_bins": [9, 10, 11, 12],
        "gl16_frames": 20,
        "glkw16_frames": 20,
        "du4_frames": 18,
        "a2_frames": 8,
        "xwi_tag": "ULTRA",
    },
}

# Exact mode names from mxc_epdc_v2_fb.ko (.data+0x428 waveform_mode_name[10][16])
MODE_NAMES: Tuple[str, ...] = (
    "init",
    "du",
    "gc16",
    "gl16",
    "glr16",
    "gld16",
    "a2",
    "du4",
    "gck16",
    "glkw16",
)

# Stock boot-allocated EPDC waveform DMA buffer limit (3,261,316 - 0x3f)
STOCK_WRF_SIZE = 3261316
STOCK_DMA_DATA_SIZE = STOCK_WRF_SIZE - 0x3F

# Measured hardware timings on PW4 ED060KC4C3 @ 85 Hz (11.7647 ms/frame)
MEASURED_HW_MS: Dict[Tuple[str, int], Tuple[float, str]] = {
    ("a2", 9): (148.0, "A2_full"),
    ("du", 9): (254.0, "DU_full @ bin 9"),
    ("du", 10): (232.0, "DU_full @ bin 10"),
    ("du", 11): (210.0, "DU_full @ bin 11"),
    ("du", 12): (188.0, "DU_full @ bin 12"),
    ("gc16", 9): (477.0, "GC16_full"),
    ("glr16", 9): (493.0, "GLR16_full (+REAGL preprocess)"),
}

# 2-bit phase code in low/high nibble of each byte in a 512-byte 5-bit EPDC LUT frame:
#   0 -> 0V (idle/NOP)
#   1 -> -15V (drive toward black, 15 -> 0)
#   2 -> +15V (drive toward white, 0 -> 15)
#   3 -> 0V (unused)
PHASE_TO_POL = (0, -1, +1, 0)
POL_TO_PHASE = {0: 0, -1: 1, +1: 2}


# ---------------------------------------------------------------------------
# Pure-stdlib FAT12 extractor for mmcblk1p2-wfm.img
# ---------------------------------------------------------------------------

def extract_wrf_from_fat12(img_path: str) -> Tuple[str, bytes, bytes]:
    """Extract the first .wrf.gz or .wrf under /waveform_to_use from a FAT12 image.

    Returns (filename, raw_wrf_bytes, original_file_bytes).
    """
    with open(img_path, "rb") as f:
        img = f.read()

    if len(img) < 512 or img[510:512] != b"\x55\xaa":
        raise ValueError(f"{img_path} does not have a valid FAT boot signature")

    bps, spc, rsvd, nfats, root_ents, _tot_sec, _media, spf = struct.unpack_from(
        "<HBHBHHBH", img, 11
    )
    fat_off = rsvd * bps
    root_off = fat_off + nfats * spf * bps
    root_sz = ((root_ents * 32) + bps - 1) // bps * bps
    data_off = root_off + root_sz

    def next_cluster(c: int) -> int:
        off = fat_off + (c * 3) // 2
        val, = struct.unpack_from("<H", img, off)
        return (val >> 4) if (c & 1) else (val & 0xFFF)

    def read_chain(start_cluster: int, size: Optional[int] = None) -> bytes:
        out = bytearray()
        c = start_cluster
        visited = set()
        while 2 <= c < 0xFF8:
            if c in visited:
                raise ValueError(f"FAT12 cluster loop at {c}")
            visited.add(c)
            co = data_off + (c - 2) * spc * bps
            out.extend(img[co : co + spc * bps])
            c = next_cluster(c)
        return bytes(out[:size]) if size is not None else bytes(out)

    def list_dir(buf: bytes) -> List[Tuple[str, bool, int, int]]:
        entries: List[Tuple[str, bool, int, int]] = []
        lfn_parts: List[Tuple[int, str]] = []
        for i in range(0, len(buf), 32):
            ent = buf[i : i + 32]
            if len(ent) < 32 or ent[0] == 0x00:
                break
            if ent[0] == 0xE5:
                lfn_parts.clear()
                continue
            attr = ent[11]
            if attr == 0x0F:  # VFAT LFN entry
                seq = ent[0] & 0x1F
                chars = ent[1:11] + ent[14:26] + ent[28:32]
                part = chars.decode("utf-16-le", errors="ignore").split("\x00")[0]
                lfn_parts.append((seq, part))
                continue
            if attr & 0x08:  # volume label
                lfn_parts.clear()
                continue
            sname_base = ent[0:8].decode("ascii", errors="ignore").strip()
            sname_ext = ent[8:11].decode("ascii", errors="ignore").strip()
            sname = f"{sname_base}.{sname_ext}" if sname_ext else sname_base
            if lfn_parts:
                lfn_parts.sort(key=lambda x: x[0])
                name = "".join(p for _, p in lfn_parts)
            else:
                name = sname
            lfn_parts.clear()
            clus, fsize = struct.unpack_from("<HI", ent, 26)
            entries.append((name, bool(attr & 0x10), clus, fsize))
        return entries

    for name, is_dir, clus, _ in list_dir(img[root_off : root_off + root_sz]):
        if is_dir and name.lower() == "waveform_to_use":
            for fname, f_is_dir, fclus, fsize in list_dir(read_chain(clus)):
                if not f_is_dir and fname.lower().endswith((".wrf.gz", ".wrf")):
                    blob = read_chain(fclus, fsize)
                    raw = gzip.decompress(blob) if fname.lower().endswith(".gz") else blob
                    return fname, raw, blob
    raise FileNotFoundError(f"No .wrf/.wrf.gz found under /waveform_to_use in {img_path}")


def load_wrf_bytes(path: str) -> Tuple[bytes, str]:
    """Load raw .wrf bytes from a .wrf/.bin file, .wrf.gz file, or FAT12 .img."""
    with open(path, "rb") as f:
        head = f.read(512)

    if path.lower().endswith(".img") or (len(head) >= 512 and head[510:512] == b"\x55\xaa"):
        fname, raw, _ = extract_wrf_from_fat12(path)
        return raw, f"{path}::waveform_to_use/{fname}"

    with open(path, "rb") as f:
        blob = f.read()

    if blob[:2] == b"\x1f\x8b":
        return gzip.decompress(blob), f"{path} (gunzipped)"
    return blob, path


# ---------------------------------------------------------------------------
# Exact kernel checksum algorithms (verified from mxc_epdc_v2_fb.ko)
# ---------------------------------------------------------------------------

def sum8(buf: bytes) -> int:
    """Exact sum8() from mxc_epdc_v2_fb.ko @ .text+0x327c."""
    return sum(buf) & 0xFF


def eink_get_computed_waveform_checksum(wfm: bytes) -> int:
    """Exact eink_get_computed_waveform_checksum() from mxc_epdc_v2_fb.ko @ .text+0x32b0.

    - Reads u32 file_size at offset 0x04.
    - If file_size == 0: returns (sum8(wfm[0x20:0x2f]) << 16) | sum8(wfm[0x00:0x1f]).
    - Else: zeroes bytes 0x00..0x03 and computes IEEE CRC32 (poly 0xedb88320)
      over wfm[0 : file_size].
    """
    if len(wfm) < 0x30:
        raise ValueError("Waveform buffer shorter than 48-byte header")
    file_size, = struct.unpack_from("<I", wfm, 0x04)
    if file_size == 0:
        c1 = sum8(wfm[0x00:0x1F])
        c2 = sum8(wfm[0x20:0x2F])
        return (c2 << 16) | c1
    if file_size > len(wfm):
        raise ValueError(
            f"Header file_size ({file_size:#x}) exceeds actual buffer length ({len(wfm):#x})"
        )
    zeroed = b"\x00\x00\x00\x00" + wfm[4:file_size]
    return zlib.crc32(zeroed) & 0xFFFFFFFF


# ---------------------------------------------------------------------------
# WRF Binary Parser & Serializer
# ---------------------------------------------------------------------------

@dataclass
class WrfHeader:
    checksum: int         # 0x00..0x03 (u32 LE)
    file_size: int        # 0x04..0x07 (u32 LE)
    serial: int           # 0x08..0x0b (u32 LE)
    run_type: int         # 0x0c
    fpl_platform: int     # 0x0d
    fpl_lot: int          # 0x0e..0x0f (u16 LE)
    mode_version: int     # 0x10
    wfm_version: int      # 0x11
    wfm_subversion: int   # 0x12
    wfm_type: int         # 0x13
    fpl_size: int         # 0x14
    mfg_code: int         # 0x15
    tuning_bias: int      # 0x16
    frame_rate_bcd: int   # 0x17 (0x85 -> 85 Hz)
    frame_rate_hz: int    # 0x18 (0x55 -> 85 decimal Hz)
    vcom_shift: int       # 0x19
    xwi_flag: int         # 0x1c..0x1e (u24 LE)
    cs1: int              # 0x1f (sum8(hdr[0x08:0x1f]))
    wmta: int             # 0x20..0x22 (u24 LE)
    fvsn: int             # 0x23
    luts_flags: int       # 0x24 ((val & 0x0c) == 4 => 5-bit grayscale)
    mc: int               # 0x25 (mode_count = mc + 1)
    trc: int              # 0x26 (temp_bin_count = trc + 1; TRT bytes = trc + 2)
    awf: int              # 0x27 (advanced waveform flag: 3 = VCD + ACD)
    cs2: int              # 0x2f (sum8(hdr[0x20:0x2f]))
    raw: bytes            # full 48-byte header

    @property
    def mode_count(self) -> int:
        return self.mc + 1

    @property
    def temp_bin_count(self) -> int:
        return self.trc + 1

    @property
    def trt_threshold_count(self) -> int:
        return self.trc + 2

    @property
    def bit_depth(self) -> int:
        return 5 if (self.luts_flags & 0x0C) == 0x04 else 4

    @property
    def frame_bytes(self) -> int:
        return 512 if self.bit_depth == 5 else 128

    @property
    def data_offset(self) -> int:
        # Verified in mxc_epdc_fb_fw_handler @ 0xb14c: (trc + 1) + 0x31 = 0x30 + trc + 2
        return 0x30 + self.trt_threshold_count

    @property
    def fps(self) -> float:
        if self.frame_rate_hz:
            return float(self.frame_rate_hz)
        hi = (self.frame_rate_bcd >> 4) & 0xF
        lo = self.frame_rate_bcd & 0xF
        return float(hi * 10 + lo) if (hi <= 9 and lo <= 9) else 85.0


@dataclass
class WrfFile:
    raw: bytes
    header: WrfHeader
    trt: List[int]                            # 15 temperature thresholds [0..48]
    mode_table_offsets: List[int]             # 10 offsets relative to data[0]
    lut_offsets: Dict[Tuple[int, int], int]   # (mode, bin) -> offset relative to data[0]
    lut_blocks: Dict[int, Tuple[int, bytes]]  # offset -> (n_frames, payload_bytes)
    vcd_offset: int
    acd_offset: int
    acd_base_ptr: int                         # ptr[12] (0x080f7c, preserved verbatim)
    xwi_offset: int
    vcd: bytes
    acd: bytes
    xwi: bytes

    def get_lut_bytes(self, mode: int, temp_bin: int) -> Tuple[int, bytes]:
        return self.lut_blocks[self.lut_offsets[(mode, temp_bin)]]

    def get_frame_count(self, mode: int, temp_bin: int) -> int:
        return self.get_lut_bytes(mode, temp_bin)[0]

    def decode_lut_nibbles(self, mode: int, temp_bin: int) -> List[List[int]]:
        """Decode LUT block into list of frames, each a 1024-entry list of 4-bit phase codes.

        Indexing within a 512-byte 5-bit frame:
          quarter q in 0..3 -> 256 transitions (128 bytes)
          idx = q * 256 + nxt4 * 16 + cur4
          byte = idx // 2; low nibble = even cur4, high nibble = odd cur4
        """
        n_frames, payload = self.get_lut_bytes(mode, temp_bin)
        frame_sz = self.header.frame_bytes
        frames: List[List[int]] = []
        for f in range(n_frames):
            raw_f = payload[f * frame_sz : (f + 1) * frame_sz]
            nibs = [0] * (frame_sz * 2)
            for i, b in enumerate(raw_f):
                nibs[2 * i] = b & 0xF
                nibs[2 * i + 1] = (b >> 4) & 0xF
            frames.append(nibs)
        return frames


def encode_lut_nibbles(frames: Sequence[Sequence[int]]) -> Tuple[int, bytes]:
    """Encode list of 1024-nibble frames back into (n_frames, payload_bytes)."""
    n_frames = len(frames)
    out = bytearray(n_frames * 512)
    for fi, nibs in enumerate(frames):
        if len(nibs) != 1024:
            raise ValueError(f"Expected 1024 nibbles per frame, got {len(nibs)}")
        base = fi * 512
        for i in range(512):
            lo = nibs[2 * i] & 0xF
            hi = nibs[2 * i + 1] & 0xF
            out[base + i] = lo | (hi << 4)
    return n_frames, bytes(out)


def parse_wrf(raw: bytes) -> WrfFile:
    if len(raw) < 0x50:
        raise ValueError(f"File too small ({len(raw)} bytes)")

    hdr_raw = raw[:0x30]
    checksum, file_size, serial = struct.unpack_from("<III", hdr_raw, 0x00)
    xwi_flag = struct.unpack_from("<I", hdr_raw, 0x1C)[0] & 0xFFFFFF
    wmta = struct.unpack_from("<I", hdr_raw, 0x20)[0] & 0xFFFFFF
    header = WrfHeader(
        checksum=checksum,
        file_size=file_size,
        serial=serial,
        run_type=hdr_raw[0x0C],
        fpl_platform=hdr_raw[0x0D],
        fpl_lot=struct.unpack_from("<H", hdr_raw, 0x0E)[0],
        mode_version=hdr_raw[0x10],
        wfm_version=hdr_raw[0x11],
        wfm_subversion=hdr_raw[0x12],
        wfm_type=hdr_raw[0x13],
        fpl_size=hdr_raw[0x14],
        mfg_code=hdr_raw[0x15],
        tuning_bias=hdr_raw[0x16],
        frame_rate_bcd=hdr_raw[0x17],
        frame_rate_hz=hdr_raw[0x18],
        vcom_shift=hdr_raw[0x19],
        xwi_flag=xwi_flag,
        cs1=hdr_raw[0x1F],
        wmta=wmta,
        fvsn=hdr_raw[0x23],
        luts_flags=hdr_raw[0x24],
        mc=hdr_raw[0x25],
        trc=hdr_raw[0x26],
        awf=hdr_raw[0x27],
        cs2=hdr_raw[0x2F],
        raw=hdr_raw,
    )

    trt = list(raw[0x30 : header.data_offset])
    data = raw[header.data_offset :]

    mc_cnt = header.mode_count
    trc_cnt = header.temp_bin_count
    mode_table_offsets = [
        struct.unpack_from("<Q", data, m * 8)[0] for m in range(mc_cnt)
    ]

    # Parse AWF / XWI pointers right after mode table pointers (verified in epdc_parse_awf_data)
    if header.awf == 3:
        vcd_offset = struct.unpack_from("<Q", data, mc_cnt * 8)[0]
        acd_offset = struct.unpack_from("<Q", data, (mc_cnt + 1) * 8)[0]
        acd_base_ptr = struct.unpack_from("<Q", data, (mc_cnt + 2) * 8)[0]
        xwi_offset = (
            struct.unpack_from("<Q", data, (mc_cnt + 3) * 8)[0]
            if header.xwi_flag
            else len(data)
        )
    else:
        raise ValueError(f"Unsupported advanced_wfm_flag={header.awf} (expected 3)")

    lut_offsets: Dict[Tuple[int, int], int] = {}
    for m in range(mc_cnt):
        m_off = mode_table_offsets[m]
        for t in range(trc_cnt):
            t_off = struct.unpack_from("<Q", data, m_off + t * 8)[0]
            lut_offsets[(m, t)] = t_off

    frame_sz = header.frame_bytes
    lut_blocks: Dict[int, Tuple[int, bytes]] = {}
    for off in sorted(set(lut_offsets.values())):
        n_frames = struct.unpack_from("<Q", data, off)[0]
        payload = data[off + 8 : off + 8 + n_frames * frame_sz]
        if len(payload) != n_frames * frame_sz:
            raise ValueError(f"Truncated LUT block at data+{off:#x}")
        lut_blocks[off] = (n_frames, payload)

    vcd = data[vcd_offset:acd_offset]
    acd = data[acd_offset:xwi_offset]
    xwi = data[xwi_offset:]

    return WrfFile(
        raw=raw,
        header=header,
        trt=trt,
        mode_table_offsets=mode_table_offsets,
        lut_offsets=lut_offsets,
        lut_blocks=lut_blocks,
        vcd_offset=vcd_offset,
        acd_offset=acd_offset,
        acd_base_ptr=acd_base_ptr,
        xwi_offset=xwi_offset,
        vcd=vcd,
        acd=acd,
        xwi=xwi,
    )


def serialize_wrf(
    base_wrf: WrfFile,
    lut_by_mode_bin: Dict[Tuple[int, int], Tuple[int, bytes]],
    xwi_label: Optional[str] = None,
    pad_to_stock_size: bool = True,
    disable_reagl_acd: bool = True,
) -> bytes:
    """Repack a complete .wrf binary with deduplicated LUTs and recomputed checksums."""
    hdr = bytearray(base_wrf.header.raw)
    mc_cnt = base_wrf.header.mode_count
    trc_cnt = base_wrf.header.temp_bin_count
    assert base_wrf.header.awf == 3

    # Build XWI trailer (length byte + ASCII label + sum8 checksum byte)
    if xwi_label is not None:
        enc = xwi_label.encode("ascii")
        if len(enc) > 255:
            raise ValueError("XWI label too long")
        xwi_body = bytes([len(enc)]) + enc
        xwi = xwi_body + bytes([sum8(xwi_body)])
    else:
        xwi = base_wrf.xwi

    # Layout inside data[0..]:
    #   [0 .. (mc_cnt + 4)*8)         : 10 mode pointers + 4 AWF/XWI entries
    #   [mode_tables_start .. lut_start): 10 * 14 * 8 bytes of temp-bin LUT pointers
    #   [lut_start .. vcd_off)        : deduplicated LUT blocks
    #   [vcd_off .. acd_off)          : VCD (10 * 14 * 16 bytes)
    #   [acd_off .. xwi_off)          : ACD (preserved verbatim with acd_base_ptr)
    #   [xwi_off .. end)              : XWI
    header_ptrs_cnt = mc_cnt + 4  # 10 modes + vcd + acd + acd_base_ptr + xwi
    mode_tables_start = header_ptrs_cnt * 8  # 0x70
    mode_table_stride = trc_cnt * 8          # 0x70
    lut_start = mode_tables_start + mc_cnt * mode_table_stride  # 0x4d0

    # Deduplicate identical LUT blocks in deterministic (mode, bin) order
    lut_blob = bytearray()
    block_offset_by_key: Dict[bytes, int] = {}
    mt_offsets: Dict[Tuple[int, int], int] = {}
    for m in range(mc_cnt):
        for t in range(trc_cnt):
            n_frames, payload = lut_by_mode_bin[(m, t)]
            block = struct.pack("<Q", n_frames) + payload
            key = hashlib.sha256(block).digest()
            if key not in block_offset_by_key:
                block_offset_by_key[key] = lut_start + len(lut_blob)
                lut_blob.extend(block)
            mt_offsets[(m, t)] = block_offset_by_key[key]

    acd_bytes = (
        (b"\x00" * (mc_cnt * trc_cnt * 4) + base_wrf.acd[mc_cnt * trc_cnt * 4 :])
        if disable_reagl_acd
        else base_wrf.acd
    )

    trt_bytes = bytes(base_wrf.trt)
    unpadded_data_sz = lut_start + len(lut_blob) + len(base_wrf.vcd) + len(acd_bytes) + len(xwi)
    target_data_sz = len(base_wrf.raw) - len(hdr) - len(trt_bytes)
    pad_len = 0
    if pad_to_stock_size:
        if unpadded_data_sz > target_data_sz:
            raise ValueError(f"Unpadded data ({unpadded_data_sz}) exceeds stock DMA size ({target_data_sz})")
        pad_len = target_data_sz - unpadded_data_sz

    vcd_off = lut_start + len(lut_blob) + pad_len
    acd_off = vcd_off + len(base_wrf.vcd)
    xwi_off = acd_off + len(acd_bytes)

    data = bytearray()
    # 10 mode table pointers
    for m in range(mc_cnt):
        data.extend(struct.pack("<Q", mode_tables_start + m * mode_table_stride))
    # 4 AWF/XWI entries
    data.extend(struct.pack("<Q", vcd_off))
    data.extend(struct.pack("<Q", acd_off))
    data.extend(struct.pack("<Q", base_wrf.acd_base_ptr))
    data.extend(struct.pack("<Q", xwi_off))
    assert len(data) == mode_tables_start

    # 10 x 14 mode/temp LUT pointers
    for m in range(mc_cnt):
        for t in range(trc_cnt):
            data.extend(struct.pack("<Q", mt_offsets[(m, t)]))
    assert len(data) == lut_start

    # LUTs + zero-pad (exact stock DMA size) + VCD + ACD + XWI
    data.extend(lut_blob)
    if pad_len:
        data.extend(b"\x00" * pad_len)
    data.extend(base_wrf.vcd)
    data.extend(acd_bytes)
    data.extend(xwi)

    total_size = len(hdr) + len(trt_bytes) + len(data)

    # Update header file_size, cs1, cs2, and full-file CRC32 matching
    # mxc_epdc_v2_fb.ko's eink_get_computed_waveform_checksum()
    struct.pack_into("<I", hdr, 0x04, total_size)
    hdr[0x1F] = sum8(hdr[0x08:0x1F])
    hdr[0x2F] = sum8(hdr[0x20:0x2F])
    struct.pack_into("<I", hdr, 0x00, 0)

    assembled = bytearray(hdr) + trt_bytes + data
    crc = zlib.crc32(assembled) & 0xFFFFFFFF
    struct.pack_into("<I", assembled, 0x00, crc)
    return bytes(assembled)


# ---------------------------------------------------------------------------
# DC Balance Analysis & Shortening
# ---------------------------------------------------------------------------

def compute_dc_matrix_16(frames: Sequence[Sequence[int]], quarter: int = 0) -> List[List[int]]:
    """Return 16x16 matrix dc[cur][nxt] = sum of phase polarities (+1/-1) for a quarter."""
    mat = [[0] * 16 for _ in range(16)]
    qoff = quarter * 256
    for f in frames:
        for nxt in range(16):
            roff = qoff + nxt * 16
            for cur in range(16):
                mat[cur][nxt] += PHASE_TO_POL[f[roff + cur]]
    return mat


def compute_dc_matrix_32(frames: Sequence[Sequence[int]]) -> List[List[int]]:
    """Return full 32x32 5-bit matrix dc[cur5][nxt5] across all 4 quarters."""
    mat = [[0] * 32 for _ in range(32)]
    for f in frames:
        for q in range(4):
            cur_hi = (q & 1) << 4
            nxt_hi = (q >> 1) << 4
            qoff = q * 256
            for nxt4 in range(16):
                roff = qoff + nxt4 * 16
                nxt5 = nxt_hi | nxt4
                for cur4 in range(16):
                    mat[cur_hi | cur4][nxt5] += PHASE_TO_POL[f[roff + cur4]]
    return mat


@dataclass
class DcBalanceReport:
    mode_name: str
    temp_bin: int
    n_frames: int
    dc_0_to_15: int
    dc_15_to_0: int
    max_diag: int
    max_2cycle: int
    max_3cycle: int
    max_32_2cycle: Optional[int] = None

    @property
    def strictly_balanced_16(self) -> bool:
        return self.max_diag == 0 and self.max_2cycle == 0 and self.max_3cycle == 0


def analyze_dc_balance(
    wrf: WrfFile, mode: int, temp_bin: int, levels: Sequence[int], check_32: bool = False
) -> DcBalanceReport:
    frames = wrf.decode_lut_nibbles(mode, temp_bin)
    mat = compute_dc_matrix_16(frames, quarter=0)
    max_diag = max(abs(mat[a][a]) for a in levels)
    max_2 = max(abs(mat[a][b] + mat[b][a]) for a in levels for b in levels)
    max_3 = max(
        abs(mat[a][b] + mat[b][c] + mat[c][a])
        for a in levels
        for b in levels
        for c in levels
    )
    max_32 = None
    if check_32:
        m32 = compute_dc_matrix_32(frames)
        max_32 = max(abs(m32[a][b] + m32[b][a]) for a in range(32) for b in range(32))

    return DcBalanceReport(
        mode_name=MODE_NAMES[mode] if mode < len(MODE_NAMES) else f"mode{mode}",
        temp_bin=temp_bin,
        n_frames=len(frames),
        dc_0_to_15=mat[0][15],
        dc_15_to_0=mat[15][0],
        max_diag=max_diag,
        max_2cycle=max_2,
        max_3cycle=max_3,
        max_32_2cycle=max_32,
    )


def _polarity_runs(seq_pol: Sequence[int]) -> List[Tuple[int, int, int, int]]:
    """Return non-zero polarity runs as (sign, count, first_idx, last_idx) ignoring 0V gaps."""
    runs: List[Tuple[int, int, int, int]] = []
    cur = 0
    cnt = 0
    si = 0
    ei = 0
    for i, v in enumerate(seq_pol):
        if v == 0:
            continue
        if v == cur:
            cnt += 1
            ei = i
        else:
            if cur != 0:
                runs.append((cur, cnt, si, ei))
            cur = v
            cnt = 1
            si = i
            ei = i
    if cur != 0:
        runs.append((cur, cnt, si, ei))
    return runs


def shorten_transition_dc_preserving(
    seq_pol: Sequence[int],
    target_active_len: int,
    desired_dc: int,
    rail_floor: int = 10,
) -> List[int]:
    """Shorten a per-transition polarity sequence to target_active_len active frames.

    Settling-tail-preserving algorithm guaranteeing exact net DC == desired_dc:
      1. If orig_dc != desired_dc (e.g. removing the -2 self-loop kick on GCK16 0->0 or
         REAGL bit-4 edge kicks), drop earliest pulses of the excess polarity.
      2. Strip leading idle (0V) frames, then trailing idle (0V) frames (the mandatory final
         0V settle frame is reserved separately at frame index target_total_frames - 1).
      3. While len(s) > target_active_len:
         a) Safe pre-shake cancellation: when >= 3 polarity runs remain, no >=2-frame 0V gap
            separates R0 and R1, R1 exceeds rail_floor (so black/white rail resets stay strong),
            and either >= 4 runs remain or R0 <= R1, cancel earliest (+1, -1) pair (R0, R1).
         b) Strip earliest 0V frame inside any >=2-frame interior alignment gap before touching
            rail/settling pulses.
         c) Strip earliest single 0V frame before the final run, then any late PWM 0V frame.
         d) Last resort: cancel earliest opposite-polarity (+1, -1) pair (R0, R1).
      4. Right-align within target_active_len by prepending idle (0V) frames so all
         transitions finish aligned at the mandatory trailing 0V settle frame.
    """
    s = list(seq_pol)
    diff = sum(s) - desired_dc
    if diff != 0:
        excess = 1 if diff > 0 else -1
        for _ in range(abs(diff)):
            s.pop(s.index(excess))

    while len(s) > target_active_len and s and s[0] == 0:
        s.pop(0)
    while len(s) > target_active_len and s and s[-1] == 0:
        s.pop()

    while len(s) > target_active_len:
        runs = _polarity_runs(s)
        safe_preshake = False
        if len(runs) >= 3:
            _r0_sign, r0_cnt, _r0_s, r0_e = runs[0]
            _r1_sign, r1_cnt, r1_s, _r1_e = runs[1]
            gap_01 = r1_s - r0_e - 1
            if gap_01 <= 1 and r1_cnt > rail_floor:
                if len(runs) >= 4:
                    safe_preshake = True
                elif len(runs) == 3 and r0_cnt <= r1_cnt:
                    safe_preshake = True

        if safe_preshake:
            s.pop(runs[1][2])
            s.pop(runs[0][2])
            while len(s) > target_active_len and s and s[0] == 0:
                s.pop(0)
            while len(s) > target_active_len and s and s[-1] == 0:
                s.pop()
            continue

        multi_z = next((i for i in range(len(s) - 1) if s[i] == 0 and s[i + 1] == 0), None)
        if multi_z is not None:
            s.pop(multi_z)
            continue

        if len(runs) >= 2:
            last_run_start = runs[-1][2]
            early_z = next((i for i in range(last_run_start) if s[i] == 0), None)
        else:
            early_z = None
        if early_z is not None:
            s.pop(early_z)
            continue

        any_z = next((i for i, v in enumerate(s) if v == 0), None)
        if any_z is not None:
            s.pop(any_z)
            continue

        if len(runs) >= 2:
            s.pop(runs[1][2])
            s.pop(runs[0][2])
            while len(s) > target_active_len and s and s[0] == 0:
                s.pop(0)
            while len(s) > target_active_len and s and s[-1] == 0:
                s.pop()
            continue

        raise ValueError(
            f"Cannot shorten transition (dc={desired_dc}) to {target_active_len} active frames"
        )

    if len(s) < target_active_len:
        s = [0] * (target_active_len - len(s)) + s

    if len(s) != target_active_len or sum(s) != desired_dc:
        raise AssertionError("Internal DC-preservation invariant violated")
    return s


def shorten_lut_dc_balanced(
    frames: Sequence[Sequence[int]],
    target_total_frames: int,
    potential_phi: Optional[Sequence[int]] = None,
    active_targets: Optional[Sequence[int]] = None,
) -> Tuple[int, bytes]:
    """Shorten a 5-bit LUT block to target_total_frames (including mandatory trailing 0 frame).

    When potential_phi (length 16) is provided, enforces exact net DC == phi[nxt4] - phi[cur4]
    across ALL 4 quarters for every nxt4 in active_targets (default: all 0..15), guaranteeing
    strict zero DC imbalance on every intra-mode and cross-mode closed cycle (16x16 and 32x32).
    Inactive target columns (e.g. non-{0,5,10,15} in DU4) stay all-zero.
    """
    if target_total_frames < 2:
        raise ValueError("target_total_frames must be >= 2")
    target_active = target_total_frames - 1  # reserve final frame for mandatory 0V settle

    # Exclude trailing zero frame if present
    active_in = frames[:-1] if all(v == 0 for v in frames[-1]) else frames

    # Derive state potential phi[g] = dc[0][g] (with phi[0] = 0) if not passed
    if potential_phi is None:
        mat0 = compute_dc_matrix_16(frames, quarter=0)
        phi = [0] + [mat0[0][g] for g in range(1, 16)]
    else:
        phi = list(potential_phi)

    target_set = set(range(16)) if active_targets is None else set(active_targets)
    min_req_active = max(
        abs(phi[n] - phi[c]) for c in range(16) for n in target_set
    )
    if target_active < min_req_active:
        raise ValueError(
            f"Target {target_total_frames}f ({target_active} active) is below the mathematical "
            f"DC-balance floor of {min_req_active + 1}f (max |phi[n]-phi[c]| = {min_req_active})"
        )

    new_frames = [[0] * 1024 for _ in range(target_total_frames)]
    for q in range(4):
        qoff = q * 256
        for nxt4 in range(16):
            if nxt4 not in target_set:
                continue
            for cur4 in range(16):
                idx = qoff + nxt4 * 16 + cur4
                seq_pol = [PHASE_TO_POL[f[idx]] for f in active_in]
                desired_dc = phi[nxt4] - phi[cur4]
                if not any(seq_pol) and desired_dc == 0:
                    continue
                short_pol = shorten_transition_dc_preserving(
                    seq_pol, target_active, desired_dc
                )
                for fi, pol in enumerate(short_pol):
                    new_frames[fi][idx] = POL_TO_PHASE[pol]
                # Final frame (target_total_frames - 1) stays 0

    return encode_lut_nibbles(new_frames)


def shorten_a2_dc_balanced(
    frames: Sequence[Sequence[int]],
    target_total_frames: int,
    min_active_pulses: int = 6,
) -> Tuple[int, bytes]:
    """Shorten symmetric binary A2 LUT to target_total_frames (including mandatory trailing 0V).

    A2 only drives 0->15 (+k) and 15->0 (-k) identically across all 4 quarters, keeping
    exact 0 intra-mode DC imbalance on every closed binary cycle (16x16 and 32x32).
    """
    target_active = target_total_frames - 1
    if target_active < min_active_pulses:
        raise ValueError(
            f"A2 target {target_total_frames}f ({target_active} active pulses) falls below "
            f"safe contrast floor of {min_active_pulses} active pulses ({min_active_pulses + 1}f)"
        )
    if target_total_frames > len(frames):
        raise ValueError(
            f"A2 target {target_total_frames}f exceeds stock A2 length ({len(frames)}f)"
        )

    new_frames = [[0] * 1024 for _ in range(target_total_frames)]
    for q in range(4):
        qoff = q * 256
        idx_0_15 = qoff + 15 * 16 + 0
        idx_15_0 = qoff + 0 * 16 + 15
        for fi in range(target_active):
            new_frames[fi][idx_0_15] = POL_TO_PHASE[+1]
            new_frames[fi][idx_15_0] = POL_TO_PHASE[-1]
        # Final frame (target_total_frames - 1) stays 0
    return encode_lut_nibbles(new_frames)


@dataclass
class LutEnergyReport:
    mode_name: str
    n_frames: int
    min_active_state_change: int
    bw_endpoint_rail: int
    min_endpoint_rail: int
    min_settling_tail: int
    zeroed_state_changes: int
    zeroed_bipolar_self_loops: int
    lost_polarity_runs: int
    unique_from_white: int
    unique_from_black: int


def audit_lut_energy(
    ref_frames: Sequence[Sequence[int]],
    gen_frames: Sequence[Sequence[int]],
    mode_name: str,
    active_targets: Sequence[int] = tuple(range(16)),
) -> LutEnergyReport:
    """Audit drive energy, settling tail retention, and endpoint strength vs stock reference LUT."""
    ref_act = ref_frames[:-1] if all(v == 0 for v in ref_frames[-1]) else ref_frames
    gen_act = gen_frames[:-1] if all(v == 0 for v in gen_frames[-1]) else gen_frames
    target_set = set(active_targets)

    min_act_sc = 999
    bw_endpt = 999
    min_endpt = 999
    min_tail = 999
    zeroed_sc = 0
    zeroed_bipolar = 0
    lost_pol = 0

    for q in range(4):
        qoff = q * 256
        for nxt4 in target_set:
            for cur4 in range(16):
                idx = qoff + nxt4 * 16 + cur4
                rpol = [PHASE_TO_POL[f[idx]] for f in ref_act]
                gpol = [PHASE_TO_POL[f[idx]] for f in gen_act]
                rnz = [v for v in rpol if v != 0]
                gnz = [v for v in gpol if v != 0]

                if cur4 == nxt4:
                    if rnz and (1 in rnz and -1 in rnz) and not gnz:
                        zeroed_bipolar += 1
                    continue

                if not rnz:
                    continue
                if not gnz:
                    zeroed_sc += 1
                    min_act_sc = 0
                    continue

                min_act_sc = min(min_act_sc, len(gnz))

                if q == 0:
                    k = 0
                    while k < min(len(rnz), len(gnz)) and rnz[-1 - k] == gnz[-1 - k]:
                        k += 1
                    min_tail = min(min_tail, k)

                    gruns = _polarity_runs(gpol)
                    rruns = _polarity_runs(rpol)
                    if {r[0] for r in rruns} != {r[0] for r in gruns}:
                        lost_pol += 1
                    if nxt4 in (0, 15) and gruns:
                        min_endpt = min(min_endpt, gruns[-1][1])
                        if (cur4, nxt4) in ((0, 15), (15, 0)):
                            bw_endpt = min(bw_endpt, gruns[-1][1])

    uniq_w = len({
        tuple(PHASE_TO_POL[f[n * 16 + 15]] for f in gen_act)
        for n in target_set
    })
    uniq_b = len({
        tuple(PHASE_TO_POL[f[n * 16 + 0]] for f in gen_act)
        for n in target_set
    })

    return LutEnergyReport(
        mode_name=mode_name,
        n_frames=len(gen_frames),
        min_active_state_change=0 if min_act_sc == 999 else min_act_sc,
        bw_endpoint_rail=0 if bw_endpt == 999 else bw_endpt,
        min_endpoint_rail=0 if min_endpt == 999 else min_endpt,
        min_settling_tail=0 if min_tail == 999 else min_tail,
        zeroed_state_changes=zeroed_sc,
        zeroed_bipolar_self_loops=zeroed_bipolar,
        lost_polarity_runs=lost_pol,
        unique_from_white=uniq_w,
        unique_from_black=uniq_b,
    )


# ---------------------------------------------------------------------------
# Verification matching mxc_epdc_v2_fb.ko
# ---------------------------------------------------------------------------

def verify_wrf(raw: bytes, allow_stock_wbf_crc: bool = False) -> Tuple[bool, List[str]]:
    """Run every structural and checksum check that mxc_epdc_v2_fb.ko implements.

    Returns (all_passed, list_of_report_lines).
    """
    lines: List[str] = []
    ok = True

    wrf = parse_wrf(raw)
    h = wrf.header

    # 1. Header cs1 (0x1f) and cs2 (0x2f)
    calc_cs1 = sum8(h.raw[0x08:0x1F])
    calc_cs2 = sum8(h.raw[0x20:0x2F])
    cs1_ok = calc_cs1 == h.cs1
    cs2_ok = calc_cs2 == h.cs2
    lines.append(
        f"[{'PASS' if cs1_ok else 'FAIL'}] hdr[0x1f] cs1: embedded={h.cs1:#04x}, computed=sum8(0x08..0x1e)={calc_cs1:#04x}"
    )
    lines.append(
        f"[{'PASS' if cs2_ok else 'FAIL'}] hdr[0x2f] cs2: embedded={h.cs2:#04x}, computed=sum8(0x20..0x2e)={calc_cs2:#04x}"
    )
    ok &= cs1_ok and cs2_ok

    # 2. eink_get_computed_waveform_checksum() (mxc_epdc_v2_fb.ko @ .text+0x32b0)
    computed_crc = eink_get_computed_waveform_checksum(raw)
    crc_match = computed_crc == h.checksum
    if crc_match:
        lines.append(
            f"[PASS] eink_get_computed_waveform_checksum(): embedded={h.checksum:#010x} == computed={computed_crc:#010x} "
            f"(file_size={h.file_size:#x}/{len(raw):#x})"
        )
    elif allow_stock_wbf_crc and h.file_size < len(raw):
        lines.append(
            f"[INFO] eink_get_computed_waveform_checksum(): embedded={h.checksum:#010x}, computed={computed_crc:#010x} "
            f"(stock pre-conversion .wbf header: file_size={h.file_size:#x} vs .wrf={len(raw):#x}; "
            f"mxc_epdc_fb_fw_handler does not call this check on .wrf)"
        )
    else:
        lines.append(
            f"[FAIL] eink_get_computed_waveform_checksum(): embedded={h.checksum:#010x} != computed={computed_crc:#010x}"
        )
        ok = False

    # 3. epdc_parse_awf_data() checks (mxc_epdc_v2_fb.ko @ .text+0x10a4)
    awf_ok = h.awf <= 3
    ptr0_ok = wrf.mode_table_offsets[0] > h.mode_count * 8
    expected_vcd_sz = h.mode_count * h.temp_bin_count * 16
    vcd_sz_ok = len(wrf.vcd) == expected_vcd_sz
    lines.append(
        f"[{'PASS' if awf_ok else 'FAIL'}] epdc_parse_awf_data(): awf={h.awf} (<= 3)"
    )
    lines.append(
        f"[{'PASS' if ptr0_ok else 'FAIL'}] epdc_parse_awf_data(): ptr[0]={wrf.mode_table_offsets[0]:#x} > mc_bytes={h.mode_count*8:#x}"
    )
    lines.append(
        f"[{'PASS' if vcd_sz_ok else 'FAIL'}] epdc_parse_awf_data(): vcd_size={len(wrf.vcd):#x} == expected={expected_vcd_sz:#x} "
        f"({h.mode_count}x{h.temp_bin_count}x16)"
    )
    ok &= awf_ok and ptr0_ok and vcd_sz_ok

    # 4. fetch_epdc_vdc_04_data() VCD record sum8 checks (mxc_epdc_v2_fb.ko @ .text+0x3704)
    vcd_bad = 0
    vcd_total = len(wrf.vcd) // 16
    for i in range(vcd_total):
        rec = wrf.vcd[i * 16 : (i + 1) * 16]
        if sum8(rec[:15]) != rec[15]:
            vcd_bad += 1
    vcd_cs_ok = vcd_bad == 0 and vcd_total == expected_vcd_sz // 16
    lines.append(
        f"[{'PASS' if vcd_cs_ok else 'FAIL'}] fetch_epdc_vdc_04_data(): VCD sum8 checksums {vcd_total - vcd_bad}/{vcd_total} valid"
    )
    ok &= vcd_cs_ok

    # 5. ACD pointer table checksums (4-byte entries: u24 LE + sum8)
    acd_ptrs = 0
    acd_bad = 0
    for off in range(0, min(len(wrf.acd), h.mode_count * h.temp_bin_count * 4), 4):
        rec = wrf.acd[off : off + 4]
        if any(rec):
            acd_ptrs += 1
            if sum8(rec[:3]) != rec[3]:
                acd_bad += 1
    acd_ok = acd_bad == 0
    lines.append(
        f"[{'PASS' if acd_ok else 'FAIL'}] ACD pointer sum8 checksums: {acd_ptrs - acd_bad}/{acd_ptrs} valid (acd_base_ptr={wrf.acd_base_ptr:#x})"
    )
    ok &= acd_ok

    # 6. XWI trailer checksum
    xwi_ok = (
        len(wrf.xwi) >= 2
        and wrf.xwi[0] == len(wrf.xwi) - 2
        and sum8(wrf.xwi[:-1]) == wrf.xwi[-1]
    )
    xwi_str = wrf.xwi[1:-1].decode("ascii", errors="replace") if len(wrf.xwi) >= 2 else ""
    lines.append(
        f"[{'PASS' if xwi_ok else 'FAIL'}] XWI trailer: {xwi_str!r} sum8={wrf.xwi[-1]:#04x}"
    )
    ok &= xwi_ok

    # 7. LUT integrity & trailing 0V settle frame & hot-reload DMA size check
    data_sz = len(raw) - h.data_offset
    dma_ok = data_sz <= STOCK_DMA_DATA_SIZE
    bad_tail = sum(
        1
        for _, payload in wrf.lut_blocks.values()
        if any(b != 0 for b in payload[-h.frame_bytes :])
    )
    bad_phase = 0
    for _, payload in wrf.lut_blocks.values():
        for b in payload:
            if (b & 0xF) > 2 or (b >> 4) > 2:
                bad_phase += 1
                break
    lut_ok = bad_tail == 0 and bad_phase == 0
    lines.append(
        f"[{'PASS' if lut_ok else 'FAIL'}] LUT blocks ({len(wrf.lut_blocks)} unique): "
        f"trailing_0V_ok={len(wrf.lut_blocks)-bad_tail}/{len(wrf.lut_blocks)}, valid_phase_codes_ok={bad_phase==0}"
    )
    lines.append(
        f"[{'PASS' if dma_ok else 'FAIL'}] proc_wfm_source_write() hot-reload DMA fit: "
        f"{data_sz:,} <= {STOCK_DMA_DATA_SIZE:,} bytes ({data_sz - STOCK_DMA_DATA_SIZE:+,} bytes)"
    )
    ok &= lut_ok and dma_ok

    return ok, lines


# ---------------------------------------------------------------------------
# CLI Commands
# ---------------------------------------------------------------------------

def cmd_inspect(path: str) -> int:
    raw, src = load_wrf_bytes(path)
    wrf = parse_wrf(raw)
    h = wrf.header
    fps = h.fps
    ms_per_frame = 1000.0 / fps

    print(f"=== Waveform Inspection: {src} ===")
    print(f"File size:      {len(raw):,} bytes ({len(raw):#x}), SHA256: {hashlib.sha256(raw).hexdigest()[:16]}...")
    print(f"Header version: wfm={h.wfm_version:#04x}.{h.wfm_subversion:#04x} type={h.wfm_type:#04x} "
          f"mode_ver={h.mode_version:#04x} run_type={h.run_type:#04x} lot=R{h.fpl_lot} mfg={h.mfg_code:#04x}")
    print(f"Panel timing:   {fps:.0f} Hz ({ms_per_frame:.4f} ms/frame), bit_depth={h.bit_depth}-bit "
          f"({h.frame_bytes} B/frame), awf={h.awf}, xwi_flag={h.xwi_flag:#x}")
    print(f"Counts:         {h.mode_count} modes, {h.temp_bin_count} temp bins "
          f"({h.trt_threshold_count} thresholds: {wrf.trt[0]}..{wrf.trt[-1]} C), "
          f"{len(wrf.lut_blocks)} unique LUT blocks")
    print(f"Data layout:    hdr=0x00..0x2f, trt=0x30..{h.data_offset-1:#04x}, "
          f"data=0x{h.data_offset:02x}+, vcd={wrf.vcd_offset:#x} ({len(wrf.vcd)}B), "
          f"acd={wrf.acd_offset:#x} ({len(wrf.acd)}B), xwi={wrf.xwi_offset:#x} ({len(wrf.xwi)}B)")
    print(f"TRT bins ({h.temp_bin_count} intervals from {h.trt_threshold_count} thresholds):")
    bin_strs = [f"b{t:02d}=[{wrf.trt[t]:2d},{wrf.trt[t+1]:2d})C" for t in range(h.temp_bin_count)]
    print("  " + "  ".join(bin_strs[:7]))
    print("  " + "  ".join(bin_strs[7:]))

    print(f"\n=== Frame Counts & Durations at {fps:.0f} Hz ({ms_per_frame:.3f} ms/frame) — Bins 8..13 (24..48 C) ===")
    hdr_cols = [
        f"b{t:2d} [{wrf.trt[t]}-{wrf.trt[t+1]}C]" for t in range(8, 14)
    ]
    print(f"{'Mode':<8} | " + " | ".join(f"{c:^14}" for c in hdr_cols))
    print("-" * (11 + 17 * 6))
    for m in range(h.mode_count):
        mname = MODE_NAMES[m] if m < len(MODE_NAMES) else f"mode{m}"
        cells = []
        for t in range(8, 14):
            nf = wrf.get_frame_count(m, t)
            ms = nf * ms_per_frame
            cells.append(f"{nf:3d}f ({ms:6.1f}ms)")
        print(f"{mname:<8} | " + " | ".join(f"{c:>14}" for c in cells))

    print("\n=== Cross-Check Against Measured PW4 Hardware Timings ===")
    print(f"{'Measurement':<32} | {'LUT Frames':>10} | {'LUT (ms)':>9} | {'HW (ms)':>8} | {'Overhead':>9}")
    print("-" * 80)
    mode_idx = {name: i for i, name in enumerate(MODE_NAMES)}
    for (mname, tbin), (hw_ms, label) in MEASURED_HW_MS.items():
        nf = wrf.get_frame_count(mode_idx[mname], tbin)
        lut_ms = nf * ms_per_frame
        oh = hw_ms - lut_ms
        print(f"{label:<32} | {nf:>8d} f | {lut_ms:>8.1f}  | {hw_ms:>7.1f}  | {oh:>+8.1f} ms")

    print("\n=== DC Balance Analysis (Bins 8..13) ===")
    print(f"{'Mode':<7} | {'Bin':>3} | {'Frames':>6} | {'0->15':>6} | {'15->0':>6} | {'|diag|':>6} | {'|2cyc|':>6} | {'|3cyc|':>6} | {'32x32':>6} | Status")
    print("-" * 86)
    for m, levels, c32 in [
        (1, [0, 15], False),
        (6, [0, 15], True),
        (7, [0, 5, 10, 15], False),
        (2, list(range(16)), True),
        (3, list(range(16)), True),
        (8, list(range(16)), True),
        (9, list(range(16)), True),
    ]:
        for t in range(8, 14):
            rep = analyze_dc_balance(wrf, m, t, levels, check_32=c32)
            s32 = f"{rep.max_32_2cycle:6d}" if rep.max_32_2cycle is not None else "   n/a"
            status = "STRICT 0" if rep.strictly_balanced_16 and (rep.max_32_2cycle in (None, 0)) else (
                f"Q0=0 (5-bit REAGL imbal={rep.max_32_2cycle})" if rep.strictly_balanced_16 else f"imbal={rep.max_diag} (0->0 kick)"
            )
            print(
                f"{rep.mode_name:<7} | b{t:02d} | {rep.n_frames:4d} f | {rep.dc_0_to_15:+6d} | "
                f"{rep.dc_15_to_0:+6d} | {rep.max_diag:6d} | {rep.max_2cycle:6d} | {rep.max_3cycle:6d} | {s32} | {status}"
            )

    print("\n=== Kernel (mxc_epdc_v2_fb.ko) Verification ===")
    ok, vlines = verify_wrf(raw, allow_stock_wbf_crc=True)
    for ln in vlines:
        print("  " + ln)
    return 0 if ok else 1


def cmd_extract(img_path: str, out_path: str) -> int:
    fname, raw, gz = extract_wrf_from_fat12(img_path)
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(raw)
    print(f"Extracted {fname} ({len(gz):,} B gz -> {len(raw):,} B wrf) to {out_path}")
    print(f"SHA256: {hashlib.sha256(raw).hexdigest()}")
    return 0


def cmd_verify(path: str) -> int:
    raw, src = load_wrf_bytes(path)
    print(f"=== Kernel Verification: {src} ===")
    ok, vlines = verify_wrf(raw, allow_stock_wbf_crc=False)
    for ln in vlines:
        print("  " + ln)
    print(f"Overall: {'PASS' if ok else 'FAIL'}")
    return 0 if ok else 1


def cmd_generate_fast(
    input_path: str,
    out_path: str,
    accel_bins: Sequence[int],
    du_source_bin: int,
    gl16_frames: Optional[int],
    gl16_source: str,
    du_frames: Optional[int] = None,
    glkw16_frames: Optional[int] = None,
    du4_frames: Optional[int] = None,
    a2_frames: Optional[int] = None,
    xwi_tag: str = "FAST",
    profile_name: str = "fast",
    emit_gz: bool = False,
) -> int:
    raw, src = load_wrf_bytes(input_path)
    wrf = parse_wrf(raw)
    h = wrf.header
    fps = h.fps
    ms_per_frame = 1000.0 / fps

    # Start with exact copy of stock LUTs for all (mode, bin)
    lut_map: Dict[Tuple[int, int], Tuple[int, bytes]] = {
        (m, t): wrf.get_lut_bytes(m, t)
        for m in range(h.mode_count)
        for t in range(h.temp_bin_count)
    }

    # Reference factory state potential phi_ref at du_source_bin (e.g. phi_12 or phi_13)
    gl_ref_frames = wrf.decode_lut_nibbles(3, du_source_bin)
    mat_ref = compute_dc_matrix_16(gl_ref_frames, quarter=0)
    phi_ref = [0] + [mat_ref[0][g] for g in range(1, 16)]
    max_abs_phi = max(abs(phi_ref[n] - phi_ref[c]) for c in range(16) for n in range(16))

    # Validate explicit --du-frames against the strict mathematical cross-mode DC floor
    du_ref_nf = wrf.get_frame_count(1, du_source_bin)
    if du_frames is not None:
        min_du_frames = max_abs_phi + 1
        if du_frames < min_du_frames:
            print(
                f"ERROR: --du-frames {du_frames} ({du_frames - 1} active frames) cannot satisfy exact 0 "
                f"cross-mode DC balance under phi_{du_source_bin} (|0->15| = {max_abs_phi} requires >= {min_du_frames}f).",
                file=sys.stderr,
            )
            return 2
        if du_frames != du_ref_nf:
            print(
                f"ERROR: factory DU at bin {du_source_bin} is already at its mathematical floor ({du_ref_nf}f); "
                f"use --target-bin 12 (13f) or --target-bin 13 (12f) to select DU length.",
                file=sys.stderr,
            )
            return 2

    target_bins = sorted(set(accel_bins) | {du_source_bin})
    use_ref_potential = gl16_source in ("ref", "bin12")

    # 1. Map DU (mode 1) at accelerated bins to factory-validated du_source_bin
    #    (bin 12 = 13f / phi_12; bin 13 = 12f / phi_13 — both at their exact DC-balance floor)
    du_fast_block = wrf.get_lut_bytes(1, du_source_bin)
    for t in accel_bins:
        lut_map[(1, t)] = du_fast_block

    # 2. Align & optionally shorten coupled 16-gray / 4-gray modes (light + dark mode)
    if use_ref_potential:
        gc_ref_frames = wrf.decode_lut_nibbles(2, du_source_bin)
        gck_ref_frames = wrf.decode_lut_nibbles(8, du_source_bin)
        glkw_ref_frames = wrf.decode_lut_nibbles(9, du_source_bin)
        du4_ref_frames = wrf.decode_lut_nibbles(7, du_source_bin)

        # GC16 (mode 2): keep full 38f factory anti-ghosting flash, strictly balanced to phi_ref
        gc_clean = shorten_lut_dc_balanced(
            gc_ref_frames, target_total_frames=len(gc_ref_frames), potential_phi=phi_ref
        )
        # GCK16 (mode 8, dark-mode full flash): align bins 9..target to du_source_bin AND clean
        # bin 12's -2 0->0 kick (bin 13 is already exact 0) so dark mode has exact 0 DC!
        gck_clean = shorten_lut_dc_balanced(
            gck_ref_frames, target_total_frames=len(gck_ref_frames), potential_phi=phi_ref
        )
        # GLKW16 (mode 9, dark-mode non-flashing): align & optionally shorten to glkw16_frames
        glkw_target_nf = glkw16_frames if glkw16_frames is not None else len(glkw_ref_frames)
        glkw_clean = shorten_lut_dc_balanced(
            glkw_ref_frames, target_total_frames=glkw_target_nf, potential_phi=phi_ref
        )
        # GL16/GLR16/GLD16 (modes 3, 4, 5): align & optionally shorten to gl16_frames
        gl_target_nf = gl16_frames if gl16_frames is not None else len(gl_ref_frames)
        gl_clean = shorten_lut_dc_balanced(
            gl_ref_frames, target_total_frames=gl_target_nf, potential_phi=phi_ref
        )
        # DU4 (mode 7): align & optionally shorten to du4_frames (preserving sparse {0,5,10,15} targets)
        if du4_frames is not None:
            du4_clean = shorten_lut_dc_balanced(
                du4_ref_frames,
                target_total_frames=du4_frames,
                potential_phi=phi_ref,
                active_targets=(0, 5, 10, 15),
            )
        else:
            du4_clean = wrf.get_lut_bytes(7, du_source_bin)

        for t in target_bins:
            lut_map[(2, t)] = gc_clean
            lut_map[(8, t)] = gck_clean
            lut_map[(9, t)] = glkw_clean
            lut_map[(7, t)] = du4_clean
            for m in (3, 4, 5):  # gl16, glr16, gld16
                lut_map[(m, t)] = gl_clean
    elif gl16_source == "native":
        if gl16_frames is not None:
            for t in target_bins:
                native_frames = wrf.decode_lut_nibbles(3, t)
                short_gl16 = shorten_lut_dc_balanced(
                    native_frames, target_total_frames=gl16_frames, potential_phi=None
                )
                for m in (3, 4, 5):
                    lut_map[(m, t)] = short_gl16
    else:
        raise ValueError(f"Unknown gl16_source: {gl16_source}")

    # 3. Optionally shorten symmetric binary A2 (mode 6) across target_bins
    if a2_frames is not None:
        a2_ref_frames = wrf.decode_lut_nibbles(6, du_source_bin)
        short_a2 = shorten_a2_dc_balanced(a2_ref_frames, target_total_frames=a2_frames)
        for t in target_bins:
            lut_map[(6, t)] = short_a2

    # Preserve stock XWI filename prefix with profile tag
    stock_xwi = wrf.xwi[1:-1].decode("ascii", errors="ignore")
    out_xwi = f"{stock_xwi}_{xwi_tag}"

    out_bytes = serialize_wrf(wrf, lut_map, xwi_label=out_xwi)
    if len(raw) == STOCK_WRF_SIZE and len(out_bytes) != STOCK_WRF_SIZE:
        raise AssertionError(
            f"Output size {len(out_bytes)} != exact stock size {STOCK_WRF_SIZE}"
        )
    fast_wrf = parse_wrf(out_bytes)

    # -----------------------------------------------------------------------
    # Strict pre-write DC-balance, cross-mode potential, and energy assertions
    # -----------------------------------------------------------------------
    energy_reports: Dict[int, LutEnergyReport] = {}
    for t in target_bins:
        du_rep = analyze_dc_balance(fast_wrf, 1, t, [0, 15], check_32=False)
        assert du_rep.strictly_balanced_16, f"DU bin {t} DC imbalance: {du_rep}"

        a2_rep = analyze_dc_balance(fast_wrf, 6, t, [0, 15], check_32=True)
        assert a2_rep.strictly_balanced_16 and a2_rep.max_32_2cycle == 0, (
            f"A2 bin {t} DC imbalance: {a2_rep}"
        )
        assert a2_rep.dc_0_to_15 >= 6 and a2_rep.dc_15_to_0 == -a2_rep.dc_0_to_15, (
            f"A2 bin {t} contrast/symmetry violation: {a2_rep}"
        )

        du4_rep = analyze_dc_balance(fast_wrf, 7, t, [0, 5, 10, 15], check_32=False)
        assert du4_rep.strictly_balanced_16, f"DU4 bin {t} DC imbalance: {du4_rep}"

        gl_rep = analyze_dc_balance(fast_wrf, 3, t, list(range(16)), check_32=True)
        assert gl_rep.strictly_balanced_16 and gl_rep.max_32_2cycle == 0, (
            f"GL16 bin {t} DC imbalance: {gl_rep}"
        )
        assert fast_wrf.lut_offsets[(3, t)] == fast_wrf.lut_offsets[(4, t)] == fast_wrf.lut_offsets[(5, t)]

        if use_ref_potential:
            for full_mode in (2, 8, 9):  # gc16, gck16, glkw16
                rep = analyze_dc_balance(fast_wrf, full_mode, t, list(range(16)), check_32=True)
                assert rep.strictly_balanced_16 and rep.max_32_2cycle == 0, (
                    f"{MODE_NAMES[full_mode]} bin {t} DC imbalance: {rep}"
                )

            # Verify exact cross-mode potential equality across ALL 4 quarters Q0..Q3
            for q in range(4):
                mat_du = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(1, t), q)
                mat_gc = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(2, t), q)
                mat_gl = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(3, t), q)
                mat_du4 = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(7, t), q)
                mat_gck = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(8, t), q)
                mat_glkw = compute_dc_matrix_16(fast_wrf.decode_lut_nibbles(9, t), q)
                for c in range(16):
                    for n in range(16):
                        exp = phi_ref[n] - phi_ref[c]
                        assert mat_gc[c][n] == exp, f"GC16 Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                        assert mat_gl[c][n] == exp, f"GL16 Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                        assert mat_gck[c][n] == exp, f"GCK16 Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                        assert mat_glkw[c][n] == exp, f"GLKW16 Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                    for n in (0, 15):
                        assert mat_du[c][n] == phi_ref[n] - phi_ref[c], (
                            f"DU Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                        )
                    for n in (0, 5, 10, 15):
                        assert mat_du4[c][n] == phi_ref[n] - phi_ref[c], (
                            f"DU4 Q{q} bin {t} ({c}->{n}) != phi_{du_source_bin}"
                        )

    # Settling & drive-energy preservation audit on representative accelerated bin
    # Tuple fields: (mode, active_targets, min_act_sc, min_bw_endpt, min_all_endpt, min_tail)
    audit_bin = target_bins[0]
    audit_specs = [
        (1, (0, 15), 2, max_abs_phi, 2, 2),
        (6, (0, 15), 6, 6, 6, 6),
        (7, (0, 5, 10, 15), 6, max_abs_phi, 8, 4),
        (3, tuple(range(16)), 6, max_abs_phi, 8, 4),
        (9, tuple(range(16)), 6, max_abs_phi, 8, 4),
        (2, tuple(range(16)), 6, max_abs_phi, max_abs_phi, max_abs_phi),
        (8, tuple(range(16)), 6, max_abs_phi, max_abs_phi, max_abs_phi),
    ]
    for m, act_t, req_min_act, req_bw_endpt, req_min_endpt, req_min_tail in audit_specs:
        ref_f = wrf.decode_lut_nibbles(m, du_source_bin)
        gen_f = fast_wrf.decode_lut_nibbles(m, audit_bin)
        er = audit_lut_energy(ref_f, gen_f, MODE_NAMES[m], active_targets=act_t)
        energy_reports[m] = er
        assert er.zeroed_state_changes == 0, f"{er.mode_name}: state-changing transition collapsed to 0!"
        assert er.zeroed_bipolar_self_loops == 0, f"{er.mode_name}: bipolar self-loop collapsed to 0!"
        assert er.lost_polarity_runs == 0, f"{er.mode_name}: lost polarity sign in {er.lost_polarity_runs} transitions!"
        assert er.min_active_state_change >= req_min_act, (
            f"{er.mode_name}: min active pulses {er.min_active_state_change} < floor {req_min_act}"
        )
        assert er.bw_endpoint_rail >= req_bw_endpt, (
            f"{er.mode_name}: B<->W endpoint rail {er.bw_endpoint_rail} < floor {req_bw_endpt}"
        )
        assert er.min_endpoint_rail >= req_min_endpt, (
            f"{er.mode_name}: min endpoint rail {er.min_endpoint_rail} < floor {req_min_endpt}"
        )
        assert er.min_settling_tail >= req_min_tail, (
            f"{er.mode_name}: min settling tail {er.min_settling_tail} < floor {req_min_tail}"
        )

    # Full mxc_epdc_v2_fb.ko verification BEFORE writing!
    ok, vlines = verify_wrf(out_bytes, allow_stock_wbf_crc=False)
    if not ok:
        print("Verification FAILED on generated waveform:", file=sys.stderr)
        for ln in vlines:
            print("  " + ln, file=sys.stderr)
        return 1

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(out_bytes)
    if emit_gz:
        gz_path = out_path + ".gz"
        with gzip.open(gz_path, "wb", compresslevel=9) as gf:
            gf.write(out_bytes)

    print(f"=== Generated DC-Balanced Waveform ({profile_name.upper()}): {out_path} ===")
    print(f"Source:       {src}")
    print(f"Output size:  {len(out_bytes):,} bytes (stock: {len(raw):,} bytes, delta: {len(out_bytes)-len(raw):+,} bytes)")
    print(f"SHA256:       {hashlib.sha256(out_bytes).hexdigest()}")
    print(
        f"Config:       profile={profile_name}, target_bin={du_source_bin} (phi_{du_source_bin}, DU={du_ref_nf}f), "
        f"accel_bins={list(accel_bins)}, target_bins={target_bins}, "
        f"GL16/GLR16/GLD16={fast_wrf.get_frame_count(3, audit_bin)}f, "
        f"GLKW16={fast_wrf.get_frame_count(9, audit_bin)}f, "
        f"DU4={fast_wrf.get_frame_count(7, audit_bin)}f, "
        f"A2={fast_wrf.get_frame_count(6, audit_bin)}f, "
        f"GC16/GCK16={fast_wrf.get_frame_count(2, audit_bin)}f"
    )

    print("\n=== Stock (bin 9 / 28C) vs Generated Timing, Settling Energy & DC Balance ===")
    print(
        f"{'Mode':<7} | {'Stock b9':>14} | {'Gen LUT':>14} | {'Est Full HW':>11} | "
        f"{'MinAct':>6} | {'Endpt':>5} | {'Tail':>4} | {'DC(16/32)'}"
    )
    print("-" * 88)
    for m in (1, 6, 7, 3, 4, 9, 2, 8):
        mname = MODE_NAMES[m]
        sf = wrf.get_frame_count(m, 9)
        ff = fast_wrf.get_frame_count(m, 9)
        sms = sf * ms_per_frame
        fms = ff * ms_per_frame
        est_hw = fms + EST_HW_FULL_OVERHEAD_MS
        levels = [0, 15] if m in (1, 6) else ([0, 5, 10, 15] if m == 7 else list(range(16)))
        rep = analyze_dc_balance(fast_wrf, m, 9, levels, check_32=(m in (2, 3, 4, 6, 8, 9)))
        imbal = f"{rep.max_3cycle}/{rep.max_32_2cycle}" if rep.max_32_2cycle is not None else f"{rep.max_3cycle}/n/a"
        er = energy_reports.get(3 if m == 4 else m)
        ma = f"{er.min_active_state_change:4d}p" if er else "  n/a"
        ep = f"{er.min_endpoint_rail:3d}p" if er else " n/a"
        tl = f"{er.min_settling_tail:3d}p" if er else " n/a"
        print(
            f"{mname:<7} | {sf:2d}f ({sms:5.1f}ms) | {ff:2d}f ({fms:5.1f}ms) | "
            f"~{est_hw:5.1f} ms  | {ma:>6} | {ep:>5} | {tl:>4} | {imbal}"
        )

    if use_ref_potential:
        print(
            f"\nCross-mode DC balance (DU <-> GL16/GLR16/GLD16 <-> GC16 <-> DU4 <-> GCK16 <-> GLKW16 "
            f"@ bins {target_bins}, Q0..Q3): VERIFIED EXACT 0 (shared phi_{du_source_bin} = {phi_ref})"
        )

    print("\n=== Kernel (mxc_epdc_v2_fb.ko) Verification ===")
    for ln in vlines:
        print("  " + ln)
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="PW4 (ED060KC4C3, 85 Hz) .wrf waveform analyzer and DC-balanced accelerator"
    )
    p.add_argument(
        "--generate-fast",
        metavar="OUT_WRF",
        help="Generate strictly DC-balanced accelerated .wrf file at OUT_WRF",
    )
    p.add_argument(
        "--profile",
        choices=tuple(PROFILES.keys()),
        default="fast",
        help="Preset profile: 'balanced' (b12, 30f GL16), 'fast' (default: b12, 26f GL16), "
             "'ultra' (b13, 12f DU, 20f GL16/GLKW16, 18f DU4, 8f A2)",
    )
    p.add_argument(
        "--input",
        default=DEFAULT_WFM_BIN,
        help=f"Input .wrf, .wrf.gz, or FAT12 .img (default: {DEFAULT_WFM_BIN})",
    )
    p.add_argument(
        "--du-bins",
        default=None,
        help="Comma-separated temp bins mapped to --target-bin (default from --profile: 9,10,11 or 9,10,11,12)",
    )
    p.add_argument(
        "--target-bin",
        type=int,
        default=None,
        help="Factory reference temp bin for coupled modes (default from --profile: 12=13f or 13=12f)",
    )
    p.add_argument(
        "--du-frames",
        type=int,
        default=None,
        help="Explicit DU frame count assertion/override (validated against strict phi_ref DC floor)",
    )
    p.add_argument(
        "--gl16-frames",
        type=int,
        default=None,
        help="Target frame count for shortened GL16/GLR16/GLD16 (default from --profile: 30/26/20)",
    )
    p.add_argument(
        "--glkw16-frames",
        type=int,
        default=None,
        help="Target frame count for shortened dark-mode GLKW16 (default from --profile: stock 38f or 20f)",
    )
    p.add_argument(
        "--du4-frames",
        type=int,
        default=None,
        help="Target frame count for shortened DU4 (default from --profile: stock 24f or 18f)",
    )
    p.add_argument(
        "--a2-frames",
        type=int,
        default=None,
        help="Target frame count for shortened symmetric binary A2 (default from --profile: stock 10f or 8f)",
    )
    p.add_argument(
        "--no-shorten-gl16",
        action="store_true",
        help="Do not shorten GL16/GLR16/GLD16 frame count",
    )
    p.add_argument(
        "--gl16-source",
        choices=("ref", "bin12", "native"),
        default="ref",
        help="Base LUT for coupled modes: 'ref'/'bin12' (strict 0 cross-mode DC with --target-bin) or 'native'",
    )
    p.add_argument(
        "--gzip",
        action="store_true",
        help="Also write <OUT_WRF>.gz alongside <OUT_WRF>",
    )

    sub = p.add_subparsers(dest="cmd")

    sp_ins = sub.add_parser("inspect", help="Parse and inspect waveform header, timings, DC balance, and checksums")
    sp_ins.add_argument("path", nargs="?", default=DEFAULT_WFM_BIN, help="Path to .wrf, .wrf.gz, or FAT12 .img")

    sp_ver = sub.add_parser("verify", help="Verify waveform passes mxc_epdc_v2_fb.ko structural and checksum checks")
    sp_ver.add_argument("path", nargs="?", default=DEFAULT_FAST_OUT, help="Path to .wrf file to verify")

    sp_ext = sub.add_parser("extract", help="Extract .wrf from FAT12 mmcblk1p2-wfm.img")
    sp_ext.add_argument("--img", default=DEFAULT_WFM_IMG, help="Path to FAT12 wfm image")
    sp_ext.add_argument("--out", required=True, help="Destination .wrf path")

    return p


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.generate_fast:
        prof = PROFILES[args.profile]
        du_source_bin = int(args.target_bin if args.target_bin is not None else prof["target_bin"])
        if args.du_bins is not None:
            accel_bins = [int(x.strip()) for x in args.du_bins.split(",") if x.strip()]
        else:
            accel_bins = list(prof["du_bins"])  # type: ignore[arg-type]
        if args.no_shorten_gl16:
            gl16_frames = None
        else:
            gl16_frames = args.gl16_frames if args.gl16_frames is not None else prof["gl16_frames"]  # type: ignore[assignment]
        glkw16_frames = args.glkw16_frames if args.glkw16_frames is not None else prof["glkw16_frames"]  # type: ignore[assignment]
        du4_frames = args.du4_frames if args.du4_frames is not None else prof["du4_frames"]  # type: ignore[assignment]
        a2_frames = args.a2_frames if args.a2_frames is not None else prof["a2_frames"]  # type: ignore[assignment]
        xwi_tag = str(prof["xwi_tag"])
        return cmd_generate_fast(
            input_path=args.input,
            out_path=args.generate_fast,
            accel_bins=accel_bins,
            du_source_bin=du_source_bin,
            gl16_frames=gl16_frames,
            gl16_source=args.gl16_source,
            du_frames=args.du_frames,
            glkw16_frames=glkw16_frames,
            du4_frames=du4_frames,
            a2_frames=a2_frames,
            xwi_tag=xwi_tag,
            profile_name=args.profile,
            emit_gz=args.gzip,
        )

    if args.cmd == "inspect":
        return cmd_inspect(args.path)
    if args.cmd == "verify":
        return cmd_verify(args.path)
    if args.cmd == "extract":
        return cmd_extract(args.img, args.out)

    parser.print_help()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
