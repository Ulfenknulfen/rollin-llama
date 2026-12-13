#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Intel HEX (the BeepBlaster firmware) -> 16-bit word image for $readmemh.

Writes 16384 words (the ATmega328P's 32 KB flash), unused words 0xFFFF:

  python3 tools/bb_hex2mem.py hdl/bb/firmware/BeepBlaster.hex hdl/bb/bb_fw.mem
"""
import sys
def load(path):
    mem = bytearray(b'\xFF' * 32768); base = 0
    for ln in open(path):
        ln = ln.strip()
        if not ln.startswith(':'): continue
        b = bytes.fromhex(ln[1:]); n, a, t = b[0], (b[1] << 8) | b[2], b[3]
        if (sum(b) & 0xFF) != 0: sys.exit(f"{path}: checksum error")
        if t == 0: mem[base + a: base + a + n] = b[4:4 + n]
        elif t == 2: base = ((b[4] << 8) | b[5]) << 4
        elif t == 4: base = ((b[4] << 8) | b[5]) << 16
        elif t == 1: break
    return mem
if __name__ == '__main__':
    m = load(sys.argv[1])
    with open(sys.argv[2], 'w') as f:
        for i in range(0, 32768, 2):
            f.write(f"{m[i] | (m[i + 1] << 8):04x}\n")
