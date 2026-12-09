#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_stage_roms.py — derive the ROM-staged build inputs from roms/.

Produces the three ROM-derived files every consumer (sim Makefiles, the
Vivado TCLs) stages by copy, so a fresh checkout needs only the raw dumps:

  build/data/sc55mk1/rom1.hex    hex byte per line of sc55-mk1's 32 KB CPU
                                 ROM1 (sc55mk1_rom1.bin) — $readmemh format
  build/data/sc55mk2/rom1.hex    same, from sc55mk2_rom1.bin (v1.01)
  build/data/sc55mk2/rom_sm.mem  1024 x 32-bit LE words of sc55mk2_rom_sm.bin
                                 (the soft M37450's 4 KB ROM; .mem because
                                 XPM_MEMORY refuses any other extension)

Every input is verified against the reference-dump table (rl_roms.py); a
mismatch warns loudly but still stages.

usage: rl_stage_roms.py [--roms roms] [--out build/data]
"""
import argparse
import os
import pathlib
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rl_roms import verify  # noqa: E402


def hexdump_bytes(src: pathlib.Path, dst: pathlib.Path, want_len: int):
    b = verify(src)
    if len(b) != want_len:
        sys.exit(f"{src}: {len(b)} bytes, expected {want_len}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    with open(dst, "w") as f:
        f.writelines(f"{x:02x}\n" for x in b)
    print(f"{dst}  ({len(b)} bytes)")


def words_le32(src: pathlib.Path, dst: pathlib.Path, want_len: int):
    b = verify(src)
    if len(b) != want_len:
        sys.exit(f"{src}: {len(b)} bytes, expected {want_len}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    with open(dst, "w") as f:
        f.writelines(f"{int.from_bytes(b[i:i+4], 'little'):08x}\n"
                     for i in range(0, len(b), 4))
    print(f"{dst}  ({len(b) // 4} words)")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--roms", default="roms", help="ROM root (default roms/)")
    ap.add_argument("--out", default="build/data",
                    help="output root (default build/data/)")
    a = ap.parse_args()
    roms, out = pathlib.Path(a.roms), pathlib.Path(a.out)

    hexdump_bytes(roms / "sc55-mk1" / "sc55mk1_rom1.bin",
                  out / "sc55mk1" / "rom1.hex", 32768)
    hexdump_bytes(roms / "sc55-mk2" / "sc55mk2_rom1.bin",
                  out / "sc55mk2" / "rom1.hex", 32768)
    words_le32(roms / "sc55-mk2" / "sc55mk2_rom_sm.bin",
               out / "sc55mk2" / "rom_sm.mem", 4096)


if __name__ == "__main__":
    main()
