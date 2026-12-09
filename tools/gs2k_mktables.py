#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""gs2k_mktables.py — the gs2k engine's lookup tables (hdl/gs2k/tables/*.hex),
all computed from formulas, nothing ROM-derived: coef.hex (4-tap Catmull-Rom,
1024 phases, Q2.14 x4 per line), exp2.hex (2^(i/1024) Q2.14), sine.hex
(Q1.15), ftab.hex (SVF f over the cutoff exponent >> 3, Q2.14), qtab.hex
(the chip's 32 dampings, Q3.13), meg_sine.hex (the effects DSP's LFO sine,
0..65535)."""
import math, os, sys
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'hdl', 'gs2k', 'tables')
os.makedirs(OUT, exist_ok=True)
def w(name, vals, fmt):
    with open(os.path.join(OUT, name), 'w') as f:
        for v in vals: f.write(fmt % v + '\n')
coef = []
for i in range(1024):
    f = i / 1024
    c = (-0.5 * f + f * f - 0.5 * f ** 3, 1 - 2.5 * f * f + 1.5 * f ** 3, 0.5 * f + 2 * f * f - 1.5 * f ** 3, -0.5 * f * f + 0.5 * f ** 3)
    c = [int(round(x * 16384)) & 0xffff for x in c]
    coef.append((c[0] << 48) | (c[1] << 32) | (c[2] << 16) | c[3])
w('coef.hex', coef, '%016x')
w('exp2.hex', [int(round(2 ** (i / 1024) * 16384)) for i in range(1024)], '%04x')
w('sine.hex', [int(round(math.sin(2 * math.pi * i / 1024) * 32767)) & 0xffff for i in range(1024)], '%04x')
w('ftab.hex', [int(round(2 * math.sin(math.pi * min(20 * 2 ** ((i * 8) / 1024), 12000) / 48000) * 16384)) for i in range(1280)], '%04x')   # f' at 48 kHz, once per frame (the chip's form)
w('qtab.hex', [((16 - ((r + 4) & 7)) << (4 - ((r + 4) >> 3))) * 64 for r in range(32)], '%04x')   # the SWP30's 32 filter_b dampings, Q3.13
w('meg_sine.hex', [int(round(32767.5 + 32767.5 * math.sin(2 * math.pi * i / 1024))) for i in range(1024)], '%04x')   # gs_meg.SINE
print("tables written to", OUT)
