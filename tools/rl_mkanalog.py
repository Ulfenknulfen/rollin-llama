#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Generate hdl/card/rl_analog_coef.sv — the per-persona coefficient sets of
the optional "vintage output stage" (rl_analog_stage.sv, design/analog-stage.md):
a digital model of the frequency response of each original unit's analog
output path, from the DAC to the output jack, applied to the card's s16
frames at the persona's native rate.

Targets, from the Roland service notes (component values; no code or data
from any emulator):

  mt32    MT-32 service notes 1st ed. (Aug. 1987), main board 79377310 00
          (firmware 1.xx = the "old" board). PCM54 DAC -> 4051 demux ->
          per-channel sample & hold (NJM072) -> two cascaded second-order
          multiple-feedback low-pass stages (M5218):
            stage 1: R1 18k (input), R2 32k (node->out), R3 22k (node->inv),
                     C1 1500p (node->gnd), C2 100p (inv->out)
            stage 2: R1 15k, R2 27k, R3 15k, C1 3300p, C2 100p
          DC gain 32/18 * 27/15 = 3.2 (normalised away here: level, not tone).
  cm32l   CM-64 service notes (Aug. 1989), LA board 79556310 00 = the CM-32L
          main board (same PCB, silk-screened for both). PCM54 -> 4051 ->
          S/H (NJM2082) -> two MFB stages (NJM4565):
            stage 1: R1 6.8k (SYN inputs; the REV input is 10k), R2 6.8k,
                     R3 6.8k, C1 5600p, C2 220p
            stage 2: R1 10k, R2 10k, R3 10k, C1 5600p, C2 220p
          (identical to the "new" MT-32 main board 79377310 01, 3rd ed.)
  sc55mk1 SC-55: uPD63200 resistor-string DAC, no oversampling, output held
  sc55mk2 for one sample period; the RC poles after it are far above the
          audio band (tens of kHz, < 0.3 dB in band) and are not modelled.
          Measured on a real SC-55 mk2:
          the sinc droop of the hold fits within 0.22 dB.

In every case the sample & hold / DAC hold is a zero-order hold at the
frame rate: |H| *= |sinc(f / fs)|. The MFB stage transfer function is

    H(s) = -(R2/R1) / (1 + s C2 (R2 R3 / R1 + R2 + R3) + s^2 C1 C2 R2 R3)

Each target (DC-normalised magnitude, 0 .. fs/2) is fitted by two cascaded
digital biquads (least squares on dB error), the coefficients quantised to
Q3.15 (18-bit, DSP48E1 B port) and the QUANTISED response checked against
the target. The integer filter the FPGA runs (25-bit Q18.7 data, 48-bit
accumulate, round-half-up to Q18.7, saturate; s16 out) is modelled by
`model()` for the testbench goldens.

    python3 tools/rl_mkanalog.py             # fit and report, write nothing
    python3 tools/rl_mkanalog.py --check     # exit 1 if the checked-in table differs
    python3 tools/rl_mkanalog.py --write     # fit, report, rewrite the table
    python3 tools/rl_mkanalog.py --golden sim/analog_stage/golden   # tb vectors

The fit needs numpy + scipy, and its result depends on their versions.
--golden does not fit: it models the coefficients in the checked-in table,
which are the ones the HDL runs, so it needs numpy only.
"""
import argparse, os, sys, struct
import numpy as np

OUT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'hdl', 'card', 'rl_analog_coef.sv'))
CBITS, CFRAC = 18, 15          # coefficient Q3.15
DFRAC = 7                      # data Q18.7 (25 bits)
DBITS = 25
NSTAGE = 5                     # b0 b1 b2 -a1 -a2
MT32_OLD = [(18e3, 32e3, 22e3, 1500e-12, 100e-12), (15e3, 27e3, 15e3, 3300e-12, 100e-12)]
MT32_NEW = [(6.8e3, 6.8e3, 6.8e3, 5600e-12, 220e-12), (10e3, 10e3, 10e3, 5600e-12, 220e-12)]
PERSONAS = [
    # name, fs, analog stages (None = hold only), note
    ('mt32',    32000.0,            MT32_OLD, 'MT-32 1st ed. main board: 2 x MFB (18k/32k/22k 1.5n/100p; 15k/27k/15k 3.3n/100p) x hold'),
    ('cm32l',   32000.0,            MT32_NEW, 'CM-64 LA board: 2 x MFB (6.8k x3 5.6n/220p; 10k x3 5.6n/220p) x hold'),
    ('sc55mk1', 32000.0,            None,     'SC-55: uPD63200 hold only (sinc)'),
    ('sc55mk2', 8474483.0 / 256.0,  None,     'SC-55 mk2: uPD63200 hold only (sinc) at 33,103.45 Hz'),
]


def mfb_mag(st, f):
    R1, R2, R3, C1, C2 = st
    s = 2j * np.pi * f
    return np.abs((R2 / R1) / (1 + s * C2 * (R2 * R3 / R1 + R2 + R3) + s * s * C1 * C2 * R2 * R3))


def target(stages, fs, f):
    h = np.abs(np.sinc(f / fs))
    if stages:
        for st in stages:
            h = h * mfb_mag(st, f)
    return h / (1.0 if not stages else np.prod([mfb_mag(st, 0.0) for st in stages]))


def biquad_mag(c, w):
    b0, b1, b2, a1, a2 = c
    z = np.exp(-1j * w)
    return np.abs((b0 + b1 * z + b2 * z * z) / (1 + a1 * z + a2 * z * z))


def cascade_mag(coefs, w):
    h = np.ones_like(w)
    for c in coefs:
        h = h * biquad_mag(c, w)
    return h


def stable(c):
    a1, a2 = c[3], c[4]
    return abs(a2) < 1 and abs(a1) < 1 + a2


def bilinear_guess(st, fs):
    # analog MFB -> digital biquad, prewarped at the stage's f0 (capped below Nyquist)
    R1, R2, R3, C1, C2 = st
    w0 = 1 / np.sqrt(R2 * R3 * C1 * C2)
    Q = 1 / (C2 * (R2 * R3 / R1 + R2 + R3) * w0)
    f0 = min(w0 / 2 / np.pi, 0.42 * fs)
    K = 1 / np.tan(np.pi * f0 / fs)          # prewarp
    # H(s) = 1 / (1 + s/(Q w0) + s^2/w0^2), s = K (1 - z^-1)/(1 + z^-1) (w0 normalised to 1)
    a0 = 1 + K / Q + K * K
    b = np.array([1, 2, 1]) / a0
    a = np.array([2 * (1 - K * K), 1 - K / Q + K * K]) / a0
    return [b[0], b[1], b[2], a[0], a[1]]


def fit(stages, fs, seed=1):
    from scipy.optimize import least_squares
    f = np.linspace(0, fs / 2 * 0.985, 600)
    w = 2 * np.pi * f / fs
    tgt = 20 * np.log10(target(stages, fs, f))
    wt = np.where(f <= 16000.0, 1.0, 0.3)

    def unpack(p):
        return [list(p[0:5]), list(p[5:10])]

    def resid(p):
        cs = unpack(p)
        pen = sum(0 if stable(c) else 1e3 * (abs(c[4]) + abs(c[3])) for c in cs)
        hd = cascade_mag(cs, w)
        return wt * (20 * np.log10(np.maximum(hd, 1e-9)) - tgt) + pen

    if stages:
        p0 = np.array(bilinear_guess(stages[0], fs) + bilinear_guess(stages[1], fs))
    else:
        p0 = np.array([0.8, 0.2, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0])
    rng = np.random.default_rng(seed)
    best = None
    for trial in range(12):
        p = p0 if trial == 0 else p0 + rng.normal(0, 0.05, p0.size)
        try:
            r = least_squares(resid, p, xtol=1e-12, ftol=1e-12, gtol=1e-12, max_nfev=4000)
        except Exception:
            continue
        if best is None or r.cost < best.cost:
            best = r
    cs = unpack(best.x)
    # DC gain exactly 1 (the target is DC-normalised): scale stage 0's numerator
    g = cascade_mag(cs, np.array([0.0]))[0]
    cs[0][0:3] = [v / g for v in cs[0][0:3]]
    return cs


def quantise(cs):
    q = []
    for c in cs:
        b0, b1, b2, a1, a2 = c
        vals = [b0, b1, b2, -a1, -a2]
        qi = [int(round(v * (1 << CFRAC))) for v in vals]
        lim = 1 << (CBITS - 1)
        assert all(-lim <= v < lim for v in qi), 'coefficient out of Q3.15 range: %r' % vals
        q.append(qi)
    return q


def q_to_float(q):
    return [[q[0] / 2 ** CFRAC, q[1] / 2 ** CFRAC, q[2] / 2 ** CFRAC, -q[3] / 2 ** CFRAC, -q[4] / 2 ** CFRAC] for q in q]


def report(name, fs, stages, q):
    cs = q_to_float(q)
    f = np.array([100, 1000, 2000, 4000, 6000, 8000, 10000, 11000, 12000, 13000, 14000, 15000, 16000], float)
    f = f[f < fs / 2]
    w = 2 * np.pi * f / fs
    tg = 20 * np.log10(target(stages, fs, f))
    dg = 20 * np.log10(cascade_mag(cs, w))
    fine = np.linspace(20, min(16000, fs / 2 * 0.98), 2000)
    err = 20 * np.log10(cascade_mag(cs, 2 * np.pi * fine / fs)) - 20 * np.log10(target(stages, fs, fine))
    lines = ['%-8s fs %.2f Hz: max |error| %.3f dB (20 Hz .. %.1f kHz), peak %+.2f dB at %.1f kHz' % (
        name, fs, np.abs(err).max(), fine[-1] / 1e3,
        20 * np.log10(cascade_mag(cs, 2 * np.pi * fine / fs)).max(), fine[np.argmax(cascade_mag(cs, 2 * np.pi * fine / fs))] / 1e3)]
    lines.append('  f(kHz)  ' + ' '.join('%6.1f' % (x / 1e3) for x in f))
    lines.append('  target  ' + ' '.join('%+6.2f' % v for v in tg))
    lines.append('  digital ' + ' '.join('%+6.2f' % v for v in dg))
    for i, c in enumerate(q):
        lines.append('  stage %d: b %d %d %d  -a %d %d  (poles |p| %.3f)' % (
            i, c[0], c[1], c[2], c[3], c[4], np.sqrt(max(-c[4] / 2 ** CFRAC, 0))))
    return '\n'.join(lines)


# ---- integer model of rl_analog_stage (bit-exact) ---------------------------
def sat(v, bits):
    lo, hi = -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    return lo if v < lo else hi if v > hi else v


def model(q, samples):
    """samples: iterable of s16; returns the s16 output sequence of one channel."""
    st = [dict(x1=0, x2=0, y1=0, y2=0) for _ in q]
    out = []
    for x in samples:
        v = int(x) << DFRAC                       # Q18.7, exact
        for i, c in enumerate(q):
            s = st[i]
            acc = c[0] * v + c[1] * s['x1'] + c[2] * s['x2'] + c[3] * s['y1'] + c[4] * s['y2']
            y = sat((acc + (1 << (CFRAC - 1))) >> CFRAC, DBITS)   # round half up, Q18.7
            s['x2'], s['x1'] = s['x1'], v
            s['y2'], s['y1'] = s['y1'], y
            v = y
        out.append(sat((v + (1 << (DFRAC - 1))) >> DFRAC, 16))
    return out


def golden(outdir, tables):
    """Per persona: a 4096-sample stimulus (impulse, full-scale steps, a
    chirp, white noise, DC extremes) and the model's output; hex, one s16
    per line, for sim/analog_stage."""
    os.makedirs(outdir, exist_ok=True)
    rng = np.random.default_rng(7)
    n = 4096
    x = np.zeros(n, int)
    x[10] = 32767; x[11] = 0
    x[100:300] = 32767; x[300:500] = -32768
    t = np.arange(600, 2600)
    x[600:2600] = (20000 * np.sin(2 * np.pi * (200 + 7.0 * (t - 600)) * (t - 600) / 32000.0)).astype(int)
    x[2600:3600] = rng.integers(-32768, 32768, 1000)
    x[3600:3700] = 32767; x[3700:3800] = -32768
    xr = [sat(-int(v), 16) for v in x]           # right channel: the negated stimulus
    with open(os.path.join(outdir, 'in_l.hex'), 'w') as fh:
        fh.write(''.join('%04x\n' % (int(v) & 0xFFFF) for v in x))
    with open(os.path.join(outdir, 'in_r.hex'), 'w') as fh:
        fh.write(''.join('%04x\n' % (int(v) & 0xFFFF) for v in xr))
    for name, q in tables.items():
        for ch, sig in (('l', x), ('r', xr)):
            y = model(q, sig)
            with open(os.path.join(outdir, 'out_%s_%s.hex' % (name, ch)), 'w') as fh:
                fh.write(''.join('%04x\n' % (int(v) & 0xFFFF) for v in y))
    print('golden vectors: %s (%d samples)' % (outdir, n))


def read_table():
    """The coefficient sets in the checked-in rl_analog_coef.sv, as quantise()
    returns them: per persona, two stages of [b0, b1, b2, -a1, -a2]."""
    tables, name, vals = {}, None, []
    for ln in open(OUT, encoding='utf-8'):
        ln = ln.strip()
        if ln.startswith('localparam [10*%d-1:0] C_' % CBITS):
            name, vals = ln.split()[2].split('_', 1)[1].lower(), []
        elif name and ln.startswith("%d'h" % CBITS):
            v = int(ln[len("%d'h" % CBITS):].rstrip(','), 16)
            vals.append(v - (1 << CBITS) if v >> (CBITS - 1) else v)
        elif name and ln == '};':
            assert len(vals) == 10, '%s: %d coefficients' % (name, len(vals))
            flat = vals[::-1]                     # the table lists coefficient 9 first
            tables[name] = [flat[0:5], flat[5:10]]
            name = None
    assert sorted(tables) == sorted(p[0] for p in PERSONAS), sorted(tables)
    return tables


def render(tables, notes, reports):
    L = ['// SPDX-License-Identifier: GPL-2.0-or-later',
         '// Copyright (C) 2026 Eivind B\u00f8hler',
         '// rl_analog_coef.sv — GENERATED by tools/rl_mkanalog.py; do not edit.',
         '// Vintage output stage coefficients (design/analog-stage.md): two cascaded',
         '// biquads per persona, Q3.15 (18-bit), order per stage b0 b1 b2 -a1 -a2,',
         '// fitted to the original unit\'s analog output path (service-manual values)',
         '// times the DAC/sample-and-hold sinc, DC gain 1. Targets:']
    for n, note in notes.items():
        L.append('//   %-8s %s' % (n, note))
    L.append('// Quantised-response check (dB vs the analog target):')
    for r in reports:
        for ln in r.split('\n'):
            L.append('//   ' + ln)
    L += ['`timescale 1ns/1ps',
          '`default_nettype none',
          'module rl_analog_coef #(',
          '    parameter string PERSONA = "mt32"',
          ') (',
          '    output wire [10*%d-1:0] coef     // [18*i +: 18] = coefficient i, i = stage*5 + {b0,b1,b2,-a1,-a2}' % CBITS,
          ');']
    for n, q in tables.items():
        flat = [v for st in q for v in st]
        L.append('    localparam [10*%d-1:0] C_%s = {' % (CBITS, n.upper()))
        for i in range(9, -1, -1):
            v = flat[i] & ((1 << CBITS) - 1)
            L.append("        %d'h%05x%s" % (CBITS, v, ',' if i else ''))
        L.append('    };')
    L.append('    assign coef =')
    for n in tables:
        L.append('        (PERSONA == "%s") ? C_%s :' % (n, n.upper()))
    L.append("        {10*%d{1'b0}};" % CBITS)
    L += ['endmodule', '`default_nettype wire']
    return '\n'.join(L) + '\n'


def main():
    ap = argparse.ArgumentParser(
        description='Fit the vintage output stage filters. Without an option, '
                    'print the fit report and write nothing.')
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true',
                      help='exit 1 if the checked-in table differs from the fit')
    mode.add_argument('--write', action='store_true',
                      help='rewrite %s with the fit' % os.path.relpath(OUT))
    mode.add_argument('--golden', metavar='DIR',
                      help='write the test bench vectors for the checked-in table to DIR')
    args = ap.parse_args()
    if args.golden:
        golden(args.golden, read_table())
        return 0
    tables, notes, reports = {}, {}, []
    for name, fs, stages, note in PERSONAS:
        cs = fit(stages, fs)
        q = quantise(cs)
        tables[name] = q
        notes[name] = note
        reports.append(report(name, fs, stages, q))
    for r in reports:
        print(r)
    txt = render(tables, notes, reports)
    if args.write:
        open(OUT, 'w', encoding='utf-8').write(txt)
        print('wrote %s' % OUT)
        return 0
    cur = open(OUT, encoding='utf-8').read() if os.path.exists(OUT) else ''
    if cur == txt:
        print('rl_mkanalog: table up to date')
        return 0
    print('rl_mkanalog: the fit differs from %s; --write rewrites it' % OUT)
    return 1 if args.check else 0


if __name__ == '__main__':
    sys.exit(main())
