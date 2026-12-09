#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_mid2pack.py — Standard MIDI File -> SC-55 MIDI pack (midi.bin / .mem).

Builds the recorded-pack format the SC-55 replayers consume:
8-byte records {step:u32 LE, byte:u8, pad[3]}, one record per wire byte,
steps monotonic. Both personas use the SAME step rate:

  mk1 (midi_replayer.sv):     a byte is due once the H8 retire count
      reaches its step. The H8 charges 12 cycles per retire at a 20.000 MHz
      virtual clock  ->  20e6 / 12 / 1000 = 5000/3 steps per ms.
  mk2 (midi_replayer_smc.sv): a byte is due once sm_cycles >= 60*step. The
      SM runs 5 sm-cycles per H8 cycle -> 20e6 * 5 / 60 / 1000 = the same
      5000/3 steps per ms.

So one pack rate serves both; only the container differs (mk1 pieces stage
midi.bin binaries, the mk2 sim stages a .mem with one hex byte per line of
the same records — pass --mem).

The synth firmware must finish booting before it reads song bytes: the mk1
asserts MIDI-ready ~4108 ms after release, the mk2 ~44.8 ms. A GS reset is
prepended at step 0 by default (safe — the UART fifo buffers it until the
firmware reads), and song events are shifted by --offset-ms (default
15000 ms, matching the recorded reference packs' ~14.4 s lead).

usage: rl_mid2pack.py in.mid out.bin [--mem out.mem] [--offset-ms N]
                      [--no-gs-reset] [--until-ms N] [--stats]
"""
import argparse
import struct
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mid2sched import parse_smf, track_events  # noqa: E402

STEPS_PER_MS = 5000.0 / 3.0
GS_RESET = bytes.fromhex("F04110421240007F0041F7")


def smf_to_msgs(path, until_ms=None):
    """[(ms, bytes), ...] merged across tracks, tempo map applied."""
    with open(path, "rb") as f:
        d = f.read()
    _fmt, div, tracks = parse_smf(d)
    evs = []
    for tno, tr in enumerate(tracks):
        for k, (tick, kind, pl) in enumerate(track_events(tr)):
            evs.append((tick, tno, k, kind, pl))
    evs.sort(key=lambda e: (e[0], e[1], e[2]))

    out, tempo, last_tick, last_us = [], 500000, 0, 0.0
    for tick, _tno, _k, kind, data in evs:
        last_us += (tick - last_tick) * tempo / div
        last_tick = tick
        if kind == "tempo":
            tempo = data
        elif kind == "msg":
            ms = last_us / 1000.0
            if until_ms is not None and ms > until_ms:
                break
            out.append((ms, data))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("mid")
    ap.add_argument("out", help="output midi.bin")
    ap.add_argument("--mem", help="also write a .mem (one hex byte per line)")
    ap.add_argument("--offset-ms", type=float, default=15000.0,
                    help="shift song events this far in (default 15000)")
    ap.add_argument("--no-gs-reset", action="store_true",
                    help="do not prepend the GS reset SysEx at step 0")
    ap.add_argument("--until-ms", type=float, default=None,
                    help="drop events past this song time")
    ap.add_argument("--stats", action="store_true")
    args = ap.parse_args()

    msgs = smf_to_msgs(args.mid, args.until_ms)

    recs = []
    if not args.no_gs_reset:
        recs.extend((0, b) for b in GS_RESET)
    for ms, data in msgs:
        step = round((ms + args.offset_ms) * STEPS_PER_MS)
        recs.extend((step, b) for b in data)

    blob = b"".join(struct.pack("<IB3x", step, b) for step, b in recs)
    with open(args.out, "wb") as f:
        f.write(blob)
    if args.mem:
        with open(args.mem, "w") as f:
            f.writelines(f"{b:02x}\n" for b in blob)

    if args.stats:
        span = (msgs[-1][0] - msgs[0][0]) / 1000.0 if msgs else 0.0
        print(f"{len(msgs)} messages, {len(recs)} records "
              f"({len(blob)} bytes), song span {span:.1f} s, "
              f"last step {recs[-1][0]}" if recs else "empty pack")


if __name__ == "__main__":
    main()
