#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""sc55mk1_mkmem.py — build the sim data images for the sc55mk1 card-top gate.

Outputs (into --out DIR):
  sdram_init.mem   2M x 32-bit words, the PSRAM preload for rl_sim_psram's
                   INIT_FILE ($readmemh): descrambled
                   wave ROM at halfword 0 + rom2 at halfword 0x180000
                   (right after the waves; sc55mk1_core ROM2_BASE_W).
                   (The midi-pack region is NOT included — the tb pushes the
                   selected piece over the real bulk-link pins.)
  midi_<p>.mem     the piece's midi.bin as one hex byte per line (for the tb's
                   bulk BFM); byte count printed on stdout.

Byte packing is what sim/psram/rl_sim_psram.sv reads: little-endian bytes
into 16-bit halfwords; 32-bit word w = {halfword(2w+1), halfword(2w)}, and
each of the two PSRAM chips takes one half. Unwritten = 0xFFFF.
"""
import argparse, os, sys, pathlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rl_roms import verify

AA = [2,0,3,4,1,9,13,10,18,17,6,15,11,16,8,5,12,7,14,19]
DD = [2,0,4,5,7,6,3,1]

def unscramble(src: bytes) -> bytes:
    out = bytearray(len(src))
    for i in range(len(src)):
        address = i & ~0xFFFFF
        for j in range(20):
            if i & (1 << j):
                address |= 1 << AA[j]
        s = src[address]
        d = 0
        for j in range(8):
            if s & (1 << DD[j]):
                d |= 1 << j
        out[i] = d
    return bytes(out)

# The pack image carries the short test pieces in the PSRAM image: slots at
# halfword 0x200000 + p*0x4000, one ref_data piece each, in autorun piece
# order. rl_mkflash.py strips this region from the release image, so the
# pieces never reach the card's flash. Piece 5 (suite, the long piece) is
# left out; the sims that play it push it themselves.
PACK_PIECES = ["chord", "multi", "bend", "filt", "poly"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--roms", default="../../roms/sc55-mk1")
    ap.add_argument("--ref",  default="../synth/ref_data")
    ap.add_argument("--piece", default="chord")
    ap.add_argument("--out",  default=".")
    ap.add_argument("--pack", action="store_true",
                    help="also write sdram_init_pack.mem (image + the five "
                         "short piece packs; the rl_mkflash.py --sc55mk1-sdram input)")
    a = ap.parse_args()
    roms = pathlib.Path(a.roms); ref = pathlib.Path(a.ref); out = pathlib.Path(a.out)

    hw = bytearray(b"\xff" * (8 << 20))          # 4M halfwords as bytes, LE

    def load(b: bytes, hw_base: int):
        hw[hw_base * 2 : hw_base * 2 + len(b)] = b

    for r in (1, 2, 3):
        raw = verify(roms / f"sc55mk1_waverom{r}.bin")
        load(unscramble(raw), (r - 1) * 0x80000)
    load(verify(roms / "sc55mk1_rom2.bin"), 0x180000)   # ROM2_BASE_W

    def write_mem(path):
        with open(path, "w") as f:
            for w in range(2 << 20):
                lo = hw[4*w]     | (hw[4*w+1] << 8)
                hi = hw[4*w+2]   | (hw[4*w+3] << 8)
                f.write(f"{(hi << 16) | lo:08x}\n")

    write_mem(out / "sdram_init.mem")

    if a.pack:
        for p, name in enumerate(PACK_PIECES):
            load((ref / name / "midi.bin").read_bytes(), 0x200000 + p * 0x4000)
        write_mem(out / "sdram_init_pack.mem")

    midi = (ref / a.piece / "midi.bin").read_bytes()
    with open(out / f"midi_{a.piece}.mem", "w") as f:
        for b in midi:
            f.write(f"{b:02x}\n")
    print(len(midi))

if __name__ == "__main__":
    main()
