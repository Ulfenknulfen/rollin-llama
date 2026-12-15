#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""The bb persona's 192 kHz -> 48 kHz decimation filter, and the fixed-point
model of the whole bb audio path (hdl/bb/bb_core.sv) that the tests compare
the HDL against bit for bit.

The BeepBlaster's output is the RC-filtered sum of four PWM pins per MCU
(hdl/bb/bb_core.sv). The card integrates the pin duty over each 1/192 kHz
interval (a box filter, exact), then this FIR takes it to 48 kHz. The
filter's passband carries the BeepBlaster's analog low-pass, its 3.3 nF
against the pins' 1.1 kOhm (43.9 kHz, -0.8 dB at 20 kHz), so the card needs
no separate RC stage.

  python3 tools/bb_mkfir.py hdl/bb/bb_fir.mem     write the coefficient ROM
"""
import sys
import numpy as np

FS_IN, DECIM = 192000, 4
TAPS = 105                            # odd: linear phase
COEF_BITS = 18                       # signed, sum = 2^17 (unity DC gain)
COEF_ONE = 1 << 17
RC_FC = 1 / (2 * np.pi * (1 / (2 / 2200 + 2 / 1e6)) * 3.3e-9)

# Pin network: per MCU u = 5000 * (H0 + H1) + 11 * (L0 + L1), H/L = OCR + 1 of the
# high-byte pins (2.2 kOhm) and low-byte pins (1 MOhm); 2.2k : 1M = 11 : 5000.
W_HI, W_LO, U_FULL = 5000, 11, 2 * (5000 + 11) * 256
THIRDS_PER_SAMPLE = 250              # 16 MHz / 192 kHz = 83 1/3 cycles = 250 thirds
S_SHIFT = 6                          # the box sum (<= 2^30) to a 24-bit sample
DC_SHIFT = 12                        # DC blocker time constant: 4096 samples at 48 kHz (1.9 Hz)
OUT_MUL, OUT_SHIFT = 13713, 21       # 24-bit scale -> s16: +-1 full scale = +-2.5 V at the pins
IDLE_U = W_HI * 2 * 129 + W_LO * 2 * 1   # the synth at rest: OCRxA = 0x80, OCRxB = 0x00


def design():
    """Least-squares FIR: flat to 20 kHz (times the RC response), stop from 28 kHz."""
    from scipy.signal import firls
    f = np.linspace(0, 20000, 41)
    rc = 1 / np.sqrt(1 + (f / RC_FC) ** 2)
    bands = []; des = []; wts = []
    for i in range(len(f) - 1):
        bands += [f[i], f[i + 1]]; des += [rc[i], rc[i + 1]]; wts.append(1.0)
    bands += [28000, FS_IN / 2]; des += [0, 0]; wts.append(400.0)
    h = firls(TAPS, bands, des, weight=wts, fs=FS_IN)
    q = np.round(h / h.sum() * COEF_ONE).astype(np.int64)
    q[TAPS // 2] += COEF_ONE - q.sum()            # exact unity at DC
    assert q.sum() == COEF_ONE and np.abs(q).max() < (1 << (COEF_BITS - 1))
    return q


def coefs(path=None):
    if path:
        return np.array([int(l, 16) - (1 << COEF_BITS) if int(l, 16) >> (COEF_BITS - 1) else int(l, 16)
                         for l in open(path) if l.strip() and not l.startswith('/')], dtype=np.int64)
    return design()


def sat16(v):
    return np.clip(v, -32768, 32767)


def box(n, u):
    """Per-step cycle counts n and node values u -> 192 kHz box sums >> S_SHIFT,
    exactly the bb_core integrator (vectorised: the running integral at each
    1/192000 s boundary, differenced)."""
    n = np.asarray(n, dtype=np.int64); u = np.asarray(u, dtype=np.int64)
    ends = np.cumsum(3 * n)                          # thirds at each step's end
    F = np.cumsum(3 * n * u)                         # integral at each step's end
    K = int(ends[-1] // THIRDS_PER_SAMPLE) if len(ends) else 0
    B = np.arange(1, K + 1, dtype=np.int64) * THIRDS_PER_SAMPLE
    i = np.searchsorted(ends, B, side='left')        # the step covering each boundary
    Fb = np.where(i > 0, F[np.maximum(i - 1, 0)], 0) + u[i] * (B - np.where(i > 0, ends[np.maximum(i - 1, 0)], 0))
    S = np.diff(np.concatenate([[0], Fb]))
    return S >> S_SHIFT


def path(left24, right24, c):
    """Two 192 kHz 24-bit streams -> 48 kHz s16 stereo, exactly as bb_core."""
    n = min(len(left24), len(right24)) // DECIM * DECIM
    out = []
    for x in (left24[:n], right24[:n]):
        hist = np.concatenate([np.zeros(TAPS - 1, dtype=np.int64), x])
        y = np.array([int(np.dot(c, hist[k + TAPS - 1 - np.arange(TAPS)])) >> 17
                      for k in range(DECIM - 1, n, DECIM)], dtype=np.int64)
        d = (IDLE_U * THIRDS_PER_SAMPLE >> S_SHIFT) << DC_SHIFT
        o = np.empty_like(y)
        for i, v in enumerate(y):
            e = v - (d >> DC_SHIFT)
            o[i] = sat16((e * OUT_MUL) >> OUT_SHIFT)
            d += ((v << DC_SHIFT) - d) >> DC_SHIFT
        out.append(o)
    return np.stack(out, 1)


if __name__ == '__main__':
    q = design()
    from scipy.signal import freqz
    w, hr = freqz(q / COEF_ONE, worN=8192, fs=FS_IN)
    pb = 20 * np.log10(np.abs(hr[w <= 20000]) * np.sqrt(1 + (w[w <= 20000] / RC_FC) ** 2))
    sb = 20 * np.log10(np.abs(hr[w >= 28000]).max())
    print(f"{TAPS} taps, passband ripple (vs RC) {pb.min():+.2f}..{pb.max():+.2f} dB, stopband {sb:.1f} dB")
    if len(sys.argv) > 1:
        with open(sys.argv[1], 'w') as f:
            f.write('// bb persona decimation FIR (tools/bb_mkfir.py): 18-bit signed, sum 2^17\n')
            for v in q: f.write(f"{int(v) & ((1 << COEF_BITS) - 1):05x}\n")
        print('wrote', sys.argv[1])
