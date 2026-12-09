#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""gs2k_simmem.py: the GS2K sample pack as a PSRAM preload for the card sims.

The PSRAM models take one 32-bit word per line ($readmemh). Word w holds
pack halfwords 2w (low half) and 2w+1 (high half), so the two chips together
hold the pack from halfword 0, as the firmware pushes samples.bin at boot.

usage: gs2k_simmem.py samples.bin out.mem
"""
import struct
import sys


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__.strip().splitlines()[-1])
    data = open(sys.argv[1], 'rb').read()
    data += b'\0' * (-len(data) % 4)
    with open(sys.argv[2], 'w') as f:
        f.writelines('%08x\n' % w for (w,) in struct.iter_unpack('<I', data))
    print('%s: %d words' % (sys.argv[2], len(data) // 4))


if __name__ == '__main__':
    main()
