#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""A 32 KB program ROM of our own for the FB-01 persona's tests, so that they
need no Yamaha ROM. It checks its RAM, resets the USART the 00 00 00 40 way,
writes the LCD, sets eight sine voices up, starts timer B and serves MIDI note
on / off from the interrupt: note n plays on channel n & 7. Every byte that
came in goes to MIDI out, and timer B's flags are counted at 8003.

  mktestrom.py testrom.bin
  mktestrom.py testrom.mem fast     halfwords for $readmemh; tests 1 KB of RAM only
"""
import sys

FAST = len(sys.argv) > 2
b, lab, fix = bytearray(), {}, []
def db(*v): b.extend(v)
def L(n): lab[n] = len(b)
def w(op, n):                                     # opcode(s) + 16-bit label or number
    db(*(op if isinstance(op, tuple) else (op,)))
    if isinstance(n, str): fix.append((len(b), n, 2)); db(0, 0)
    else: db(n & 255, n >> 8)
def jr(op, n): db(op); fix.append((len(b), n, 1)); db(0)
def out(p, v): db(0x3E, v, 0xD3, p)               # ld a,v / out (p),a

db(0xF3); w(0x31, 0xC000); w(0xC3, 'start')
b.extend(bytes(0x38 - len(b)))
# ---- interrupt: IM 1
db(0xF5, 0xC5, 0xE5)                              # push af, bc, hl
db(0xDB, 0x01, 0xE6, 0x02); jr(0x28, 'norxt')     # OPP status: timer B
db(0x0E, 0x14, 0x06, 0x2A); w(0xCD, 'opp')        # clear the flag, run on
w(0x2A, 0x8003); db(0x23); w(0x22, 0x8003)
L('norxt')
db(0xDB, 0x11, 0xE6, 0x02); jr(0x28, 'done')      # USART: a byte?
db(0xDB, 0x10, 0x47)
db(0xD3, 0x10)                                    # to MIDI out
db(0xB7); w(0xF2, 'data')                         # jp p: a data byte
w(0x32, 0x8000); db(0xAF); w(0x32, 0x8001); jr(0x18, 'done')
L('data')
w(0x3A, 0x8001); db(0xB7); jr(0x20, 'second')
db(0x3C); w(0x32, 0x8001); db(0x78); w(0x32, 0x8002); jr(0x18, 'done')
L('second')
db(0xAF); w(0x32, 0x8001)
w(0x3A, 0x8000); db(0xE6, 0xE0, 0xFE, 0x80); jr(0x20, 'done')   # 8x / 9x only
w(0x3A, 0x8002); db(0xE6, 0x07, 0x6F)             # l = channel
w(0x3A, 0x8000); db(0xE6, 0x10); jr(0x28, 'off')
db(0x78, 0xB7); jr(0x28, 'off')                   # velocity 0
db(0xE5); w(0x3A, 0x8002); db(0x5F, 0x16, 0x00); w(0x21, 'kc'); db(0x19, 0x46, 0xE1)   # b = kc[note] (e, d are free here)
db(0x7D, 0xC6, 0x28, 0x4F); w(0xCD, 'opp')
db(0x7D, 0xF6, 0x78, 0x47); jr(0x18, 'key')
L('off'); db(0x45)
L('key'); db(0x0E, 0x08); w(0xCD, 'opp')
L('done')
db(0xE1, 0xC1, 0xF1, 0xFB, 0xC9)
# ---- opp: register c = b
L('opp')
L('o1'); db(0xDB, 0x01, 0x07); jr(0x38, 'o1')     # busy
db(0x79, 0xD3, 0x00)
L('o2'); db(0xDB, 0x01, 0x07); jr(0x38, 'o2')
db(0x78, 0xD3, 0x01, 0xC9)
# ---- start
L('start')
w(0x21, 0x8000)                                   # RAM: write address ^ 55, read back through the mirror
L('r1'); db(0x7C, 0xAD, 0xEE, 0x55, 0x77, 0x23, 0x7C, 0xFE, 0x84 if FAST else 0xBF); jr(0x20, 'r1')
w(0x21, 0xC000)
L('r2'); db(0x7C, 0xE6, 0xBF, 0xAD, 0xEE, 0x55, 0xBE); w(0xC2, 'bad'); db(0x23, 0x7C, 0xFE, 0xC4 if FAST else 0xFF); jr(0x20, 'r2')
w(0x21, 0); w(0x22, 0x8000); w(0x22, 0x8002); w(0x22, 0x8004)
for v in (0, 0, 0, 0x40, 0x4E, 0x15): out(0x11, v)   # x16, 8 bits; TX and RX on, errors cleared
db(0xDB, 0x20, 0x3C); w(0xC2, 'bad')              # the panel reads FF
w(0x21, 'lcdt')                                   # LCD: rs, byte ... FF
L('l1'); db(0x7E, 0x23, 0xFE, 0xFF); jr(0x28, 'l3')
L('l2'); db(0xF5, 0xDB, 0x30, 0x07); jr(0x38, 'l2'); db(0xF1, 0xB7, 0x7E, 0x23); jr(0x28, 'l0')
db(0xD3, 0x31); jr(0x18, 'l1')
L('l0'); db(0xD3, 0x30); jr(0x18, 'l1')
L('l3')
w(0x21, 'patch')
L('p1'); db(0x7E, 0x23, 0xFE, 0x1F); jr(0x28, 'p2'); db(0x4F, 0x46, 0x23); w(0xCD, 'opp'); jr(0x18, 'p1')
L('p2')
out(0x11, 0x14)                                   # TX off: its empty register would hold INT
db(0xED, 0x56, 0xFB)
L('main'); db(0x76); jr(0x18, 'main')
L('bad'); out(0x30, 0x80); out(0x31, ord('!')); db(0x76)
L('kc')
for n in range(128):                              # KC 4A = A4 at 3.58 MHz; here 4 MHz, 1.9 semitones higher
    k = n - 13
    db(0 if k < 0 else min(7, k // 12) << 4 | (0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14)[k % 12])
L('lcdt')
for v in (0x38, 0x0C, 0x06, 0x01, 0x80): db(0, v)
for c in 'FB-01 te': db(1, ord(c))
db(0, 0xC0)
for c in 'st ROM 1': db(1, ord(c))
db(0xFF)
L('patch')
for r in range(8): db(r, 0)
for ch in range(8):
    db(0x20 + ch, 0xC7, 0x30 + ch, 0, 0x38 + ch, 0)
    for o in range(4):
        s = ch + 8 * o
        db(0x40 + s, 1, 0x60 + s, 0x10 if o == 3 else 0x7F, 0x80 + s, 0x1F, 0xA0 + s, 0, 0xC0 + s, 0, 0xE0 + s, 0x0A)
db(0x12, 0xF0, 0x14, 0x2A, 0x1F)                  # timer B: 16 x 2048 clocks = 8.192 ms
for at, n, k in fix:
    if k == 2: b[at], b[at + 1] = lab[n] & 255, lab[n] >> 8
    else:
        d = lab[n] - at - 1; assert -128 <= d < 128, n; b[at] = d & 255
b.extend(b'\xff' * (32768 - len(b)))
if sys.argv[1].endswith('.mem'):
    open(sys.argv[1], 'w').writelines(f'{b[i + 1]:02x}{b[i]:02x}\n' for i in range(0, 32768, 2))
else:
    open(sys.argv[1], 'wb').write(b)
