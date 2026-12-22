#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""rl_jv880_sector.py: put the JV-880 into a v8 data-sector file in place of the
sc55mk1 (record 2), from the JV-880 ROMs alone.

The data sector (build/v8-data-sector.hex) holds offsets, lengths and hashes,
no ROM bytes; tools/rl_mkflash.py --data-sector builds the release UF2s from
it. A full ROM build needs every persona's ROMs; this changes only what the
JV-880's ROMs determine, so the other records and their hashes stay as they
are:

  record 2       jv880: bitstream slot 0x3B0000, images (0x1B80000, 4.25 MB,
                 PSRAM hw 0) and (0x850000, 32 KB, rom1 window 0x700000),
                 select 0xFFFF06 = 0x0010, telemetry fmt 0x56
  RLPH[2]        push hash of its images (no resident map)
  RLRM           fmt 3; entry 2 base 0x080000 (the sc55mk1's), extent with
                 bit 31 set (volatile: it overlaps the sc55mk2's first 1 MB),
                 hash_cold 0 (the firmware does not cold-fill with a volatile
                 persona present), hash_warm = base register + rom1
  RLSH[2]        solo fill: base register, PSRAM image, base register, rom1
  RLFT[2]        0 (no firmware table)

  python3 tools/rl_jv880_sector.py --roms <jv880 dir> [--sector build/v8-data-sector.hex]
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
    ps, r1 = m.jv880_images(a.roms)
    imgs = [(m.JV880_UPPER_OFF, len(ps), 0), (m.JV880_ROM1_OFF, len(r1), m.ROM1_WINDOW_HW)]
    blob = {m.JV880_UPPER_OFF: ps, m.JV880_ROM1_OFF: r1}
    # record 2
    r = m.REC_OFF + 2 * m.REC_LEN
    b = b'jv880'.ljust(8, b'\0') + struct.pack('<III', m.SC55MK1_BIT_OFF, 0, len(imgs))
    for i in range(4):
        off, ln, hw = imgs[i] if i < len(imgs) else (0, 0, 0)
        b += struct.pack('<III', off, ln, hw)
    b += struct.pack('<IHBB', m.SEL_REG_HW, m.SEL_LIVE, m.FMT_JV880, m.CODEC_STORED) + struct.pack('<I', 0)
    assert len(b) == m.REC_LEN
    sec[r:r + m.REC_LEN] = b
    # RLPH
    o = m.PUSH_TBL_OFF - m.MANIFEST_OFF
    struct.pack_into('<Q', sec, o + 8 + 2 * 8, m.push_hash([(hw, blob[off]) for off, ln, hw in imgs]))
    # RLRM: fmt 3, entry 2
    o = m.RES_TBL_OFF - m.MANIFEST_OFF
    struct.pack_into('<I', sec, o + 4, 3)
    base = m.JV880_PSRAM_BASE
    ext = (len(ps) // 2 + m.BASE_UNIT_HW - 1) // m.BASE_UNIT_HW * m.BASE_UNIT_HW
    reg = (m.BASE_REG_HW, bytes([(base // m.BASE_UNIT_HW) & 0xFF, 0]))
    warm = m.push_hash([reg, (m.ROM1_WINDOW_HW, r1)])
    struct.pack_into('<IIQQ', sec, o + 16 + 2 * 24, base, ext | 0x80000000, 0, warm)
    # RLSH
    o = m.SOLO_TBL_OFF - m.MANIFEST_OFF
    solo = m.push_hash([reg, (0, ps), reg, (m.ROM1_WINDOW_HW, r1)])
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
    print(f"jv880 in record 2: push {m.push_hash([(hw, blob[off]) for off, ln, hw in imgs]):#018x}, "
          f"base {base:#x} extent {ext:#x} (volatile), warm {warm:#018x}, solo {solo:#018x}")


if __name__ == '__main__':
    main()
