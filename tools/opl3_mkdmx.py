#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Write build/opl3-dmxopl.bin: the OPL3 persona's second instrument bank,
DMXOPL, as the flash block the firmware reads in place (core/opl3_dmx.c).

The OPL3 plays with the Windows 9x SB16 FM driver's timbres by default
(core/opl3_ctl.c, opl3_bank.h, in the firmware). DMXOPL
(https://github.com/sneakernets/DMXOPL, MIT License, the notice travels in
the block) is the switchable alternative. It does not fit the 128 KB
firmware slot next to the default, so it lives in flash at 0xF30000
(core/flash_layout.h RL_FLASH_OPL3_DMX_OFF), placed by tools/rl_mkflash.py
in every release UF2.

The block, little-endian:

  0x00  u32 magic 'RLDX'      0x04  u32 format (1)
  0x08  u32 instruments (175) 0x0C  u32 payload bytes
  0x10  u32 CRC-32 (zlib) of the payload
  0x14  12 bytes zero
  0x20  payload:
        u16 OPL3_SEMI[12]   F-number x 64 of MIDI notes 0..11 at 48 kHz
        u16 OPL3_FRAC[32]   2^15 x 2^(f / 384), f = 0..31
        u8  OPL3_ATT[128]   attenuation, 0.75 dB steps, of a MIDI level x
                            (40 log10(x / 127) dB)
        u8  bank[175][25]   GENMIDI.op2's 36-byte records packed:
                [0]    flags: bit 0 fixed pitch (the note is [2]), bit 2 double voice
                [1]    fine tune of the second voice: (x / 2 - 64) 1/32 semitones
                [2]    fixed note
                [3:13] voice 1, [14:24] voice 2, each:
                       [0] modulator 0x20   [1] 0x60   [2] 0x80   [3] 0x40 (KSL | level)
                       [4] carrier 0x20     [5] 0x60   [6] 0x80   [7] 0x40 (KSL | level)
                       [8] waveforms: modulator 0xE0 in bits 2:0, carrier in bits 6:4
                       [9] feedback / connection (0xC0 bits 3:0)
                       [10] note offset (signed semitones)
  then  the DMXOPL source line and its MIT License notice, ASCII, NUL-ended

The pitch tables: fnum x 4 = (SEMI[s] * FRAC[f] + 2^18) >> 19 at block 0
for pitch p = 32 s + f in 1/32 semitones; the firmware shifts that by the
octave and down into 10 bits, the block counting the shifts.

    tools/opl3_mkdmx.py <GENMIDI.op2> [--out build/opl3-dmxopl.bin]
"""
import argparse, hashlib, math, os, struct, sys, zlib

N_INSTR = 175
REC = 36
PREC = 25
FS = 48000.0
MAGIC = 0x58444C52           # 'RLDX'
FORMAT = 1
HDR = 0x20
SLOT = 0x2000                # 8 KB at 0xF30000

MIT = """MIT License

Copyright (c) 2017

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('op2')
    ap.add_argument('--out', default=os.path.join(os.path.dirname(__file__), '..', 'build', 'opl3-dmxopl.bin'))
    a = ap.parse_args()
    b = open(a.op2, 'rb').read()
    if b[:8] != b'#OPL_II#' or len(b) < 8 + N_INSTR * (REC + 32):
        sys.exit(f'{a.op2}: not a GENMIDI.op2 file')
    recs = [b[8 + i * REC: 8 + (i + 1) * REC] for i in range(N_INSTR)]
    names = [b[8 + N_INSTR * REC + i * 32: 8 + N_INSTR * REC + (i + 1) * 32].split(b'\0')[0].decode('latin-1')
             for i in range(N_INSTR)]
    sha1 = hashlib.sha1(b).hexdigest()

    packed = []
    for r in recs:
        flags = r[0] | (r[1] << 8)
        assert flags & ~0x7 == 0, flags
        out = [flags & 0xFF, r[2], r[3]]
        for v in (r[4:20], r[20:36]):
            off = v[14] | (v[15] << 8)
            off = off - 65536 if off >= 32768 else off
            assert -128 <= off <= 127 and v[3] < 8 and v[10] < 8 and v[6] < 16
            out += [v[0], v[1], v[2], (v[4] & 0xC0) | (v[5] & 0x3F),
                    v[7], v[8], v[9], (v[11] & 0xC0) | (v[12] & 0x3F),
                    v[3] | (v[10] << 4), v[6], off & 0xFF]
        assert len(out) == PREC
        packed.append(out)

    semi = [round(440.0 * 2 ** ((s - 69) / 12.0) * 2 ** 20 / FS * 64) for s in range(12)]
    frac = [round(2 ** (f / 384.0) * 32768) for f in range(32)]
    assert max(semi) * max(frac) < 2 ** 32
    for k in range(384):        # the product against the exact value
        exact = 440.0 * 2 ** ((k / 32.0 - 69) / 12.0) * 2 ** 20 / FS * 4
        got = (semi[k // 32] * frac[k % 32] + (1 << 18)) >> 19
        assert abs(got - exact) <= 0.75, (k, got, exact)
    att = [63 * 4]
    for x in range(1, 128):
        att.append(round(-40 * math.log10(x / 127.0) / 0.75))

    payload = struct.pack('<12H', *semi) + struct.pack('<32H', *frac) + bytes(att) \
            + b''.join(bytes(r) for r in packed)
    hdr = struct.pack('<5I', MAGIC, FORMAT, N_INSTR, len(payload), zlib.crc32(payload)) + bytes(12)
    notice = (f'DMXOPL, GENMIDI.op2 sha1 {sha1}, https://github.com/sneakernets/DMXOPL\n\n'
              + MIT + '\n').encode('ascii') + b'\0'
    blob = hdr + payload + notice
    assert len(hdr) == HDR and len(blob) <= SLOT
    open(a.out, 'wb').write(blob)
    print(f'{a.out}: {N_INSTR} instruments from {a.op2} (sha1 {sha1}), {len(blob)} bytes')


if __name__ == '__main__':
    main()
