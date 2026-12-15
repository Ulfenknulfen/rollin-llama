#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""bb_core's audio against the model in tools/bb_mkfir.py, bit for bit, from
the step streams tb_core wrote. Optionally writes the output as a WAV."""
import sys, os, numpy as np
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../tools'))
import bb_mkfir as m
def steps(p):
    raw = np.fromfile(p, dtype=np.uint8).reshape(-1, 5)
    return raw[:, 0], raw[:, 1:].copy().view('<u4').ravel()
s1 = m.box(*steps('steps1.bin'))
s2 = m.box(*steps('steps2.bin'))
D = 116750 * 3 // 250
idle = (m.IDLE_U * m.THIRDS_PER_SAMPLE) >> m.S_SHIFT
s2 = np.concatenate([np.full(D, idle, dtype=np.int64), s2])
hdl = np.fromfile('out.raw', dtype='<i2').reshape(-1, 2).astype(np.int64)
c = m.coefs(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../../hdl/bb/bb_fir.mem'))
n = len(hdl)
ref = m.path(s1[:4 * n + 8], s2[:4 * n + 8], c)[:n]
diff = np.abs(ref - hdl).max(axis=1)
bad = np.nonzero(diff)[0]
print(f"{n} frames, model vs HDL: {'IDENTICAL' if len(bad) == 0 else f'{len(bad)} frames differ, first at {bad[0]}'}")
if len(sys.argv) > 1:
    import scipy.io.wavfile as wf
    wf.write(sys.argv[1], 48000, hdl.astype(np.int16)); print('wrote', sys.argv[1])
sys.exit(1 if len(bad) else 0)
