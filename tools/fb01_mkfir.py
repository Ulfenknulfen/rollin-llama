#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""The FB-01's 62.5 kHz -> 48 kHz filter (hdl/fb01/rl_fb01_src.sv).

  python3 tools/fb01_mkfir.py hdl/fb01/fb_fir.mem     write the coefficient ROM
"""
import sys
import numpy as np

PHASES, TAPS, FS = 96, 40, 62500.0
ONE = 1 << 17
PASS, STOP = 19000.0, 28000.0


def design():
    n = PHASES * TAPS
    t = (np.arange(n) - (n - 1) / 2) / PHASES            # in input samples
    fc = (PASS + STOP) / 2 / FS
    h = 2 * fc * np.sinc(2 * fc * t) * np.kaiser(n, 0.1102 * (90 - 8.7))
    h = h.reshape(TAPS, PHASES)
    h /= h.sum(axis=0)                                   # every phase has unity gain at DC
    q = np.round(h * ONE).astype(np.int64)
    q[TAPS // 2 - 1] += ONE - q.sum(axis=0)
    assert np.abs(q).max() < ONE and (q.sum(axis=0) == ONE).all()
    return q.reshape(-1)


def main():
    q = design()
    H = np.abs(np.fft.rfft(q, 1 << 18)) / ONE / PHASES
    f = np.fft.rfftfreq(1 << 18, 1 / (FS * PHASES))
    db = 20 * np.log10(H + 1e-12)
    print(f"passband to {PASS/1000:.0f} kHz: {db[f <= PASS].min():.3f} .. {db[f <= PASS].max():.3f} dB; "
          f"from {STOP/1000:.0f} kHz: {db[f >= STOP].max():.1f} dB")
    if len(sys.argv) > 1:
        with open(sys.argv[1], 'w') as o:
            o.write('// tools/fb01_mkfir.py: 40 taps x 96 phases, signed 18 bits, 2^17 = 1\n')
            o.writelines(f'{int(v) & 0x3FFFF:05x}\n' for v in q)


if __name__ == '__main__':
    main()
