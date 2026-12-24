#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_manifest_check.py: validate a built v8 flash image before flashing it.

Parses the manifest out of an rl_mkflash.py image with the byte offsets
fw/rp2040/core/flash_layout.c walks, and checks:

  * The 80-byte record stride. The firmware walks records at 80 bytes; a
    tool that packed them at any other stride would parse persona 0 clean
    and skew every later one. This check reads the built image, so it
    catches a stride mismatch that a unit test building its own records
    would miss.
  * Names must be printable. A misaligned record turns the name into
    binary bytes, so this is the cheapest skew detector.
  * Slot containment: every image lies entirely inside one slot of the
    v8 map.
  * Codec: every bitstream is stored. The firmware refuses any other codec.
    With --bit name=path the stored bytes are compared to the original .bit.
  * The resident map, solo hashes, version block, firmware self-check and
    gs2k control-table CRC, and the physical PSRAM layout.

Usage:
  rl_manifest_check.py image.img
  rl_manifest_check.py image.img --bit sc55mk1=build/card/release-bits/sc55mk1_card.bit --bit mt32=...
"""
import argparse
import os
import struct
import sys
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rl_mkflash import read_bit   # the same header stripping the image was built with

MAGIC = 0x4C464C52          # "RLFL"
MANIFEST_OFF = 0x020000
PERSONA_BYTES = 80          # flash_layout.c stride, not the 76 bytes of fields
MAX_PERSONAS, MAX_IMAGES = 9, 4
CODEC_NAME = {0: 'stored', 1: 'deflate', 2: 'lz4'}

# (name, offset, slot) of the v8 map; keep in step with tools/rl_mkflash.py
SLOTS = [('mt32 ctl',   0x030000, 0x020000), ('cm32l bit',  0x1F0000, 0x1C0000),
         ('mu50 bit',   0x3B0000, 0x1C0000), ('mk2 bit',    0x570000, 0x1C0000),
         ('mt32 data',  0x730000, 0x090000), ('cm32l data', 0x7C0000, 0x090000),
         ('mu50 prog',  0x850000, 0x080000), ('awe32 bit',  0x8D0000, 0x1C0000),
         ('awe32 rom',  0xA90000, 0x100000), ('fb01 rom',   0xB98000, 0x008000), ('gs2k bit',   0xBA0000, 0x1C0000),
         ('gs2k ctl',   0xD60000, 0x038000), ('bb bit',     0xD98000, 0x188000),
         ('mk2 roms',   0xF20000, 0x010000), ('opl3 dmx',   0xF30000, 0x002000),
         ('awe32 ram',  0xF60000, 0x079000), ('awe32 tables', 0xFD9000, 0x027000),
         ('mk2 upper',  0x1000000, 0x380000), ('gs2k samples', 0x1380000, 0x800000),
         ('mu50 waves', 0x1B80000, 0x400000)]
FW_TABLE_HW = 0xFF0000      # an image the firmware reads itself (gs2k control tables): never pushed

def u32(b, o): return struct.unpack_from('<I', b, o)[0]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('image')
    ap.add_argument('--bit', action='append', default=[], metavar='NAME=PATH',
                    help='compare the stored bitstream against the original .bit')
    a = ap.parse_args()

    img = open(a.image, 'rb').read()
    originals = {}
    for spec in a.bit:
        n, _, p = spec.partition('=')
        # read_bit strips the .bit header as rl_mkflash did on the way in
        originals[n] = read_bit(p)

    errs = []
    def bad(msg):
        errs.append(msg)
        print(f"  FAIL  {msg}")

    m = img[MANIFEST_OFF:MANIFEST_OFF + 12 + MAX_PERSONAS * PERSONA_BYTES]
    if u32(m, 0) != MAGIC:
        sys.exit(f"bad magic 0x{u32(m,0):08X} (expected RLFL) — not a manifest")
    ver, n = u32(m, 4), u32(m, 8)
    print(f"manifest v{ver}, {n} persona(s)")
    # resident map (RLRM @0x020400): per-persona PSRAM base + cold/warm hashes
    rt = img[0x020400:0x020400 + 16 + MAX_PERSONAS * 24]
    res_base = None                     # per persona, for the PSRAM layout check below
    volatile = set()                    # RLRM fmt 3: personas allowed to overlap
    if u32(rt, 0) == 0x4D524C52:
        rfmt, rn = u32(rt, 4), u32(rt, 8)
        print(f"resident map fmt {rfmt}, {rn} persona(s):")
        if rfmt not in (1, 2, 3): bad(f"resident map fmt {rfmt}: the firmware knows 1 to 3")
        if rn != n: bad(f"resident map covers {rn} personas, manifest has {n}")
        top = 0
        res_base = []
        for i in range(min(rn, MAX_PERSONAS)):
            b, e, hc, hw = struct.unpack_from('<IIQQ', rt, 16 + i * 24)
            res_base.append(b)
            if rfmt >= 3 and e >> 31: volatile.add(i); e &= 0x7FFFFFFF
            print(f"      [{i}] base 0x{b:06X} extent 0x{e:06X}  cold {hc:016x}  warm {hw:016x}{'  volatile' if i in volatile else ''}")
            if b & 0xFFFF: bad(f"resident base 0x{b:X} not a 64 K-halfword multiple")
            top = max(top, b + e)
        if top > 0x800000: bad(f"resident map top 0x{top:X} exceeds the 16 MB PSRAM")
    else:
        print("resident map: none (firmware falls back to the per-switch full push)")
    # solo hashes (RLSH @0x020500): per persona the push hash of a fill of
    # its own PSRAM data only, for a card without every persona's ROMs
    sh = img[0x020500:0x020500 + 16 + MAX_PERSONAS * 8]
    if u32(sh, 0) == 0x48534C52:
        sfmt, sn = u32(sh, 4), u32(sh, 8)
        print(f"solo hashes fmt {sfmt}, {sn} persona(s): " +
              " ".join(f"{struct.unpack_from('<Q', sh, 16 + i * 8)[0]:016x}" for i in range(min(sn, MAX_PERSONAS))))
        if sfmt != 1: bad(f"solo hash table fmt {sfmt}: the firmware knows 1")
        if sn != n: bad(f"solo hash table covers {sn} personas, manifest has {n}")
        if res_base is None: bad("solo hash table without a resident map (the firmware ignores it)")
    else:
        print("solo hashes: none (a persona boots only when every persona's ROMs are present)")

    # firmware self-check trailer (fw_check.h): the same CRC the firmware
    # computes at boot and the flasher shows in its Firmware section
    from rl_fwcrc import find_trailer_or_none, check_bin, check_ext
    fw_slot = bytes(img[0:0x020000])
    if find_trailer_or_none(fw_slot) is None:
        print("firmware: no self-check trailer (pre-v1.1.3 firmware)")
    elif not check_bin(fw_slot, 'firmware'):
        bad("firmware self-check CRC mismatch")
    elif not check_ext(bytes(img[0:0x090000]), 'firmware'):
        bad("firmware part 2 missing, damaged or of another build")

    # release version block (RLVR @0x020300): fmt 2 adds the minimum board rev
    vb = img[0x020300:0x020300 + 0x58]
    if u32(vb, 0) == 0x52564C52:
        vfmt = u32(vb, 4)
        vs = lambda o, n: vb[o:o + n].split(b'\0')[0].decode(errors='replace')
        line = f"version block fmt {vfmt}: {vs(8, 32)} git {vs(40, 24)} {vs(64, 16)}"
        if vfmt >= 2:
            line += f"  min board rev {vb[0x50]}.{vb[0x51]}"
        print(line)
    else:
        print("version block: absent")
    if ver not in (4, 5, 6, 7, 8):
        bad(f"version {ver}, firmware expects 4 to 8")
    if not 1 <= n <= MAX_PERSONAS:
        sys.exit(f"n_personas {n} out of range")

    ps_imgs = []                        # (persona, name, image, flash off, bytes, hw) of PSRAM-bound images
    for p in range(n):
        q = 12 + p * PERSONA_BYTES
        raw_name = m[q:q+8]
        name = raw_name.split(b'\0')[0].decode('ascii', 'replace')
        printable = all(c == 0 or 32 <= c < 127 for c in raw_name)
        bit_off, bit_bytes, n_img = u32(m, q+8), u32(m, q+12), u32(m, q+16)
        sel_hw = u32(m, q+68)
        sel_val = struct.unpack_from('<H', m, q+72)[0]
        fmt, codec = m[q+74], m[q+75]
        raw_bytes = u32(m, q+76)

        print(f"\n[{p}] {name!r}  bit @0x{bit_off:06X} {bit_bytes:,}B "
              f"codec={CODEC_NAME.get(codec, codec)} raw={raw_bytes:,} "
              f"images={n_img} sel_hw=0x{sel_hw:06X} sel=0x{sel_val:04X} fmt=0x{fmt:02X}")
        if not printable:
            bad(f"persona {p}: name is not printable ({raw_name!r}) — record skew?")
        if n_img > MAX_IMAGES:
            bad(f"persona {p}: n_images {n_img} > {MAX_IMAGES} (fw zeroes the manifest)")
        if codec != 0:
            bad(f"persona {p}: codec {CODEC_NAME.get(codec, codec)}: the firmware takes stored bitstreams only")

        for i in range(min(n_img, MAX_IMAGES)):
            off, ln, hw = (u32(m, q+20+i*12), u32(m, q+24+i*12), u32(m, q+28+i*12))
            print(f"      image{i}  flash @0x{off:06X} {ln:>9,}B -> hw 0x{hw:06X}{'  (firmware tables, not pushed)' if hw == FW_TABLE_HW else ''}")
            if hw < 0x700000: ps_imgs.append((p, name, i, off, ln, hw))
            if off + ln > len(img):
                bad(f"persona {p} image{i} @0x{off:06X}+{ln} lies past the end of the "
                    f"{len(img) >> 20} MB file (an upper-half image needs the 32 MB .img)")
            # Every image must lie entirely within one slot. An image that
            # starts outside every slot (in free space, say) fails too.
            inside = any(so <= off and off + ln <= so + sl for _, so, sl in SLOTS)
            if not inside:
                bad(f"persona {p} image{i} @0x{off:06X}+{ln} is not contained "
                    f"in any slot")

        stored = img[bit_off:bit_off + bit_bytes]
        if codec == 0 and raw_bytes not in (0, bit_bytes):
            bad(f"persona {p}: stored codec but raw_bytes={raw_bytes}")
        got = stored
        # BB_BTS, OPL3 and FB01 are one bitstream: --bit bb=... checks them all
        if name in ('BB_BTS', 'OPL3', 'FB01') and 'bb' in originals and name not in originals:
            originals[name] = originals['bb']
        if name in originals:
            if got == originals[name]:
                print(f"      MATCHES the original bitstream ({len(got):,} bytes)")
            else:
                bad(f"persona {p}: bitstream differs from the supplied original")

    # RLFT (0x020600): the expected CRC-32 + length of each persona's
    # firmware-table image (the gs2k control tables), checked against the bytes
    ft = img[0x020600:0x020600 + 16 + MAX_PERSONAS * 8]
    if u32(ft, 0) == 0x54464C52:
        fn = u32(ft, 8)
        print(f"\ntable hashes fmt {u32(ft, 4)}, {fn} persona(s):")
        if fn != n: bad(f"table hashes cover {fn} personas, manifest has {n}")
        for p in range(min(fn, n)):
            c, ln = struct.unpack_from('<II', ft, 16 + 8 * p)
            q = 12 + p * PERSONA_BYTES; nm = m[q:q+8].split(b'\0')[0].decode('ascii', 'replace')
            tabs = [(u32(m, q+20+i*12), u32(m, q+24+i*12)) for i in range(min(u32(m, q+16), MAX_IMAGES)) if u32(m, q+28+i*12) == FW_TABLE_HW]
            if not ln and not tabs: continue
            if not tabs: bad(f"{nm}: table hash present but no firmware-table image"); continue
            o, l2 = tabs[0]; got = zlib.crc32(bytes(img[o:o + l2])) & 0xFFFFFFFF
            ok = ln == l2 and got == c
            print(f"      {nm}: crc {c:08x} len {ln:,}  image @0x{o:06X} {l2:,}B crc {got:08x}  {'OK' if ok else 'MISMATCH'}")
            if not ok: bad(f"{nm}: firmware-table image does not match its table hash")

    # Physical PSRAM layout under the resident map: base + raw address of
    # every PSRAM-bound image. Overlaps are refused unless the two are the
    # SAME flash bytes at the same physical address (a shared base: the
    # CM-32L PCM's lower half is the MT-32 PCM; fmt 2 sends it once).
    if res_base is not None and len(res_base) >= n:
        rows = sorted(((res_base[p] + hw) % 0x800000, ln, p, nm, i, off)
                      for p, nm, i, off, ln, hw in ps_imgs)
        print("\nPSRAM layout (KiB):")
        seen = {}
        for lo, ln, p, nm, i, off in rows:
            key = (lo, ln, off)
            tag = f"  = {seen[key]} (shared, sent once)" if key in seen else ""
            seen.setdefault(key, f"{nm} image{i}")
            print(f"  {lo * 2 / 1024:10,.1f} .. {(lo * 2 + ln) / 1024:10,.1f}  {ln / 1024:9,.1f}  {nm} image{i}{tag}")
        for a_, (lo, ln, p, nm, i, off) in enumerate(rows):
            for lo2, ln2, p2, nm2, i2, off2 in rows[a_ + 1:]:
                if lo2 * 2 < lo * 2 + ln and lo * 2 < lo2 * 2 + ln2 and (lo, ln, off) != (lo2, ln2, off2):
                    if p in volatile or p2 in volatile:
                        print(f"  note: {nm} image{i} and {nm2} image{i2} overlap (volatile: the firmware fills them solo)")
                    else:
                        bad(f"PSRAM overlap: {nm} image{i} and {nm2} image{i2}")
        used = sum(ln for (lo, ln, off) in {(r[0], r[1], r[5]) for r in rows})
        print(f"  used {used / 1024:,.1f} KiB, free {(16 << 10) - used / 1024:,.1f} KiB of 16,384")

    print()
    if errs:
        print(f"{len(errs)} problem(s) — DO NOT FLASH")
        return 1
    print("all checks passed")
    return 0

if __name__ == '__main__':
    sys.exit(main())
