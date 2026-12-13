#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_ds_v6.py: turn the manifest-v5 data sector (five personas) into the v6
one (seven: + bblaster, bbtable) WITHOUT the ROMs.

The data sector (build/v8-data-sector.hex) is what tools/rl_mkflash.py
--data-sector builds the release UF2s from; `make release` rewrites it from
the canonical ROMs. Adding the BeepBlaster personas changes it, and every
value it needs can be had from the v5 sector alone:

  - the five old records and their RLPH, RLSH and RLFT entries stay as they
    are; so does their RLRM entry, because bblaster and bbtable add nothing
    to the cold fill (no PSRAM data: rl_mkflash.py resident_map, persona.c);
  - bblaster and bbtable push nothing (RLPH 0, RLFT none), sit at PSRAM base
    0 with extent 0, and their warm and solo fills are base writes only;
  - their cold-fill hash is the hash of the old fill followed by one base
    write. The fill's own hash is not stored, but gs2k's cold hash is that
    fill followed by gs2k's base write (gs2k has no BRAM image), and the
    push hash steps h = rotl(h, 1) ^ term, so one step can be undone:
    h_fill = rotr(hash_cold(gs2k) ^ term(base write, seq), 1), with seq the
    fill's length in halfwords. The length follows from the records.

  python3 tools/rl_ds_v6.py build/v8-data-sector.hex [out]   (default: in place)
  python3 tools/rl_ds_v6.py --selftest     checks the derivation against
                                           rl_mkflash.resident_map on random data
"""
import os, random, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rl_mkflash as M

M64 = (1 << 64) - 1
rotl = lambda h: ((h << 1) | (h >> 63)) & M64
rotr = lambda h: ((h >> 1) | ((h & 1) << 63)) & M64


def term(addr, lo, hi, seq):
    return (((addr << 16) | (hi << 8) | lo) + seq) & M64


def reg_term(base_hw, seq):
    """The term of one base-register write (rl_mkflash.resident_map's reg())."""
    return term(M.BASE_REG_HW, (base_hw // M.BASE_UNIT_HW) & 0xFF, 0, seq)


def fill_len(records, bases):
    """Halfwords the cold fill sends: per persona with PSRAM data its base write
    and its PSRAM images, an image already sent (same flash bytes to the same
    physical address) only once."""
    n, sent = 0, set()
    for name, imgs in records:
        ps = [(o, ln, hw) for o, ln, hw in imgs if hw < M.BRAM_WINDOW_HW]
        if not ps:
            continue
        n += 1
        for o, ln, hw in ps:
            key = (o, ln, (bases[name] + hw) % M.PSRAM_HW)
            if key not in sent:
                sent.add(key); n += ln // 2
    return n


def bb_hashes(records, bases, gs2k_cold, gs2k_base):
    """(hash_cold, hash_warm, hash_solo) of a persona with no data at base 0."""
    s = fill_len(records, bases) & 0xFFFF
    h_fill = rotr(gs2k_cold ^ reg_term(gs2k_base, s))
    cold = rotl(h_fill) ^ reg_term(0, s)
    warm = reg_term(0, 0)                           # h = rotl(0) ^ term
    solo = rotl(warm) ^ reg_term(0, 1)
    return cold, warm, solo


def records_of(sec):
    n = struct.unpack_from('<I', sec, 8)[0]
    out = []
    for i in range(n):
        r = M.REC_OFF + i * M.REC_LEN
        name = bytes(sec[r:r + 8]).rstrip(b'\0').decode()
        k = struct.unpack_from('<I', sec, r + 16)[0]
        imgs = [struct.unpack_from('<III', sec, r + 20 + 12 * j) for j in range(k)]
        out.append((name, imgs))
    return out


def convert(src, dst):
    sec = M.read_data_sector(src)
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    if magic != M.MAGIC or ver != 5 or n != 5:
        sys.exit(f"{src}: not a manifest v5 five-persona data sector")
    recs = records_of(sec)
    res = [struct.unpack_from('<IIQQ', sec, 0x400 + 16 + 24 * i) for i in range(5)]
    bases = {name: res[i][0] for i, (name, _) in enumerate(recs)}
    push = [struct.unpack_from('<Q', sec, 0x200 + 8 + 8 * i)[0] for i in range(5)]
    solo = [struct.unpack_from('<Q', sec, 0x500 + 16 + 8 * i)[0] for i in range(5)]
    ftab = [struct.unpack_from('<II', sec, 0x600 + 16 + 8 * i) for i in range(5)]
    gi = [name for name, _ in recs].index('gs2k')
    cold, warm, solo_bb = bb_hashes(recs, bases, res[gi][2], res[gi][0])

    out = bytearray(b'\xFF' * 0x1000)
    out[0:12] = struct.pack('<III', M.MAGIC, 6, 7)
    out[12:12 + 5 * 80] = sec[12:12 + 5 * 80]
    for i, (name, selv) in enumerate((('bblaster', M.SEL_BBLASTER), ('bbtable', M.SEL_BBTABLE))):
        b = name.encode().ljust(8, b'\0') + struct.pack('<III', M.BB_BIT_OFF, 0, 0) + b'\0' * 48
        b += struct.pack('<IHBB', M.SEL_REG_HW, selv, M.FMT_BB, M.CODEC_STORED) + struct.pack('<I', 0)
        assert len(b) == 80
        out[12 + (5 + i) * 80:12 + (6 + i) * 80] = b
    v = M.VER_BLK_OFF - M.MANIFEST_OFF
    out[v:v + 0x58] = b'\xFF' * 0x58                 # cleared, as data_sector_of leaves it
    rt = struct.pack('<IIII', M.RES_TBL_MAGIC, M.RES_TBL_FMT, 7, 0)
    for e in res: rt += struct.pack('<IIQQ', *e)
    for _ in range(2): rt += struct.pack('<IIQQ', 0, 0, cold, warm)
    out[0x400:0x400 + len(rt)] = rt
    st = struct.pack('<IIII', M.SOLO_TBL_MAGIC, 1, 7, 0) + b''.join(struct.pack('<Q', h) for h in solo + [solo_bb] * 2)
    out[0x500:0x500 + len(st)] = st
    ft = struct.pack('<IIII', M.FWTAB_TBL_MAGIC, 1, 7, 0) + b''.join(struct.pack('<II', *e) for e in ftab + [(0, 0)] * 2)
    out[0x600:0x600 + len(ft)] = ft
    pt = struct.pack('<II', M.PUSH_TBL_MAGIC, 7) + b''.join(struct.pack('<Q', h) for h in push + [0, 0])
    out[M.PUSH_TBL_OFF - M.MANIFEST_OFF:M.PUSH_TBL_OFF - M.MANIFEST_OFF + len(pt)] = pt
    # write in data-sector text form (rl_mkflash.write_data_sector's layout)
    class _Img(bytearray):
        pass
    img = bytearray(b'\xFF' * (M.MANIFEST_OFF + 0x1000))
    img[M.MANIFEST_OFF:] = out
    M.write_data_sector(dst, img)
    print(f"bblaster/bbtable: cold {cold:016x} warm {warm:016x} solo {solo_bb:016x}")


def selftest():
    """The derivation against rl_mkflash.resident_map / solo_hashes on random
    images laid out like the real map (CM-32L sharing the MT-32 PCM half)."""
    rnd = random.Random(7)
    img = bytearray(rnd.randbytes(0x40000 * 8))
    def im(o, ln, hw): return (o, ln, hw)
    five = [('mt32', [im(0x0000, 0x4000, 0), im(0x8000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
            ('cm32l', [im(0x0000, 0x4000, 0), im(0x10000, 0x4000, 0x2000), im(0x18000, 0x800, M.CTL_WINDOW_HW)], M.SEL_REG_HW),
            ('sc55mk1', [im(0x20000, 0x6000, 0), im(0x30000, 0x1000, M.ROM1_WINDOW_HW)], M.SEL_REG_HW),
            ('sc55mk2', [im(0x40000, 0x5000, 0), im(0x50000, 0x1000, M.ROM1_WINDOW_HW), im(0x58000, 0x200, M.ROMSM_WINDOW_HW)], M.SEL_REG_HW),
            ('gs2k', [im(0x60000, 0x9000, 0)], M.SEL_HW_GS2K)]
    seven = five + [('bblaster', [], M.SEL_REG_HW), ('bbtable', [], M.SEL_REG_HW)]
    r5, r7 = M.resident_map(five, img), M.resident_map(seven, img)
    assert r5 == r7[:5], "the BeepBlaster records changed an old persona's entry"
    s7 = M.solo_hashes(seven, r7, img)
    assert s7[:5] == M.solo_hashes(five, r5, img)
    recs = [(n, i) for n, i, _ in five]
    bases = {n: r5[k][0] for k, (n, _) in enumerate(recs)}
    cold, warm, solo = bb_hashes(recs, bases, r5[4][2], r5[4][0])
    assert (r7[5][0], r7[5][1], r7[5][2], r7[5][3]) == (0, 0, cold, warm), (r7[5], cold, warm)
    assert r7[6] == r7[5] and s7[5] == s7[6] == solo, (s7[5:], solo)
    print("selftest: derived bblaster/bbtable hashes match rl_mkflash, old entries unchanged")


if __name__ == '__main__':
    if sys.argv[1:] == ['--selftest']:
        selftest()
    else:
        convert(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else sys.argv[1])
