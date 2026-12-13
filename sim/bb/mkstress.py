#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Random MIDI byte stream at full DIN rate (320 us per byte) for the lockstep
tests: notes on every channel, program changes over all 128 programs,
controllers (volume, pan, all-sound-off, all-notes-off, and others), pitch
bend, channel pressure, SysEx, real-time bytes and running status."""
import random, struct, sys
random.seed(int(sys.argv[3]) if len(sys.argv) > 3 else 1)
secs = float(sys.argv[2]); t = 0.3; out = []
def emit(bs):
    global t
    for b in bs: out.append((t, b)); t += 320e-6
while t < secs:
    ch = random.randrange(16); k = random.random()
    if k < 0.40: emit([0x90 | ch, random.randrange(128), random.randrange(128)])
    elif k < 0.60: emit([0x80 | ch, random.randrange(128), random.randrange(128)])
    elif k < 0.66: emit([0xC0 | ch, random.randrange(128)])
    elif k < 0.78: emit([0xB0 | ch, random.choice([7, 10, 1, 64, 120, 123, 121, 91]), random.choice([0, 127, random.randrange(128)])])
    elif k < 0.86: emit([0xE0 | ch, random.randrange(128), random.randrange(128)])
    elif k < 0.88: emit([0xD0 | ch, random.randrange(128)])
    elif k < 0.90: emit([0xA0 | ch, random.randrange(128), random.randrange(128)])
    elif k < 0.92: emit([0xF0] + [random.randrange(128) for _ in range(random.randrange(1, 40))] + [0xF7])
    elif k < 0.94: emit([random.choice([0xF8, 0xFE, 0xFA, 0xFC])])
    elif k < 0.97: emit([0x90 | ch] + sum(([random.randrange(128), random.randrange(128)] for _ in range(4)), []))  # running status
    else: t += random.random() * 0.05           # a gap
with open(sys.argv[1], 'wb') as f:
    for tt, b in out: f.write(struct.pack('<dB', tt, b))
print(len(out), 'bytes')
