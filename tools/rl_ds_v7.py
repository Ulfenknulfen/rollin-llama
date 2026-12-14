#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_ds_v7.py: turn the manifest-v6 data sector (seven personas) into the v7
one (eight: + OPL3) WITHOUT the ROMs.

The data sector (build/v8-data-sector.hex) is what tools/rl_mkflash.py
--data-sector builds the release UF2s from; `make release` rewrites it from
the canonical ROMs. The OPL3 persona is a third record on the BeepBlaster's
bitstream (select value 0x0002) and, like BB_BTS and BB_Beep, has no data
images, so every value it needs is already in the v6 sector:

  - the seven old records and all their table entries stay as they are: a
    persona without PSRAM data adds nothing to the cold fill (rl_mkflash.py
    resident_map, persona.c);
  - the OPL3 record is BB_BTS's with the name and select value changed, and
    its RLRM, RLSH, RLFT and RLPH entries are BB_BTS's: PSRAM base 0, extent
    0, the same cold, warm and solo fills (each a fill of no data of its own
    at base 0), nothing pushed, no firmware tables.

  python3 tools/rl_ds_v7.py build/v8-data-sector.hex [out]   (default: in place)
  python3 tools/rl_ds_v7.py --selftest     checks the claims above against
                                           rl_mkflash.resident_map on random data
"""
import os, random, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rl_mkflash as M


def convert(src, dst):
    sec = M.read_data_sector(src)
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    if magic != M.MAGIC or ver != 6 or n != 7:
        sys.exit(f"{src}: not a manifest v6 seven-persona data sector")
    names = [bytes(sec[M.REC_OFF + i * M.REC_LEN:M.REC_OFF + i * M.REC_LEN + 8]).rstrip(b'\0').decode() for i in range(7)]
    if names != list(M.PERSONAS[:7]):
        sys.exit(f"{src}: records {names}, expected {list(M.PERSONAS[:7])}")
    bi = names.index('BB_BTS')
    pt = M.PUSH_TBL_OFF - M.MANIFEST_OFF
    for off, magic_, stride in ((0x400, M.RES_TBL_MAGIC, 24), (0x500, M.SOLO_TBL_MAGIC, 8),
                                (0x600, M.FWTAB_TBL_MAGIC, 8)):
        if struct.unpack_from('<II', sec, off)[0] != magic_ or struct.unpack_from('<I', sec, off + 8)[0] != 7:
            sys.exit(f"{src}: table at 0x{off:03x} is not a seven-persona {magic_:08x} table")
    if struct.unpack_from('<II', sec, pt) != (M.PUSH_TBL_MAGIC, 7):
        sys.exit(f"{src}: no seven-persona RLPH table at 0x{pt:03x}")

    out = bytearray(sec)
    struct.pack_into('<II', out, 4, 7, 8)
    r = M.REC_OFF + bi * M.REC_LEN
    rec = bytearray(sec[r:r + M.REC_LEN])
    rec[0:8] = b'OPL3'.ljust(8, b'\0')
    struct.pack_into('<H', rec, 0x48, M.SEL_OPL3)
    assert struct.unpack_from('<I', rec, 0x44)[0] == M.SEL_REG_HW and rec[0x4A] == M.FMT_BB
    r8 = M.REC_OFF + 7 * M.REC_LEN
    assert r8 + M.REC_LEN <= M.VER_BLK_OFF - M.MANIFEST_OFF
    out[r8:r8 + M.REC_LEN] = rec
    def dup(off, stride, hdr, count_at):
        """the table's count to 8, and BB_BTS's entry as entry 7"""
        struct.pack_into('<I', out, off + count_at, 8)
        out[off + hdr + stride * 7:off + hdr + stride * 8] = sec[off + hdr + stride * bi:off + hdr + stride * (bi + 1)]
    dup(0x400, 24, 16, 8)                # RLRM: magic, fmt, n, 0; base, extent, cold, warm
    dup(0x500, 8, 16, 8)                 # RLSH: magic, fmt, n, 0; hash
    dup(0x600, 8, 16, 8)                 # RLFT: magic, fmt, n, 0; crc, length
    dup(pt, 8, 8, 4)                     # RLPH: magic, n; hash
    img = bytearray(b'\xFF' * (M.MANIFEST_OFF + 0x1000))
    img[M.MANIFEST_OFF:] = out
    M.write_data_sector(dst, img)
    print(f"OPL3: record 7 at sel 0x{M.SEL_OPL3:04x}, table entries copied from BB_BTS")


def selftest():
    """OPL3's entries against rl_mkflash.resident_map / solo_hashes on random
    images laid out like the real map: the old seven unchanged, OPL3 = BB_BTS."""
    rnd = random.Random(8)
    img = bytearray(rnd.randbytes(0x40000 * 8))
    def im(o, ln, hw): return (o, ln, hw)
    seven = [('mt32', [im(0x0000, 0x4000, 0), im(0x8000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
             ('cm32l', [im(0x0000, 0x4000, 0), im(0x10000, 0x4000, 0x2000), im(0x18000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
             ('sc55mk1', [im(0x20000, 0x6000, 0), im(0x30000, 0x1000, M.ROM1_WINDOW_HW)], M.SEL_REG_HW),
             ('sc55mk2', [im(0x40000, 0x5000, 0), im(0x50000, 0x1000, M.ROM1_WINDOW_HW), im(0x58000, 0x200, M.ROMSM_WINDOW_HW)], M.SEL_REG_HW),
             ('gs2k', [im(0x60000, 0x9000, 0)], M.SEL_HW_GS2K),
             ('BB_BTS', [], M.SEL_REG_HW), ('BB_Beep', [], M.SEL_REG_HW)]
    eight = seven + [('OPL3', [], M.SEL_REG_HW)]
    r7, r8 = M.resident_map(seven, img), M.resident_map(eight, img)
    assert r8[:7] == r7, "the OPL3 record changed an old persona's entry"
    assert r8[7] == r8[5], (r8[7], r8[5])
    s7, s8 = M.solo_hashes(seven, r7, img), M.solo_hashes(eight, r8, img)
    assert s8[:7] == s7 and s8[7] == s8[5], (s8, s7)
    assert M.PERSONAS[7] == 'OPL3' and M.BIT_OF['OPL3'] == 'bb' and M.BIT_SLOTS['OPL3'] == M.BB_BIT_OFF
    print("selftest: OPL3 entries equal BB_BTS's in rl_mkflash, old entries unchanged")


if __name__ == '__main__':
    if sys.argv[1:] == ['--selftest']:
        selftest()
    else:
        convert(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else sys.argv[1])
