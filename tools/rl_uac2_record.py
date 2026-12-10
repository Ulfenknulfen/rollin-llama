#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_uac2_record.py - bit-exact recording of the Rollin' Llama USB audio input.

Records the card's UAC2 input in WASAPI exclusive mode (Windows), i.e. past
the Windows mixer, level control and audio effects, as 48 kHz / 16-bit
stereo, and writes a FLAC file. A shared-mode recording is not bit-exact: it
can change samples and insert silence of its own.

    python rl_uac2_record.py out.flac [--seconds 60] [--diag]
    python rl_uac2_record.py --check out.flac        (check a file, no recording)
    python rl_uac2_record.py --list

--diag checks the counters of a diagnostic firmware build
(RL_UAC2_TEST_COUNTER / RL_UAC2_TEST_STATS, see BUILDING.md):

    R = (packet & 0xFF) << 8 | index, bit 7 of the index set on frames the
        card's ring could not supply (zero-padded)
    L = running sample counter; with RL_UAC2_TEST_STATS the first 13 frames of
        each packet hold instead: [0] ring level, [1] feed packets, [2] link
        CRC errors, [3] link junk bytes, [4] ring overruns, [5] missed USB
        frames, [6] main-loop passes > 1 ms, [7] worst main-loop period in us
        since the last persona switch (saturated), [8] engine starvations,
        [9] fetch starvations, [10] PSRAM bursts, [11] peak active slots,
        [12] telemetry frames (low 16 bits each)

The check reads the sample counter on frames with index >= 13, which carry it
in both builds, so it sees lost, repeated and inserted frames as well as whole
lost packets.

Needs: python -m pip install sounddevice soundfile numpy
"""
import argparse
import sys

import numpy as np
import soundfile as sf

STATS_FRAMES = 13


def check_counters(rec):
    """Check a recording of a diagnostic build. Returns (ok, report lines)."""
    if rec.ndim != 2 or rec.shape[1] < 2 or len(rec) < 1000:
        return False, ['too short or not stereo']
    left = rec[:, 0].astype(np.int64) & 0xFFFF
    right = rec[:, 1].astype(np.int64) & 0xFFFF
    idx = right & 0x7F
    pad = (right & 0x80) != 0
    pkt = right >> 8

    # A packet starts at index 0 when the next frame continues it (index 1,
    # same packet number); a frame of silence inserted by the host (all zero)
    # does not. A diagnostic stream is one where nearly every frame either
    # continues the frame before it or starts a packet; audio does not.
    cont = np.r_[False, (idx[1:] == idx[:-1] + 1) & (pkt[1:] == pkt[:-1])]
    start = (idx == 0) & np.r_[cont[1:], False]
    # All-zero frames (silence the host inserted, or a recording that starts
    # before the stream) say nothing either way; leave them out of the ratio
    # so silence is reported below instead of hiding the pattern.
    # (A counter frame can itself read 0/0; it fits the pattern, so only
    # zero frames that do not are counted.)
    silent = (left == 0) & (right == 0) & ~(cont | start)
    if silent.all() or (cont | start)[~silent].mean() < 0.98:
        return False, ['no counter pattern: not a diagnostic build, or the '
                       'recording is not bit-exact']

    lines, ok = [], True
    n_silent = int(silent.sum())
    if n_silent:
        lines.append(f'all-zero frames (silence, e.g. inserted by the host): '
                     f'{n_silent} ({n_silent / 48000:.3f} s)')
    starts = np.flatnonzero(start)
    sizes = np.diff(starts)
    u, c = np.unique(sizes, return_counts=True)
    lines.append(f'packets: {len(starts)}, sizes ' +
                 ', '.join(f'{a}: {b}' for a, b in zip(u.tolist(), c.tolist())))
    odd = int(((sizes < 40) | (sizes > 56)).sum())
    if odd:
        ok = False
        lines.append(f'  {odd} packets with an odd size (broken frames)')

    # Packet numbers: +1 mod 256 from packet to packet.
    dp = (pkt[starts[1:]] - pkt[starts[:-1]]) % 256
    lost_pk = int((dp - 1)[(dp > 1) & (dp < 128)].sum())
    rep_pk = int(((dp == 0) | (dp >= 128)).sum())

    # Sample counter on frames that carry it in both builds.
    sel = np.flatnonzero(idx >= STATS_FRAMES)
    # Counter advance minus position advance between neighbours: > 0 frames
    # lost, < 0 frames inserted or repeated (taken mod 65536, signed, so a
    # repeat is not read as a near-full wrap of lost frames).
    dl = (left[sel[1:]] - left[sel[:-1]]) % 65536
    dpos = sel[1:] - sel[:-1]
    diff = (dl - dpos + 32768) % 65536 - 32768
    lost_fr = int(diff[diff > 0].sum())
    ins_fr = int(-diff[diff < 0].sum())

    padded = int(pad.sum())
    lines.append(f'lost frames (counter): {lost_fr}, inserted or repeated frames: {ins_fr}')
    lines.append(f'packet numbers: {lost_pk} skipped, {rep_pk} repeated')
    lines.append(f'zero-padded frames (card ring ran short): {padded} '
                 f'({padded / len(rec) * 100:.3f} %)')
    if lost_fr or ins_fr or lost_pk or rep_pk:
        ok = False
    # One padded packet at stream start is the ring filling; more is not.
    if padded > 2 * 49:
        ok = False
    lines.append('counters intact' if ok else 'counters NOT intact')
    return ok, lines


def find_device(sd):
    apis = sd.query_hostapis()
    wasapi = next((i for i, a in enumerate(apis) if 'WASAPI' in a['name']), None)
    for i, d in enumerate(sd.query_devices()):
        if d['max_input_channels'] >= 2 and 'llama' in d['name'].lower():
            if wasapi is None or d['hostapi'] == wasapi:
                return i, d, wasapi is not None
    return None, None, False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('out', nargs='?', default='uac2.flac')
    ap.add_argument('--seconds', type=float, default=60)
    ap.add_argument('--device', type=int, help='device number from --list')
    ap.add_argument('--list', action='store_true', help='list the audio inputs and exit')
    ap.add_argument('--diag', action='store_true',
                    help='check the counters of a diagnostic firmware build')
    ap.add_argument('--check', metavar='FILE',
                    help='check the counters in an existing recording, then exit')
    a = ap.parse_args()

    if a.check:
        rec, _ = sf.read(a.check, dtype='int16')
        ok, lines = check_counters(rec)
        print('\n'.join(lines))
        sys.exit(0 if ok else 1)

    import sounddevice as sd
    if a.list:
        apis = sd.query_hostapis()
        for i, d in enumerate(sd.query_devices()):
            if d['max_input_channels'] > 0:
                print(f"{i:3d}  {d['name']}  [{apis[d['hostapi']]['name']}]")
        return

    if a.device is not None:
        dev, info = a.device, sd.query_devices(a.device)
        exclusive = 'WASAPI' in sd.query_hostapis(info['hostapi'])['name']
    else:
        dev, info, exclusive = find_device(sd)
        if dev is None:
            sys.exit("no Rollin' Llama input found - is USB audio switched on in the "
                     "web flasher's Settings? (--list shows all inputs)")
    print(f"recording {a.seconds:g} s from: {info['name']}"
          f"{' (WASAPI exclusive)' if exclusive else ' (NOT exclusive: may not be bit-exact)'}")
    extra = sd.WasapiSettings(exclusive=True) if exclusive else None
    rec = sd.rec(int(a.seconds * 48000), samplerate=48000, channels=2,
                 dtype='int16', device=dev, extra_settings=extra)
    sd.wait()
    sf.write(a.out, rec, 48000, subtype='PCM_16')
    print(f"wrote {a.out}: {len(rec)} frames")

    if a.diag:
        ok, lines = check_counters(rec)
        print('\n'.join(lines))
        sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
