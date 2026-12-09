#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Check that the release bitstreams were built from HEAD.

    rl_bits_check.py BITS persona...

Each persona TCL writes <persona>_card.src next to <persona>_card.bit (see
build/common/source_stamp.tcl). Copy both files into BITS. This script
fails unless every stamp names the commit at HEAD, a clean tree, no
-tclargs and no RTL override, and holds the CRC-32 of the .bit beside it.
"""
import os
import subprocess
import sys
import zlib


def read_stamp(path):
    keys = {}
    overrides = []
    with open(path) as f:
        for line in f:
            key, _, val = line.rstrip('\n').partition(' ')
            if key == 'override':
                overrides.append(val)
            elif key:
                keys[key] = val
    return keys, overrides


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__.strip())
    bits, personas = sys.argv[1], sys.argv[2:]
    head = subprocess.run(['git', 'rev-parse', 'HEAD'], capture_output=True,
                          text=True, check=True).stdout.strip()
    errors = []
    for p in personas:
        bit = os.path.join(bits, f'{p}_card.bit')
        src = os.path.join(bits, f'{p}_card.src')
        if not os.path.isfile(src):
            errors.append(f'{p}: no {src}. Copy it from the Vivado run directory with the .bit')
            continue
        keys, overrides = read_stamp(src)
        with open(bit, 'rb') as f:
            crc = '%08x' % zlib.crc32(f.read())
        want = keys.get('bit', '').rpartition(' crc32 ')[2] or 'missing'
        if crc != want:
            errors.append(f'{p}: {bit} has CRC-32 {crc}, the stamp names {want}, so the stamp belongs to another build')
        commit = keys.get('commit', 'missing')
        if commit != head:
            errors.append(f'{p}: built from commit {commit}, HEAD is {head}')
        if keys.get('dirty') != 'no':
            errors.append(f'{p}: built from a tree with uncommitted changes (dirty {keys.get("dirty", "missing")})')
        if keys.get('args', '-') != '-':
            errors.append(f'{p}: built with -tclargs {keys["args"]}')
        for o in overrides:
            errors.append(f'{p}: built with the RTL override {o}')
    if errors:
        print('refusing: the bitstreams in %s do not match HEAD' % bits)
        for e in errors:
            print('  ' + e)
        sys.exit(1)
    print(f'bitstreams: all {len(personas)} built from {head[:12]}')


if __name__ == '__main__':
    main()
