#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Generate the sc55mk2 PSRAM preload image for the card-level testbench.

sim/psram/rl_sim_psram.sv loads it with $readmemh: one 32-bit word per line,
word w holding halfword 2w in the low half and 2w+1 in the high half. Each of
the two PSRAM chips takes one half.

Contents match what rl_mkflash.py pushes to the card: descrambled waverom1
and waverom2 then rom2, contiguous from halfword 0, so the sim and the card
see the same bytes. Everything else is 0xFFFF, the background tb_sc55mk2.cpp's
model uses. On the card, unwritten PSRAM holds power-up contents; the
testbench's INITF parameter can load a garbage-filled image to test that.

  rl_mk2_simmem.py <romdir> <out.mem>
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rl_mkflash import mk2_images

WORDS = 2 * 1024 * 1024                    # 8 MB as 32-bit words

def main():
    romdir, out = sys.argv[1], sys.argv[2]
    mem = bytearray(b'\xFF' * (WORDS * 4))
    for hw, blob in mk2_images(romdir):
        off = hw * 2                       # halfword address -> byte offset
        mem[off:off + len(blob)] = blob
    with open(out, 'w') as f:
        f.write('\n'.join(
            f'{int.from_bytes(mem[i*4:i*4+4], "little"):08x}' for i in range(WORDS)))
        f.write('\n')
    print(f'wrote {out}: {WORDS:,} words')


if __name__ == '__main__':
    main()
