#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Follow a WAV that a running simulation is still writing and compare it frame
for frame against a finished reference WAV (same stimulus, e.g. the gate-level
netlist against the RTL). Reports progress, stops at the first mismatch (and
can kill the simulation), or at --frames matching frames / when the sim exits.

    wavcmp_live.py ref.wav growing.wav [--kill PATTERN] [--frames N] [--idle-s 900]
"""
import argparse, os, struct, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument('ref'); ap.add_argument('dut')
ap.add_argument('--kill', help='pkill -f PATTERN on the first mismatch')
ap.add_argument('--frames', type=int, default=0, help='stop after this many matching frames')
ap.add_argument('--idle-s', type=int, default=900, help='give up when the file stops growing for this long')
a = ap.parse_args()

ref = open(a.ref, 'rb').read()[44:]
while not os.path.exists(a.dut):
    time.sleep(5)
pos, last_grow, last_report = 0, time.time(), 0
with open(a.dut, 'rb') as f:
    while True:
        f.seek(44 + pos)
        chunk = f.read()
        chunk = chunk[:len(chunk) // 4 * 4]
        if chunk:
            last_grow = time.time()
            want = ref[pos:pos + len(chunk)]
            if len(want) < len(chunk):
                print(f"reference exhausted at frame {len(ref)//4}; all {pos//4 + len(want)//4} compared frames match", flush=True)
                sys.exit(0)
            if chunk != want:
                i = next(k for k in range(0, len(chunk), 4) if chunk[k:k+4] != want[k:k+4])
                fr = (pos + i) // 4
                g = struct.unpack('<hh', chunk[i:i+4]); w = struct.unpack('<hh', want[i:i+4])
                print(f"MISMATCH at frame {fr} ({fr/33103:.3f} s): got L/R {g}, want {w}", flush=True)
                if a.kill:
                    subprocess.run(['pkill', '-f', a.kill]); print(f"killed: {a.kill}", flush=True)
                sys.exit(1)
            pos += len(chunk)
            if pos // 4 - last_report >= 3310:          # every ~0.1 s of audio
                last_report = pos // 4
                print(f"{pos//4} frames ({pos/4/33103:.2f} s) identical", flush=True)
            if a.frames and pos // 4 >= a.frames:
                print(f"DONE: {pos//4} frames identical", flush=True); sys.exit(0)
        elif time.time() - last_grow > a.idle_s:
            print(f"file stopped growing; {pos//4} frames ({pos/4/33103:.2f} s) identical", flush=True)
            sys.exit(0)
        time.sleep(5)
