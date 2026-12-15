#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""A MIDI file as a timed byte stream for the bb testbenches: records of
{double seconds; uint8 byte}, full status bytes (no running status), at
most one byte per 320 us (31250 baud).

  python3 mkevents.py song.mid out.ev [lead_seconds]"""
import sys, struct, mido
mid = mido.MidiFile(sys.argv[1]); lead = float(sys.argv[3]) if len(sys.argv) > 3 else 0.5
t = lead; tx = 0.0; out = []
for msg in mid:                       # iteration yields real-time deltas
    t += msg.time
    if msg.is_meta: continue
    for b in msg.bytes():
        tx = max(tx + 320e-6, t); out.append((tx, b))
with open(sys.argv[2], 'wb') as f:
    for tt, b in out: f.write(struct.pack('<dB', tt, b))
print(len(out), 'bytes, ends at %.2f s' % (out[-1][0] if out else 0))
