#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""rl_mu50_sector.py: put the MU50 into a v8 data-sector file in place of the
sc55mk1 (record 2), from the MU50 ROMs alone.

The data sector (build/v8-data-sector.hex) holds offsets, lengths and hashes,
no ROM bytes; tools/rl_mkflash.py --data-sector builds the release UF2s from
it. A full ROM build needs every persona's ROMs; this changes only what the
MU50's ROMs determine, so the other records and their hashes stay as they
are:

  record 2       mu50: bitstream slot 0x3B0000, images (0x1B80000, 4 MB,
                 PSRAM hw 0: the waves) and (0x850000, 512 KB, PSRAM hw
                 0x200000: the program ROM), select 0xFFFF06 = 0x0010,
                 telemetry fmt 0x57
  RLPH[2]        push hash of its images (no resident map)
  RLRM           fmt 3; entry 2 base 0x080000 (the sc55mk1's), extent
                 0x2D0000 (with the MEG delay memory the card zeroes) with
                 bit 31 set (volatile: it overlaps others), hash_cold 0 (the
                 firmware does not cold-fill with a volatile persona
                 present), hash_warm = the base register alone
  RLSH[2]        solo fill: base register, waves, program ROM, base register
  RLFT[2]        0 (no firmware table)

  python3 tools/rl_mu50_sector.py --roms <mu50 dir> [--sector build/v8-data-sector.hex]
"""
import argparse
import os
import struct
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rl_mkflash as m


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--roms', required=True)
    ap.add_argument('--sector', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'build', 'v8-data-sector.hex'))
    a = ap.parse_args()
    sec = m.read_data_sector(a.sector)
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    if magic != m.MAGIC or ver != m.MANIFEST_VER or n != 8:
        sys.exit(f"{a.sector}: not a v8 eight-persona sector")
    w, pr = m.mu50_images(a.roms)
    imgs = [(m.MU50_UPPER_OFF, len(w), 0), (m.MU50_PROG_OFF, len(pr), m.MU50_PROG_HW)]
    blob = {m.MU50_UPPER_OFF: w, m.MU50_PROG_OFF: pr}
    # record 2
    r = m.REC_OFF + 2 * m.REC_LEN
    b = b'mu50'.ljust(8, b'\0') + struct.pack('<III', m.SC55MK1_BIT_OFF, 0, len(imgs))
    for i in range(4):
        off, ln, hw = imgs[i] if i < len(imgs) else (0, 0, 0)
        b += struct.pack('<III', off, ln, hw)
    b += struct.pack('<IHBB', m.SEL_REG_HW, m.SEL_LIVE, m.FMT_MU50, m.CODEC_STORED) + struct.pack('<I', 0)
    assert len(b) == m.REC_LEN
    sec[r:r + m.REC_LEN] = b
    # RLPH
    o = m.PUSH_TBL_OFF - m.MANIFEST_OFF
    struct.pack_into('<Q', sec, o + 8 + 2 * 8, m.push_hash([(hw, blob[off]) for off, ln, hw in imgs]))
    # RLRM: fmt 3, entry 2
    o = m.RES_TBL_OFF - m.MANIFEST_OFF
    struct.pack_into('<I', sec, o + 4, 3)
    base = m.MU50_PSRAM_BASE
    ext = (m.MU50_EXTENT_HW + m.BASE_UNIT_HW - 1) // m.BASE_UNIT_HW * m.BASE_UNIT_HW
    reg = (m.BASE_REG_HW, bytes([(base // m.BASE_UNIT_HW) & 0xFF, 0]))
    warm = m.push_hash([reg])
    struct.pack_into('<IIQQ', sec, o + 16 + 2 * 24, base, ext | 0x80000000, 0, warm)
    # RLSH
    o = m.SOLO_TBL_OFF - m.MANIFEST_OFF
    solo = m.push_hash([reg, (0, w), (m.MU50_PROG_HW, pr), reg])
    struct.pack_into('<Q', sec, o + 16 + 2 * 8, solo)
    # RLFT
    o = m.FWTAB_TBL_OFF - m.MANIFEST_OFF
    struct.pack_into('<II', sec, o + 16 + 2 * 8, 0, 0)
    # write back in the file's own format
    hdr = [l for l in open(a.sector) if l.startswith('#')]
    with open(a.sector, 'w') as f:
        f.writelines(hdr)
        for off in range(0, len(sec), 32):
            row = sec[off:off + 32]
            if row != b'\xFF' * 32:
                f.write(f'{off:03x}: {row.hex()}\n')
    print(f"mu50 in record 2: push {m.push_hash([(hw, blob[off]) for off, ln, hw in imgs]):#018x}, "
          f"base {base:#x} extent {ext:#x} (volatile), warm {warm:#018x}, solo {solo:#018x}")


if __name__ == '__main__':
    main()
