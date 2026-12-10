#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_uac2_record.py - bit-exact recording of the Rollin' Llama USB audio input.

Records the card's UAC2 input in WASAPI exclusive mode (Windows), i.e. past
the Windows mixer, level slider and audio effects, as 48 kHz / 16-bit
stereo, and writes a FLAC file.

    python rl_uac2_record.py out.flac [--seconds 60] [--list]

Needs: python -m pip install sounddevice soundfile numpy
"""
import argparse
import sys

import numpy as np
import sounddevice as sd
import soundfile as sf


def find_device():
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
    ap.add_argument('--list', action='store_true', help='list the audio devices and exit')
    a = ap.parse_args()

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
        dev, info, exclusive = find_device()
        if dev is None:
            sys.exit("no Rollin' Llama input found - is USB audio switched on in the "
                     "web flasher's Settings? (--list shows all inputs)")
    print(f"recording {a.seconds:g} s from: {info['name']}"
          f"{' (WASAPI exclusive)' if exclusive else ''}")
    extra = sd.WasapiSettings(exclusive=True) if exclusive else None
    rec = sd.rec(int(a.seconds * 48000), samplerate=48000, channels=2,
                 dtype='int16', device=dev, extra_settings=extra)
    sd.wait()
    sf.write(a.out, rec, 48000, subtype='PCM_16')
    print(f"wrote {a.out}: {len(rec)} frames")

    # Quick check for the diagnostic firmware: R = (packet << 8) | index.
    r = rec[:, 1].astype(np.int32) & 0x7F
    starts = np.flatnonzero(r == 0)
    if len(starts) > 100:
        sizes = np.diff(starts)
        ok = np.mean((sizes >= 40) & (sizes <= 56)) * 100
        print(f"diagnostic counters: {ok:.1f} % of packets look intact"
              f"{'' if ok > 99 else ' - NOT bit-exact, see the notes'}")


if __name__ == '__main__':
    main()
