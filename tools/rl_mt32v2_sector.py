#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""rl_mt32v2_sector.py: make record 0 of a v8 data-sector file the MT-32 2.07
on the CM-32L's bitstream, from the MT-32 ROMs alone.

The MT-32 1.07 had its own bitstream (gen-1 board, 64 KB control ROM in two
halves). The 2.07 runs on the gen-2 board of rl_top_cm32l: a 128 KB control
ROM there is the MT-32 (banking of the upper 64 KB, the MT-32 reverb tables,
the VOLUME knob turned up after the sign-on). What changes in the sector:

  record 0       mt32: bitstream slot 0x1F0000 (the cm32l's), images
                 (0x730000, 512 KB, PSRAM hw 0: the permuted PCM, as before)
                 and (0x030000, 128 KB, hw 0x700000: the control ROM, in the
                 old mt32 bitstream slot), telemetry fmt 0x34 (the cm32l
                 bitstream's)
  RLPH[0]        push hash of its images
  RLRM[0]        base and extent as before; hash_warm = base register + the
                 control ROM push (hash_cold is never used with fmt 3)
  RLSH[0]        solo fill: base register, PCM, base register, control ROM

  python3 tools/rl_mt32v2_sector.py --roms <dir with MT32_PCM.ROM, MT32_CTRL_207.ROM>
"""
import argparse
import hashlib
import os
import struct
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rl_mkflash as m
from mt32_mkmem import shuffle_hw

CTL_SHA1 = '47b52adefedaec475c925e54340e37673c11707c'   # MT-32 v2.07 90-05-23
PCM_SHA1 = 'f6b1eebc4b2d200ec6d3d21d51325d5b48c60252'


def pcm_flash(pcm):
    """The PCM as the mt32 data slot stores it: halfwords permuted, LE."""
    out = bytearray(len(pcm))
    for i in range(0, len(pcm), 2):
        struct.pack_into('<H', out, i, shuffle_hw(pcm[i], pcm[i + 1]))
    return bytes(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--roms', required=True)
    ap.add_argument('--ctl', default='MT32_CTRL_207.ROM')
    ap.add_argument('--pcm', default='MT32_PCM.ROM')
    ap.add_argument('--sector', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'build', 'v8-data-sector.hex'))
    a = ap.parse_args()
    ctl = open(os.path.join(a.roms, a.ctl), 'rb').read()
    pcm = open(os.path.join(a.roms, a.pcm), 'rb').read()
    if hashlib.sha1(ctl).hexdigest() != CTL_SHA1:
        sys.exit(f"{a.ctl}: not the MT-32 v2.07 control ROM")
    if hashlib.sha1(pcm).hexdigest() != PCM_SHA1:
        sys.exit(f"{a.pcm}: not the MT-32 PCM ROM")
    sec = m.read_data_sector(a.sector)
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    if magic != m.MAGIC or ver != m.MANIFEST_VER or n != 8:
        sys.exit(f"{a.sector}: not a v8 eight-persona sector")
    pf = pcm_flash(pcm)
    imgs = [(m.MT32_DATA_OFF, len(pf), 0), (m.MT32_CTL_OFF, len(ctl), m.CTL_WINDOW_HW)]
    blob = {m.MT32_DATA_OFF: pf, m.MT32_CTL_OFF: ctl}
    # the stored PCM image must be the one the record had (same place, same length)
    r = m.REC_OFF
    old = struct.unpack_from('<III', sec, r + 20)
    if old != (m.MT32_DATA_OFF, len(pf), 0):
        sys.exit(f"record 0 image 0 is {old}, not the PCM at {m.MT32_DATA_OFF:#x}")
    b = b'mt32'.ljust(8, b'\0') + struct.pack('<III', m.CM32L_BIT_OFF, 0, len(imgs))
    for i in range(4):
        off, ln, hw = imgs[i] if i < len(imgs) else (0, 0, 0)
        b += struct.pack('<III', off, ln, hw)
    b += struct.pack('<IHBB', m.SEL_REG_HW, m.SEL_LIVE, m.FMT_CM32L, m.CODEC_STORED) + struct.pack('<I', 0)
    assert len(b) == m.REC_LEN
    sec[r:r + m.REC_LEN] = b
    # RLPH
    o = m.PUSH_TBL_OFF - m.MANIFEST_OFF
    push = m.push_hash([(hw, blob[off]) for off, ln, hw in imgs])
    struct.pack_into('<Q', sec, o + 8, push)
    # RLRM entry 0: keep base/extent/cold, new warm
    o = m.RES_TBL_OFF - m.MANIFEST_OFF
    base, ext, cold, _ = struct.unpack_from('<IIQQ', sec, o + 16)
    reg = (m.BASE_REG_HW, bytes([(base // m.BASE_UNIT_HW) & 0xFF, 0]))
    warm = m.push_hash([reg, (m.CTL_WINDOW_HW, ctl)])
    struct.pack_into('<IIQQ', sec, o + 16, base, ext, cold, warm)
    # RLSH
    o = m.SOLO_TBL_OFF - m.MANIFEST_OFF
    solo = m.push_hash([reg, (0, pf), reg, (m.CTL_WINDOW_HW, ctl)])
    struct.pack_into('<Q', sec, o + 16, solo)
    hdr = [l for l in open(a.sector) if l.startswith('#')]
    with open(a.sector, 'w') as f:
        f.writelines(hdr)
        for off in range(0, len(sec), 32):
            row = sec[off:off + 32]
            if row != b'\xFF' * 32:
                f.write(f'{off:03x}: {row.hex()}\n')
    print(f"mt32 2.07 in record 0: push {push:#018x}, warm {warm:#018x}, solo {solo:#018x}")


if __name__ == '__main__':
    main()
