#!/usr/bin/env python3
"""Verify built kindle_input_boost.ko ELF/ABI/vermagic/struct-module/CRCs against stock mxc_epdc_v2_fb.ko."""

import pathlib
import struct
import subprocess
import sys

EXPECTED_VERMAGIC = "4.1.15-lab126 SMP preempt mod_unload modversions ARMv7 p2v8 "


def parse_elf32(path: pathlib.Path):
    data = path.read_bytes()
    if data[:4] != b"\x7fELF":
        raise SystemExit(f"Not an ELF file: {path}")

    ei_class, ei_data = data[4], data[5]
    e_type, e_machine, e_version = struct.unpack_from("<HHI", data, 16)
    e_shoff = struct.unpack_from("<I", data, 32)[0]
    e_flags = struct.unpack_from("<I", data, 36)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 46)
    shstr_off = struct.unpack_from("<I", data, e_shoff + e_shstrndx * e_shentsize + 16)[0]

    sections = {}
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        hdr = struct.unpack_from("<10I", data, off)
        end = data.index(b"\0", shstr_off + hdr[0])
        name = data[shstr_off + hdr[0]:end].decode("latin1")
        sections[name] = {
            "index": i,
            "type": hdr[1],
            "flags": hdr[2],
            "offset": hdr[4],
            "size": hdr[5],
            "link": hdr[6],
            "info": hdr[7],
            "align": hdr[8],
            "entsize": hdr[9],
        }

    # Parse symtab
    syms = []
    if ".symtab" in sections and ".strtab" in sections:
        st = sections[".symtab"]
        strt = sections[".strtab"]
        for pos in range(st["offset"], st["offset"] + st["size"], 16):
            st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, pos)
            end = data.index(b"\0", strt["offset"] + st_name)
            sname = data[strt["offset"] + st_name:end].decode("latin1")
            syms.append((sname, st_value, st_size, st_info, st_shndx))

    # Parse .modinfo
    modinfo = {}
    if ".modinfo" in sections:
        mi = sections[".modinfo"]
        for entry in data[mi["offset"]:mi["offset"] + mi["size"]].split(b"\0"):
            if b"=" in entry:
                k, v = entry.decode("latin1").split("=", 1)
                modinfo.setdefault(k, []).append(v)

    # Parse __versions
    versions = {}
    if "__versions" in sections:
        vs = sections["__versions"]
        for pos in range(vs["offset"], vs["offset"] + vs["size"], 64):
            crc = struct.unpack_from("<I", data, pos)[0]
            sym = data[pos + 4:pos + 64].split(b"\0", 1)[0].decode("latin1")
            versions[sym] = crc

    # Parse relocations for .gnu.linkonce.this_module
    this_mod_rels = {}
    if ".rel.gnu.linkonce.this_module" in sections:
        rs = sections[".rel.gnu.linkonce.this_module"]
        for pos in range(rs["offset"], rs["offset"] + rs["size"], 8):
            r_offset, r_info = struct.unpack_from("<II", data, pos)
            r_sym = r_info >> 8
            this_mod_rels[syms[r_sym][0]] = r_offset

    # Undefined external symbols
    undef_syms = sorted(
        sname for (sname, _v, _sz, info, shndx) in syms
        if shndx == 0 and sname and (info >> 4) in (1, 2)  # STB_GLOBAL / STB_WEAK
    )

    # Thumb mapping symbols ($t)
    thumb_syms = [sname for (sname, _v, _sz, _i, _sh) in syms if sname == "$t" or sname.startswith("$t.")]

    return {
        "class": ei_class,
        "data": ei_data,
        "type": e_type,
        "machine": e_machine,
        "flags": e_flags,
        "sections": sections,
        "modinfo": modinfo,
        "versions": versions,
        "this_mod_rels": this_mod_rels,
        "undef_syms": undef_syms,
        "thumb_count": len(thumb_syms),
    }


def load_symvers(path: pathlib.Path):
    out = {}
    if not path.exists():
        return out
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) >= 2:
            out[parts[1]] = int(parts[0], 16)
    return out


def readelf_aeabi(path: pathlib.Path) -> str:
    res = subprocess.run(["readelf", "-A", str(path)], capture_output=True, text=True, check=True)
    return res.stdout.strip()


def main():
    if len(sys.argv) < 3:
        print(f"Usage: {sys.argv[0]} <built.ko> <stock_mxc_epdc_v2_fb.ko> [live_symvers]", file=sys.stderr)
        return 2

    built_path = pathlib.Path(sys.argv[1])
    stock_path = pathlib.Path(sys.argv[2])
    live_symvers_path = pathlib.Path(sys.argv[3]) if len(sys.argv) > 3 else None

    built = parse_elf32(built_path)
    stock = parse_elf32(stock_path)
    live_symvers = load_symvers(live_symvers_path) if live_symvers_path else {}

    ok = True
    def check(label, cond, detail=""):
        nonlocal ok
        status = "PASS" if cond else "FAIL"
        if not cond:
            ok = False
        print(f"[{status}] {label}" + (f": {detail}" if detail else ""))

    # 1. ELF Header & ABI
    check("ELF32 LSB REL ARM", (built["class"], built["data"], built["type"], built["machine"]) == (1, 1, 1, 40),
          f"class={built['class']} data={built['data']} type={built['type']} machine={built['machine']}")
    check("ELF e_flags match stock (EABI5 soft/no-VFP)", built["flags"] == stock["flags"],
          f"built=0x{built['flags']:x} stock=0x{stock['flags']:x}")
    check("100% ARM32 (zero Thumb $t mapping symbols)", built["thumb_count"] == 0,
          f"thumb_syms={built['thumb_count']}")

    # 2. vermagic (exact trailing space)
    vermagic = built["modinfo"].get("vermagic", [""])[0]
    stock_vm = stock["modinfo"].get("vermagic", [""])[0]
    check("vermagic exact match (incl. trailing space)", vermagic == EXPECTED_VERMAGIC and vermagic == stock_vm,
          f"built={vermagic!r}")
    check("license=GPL", built["modinfo"].get("license", [""])[0] == "GPL",
          f"license={built['modinfo'].get('license')}")

    # 3. struct module (.gnu.linkonce.this_module) ABI match
    b_tm = built["sections"].get(".gnu.linkonce.this_module", {})
    s_tm = stock["sections"].get(".gnu.linkonce.this_module", {})
    check("sizeof(struct module) matches stock", b_tm.get("size") == s_tm.get("size"),
          f"built={b_tm.get('size')} stock={s_tm.get('size')}")
    check("struct module init_module offset matches stock",
          built["this_mod_rels"].get("init_module") == stock["this_mod_rels"].get("init_module"),
          f"built={hex(built['this_mod_rels'].get('init_module', -1))} stock={hex(stock['this_mod_rels'].get('init_module', -1))}")
    check("struct module cleanup_module offset matches stock",
          built["this_mod_rels"].get("cleanup_module") == stock["this_mod_rels"].get("cleanup_module"),
          f"built={hex(built['this_mod_rels'].get('cleanup_module', -1))} stock={hex(stock['this_mod_rels'].get('cleanup_module', -1))}")

    # 4. struct kernel_param stride match (16 bytes per param)
    b_param = built["sections"].get("__param", {})
    check("__param section aligned to 16-byte struct kernel_param",
          b_param.get("size", 0) > 0 and b_param.get("size", 0) % 16 == 0,
          f"size={b_param.get('size')} ({b_param.get('size', 0)//16} params)")

    # 5. __versions completeness & CRC verification
    missing_version = [s for s in built["undef_syms"] if s not in built["versions"]]
    check("Every imported external symbol has a __versions CRC", len(missing_version) == 0,
          f"missing={missing_version}" if missing_version else f"{len(built['versions'])} symbols")

    print("\n=== Imported __versions CRC Audit ===")
    unverified_live = []
    mismatched = []
    for sym, crc in built["versions"].items():
        if sym in stock["versions"]:
            scrc = stock["versions"][sym]
            tag = "MATCH(stock-ko)" if crc == scrc else f"MISMATCH(stock-ko=0x{scrc:08x})"
            if crc != scrc:
                mismatched.append((sym, crc, scrc))
        elif sym in live_symvers:
            lcrc = live_symvers[sym]
            tag = "MATCH(live-devmem)" if crc == lcrc else f"MISMATCH(live=0x{lcrc:08x})"
            if crc != lcrc:
                mismatched.append((sym, crc, lcrc))
        else:
            tag = "GENKSYMS-ONLY (verify via /dev/mem on Kindle if insmod disagrees)"
            unverified_live.append((sym, crc))
        print(f"  0x{crc:08x}  {sym:<30s}  {tag}")

    check("Zero CRC mismatches against verified stock/live CRCs", len(mismatched) == 0,
          f"mismatched={mismatched}" if mismatched else "all verified CRCs exact match")

    print("\n=== AEABI Attributes Comparison ===")
    b_aeabi = readelf_aeabi(built_path)
    s_aeabi = readelf_aeabi(stock_path)
    print("-- built --")
    print(b_aeabi)
    print("-- stock --")
    print(s_aeabi)

    if unverified_live:
        print(f"\nNOTE: {len(unverified_live)} symbol(s) used genksyms CRCs not present in mxc_epdc_v2_fb.ko:")
        for sym, crc in unverified_live:
            print(f"  - {sym}: 0x{crc:08x}")

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
