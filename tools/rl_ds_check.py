#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_ds_check.py: check the personas without ROM data in build/v8-data-sector.hex.

BB_BTS and OPL3 have no data images and FB01's, a block RAM ROM in two versions,
is left out of every hash, so the rest of the sector must not depend
on them. Checked here without the ROMs:

  - the sector's records and tables are rl_mkflash.py's personas, in its order;
  - they sit at PSRAM base 0 with extent 0, push nothing, have no
    firmware table, and share their fill hashes;
  - on random images laid out like the real map, rl_mkflash.resident_map and
    solo_hashes give the five ROM personas the same entries with and without
    these, and these the same entries as each other.

  python3 tools/rl_ds_check.py [sector.hex]
"""
import os, random, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rl_mkflash as M

HERE = os.path.dirname(os.path.abspath(__file__))
NO_DATA = ('BB_BTS', 'OPL3', 'FB01')


def check_sector(path):
    sec, N = M.read_data_sector(path), len(M.PERSONAS)
    assert struct.unpack_from('<III', sec, 0) == (M.MAGIC, M.MANIFEST_VER, N)
    names = [bytes(sec[M.REC_OFF + i * M.REC_LEN:][:8]).rstrip(b'\0').decode() for i in range(N)]
    assert names == list(M.PERSONAS), names
    o = lambda a: a - M.MANIFEST_OFF
    for off, magic in ((o(M.RES_TBL_OFF), M.RES_TBL_MAGIC), (o(M.SOLO_TBL_OFF), M.SOLO_TBL_MAGIC),
                       (o(M.FWTAB_TBL_OFF), M.FWTAB_TBL_MAGIC)):
        m, _, n = struct.unpack_from('<III', sec, off)
        assert (m, n) == (magic, N), hex(off)
    assert struct.unpack_from('<II', sec, o(M.PUSH_TBL_OFF)) == (M.PUSH_TBL_MAGIC, N)
    ents = []
    for name in NO_DATA:
        i = names.index(name)
        r = struct.unpack_from('<IIII', sec, M.REC_OFF + i * M.REC_LEN + 16)
        assert r == ((1, M.FB01_ROM_OFF, M.FB01_ROM_SLOT, M.ROM1_WINDOW_HW) if name == 'FB01' else (0, 0, 0, 0)), name
        res = struct.unpack_from('<IIQQ', sec, o(M.RES_TBL_OFF) + 16 + 24 * i)
        assert res[:2] == (0, 0), (name, res)
        assert struct.unpack_from('<II', sec, o(M.FWTAB_TBL_OFF) + 16 + 8 * i) == (0, 0), name
        assert struct.unpack_from('<Q', sec, o(M.PUSH_TBL_OFF) + 8 + 8 * i)[0] == 0, name
        ents.append((res, struct.unpack_from('<Q', sec, o(M.SOLO_TBL_OFF) + 16 + 8 * i)[0]))
    assert ents[0] == ents[1] == ents[2], ents


def check_derivation():
    img = bytearray(random.Random(8).randbytes(0x40000 * 8))
    five = [('mt32', [(0x0000, 0x4000, 0), (0x8000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
            ('cm32l', [(0x0000, 0x4000, 0), (0x10000, 0x4000, 0x2000), (0x18000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
            ('sc55mk1', [(0x20000, 0x6000, 0), (0x30000, 0x1000, M.ROM1_WINDOW_HW)], M.SEL_REG_HW),
            ('sc55mk2', [(0x40000, 0x5000, 0), (0x50000, 0x1000, M.ROM1_WINDOW_HW), (0x58000, 0x200, M.ROMSM_WINDOW_HW)], M.SEL_REG_HW),
            ('gs2k', [(0x60000, 0x9000, 0)], M.SEL_HW_GS2K)]
    both = five + [(n, [], M.SEL_REG_HW) for n in NO_DATA]
    assert [p[0] for p in both] == list(M.PERSONAS)
    r5, r7 = M.resident_map(five, img), M.resident_map(both, img)
    s5, s7 = M.solo_hashes(five, r5, img), M.solo_hashes(both, r7, img)
    assert r7[:5] == r5 and s7[:5] == s5, "a persona without data changed another's entry"
    assert r7[5] == r7[6] == r7[7] and s7[5] == s7[6] == s7[7]


if __name__ == '__main__':
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, '..', 'build', 'v8-data-sector.hex')
    check_sector(path)
    check_derivation()
    print(f"rl_ds_check: {len(M.PERSONAS)} personas, BB_BTS, OPL3 and FB01 entries OK")
