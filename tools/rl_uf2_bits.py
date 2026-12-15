#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_uf2_bits.py: take the bitstreams out of a release UF2.

A release UF2 (rl_mkflash.py --uf2-release or --uf2-full) carries the
manifest sector and every bitstream slot. This writes each bitstream the
manifest names, as raw configuration bytes, to <outdir>/<name>_card.bin,
which rl_mkflash.py takes in place of a .bit (--<name>-bit). Personas that
share a bitstream (BB_BTS, BB_Beep, OPL3) give one file, bb_card.bin. Useful to
build an image with a changed firmware or one new bitstream without
rebuilding the others in Vivado.

  python3 tools/rl_uf2_bits.py rollin-llama-v1.1.6.uf2 build/card/uf2-bits
"""
import os, struct, sys

def flash_of(path):
    img = {}
    d = open(path, 'rb').read()
    for o in range(0, len(d), 512):
        b = d[o:o + 512]
        m0, m1, flags, addr, n = struct.unpack_from('<IIIII', b, 0)
        if m0 != 0x0A324655 or m1 != 0x9E5D5157:
            sys.exit(f"{path}: block {o // 512} is not a UF2 block")
        img[addr - 0x10000000] = b[32:32 + n]
    return img

def read(img, off, n):
    out = bytearray()
    for a in range(off & ~0xFF, off + n, 256):
        blk = img.get(a)
        if blk is None:
            sys.exit(f"flash 0x{a:06X} is not in the UF2")
        out += blk
    s = off - (off & ~0xFF)
    return bytes(out[s:s + n])

def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    img = flash_of(sys.argv[1])
    man = read(img, 0x020000, 12)
    magic, ver, n = struct.unpack('<III', man)
    if magic != 0x4C464C52:
        sys.exit("no manifest in the UF2")
    os.makedirs(sys.argv[2], exist_ok=True)
    done = set()
    for i in range(n):
        r = read(img, 0x020000 + 12 + 80 * i, 80)
        name = r[:8].rstrip(b'\0').decode()
        off, ln = struct.unpack_from('<II', r, 8)
        key = 'bb' if name in ('BB_Beep', 'BB_BTS', 'OPL3') else name
        if (off, ln) in done:
            continue
        done.add((off, ln))
        p = os.path.join(sys.argv[2], f'{key}_card.bin')
        open(p, 'wb').write(read(img, off, ln))
        print(f"{name:9s} @0x{off:06X} {ln:>9,} bytes -> {p}")

if __name__ == '__main__':
    main()
