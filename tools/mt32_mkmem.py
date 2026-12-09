#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""mt32_mkmem.py — build the sim data images for the mt32 card-top gate.

Card PSRAM map (halfword addresses, as in rl_top_mt32 and rl_top_cm32l):
  0x000000  PCM ROM, bit-permuted (R5_SHUFFLE, see shuffle_hw). rl_mkflash.py
            copies this permuted image into flash, so the card's RP2040
            pushes the same layout.
  0x200000  event slots: 6 scenes x 0x8000 words; 4-word header
            {ev_count LE32, target LE32} + 8-byte events {tick LE32, byte, pad3}
The piece select is the rl_bulk_rx register 0xFFFF06, which the tb writes
over the bulk link. It is not part of this image.

Outputs (into --out DIR):
  sdram_init.mem  2M x 32-bit words, the PSRAM preload for rl_sim_psram's
                  INIT_FILE ($readmemh)
  ctl.mem         the control ROM as hex bytes (pushed over the bulk link to
                  the 0x700000 ctlrom window); byte count printed on stdout
  ctl_src.txt     provenance stamp: "<sha1> <resolved path>" for the image
                  ctl.mem was made from, written by the same run as ctl.mem.

The stamp catches a stale ctl.mem. ctl.mem is gitignored and make rebuilds it
only when it is missing or older than its prerequisite. Staging a second
control ROM over a first one can then leave the first ROM's bytes in place,
and the sim renders the wrong firmware against the right golden. `make
check-rom` in sim/mt32top and sim/cm32ltop fails on that mismatch, and the tb
prints the start of the ROM's sha1 (CTL_ID) in its RESULT line.

Scene list/order = pieces 0-5.
"""
import argparse, hashlib, os, pathlib, struct, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rl_roms import verify

SCENES = ['saw', 'sq_attack', 'pcm_oneshot', 'ring_ss', 'piano_chord', 'rev_room']
SCENE_TARGET = 19200
SLOT_WORDS = 0x8000
EV_BASE_HW = 0x200000

def shuffle_hw(lo: int, hi: int) -> int:
    # R5_SHUFFLE: {lo[7], hi[6], lo[6:0], hi[5:0], hi[7]}
    return (((lo >> 7) & 1) << 15) | (((hi >> 6) & 1) << 14) \
         | ((lo & 0x7F) << 7) | ((hi & 0x3F) << 1) | ((hi >> 7) & 1)

def evt_events(path):
    evs, t = [], 0
    for line in open(path):
        if line.startswith('#') or not line.strip():
            continue
        dt, hx = line.split()
        t += int(dt)
        for i in range(0, len(hx), 2):
            evs.append((t, int(hx[i:i+2], 16)))
    return evs

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--roms",   default="../../roms/mt32")
    ap.add_argument("--pcm-rom", default="MT32_PCM.ROM",
                    help="PCM ROM filename in --roms (cm32l: CM32L_PCM.ROM, 1 MB)")
    ap.add_argument("--ctl-rom", default="MT32_CONTROL.ROM",
                    help="control ROM filename in --roms (cm32l: CM32L_CONTROL.ROM)")
    ap.add_argument("--scenes", default="../scenes",
                    help="dir with the six .evt scenes (sim/scenes)")
    ap.add_argument("--out",    default=".")
    ap.add_argument("--ctl-only", action="store_true",
                    help="write ctl.mem + ctl_src.txt only; skip the PCM/scene "
                         "PSRAM image, which does not depend on the control ROM")
    a = ap.parse_args()
    roms = pathlib.Path(a.roms); scenes = pathlib.Path(a.scenes)
    out = pathlib.Path(a.out)

    # ------------------------------------------------------- control ROM
    # Done first and unconditionally: it is the only output --ctl-only keeps,
    # and the stamp must land with the bytes it describes.
    ctl_src = roms / a.ctl_rom
    ctl = verify(ctl_src)
    with open(out / "ctl.mem", "w") as f:
        for b in ctl:
            f.write(f"{b:02x}\n")
    (out / "ctl_src.txt").write_text(
        "%s %s\n" % (hashlib.sha1(ctl).hexdigest(), ctl_src.resolve()))
    # stdout is the byte count and NOTHING else -- the Makefiles redirect it
    # straight into ctl_bytes.txt.  Chatter goes to stderr.
    sys.stderr.write("mt32_mkmem: ctl.mem <- %s  sha1 %s  (%d bytes)\n"
                     % (ctl_src, hashlib.sha1(ctl).hexdigest(), len(ctl)))
    if a.ctl_only:
        print(len(ctl))
        return

    hw = bytearray(b"\xff" * (8 << 20))          # 4M halfwords as bytes, LE

    def put_hw(hw_addr: int, val: int):
        hw[hw_addr * 2]     = val & 0xFF
        hw[hw_addr * 2 + 1] = (val >> 8) & 0xFF

    # PCM ROM at halfword 0, permuted byte-pair -> halfword
    pcm = verify(roms / a.pcm_rom)
    for i in range(0, len(pcm), 2):
        put_hw(i >> 1, shuffle_hw(pcm[i], pcm[i + 1]))

    # event slots
    for p, name in enumerate(SCENES):
        evs = evt_events(scenes / f"{name}.evt")
        base = EV_BASE_HW + p * SLOT_WORDS
        put_hw(base + 0, len(evs) & 0xFFFF)
        put_hw(base + 1, len(evs) >> 16)
        put_hw(base + 2, SCENE_TARGET & 0xFFFF)
        put_hw(base + 3, SCENE_TARGET >> 16)
        for k, (tick, byt) in enumerate(evs):
            e = struct.pack("<IBxxx", tick, byt)
            for j in range(4):
                put_hw(base + 4 + k * 4 + j, e[2*j] | (e[2*j+1] << 8))

    with open(out / "sdram_init.mem", "w") as f:
        for w in range(2 << 20):
            lo = hw[4*w]   | (hw[4*w+1] << 8)
            hi = hw[4*w+2] | (hw[4*w+3] << 8)
            f.write(f"{(hi << 16) | lo:08x}\n")

    print(len(ctl))

if __name__ == "__main__":
    main()
