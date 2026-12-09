#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_displog.py — summarise a display-write log from sim/models/rl_disp_mon.sv.

    python3 tools/rl_displog.py sim/sc55mk1top/disp_sc55mk1.log [--from SEC] [--text]

Lines are "<time_ns> <frames> <rs> <byte_hex>". Prints the write rate over
the active span and over the busiest second, a gap histogram, the densest
1 ms / 10 ms windows (FIFO sizing), burst statistics, the dominant refresh
period (autocorrelation of the 1 ms-binned write times), and with --text a
crude HD44780 DDRAM replay (SC-55; the MT-32's SED1200 is not modelled, its
data bytes are shown as a stream instead).
"""
import argparse, collections, math, sys

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('log')
    ap.add_argument('--from', dest='t0', type=float, default=0.0, help='ignore writes before this sim second (boot)')
    ap.add_argument('--text', action='store_true')
    ap.add_argument('--sed1200', action='store_true', help='treat rs=1 bytes as plain text (MT-32)')
    ap.add_argument('--frames-time', type=float, metavar='RATE', default=0.0,
                    help='derive time from the frames column at RATE Hz (logs whose time column is 0)')
    a = ap.parse_args()
    w = []
    for ln in open(a.log):
        p = ln.split()
        if len(p) != 4: continue
        t = float(p[0]) * 1e-9 if not a.frames_time else int(p[1]) / a.frames_time
        if t < a.t0: continue
        w.append((t, int(p[1]), int(p[2]), int(p[3], 16)))
    if not w:
        print('no writes'); return
    ts = [x[0] for x in w]
    span = ts[-1] - ts[0]
    n = len(w)
    nd = sum(1 for x in w if x[2])
    print(f'{n} writes ({nd} data, {n-nd} command) from {ts[0]:.3f} s to {ts[-1]:.3f} s (span {span:.3f} s)')
    if span > 0: print(f'mean rate over span: {n/span:.1f} writes/s')
    per_sec = collections.Counter(int(t) for t in ts)
    busiest = max(per_sec.items(), key=lambda kv: kv[1])
    print('per second: ' + ' '.join(f'{s}:{c}' for s, c in sorted(per_sec.items())))
    print(f'busiest second: {busiest[0]} with {busiest[1]} writes')
    # gaps
    gaps = [b - a_ for a_, b in zip(ts, ts[1:])]
    if gaps:
        edges = [10e-6, 50e-6, 100e-6, 500e-6, 1e-3, 5e-3, 10e-3, 50e-3, 100e-3, 1.0]
        hist = collections.Counter()
        for g in gaps:
            k = next((e for e in edges if g < e), None)
            hist[k] += 1
        print('gap histogram (upper bound):')
        for e in edges + [None]:
            if hist[e]: print(f'  < {"inf" if e is None else f"{e*1e6:.0f} us"}: {hist[e]}')
        print(f'min gap {min(gaps)*1e6:.1f} us, median {sorted(gaps)[len(gaps)//2]*1e6:.1f} us')
    # densest windows
    for win in (1e-3, 10e-3):
        j = 0; best = 0
        for i in range(n):
            while ts[i] - ts[j] > win: j += 1
            best = max(best, i - j + 1)
        print(f'max writes in any {win*1e3:.0f} ms: {best}')
    # bursts: gaps < 50 us
    bursts = []; cur = 1
    for g in gaps:
        if g < 50e-6: cur += 1
        else: bursts.append(cur); cur = 1
    bursts.append(cur)
    bc = collections.Counter(bursts)
    print(f'bursts (<50 us gaps): {len(bursts)}, longest {max(bursts)}, sizes: ' +
          ' '.join(f'{k}x{v}' for k, v in sorted(bc.items())[:12]))
    # dominant period via autocorrelation of 1 ms bins (1 ms .. 2 s lags)
    if span > 0.5:
        b0 = ts[0]; nb = int(span * 1000) + 1
        bins = [0] * nb
        for t in ts: bins[int((t - b0) * 1000)] += 1
        m = sum(bins) / nb
        x = [v - m for v in bins]
        best = (0, 0.0)
        var = sum(v * v for v in x) or 1.0
        for lag in range(1, min(2000, nb // 2)):
            c = sum(x[i] * x[i + lag] for i in range(nb - lag)) / var
            if c > best[1]: best = (lag, c)
        print(f'dominant period: {best[0]} ms (autocorrelation {best[1]:.2f})')
    if a.text:
        if a.sed1200:
            txt = ''.join(chr(x[3]) if 0x20 <= x[3] < 0x7f else '.' for x in w if x[2])
            print('data byte stream:', txt[-400:])
        else:
            ddram = [0x20] * 128; cg = [0] * 64; ac = 0; cgmode = False; inc = True
            for _, _, rs, b in w:
                if rs:
                    if cgmode: cg[ac & 63] = b; ac = (ac + 1) & 63
                    else: ddram[ac & 127] = b; ac = (ac + (1 if inc else -1)) & 127
                else:
                    if b & 0x80: ac = b & 0x7f; cgmode = False
                    elif b & 0x40: ac = b & 0x3f; cgmode = True
                    elif b & 0x04 == 0x04 and b < 0x08: inc = bool(b & 2)
                    elif b == 1: ddram = [0x20] * 128; ac = 0
            row = lambda o: ''.join(chr(c) if 0x20 <= c < 0x7f else ('#' if c < 8 else '?') for c in ddram[o:o+40])
            print('DDRAM row 1:', repr(row(0)))
            print('DDRAM row 2:', repr(row(0x40)))
            print('CGRAM:', ' '.join(f'{v:02x}' for v in cg))

if __name__ == '__main__':
    main()
