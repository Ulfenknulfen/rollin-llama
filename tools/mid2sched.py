#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""mid2sched.py: convert a Standard MIDI File to a MIDI wire schedule.

Output: one "<ms> <hexbytes>" line per wire message, times in milliseconds
from song start, merged across tracks, tempo map applied. sim/rp2040/
host_synth_ctl.c reads this format (sim/gs2ktop/song.sched is one), and
tools/rl_mid2pack.py imports the SMF parser from here.

SysEx is emitted byte-exact: an SMF F0 event becomes F0 + payload (the
payload already ends in F7), and an SMF F7 "escape" event is emitted as its
raw bytes. Meta events are consumed: tempo is applied, the rest dropped.
Running status is handled.

usage: mid2sched.py in.mid out.sched [--until-ms N] [--stats]
"""
import argparse


def vlq(d, i):
    v = 0
    while True:
        b = d[i]; i += 1
        v = (v << 7) | (b & 0x7F)
        if not (b & 0x80):
            return v, i


def parse_smf(d):
    assert d[:4] == b'MThd', "not an SMF"
    hlen = int.from_bytes(d[4:8], 'big')
    fmt = int.from_bytes(d[8:10], 'big')
    ntrk = int.from_bytes(d[10:12], 'big')
    div = int.from_bytes(d[12:14], 'big')
    assert not (div & 0x8000), "SMPTE timebase not supported"
    i = 8 + hlen
    tracks = []
    for _ in range(ntrk):
        assert d[i:i+4] == b'MTrk', "bad track chunk"
        tlen = int.from_bytes(d[i+4:i+8], 'big')
        tracks.append(d[i+8:i+8+tlen])
        i += 8 + tlen
    return fmt, div, tracks


def track_events(tr):
    """Yield (tick, kind, payload). kind: 'msg' wire bytes, 'tempo' us/qn."""
    i, tick, status = 0, 0, 0
    while i < len(tr):
        dt, i = vlq(tr, i)
        tick += dt
        b = tr[i]
        if b == 0xFF:                       # meta
            mtype = tr[i+1]
            mlen, j = vlq(tr, i + 2)
            data = tr[j:j+mlen]
            i = j + mlen
            if mtype == 0x51:
                yield tick, 'tempo', int.from_bytes(data, 'big')
            elif mtype == 0x2F:
                return
        elif b == 0xF0:                     # sysex: F0 + payload (ends F7)
            mlen, j = vlq(tr, i + 1)
            yield tick, 'msg', bytes([0xF0]) + tr[j:j+mlen]
            i = j + mlen
            status = 0
        elif b == 0xF7:                     # sysex escape: raw bytes
            mlen, j = vlq(tr, i + 1)
            yield tick, 'msg', tr[j:j+mlen]
            i = j + mlen
            status = 0
        else:
            if b & 0x80:
                status = b
                i += 1
            assert status & 0x80, "running status with no status byte"
            n = 1 if (status & 0xF0) in (0xC0, 0xD0) else 2
            yield tick, 'msg', bytes([status]) + tr[i:i+n]
            i += n


def main():
    ap = argparse.ArgumentParser(description='Convert a Standard MIDI File to a '
                                             '"<ms> <hexbytes>" wire schedule.')
    ap.add_argument('mid', help='input .mid')
    ap.add_argument('sched', help='output schedule')
    ap.add_argument('--until-ms', type=float, default=None,
                    help='drop messages after this many milliseconds')
    ap.add_argument('--stats', action='store_true', help='also print the largest message size')
    a = ap.parse_args()
    until, stats = a.until_ms, a.stats
    d = open(a.mid, 'rb').read()
    fmt, div, tracks = parse_smf(d)

    ev = []                                  # (tick, order, kind, payload)
    for tno, tr in enumerate(tracks):
        for k, (tick, kind, pl) in enumerate(track_events(tr)):
            ev.append((tick, tno, k, kind, pl))
    ev.sort(key=lambda e: (e[0], e[1], e[2]))

    # tempo map -> ms. Default 120 bpm until the first tempo event.
    out, n_sysex, n_note = [], 0, 0
    us_per_qn, last_tick, last_ms = 500000, 0, 0.0
    for tick, _tno, _k, kind, pl in ev:
        ms = last_ms + (tick - last_tick) * us_per_qn / (div * 1000.0)
        last_tick, last_ms = tick, ms
        if kind == 'tempo':
            us_per_qn = pl
            continue
        if until is not None and ms > until:
            break
        out.append((ms, pl))
        if pl and pl[0] == 0xF0:
            n_sysex += 1
        if pl and (pl[0] & 0xF0) == 0x90 and len(pl) > 2 and pl[2] > 0:
            n_note += 1

    with open(a.sched, 'w') as f:
        for ms, pl in out:
            f.write(f"{ms:.3f} {' '.join(f'{b:02X}' for b in pl)}\n")
    dur = out[-1][0] / 1000.0 if out else 0.0
    print(f"{a.sched}: {len(out)} messages, {n_note} note-ons, "
          f"{n_sysex} sysex, {dur:.1f} s")
    if stats:
        big = max((len(pl) for _, pl in out), default=0)
        print(f"largest message: {big} bytes")


if __name__ == '__main__':
    main()
