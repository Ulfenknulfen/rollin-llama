#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""mkmeg.py: the SWP00 effects (MEG) as microcode for swp00_meg.sv.

The program below is MAME's swp00.cpp effects code (sound_stream_update after
the channel loop, Olivier Galibert) written statement by statement in a small
DSL. Every value gets its own register (SSA within a frame); the persistent
effect state lives in named registers. sim/mu50/meg_interp.cpp runs the same
microcode in C++ and is checked bit-exact against the reference model;
swp00_meg.sv executes it in hardware.

Writes meg_ucode.hex (one 72-bit word per line, for $readmemh), meg_ucode.h
(the same words for the C++ interpreter) and meg_ucode.lst.

Word: op[5:0] d[14:6] a[23:15] b[32:24] k[40:33] x[56:41] (16 bits, signed
where it is an immediate).
"""
import sys, os

OPS = ['NOP', 'MUL', 'MULV', 'ADD', 'SUB', 'LDC', 'LDI', 'ANDM', 'SHL', 'ASR', 'LSR', 'LSAT', 'SAT18',
       'GSTEP', 'LWRAP', 'LWRAPK', 'ALFOB', 'MULU', 'MACZ', 'MAC', 'ACCSH', 'MRD', 'MWR', 'JEQ', 'JMP',
       'END', 'LDR', 'ADDI', 'MOV']
OP = {n: i for i, n in enumerate(OPS)}
REV, CHO, VAR = 0, 1, 2

NREG = 512
# fixed registers
R_ZERO = 0
R_DRY_L, R_DRY_R, R_REV, R_CHO_L, R_CHO_R, R_VAR_L, R_VAR_R = range(1, 8)
R_OUT_L, R_OUT_R = 8, 9

STATE = ['rev_vol', 'cho_vol', 'var_vol', 'var_lfo_phase', 'var_lfo_h_1', 'var_lfo_h_2',
         'var_lfo1a', 'var_lfo2a', 'var_lfo3a', 'var_lfo4a',
         'var_filter_1', 'var_filter_2', 'var_filter_3',
         'var_filter_l_1', 'var_filter_l_2', 'var_filter_l_3', 'var_filter_r_1', 'var_filter_r_2', 'var_filter_r_3',
         'var_filter2_1', 'var_filter2_2a', 'var_filter2_2b', 'var_filter2_3a', 'var_filter2_3b', 'var_filter2_4',
         'var_filter3_1', 'var_filter3_2',
         'var_filterp_l_1', 'var_filterp_l_2', 'var_filterp_l_3', 'var_filterp_l_4', 'var_filterp_l_5', 'var_filterp_l_6',
         'var_filterp_r_1', 'var_filterp_r_2', 'var_filterp_r_3', 'var_filterp_r_4', 'var_filterp_r_5', 'var_filterp_r_6',
         'var_h1', 'var_h2', 'var_h3', 'var_h4',
         'cho_lfo_phase', 'cho_filter_l_1', 'cho_filter_l_2', 'cho_filter_l_3',
         'cho_filter_r_1', 'cho_filter_r_2', 'cho_filter_r_3',
         'rev_filter_1', 'rev_filter_2', 'rev_filter_3', 'rev_hist_a', 'rev_hist_b', 'rev_hist_c', 'rev_hist_d']
S = {n: 16 + i for i, n in enumerate(STATE)}
FIRST_TEMP = 16 + len(STATE)


class Prog:
    def __init__(self):
        self.code = []
        self.next = FIRST_TEMP
        self.hi = FIRST_TEMP
        self.labels = {}
        self.fix = []

    def emit(self, op, d=0, a=0, b=0, k=0, x=0, note=''):
        self.code.append([OP[op], d, a, b, k, x, note])

    def t(self):
        r = self.next
        self.next += 1
        self.hi = max(self.hi, self.next)
        assert self.next <= NREG, 'out of registers'
        return r

    # ---- arithmetic, each returns a fresh register
    def op3(self, op, a=0, b=0, k=0, x=0):
        d = self.t(); self.emit(op, d, a, b, k, x); return d

    def m7(self, v, k): return self.op3('MUL', v, 0, k, 7)
    def m9(self, v, k): return self.op3('MUL', v, 0, k, 9)
    def m7v(self, v, m): return self.op3('MULV', v, m, 0, 7)
    def m9v(self, v, m): return self.op3('MULV', v, m, 0, 9)
    def mulv(self, v, m, sh): return self.op3('MULV', v, m, 0, sh)
    def add(self, *v):
        r = v[0]
        for y in v[1:]:
            r = self.op3('ADD', r, y)
        return r
    def sub(self, a, b): return self.op3('SUB', a, b)
    def ldc(self, k): return self.op3('LDC', 0, 0, k)          # m_const[k], raw
    def ldr(self, k): return self.op3('LDR', 0, 0, k)          # rext(k)
    def ldi(self, val, sh=0):
        assert -32768 <= val < 32768
        return self.op3('LDI', 0, 0, sh, val & 0xffff)
    def andm(self, a, bits): return self.op3('ANDM', a, 0, bits)
    def shl(self, a, n): return self.op3('SHL', a, 0, n)
    def asr(self, a, n): return self.op3('ASR', a, 0, n)
    def lsr(self, a, n): return self.op3('LSR', a, 0, n)
    def addi(self, a, imm): return self.op3('ADDI', a, 0, 0, imm & 0xffff)
    def lsat(self, a): return self.op3('LSAT', a)
    def sat18(self, a): return self.op3('SAT18', a)
    def gstep(self, k): return self.op3('GSTEP', 0, 0, k)
    def lwrap(self, ph, dl): return self.op3('LWRAP', ph, dl)
    def lwrapk(self, ph, imm): return self.op3('LWRAPK', ph, 0, 0, imm & 0xffff)
    def mulu(self, a, b): return self.op3('MULU', a, b)
    def mov(self, d, a): self.emit('MOV', d, a)

    def mac2(self, a1, b1, a2, b2, sh):
        self.emit('MACZ')
        self.emit('MAC', 0, a1, b1)
        self.emit('MAC', 0, a2, b2)
        return self.op3('ACCSH', 0, 0, sh)

    # ---- delay memory
    def r(self, buf, offreg, idx=0, plus=0):
        return self.op3('MRD', idx, plus, offreg // 3, buf)
    def w(self, buf, offreg, v):
        self.emit('MWR', 0, v, 0, offreg // 3, buf)

    # ---- MAME's helpers
    def lfo_step(self, st, reg):
        self.mov(st, self.andm(self.add(st, self.gstep(reg)), 23))
    def lfo_wrap(self, ph, delta_reg): return self.lwrap(ph, delta_reg)
    def lfo_wrap_reg(self, ph, k): return self.lwrap(ph, self.ldr(k))
    def lfo_scale(self, ph, k): return self.lsat(self.shl(self.sub(ph, self.shl(self.ldr(k), 13)), 2))
    def lfo_mod(self, ph, k): return self.addi(self.asr(self.m9(ph, k), 13), 0x200)
    def filtered_lfo_step(self, pos, ph, deltareg, post, scale, fb):
        x = ph if deltareg == -1 else self.lwrapk(ph, deltareg)      # (MAME passes the register number)
        p1 = self.lsat(self.sub(x, self.shl(self.ldr(post), 13)))
        s1 = self.gstep(scale)
        s2 = self.sub(self.ldi(1, 22), self.gstep(fb))
        self.mov(pos, self.mac2(s1, p1, s2, pos, 22))
    def alfo(self, ph, delta, level, offreg, sub):
        lp = self.lwrap(ph, delta)
        off = self.ldr(offreg)
        if sub:
            off = self.sub(R_ZERO, off)
        base = self.add(self.mulv(lp, self.ldr(level), 19), self.shl(off, 3))
        return self.op3('ALFOB', base)
    def rlfo(self, buf, offreg, ph, delta, level):
        lp = self.lwrap(ph, delta)
        o = self.mulu(lp, self.ldr(level))
        i = self.lsr(o, 22)
        f = self.andm(o, 22)
        g = self.sub(self.ldi(1, 22), f)
        v0 = self.r(buf, offreg, i, 0)
        v1 = self.r(buf, offreg, i, 1)
        return self.mac2(v1, f, v0, g, 22)
    def rlfo2(self, buf, offreg, offset):
        i = self.asr(offset, 11)
        f = self.andm(offset, 11)
        g = self.sub(self.ldi(0x800), f)
        v0 = self.r(buf, offreg, i, 0)
        v1 = self.r(buf, offreg, i, 1)
        return self.mac2(v1, f, v0, g, 11)

    def label(self, n): self.labels[n] = len(self.code)
    def jeq(self, variant, lab): self.fix.append((len(self.code), lab)); self.emit('JEQ', 0, 0, 0, variant, 0)
    def jmp(self, lab): self.fix.append((len(self.code), lab)); self.emit('JMP')


def build():
    p = Prog()
    s = S
    # ===================================================== variation
    p.mov(s['var_vol'], p.add(p.m9(s['var_vol'], 0xbd), p.ldc(0xbc)))
    var_l = p.m7(R_VAR_L, 0x04)
    var_r = p.m7(R_VAR_R, 0x07)
    var_out_l = p.t(); var_out_r = p.t()
    base_next = p.next
    p.jeq(1, 'v40'); p.jeq(2, 'v80'); p.jeq(3, 'vc0')
    # ---------------- 0x00
    a = p.add(p.m7(s['var_filter_l_1'], 0x7e), p.m7(var_l, 0x7f), p.m9(s['var_filter_l_2'], 0x80))
    fl = p.add(p.m7(s['var_filter_l_2'], 0xa7), p.m7(a, 0xa8), p.m9(s['var_filter_l_3'], 0xa9))
    p.mov(s['var_filter_l_1'], var_l); p.mov(s['var_filter_l_2'], a); p.mov(s['var_filter_l_3'], fl)
    b = p.add(p.m7(s['var_filter_r_1'], 0x98), p.m7(var_r, 0x99), p.m9(s['var_filter_r_2'], 0x9a))
    fr = p.add(p.m7(s['var_filter_r_2'], 0x9b), p.m7(b, 0x9c), p.m9(s['var_filter_r_3'], 0x9d))
    p.mov(s['var_filter_r_1'], var_r); p.mov(s['var_filter_r_2'], b); p.mov(s['var_filter_r_3'], fr)
    p.lfo_step(s['var_lfo_phase'], 0x77)
    ph2 = p.andm(p.m7(p.m7(s['var_lfo_phase'], 0x6d), 0x70), 23)
    p.filtered_lfo_step(s['var_lfo1a'], s['var_lfo_phase'], 0x6e, 0x6f, 0x72, 0x71)
    p.filtered_lfo_step(s['var_lfo2a'], s['var_lfo_phase'], 0x79, 0x7a, 0x7c, 0x7b)
    p.filtered_lfo_step(s['var_lfo3a'], s['var_lfo_phase'], 0x88, 0x89, 0x8b, 0x8a)
    lfo1b = p.lfo_scale(s['var_lfo1a'], 0x73)
    lfo2b = p.lfo_scale(s['var_lfo1a'], 0x7d)
    lfo3b = p.lfo_scale(s['var_lfo1a'], 0x8c)
    lfo1c = p.lfo_wrap_reg(ph2, 0x74)
    lfo2c = p.lfo_wrap_reg(ph2, 0x84)
    lfo3c = p.lfo_wrap_reg(ph2, 0x8d)
    p.filtered_lfo_step(s['var_lfo4a'], lfo3c, -1, 0x8e, 0x90, 0x8f)
    lfo4b = p.lfo_scale(s['var_lfo4a'], 0x91)
    tap1 = p.rlfo2(VAR, 0x78, p.add(p.m9(lfo1b, 0x75), p.m9(lfo1c, 0x76)))
    tap2 = p.rlfo2(VAR, 0x87, p.add(p.m9(lfo2b, 0x85), p.m9(lfo2c, 0x86)))
    tap3 = p.rlfo2(VAR, 0x99, p.add(p.m9(lfo3b, 0x95), p.m9(lfo3c, 0x96)))
    tap4 = p.rlfo2(VAR, 0xa8, p.m9(lfo4b, 0xa5))
    mod1 = p.lfo_mod(lfo1b, 0x83)
    mod2 = p.lfo_mod(lfo2b, 0x94)
    mod3 = p.lfo_mod(lfo3b, 0xa4)
    p.mov(s['var_lfo_h_1'], p.add(p.m9(s['var_lfo_h_1'], 0x9e), p.m9(tap1, 0x9f)))
    p.mov(s['var_lfo_h_2'], p.add(p.m9(s['var_lfo_h_2'], 0xa0), p.m9(tap1, 0xa1)))
    p.w(VAR, 0xae, p.add(fl, p.m9(fr, 0xaa), p.m9(s['var_lfo_h_1'], 0xab), p.m9(s['var_lfo_h_2'], 0xac)))
    p.w(VAR, 0xb1, p.add(p.m9(fr, 0xad), p.m9(s['var_lfo_h_1'], 0xae), p.m9(s['var_lfo_h_2'], 0xaf)))
    p.mov(var_out_l, p.add(p.m9(fl, 0xb2), p.m9(fr, 0xb3), p.m9(p.m9v(tap2, mod1), 0xb4), p.m9(p.m9v(tap3, mod3), 0xb5), p.m9(tap4, 0xb6)))
    p.mov(var_out_r, p.add(p.m9(fl, 0xb7), p.m9(fr, 0xb8), p.m9(p.m9v(tap2, mod2), 0xb9), p.m9(p.m9v(tap3, mod3), 0xba), p.m9(tap4, 0xbb)))
    p.jmp('cho')
    hi = p.next
    # ---------------- 0x40
    p.next = base_next
    p.label('v40')
    a = p.add(p.m7(s['var_filter_l_1'], 0x6d), p.m7(var_l, 0x6e), p.m9(s['var_filter_l_2'], 0x6f))
    fl = p.add(p.m7(s['var_filter_l_2'], 0x70), p.m7(a, 0x71), p.m9(s['var_filter_l_3'], 0x72))
    p.mov(s['var_filter_l_1'], var_l); p.mov(s['var_filter_l_2'], a); p.mov(s['var_filter_l_3'], fl)
    b = p.add(p.m7(s['var_filter_r_1'], 0x73), p.m7(var_r, 0x74), p.m9(s['var_filter_r_2'], 0x75))
    fr = p.add(p.m7(s['var_filter_r_2'], 0x76), p.m7(b, 0x77), p.m9(s['var_filter_r_3'], 0x78))
    p.mov(s['var_filter_r_1'], var_r); p.mov(s['var_filter_r_2'], b); p.mov(s['var_filter_r_3'], fr)
    fp = lambda n: s['var_filterp_' + n]
    raw_l = p.add(p.m9(fp('l_4'), 0x7b), p.m9(fp('l_5'), 0x7c), p.m9(fp('l_6'), 0x7d))
    raw_r = p.add(p.m9(fp('r_4'), 0x7e), p.m9(fp('r_5'), 0x7f), p.m9(fp('r_6'), 0x80))
    o_l = p.add(p.m9(raw_l, 0xa3), p.m9(fp('r_3'), 0xa4), p.m9(fp('r_5'), 0xa5))
    o_r = p.m9(raw_r, 0xa7)
    p.lfo_step(s['var_lfo_phase'], 0x79)
    alfo_l = p.sub(p.ldi(0x200), p.alfo(s['var_lfo_phase'], R_ZERO, 0x83, 0x82, False))
    alfo_r = p.sub(p.ldi(0x200), p.alfo(s['var_lfo_phase'], p.ldc(0x9c), 0x9e, 0x9d, False))
    l1 = p.add(p.m9(fl, 0x84), p.m9(fr, 0x85), p.m9(raw_l, 0x86), p.m9(raw_r, 0x87))
    l2 = p.add(fp('l_1'), p.m9v(p.sub(fp('l_2'), l1), alfo_l)); p.mov(fp('l_1'), l1)
    l3 = p.add(fp('l_2'), p.m9v(p.sub(fp('l_3'), l2), alfo_l)); p.mov(fp('l_2'), l2)
    l4 = p.add(fp('l_3'), p.m9v(p.sub(fp('l_4'), l3), alfo_l)); p.mov(fp('l_3'), l3)
    l5 = p.add(fp('l_4'), p.m9v(p.sub(fp('l_5'), l4), alfo_l)); p.mov(fp('l_4'), l4)
    p.mov(fp('l_6'), p.add(fp('l_5'), p.m9v(p.sub(fp('l_6'), l5), alfo_l))); p.mov(fp('l_5'), l5)
    r1 = p.add(p.m9(fr, 0x9f), p.m9(raw_l, 0xa0), p.m9(raw_r, 0xa1))
    r2 = p.add(fp('r_1'), p.m9v(p.sub(fp('r_2'), r1), alfo_r)); p.mov(fp('r_1'), r1)
    r3 = p.add(fp('r_2'), p.m9v(p.sub(fp('r_3'), r2), alfo_r)); p.mov(fp('r_2'), r2)
    r4 = p.add(fp('r_3'), p.m9v(p.sub(fp('r_4'), r3), alfo_r)); p.mov(fp('r_3'), r3)
    r5 = p.add(fp('r_4'), p.m9v(p.sub(fp('r_5'), r4), alfo_r)); p.mov(fp('r_4'), r4)
    p.mov(fp('r_6'), p.add(fp('r_5'), p.m9v(p.sub(fp('r_6'), r5), alfo_r))); p.mov(fp('r_5'), r5)
    p.mov(var_out_l, p.add(o_l, p.m9(fl, 0xa2)))
    p.mov(var_out_r, p.add(o_r, p.m9(fr, 0xa6)))
    p.jmp('cho')
    hi = max(hi, p.next)
    # ---------------- 0x80
    p.next = base_next
    p.label('v80')
    vm = p.add(p.m9(var_l, 0x6d), p.m9(var_r, 0x6e))
    f2 = p.add(p.m7(s['var_filter_1'], 0x6f), p.m7(vm, 0x70), p.m9(s['var_filter_2'], 0x71))
    vf = p.add(p.m7(s['var_filter_2'], 0x72), p.m7(f2, 0x73), p.m9(s['var_filter_3'], 0x74))
    p.mov(s['var_filter_1'], vm); p.mov(s['var_filter_2'], f2); p.mov(s['var_filter_3'], vf)
    p.w(VAR, 0x7e, p.add(p.m9(p.r(VAR, 0x6c), 0x7b), p.m9(vm, 0x7c)))
    tap0 = p.add(p.m7(p.r(VAR, 0x6c), 0x7e), p.m7(vm, 0x7f))
    p.w(VAR, 0x84, p.add(p.m9(p.r(VAR, 0x78), 0x81), p.m9(tap0, 0x82)))
    f3_1 = p.r(VAR, 0x6f)
    f3_2 = p.add(p.m7(s['var_filter2_1'], 0x77), p.m7(f3_1, 0x78), p.m9(s['var_filter3_2'], 0x79))
    p.w(VAR, 0x87, p.add(p.m7(p.r(VAR, 0x78), 0x84), p.m7(tap0, 0x85), p.m9(f3_2, 0x86)))
    p.mov(s['var_filter3_1'], f3_1); p.mov(s['var_filter3_2'], f3_2)
    tap1 = p.add(*[p.m9(p.r(VAR, o), k) for o, k in ((0x6f, 0x99), (0x72, 0x9a), (0x75, 0x9b), (0x8d, 0x9c), (0x90, 0x9d), (0x93, 0x9e), (0x96, 0x9f))])
    tap2 = p.add(*[p.m9(p.r(VAR, o), k) for o, k in ((0x9f, 0xb4), (0xa2, 0xb5), (0xa5, 0xb6), (0xa8, 0xb7), (0xab, 0xb8), (0xae, 0xb9), (0xb1, 0xba))])
    p.w(VAR, 0xb7, tap1)
    p.w(VAR, 0xba, tap2)
    tap2b = p.add(tap2, p.m9(p.r(REV, 0xb4), 0xbb))
    p.w(VAR, 0x8a, p.add(p.m9(p.r(VAR, 0x7b), 0x88), p.m9(tap2b, 0x89)))
    gate_l = p.add(p.m7(p.r(VAR, 0x7b), 0x8b), p.m7(tap2b, 0x8c))
    tap1b = p.add(tap1, p.m9(p.r(REV, 0x99), 0xa0))
    p.w(VAR, 0x9c, p.add(p.m9(p.r(VAR, 0x81), 0x8e), p.m9(tap1b, 0x8f)))
    gate_r = p.add(p.m7(p.r(VAR, 0x7b), 0x8b), p.m7(tap1b, 0x8c))
    d1 = p.sat18(p.m7(vf, 0x76))
    d2 = p.sat18(p.m7(d1, 0x83))
    d3 = p.sat18(p.m7(d2, 0x87))
    d4 = p.sat18(p.m7(d3, 0x8a))
    d5 = p.sat18(p.m7(d4, 0x8d))
    d6 = p.sat18(p.m7(d5, 0x90))
    disto = p.m9(p.add(p.m9(d1, 0x91), p.m9(d2, 0x92), p.m9(d3, 0x93), p.m9(d4, 0x94), p.m9(d5, 0x95), p.m9(d6, 0x96)), 0xa1)
    g = lambda n: s['var_filter2_' + n]
    f22 = p.add(p.m7(g('1'), 0xa2), p.m7(disto, 0xa3), p.m9(g('2a'), 0xa4))
    f23 = p.add(p.m7(g('3b'), 0xa5), p.m7(g('3a'), 0xa6), p.m7(g('2b'), 0xa7), p.m7(g('2a'), 0xa8), p.m7(f22, 0xa9))
    f24 = p.add(p.m7(g('3a'), 0xaa), p.m7(f23, 0xab), p.m9(g('4'), 0xac))
    p.mov(g('1'), disto)
    p.mov(g('2b'), g('2a')); p.mov(g('2a'), f22)
    p.mov(g('3b'), g('3a')); p.mov(g('3a'), f23)
    p.mov(g('4'), f24)
    p.mov(var_out_l, p.add(p.m9(var_l, 0xad), p.m9(gate_l, 0xaf), p.m9(f24, 0xb0)))
    p.mov(var_out_r, p.add(p.m9(var_r, 0xb1), p.m9(gate_r, 0xb2), p.m9(f24, 0xb3)))
    p.jmp('cho')
    hi = max(hi, p.next)
    # ---------------- 0xc0
    p.next = base_next
    p.label('vc0')
    vm = p.add(p.m9(var_l, 0x6d), p.m9(var_r, 0x6e))
    f2 = p.add(p.m7(s['var_filter_1'], 0x6f), p.m7(vm, 0x70), p.m9(s['var_filter_2'], 0x71))
    vf = p.add(p.m7(s['var_filter_2'], 0x72), p.m7(f2, 0x73), p.m9(s['var_filter_3'], 0x74))
    p.mov(s['var_filter_1'], vm); p.mov(s['var_filter_2'], f2); p.mov(s['var_filter_3'], vf)
    t1a = p.r(VAR, 0x6c); t1b = p.r(VAR, 0x6f); t1c = p.r(VAR, 0x72)
    p.w(VAR, 0x75, p.add(vf, p.m9(t1a, 0x75)))
    p.w(VAR, 0x78, p.add(p.m9(t1b, 0x76), p.m9(t1a, 0x77)))
    t2a = p.add(p.m7(t1b, 0x78), p.m7(t1a, 0x79))
    p.w(VAR, 0x7b, p.add(p.m9(t1b, 0x7a), p.m9(t2a, 0x7b)))
    t2b = p.add(p.m7(t1c, 0x7c), p.m7(t2a, 0x7d))
    t1d = p.r(VAR, 0x9c); t1e = p.r(VAR, 0x9f)
    p.w(VAR, 0xa8, p.add(p.m9(s['var_h1'], 0xa5), p.m9(t1d, 0xa6), p.m9(t2b, 0xa7))); p.mov(s['var_h1'], t1d)
    p.w(VAR, 0xae, p.add(p.m9(s['var_h2'], 0xa8), p.m9(t1e, 0xa9), p.m9(t2b, 0xaa))); p.mov(s['var_h2'], t1e)
    t1f = p.r(VAR, 0xab); t1g = p.r(VAR, 0xb1)
    p.w(VAR, 0xb7, p.add(p.m9(s['var_h3'], 0xb3), p.m9(t1f, 0xb4), p.m9(t2b, 0xb5))); p.mov(s['var_h3'], t1f)
    p.w(VAR, 0xba, p.add(p.m9(s['var_h4'], 0xb6), p.m9(t1g, 0xb7), p.m9(t2b, 0xb8))); p.mov(s['var_h4'], t1g)
    t1h = p.r(VAR, 0x7e)
    t3a = p.add(p.m9(p.add(p.r(VAR, 0x81), p.r(VAR, 0x84), p.r(VAR, 0x87), p.r(VAR, 0x8a)), 0x8f), p.m9(t1h, 0x93))
    t3b = p.r(VAR, 0xa5)
    p.w(VAR, 0xb4, p.add(p.m9(t3b, 0xaf), p.m9(t3a, 0xb0)))
    o_l = p.add(p.m7(t3b, 0xb1), p.m7(t3a, 0xb2))
    t4a = p.add(p.m9(p.add(p.r(VAR, 0x8d), p.r(VAR, 0x90), p.r(VAR, 0x93), p.r(VAR, 0x96)), 0x9c), p.m9(t1h, 0xa0))
    t4b = p.r(VAR, 0x99)
    p.w(VAR, 0xa2, p.add(p.m9(t4b, 0xa1), p.m9(t4a, 0xa2)))
    o_r = p.add(p.m7(t4b, 0xa3), p.m7(t4a, 0xa4))
    a = p.add(p.m7(s['var_filter_l_1'], 0x80), p.m7(var_l, 0x81), p.m9(s['var_filter_l_2'], 0x82))
    fl = p.add(p.m7(s['var_filter_l_2'], 0x83), p.m7(a, 0x84), p.m9(s['var_filter_l_3'], 0x85))
    p.mov(s['var_filter_l_1'], var_l); p.mov(s['var_filter_l_2'], a); p.mov(s['var_filter_l_3'], fl)
    b = p.add(p.m7(s['var_filter_r_1'], 0x6f), p.m7(var_r, 0x70), p.m9(s['var_filter_r_2'], 0x71))
    fr = p.add(p.m7(s['var_filter_r_2'], 0x72), p.m7(b, 0x73), p.m9(s['var_filter_r_3'], 0x74))
    p.mov(s['var_filter_r_1'], var_r); p.mov(s['var_filter_r_2'], b); p.mov(s['var_filter_r_3'], fr)
    w_l = p.add(p.m7(fl, 0x94), p.m7(fr, 0x95))
    w_r = p.m7(fr, 0x88)
    p.lfo_step(s['var_lfo_phase'], 0x7e)
    amp = p.alfo(s['var_lfo_phase'], R_ZERO, 0x86, 0x87, True)
    fp = lambda n: s['var_filterp_' + n]
    p.mov(fp('l_1'), p.add(p.m9v(p.add(p.m9(fp('l_1'), 0x89), p.m9(fp('l_2'), 0x8a), w_l), amp), p.m9(fp('l_1'), 0x8b)))
    p.mov(fp('l_2'), p.add(p.m9v(fp('l_1'), amp), p.m9(fp('l_2'), 0x8d)))
    p.mov(fp('r_1'), p.add(p.m9v(p.add(p.m9(fp('r_1'), 0x96), p.m9(fp('r_2'), 0x97), w_r), amp), p.m9(fp('r_1'), 0x98)))
    p.mov(fp('r_2'), p.add(p.m9v(fp('r_1'), amp), p.m9(fp('r_2'), 0x9a)))
    p.mov(var_out_l, p.add(p.m9(fl, 0xb9), p.m9(fp('l_1'), 0xba), p.m9(o_l, 0xbb)))
    p.mov(var_out_r, p.add(p.m9(fr, 0xab), p.m9(var_r, 0xac), p.m9(fp('r_1'), 0xad), p.m9(o_r, 0xae)))
    hi = max(hi, p.next)
    p.next = hi
    # ===================================================== chorus
    p.label('cho')
    p.mov(s['cho_vol'], p.add(p.m9(s['cho_vol'], 0x58), p.ldc(0x57)))
    cho_l = p.add(p.m7(R_CHO_L, 0x02), p.m9v(p.m7(var_out_l, 0x03), s['var_vol']))
    cho_r = p.add(p.m7(R_CHO_R, 0x05), p.m9v(p.m7(var_out_r, 0x06), s['var_vol']))
    p.lfo_step(s['cho_lfo_phase'], 0x09)
    c1 = p.rlfo(CHO, 0x1b, s['cho_lfo_phase'], R_ZERO, 0x1a)
    c2 = p.rlfo(CHO, 0x2a, s['cho_lfo_phase'], p.ldc(0x25), 0x28)
    c3 = p.rlfo(CHO, 0x39, s['cho_lfo_phase'], p.ldc(0x34), 0x37)
    r2 = p.add(p.m7(s['cho_filter_r_1'], 0x3c), p.m7(cho_r, 0x3d), p.m9(s['cho_filter_r_2'], 0x3e))
    fr = p.add(p.m7(s['cho_filter_r_2'], 0x3f), p.m7(r2, 0x40), p.m9(s['cho_filter_r_3'], 0x41))
    p.mov(s['cho_filter_r_1'], cho_r); p.mov(s['cho_filter_r_2'], r2); p.mov(s['cho_filter_r_3'], fr)
    l2 = p.add(p.m7(s['cho_filter_l_1'], 0x49), p.m7(cho_l, 0x4a), p.m9(s['cho_filter_l_2'], 0x4b))
    fl = p.add(p.m7(s['cho_filter_l_2'], 0x4c), p.m7(l2, 0x4d), p.m9(s['cho_filter_l_3'], 0x4e))
    p.mov(s['cho_filter_l_1'], cho_l); p.mov(s['cho_filter_l_2'], l2); p.mov(s['cho_filter_l_3'], fl)
    p.w(CHO, 0x42, p.add(p.m9(c2, 0x42), fr))
    p.w(CHO, 0x51, p.add(p.m9(c1, 0x4f), fl, p.m9(fr, 0x50)))
    cho_out_l = p.add(p.m9(c1, 0x60), p.m9(c3, 0x61))
    cho_out_r = p.add(p.m9(c2, 0x69), p.m9(c3, 0x6a))
    # ===================================================== reverb
    p.mov(s['rev_vol'], p.add(p.m9(s['rev_vol'], 0x0c), p.ldc(0x0b)))
    rev = p.m7(R_REV, 0x11)
    rev = p.add(rev, p.m9v(p.add(p.m7(cho_out_l, 0x12), p.m7(cho_out_r, 0x13)), s['cho_vol']))
    rev = p.add(rev, p.m9v(p.add(p.m7(var_out_l, 0x14), p.m7(var_out_r, 0x15)), s['var_vol']))
    f2 = p.add(p.m7(s['rev_filter_1'], 0x2d), p.m7(rev, 0x2e), p.m9(s['rev_filter_2'], 0x2f))
    rf = p.add(p.m7(s['rev_filter_2'], 0x30), p.m7(f2, 0x31), p.m9(s['rev_filter_3'], 0x32))
    p.mov(s['rev_filter_1'], rev); p.mov(s['rev_filter_2'], f2); p.mov(s['rev_filter_3'], rf)
    p.w(REV, 0x30, p.add(p.m9(p.r(REV, 0x21), 0x29), p.m9(p.r(REV, 0x18), 0x2a)))
    p.w(REV, 0x33, p.add(p.m9(p.r(REV, 0x1b), 0x33), rf))
    rev_1 = p.add(p.m7(p.r(REV, 0x33), 0x2b), p.m7(p.r(REV, 0x18), 0x2c))
    rev_2 = p.add(p.m7(p.r(REV, 0x27), 0x3a), p.m7(rev_1, 0x3b))
    p.w(REV, 0x3f, p.add(p.m9(p.r(REV, 0x39), 0x38), p.m9(rev_1, 0x39)))
    p.w(REV, 0x5d, p.add(p.m9(s['rev_hist_a'], 0x59), p.m9(p.r(REV, 0x24), 0x5a), p.m9(rev_2, 0x5b)))
    p.mov(s['rev_hist_a'], p.r(REV, 0x24))
    p.w(REV, 0x63, p.add(p.m9(s['rev_hist_b'], 0x5c), p.m9(p.r(REV, 0x54), 0x5d), p.m9(rev_2, 0x5e)))
    p.mov(s['rev_hist_b'], p.r(REV, 0x54))
    p.w(REV, 0x69, p.add(p.m9(s['rev_hist_c'], 0x62), p.m9(p.r(REV, 0x5a), 0x63), p.m9(rev_2, 0x64)))
    p.mov(s['rev_hist_c'], p.r(REV, 0x63))
    p.w(REV, 0x6c, p.add(p.m9(s['rev_hist_d'], 0x65), p.m9(p.r(REV, 0x60), 0x66), p.m9(rev_2, 0x67)))
    p.mov(s['rev_hist_d'], p.r(REV, 0x66))
    bl = p.add(p.m9(p.add(p.r(REV, 0x00), p.r(REV, 0x03), p.r(REV, 0x06), p.r(REV, 0x09)), 0x1c), p.m9(p.r(REV, 0xbd), 0x1b))
    p.w(REV, 0x48, p.add(p.m9(p.r(REV, 0x36), 0x45), p.m9(bl, 0x46)))
    rev_out_l = p.add(p.m7(p.r(REV, 0x36), 0x47), p.m7(bl, 0x48))
    br = p.add(p.m9(p.add(p.r(REV, 0x0c), p.r(REV, 0x0f), p.r(REV, 0x12), p.r(REV, 0x15)), 0x21), p.m9(p.r(REV, 0xbd), 0x20))
    p.w(REV, 0x48, p.add(p.m9(p.r(REV, 0x36), 0x51), p.m9(br, 0x52)))
    rev_out_r = p.add(p.m7(p.r(REV, 0x36), 0x53), p.m7(br, 0x54))
    # ===================================================== dry
    dl = p.m7(R_DRY_L, 0xbe)
    dr = p.m7(R_DRY_R, 0x01)
    p.mov(R_OUT_L, p.add(dl, p.add(p.add(p.m9v(rev_out_l, s['rev_vol']), p.m9v(p.m9(cho_out_l, 0x17), s['cho_vol'])), p.m9v(p.m9(var_out_l, 0x18), s['var_vol']))))
    p.mov(R_OUT_R, p.add(dr, p.add(p.add(p.m9v(rev_out_r, s['rev_vol']), p.m9v(p.m9(cho_out_r, 0x0e), s['cho_vol'])), p.m9v(p.m9(var_out_r, 0x0f), s['var_vol']))))
    p.emit('END')
    if os.environ.get('NOSCHED') is None:
        # jumps keep their label name in the note until fixed up
        for at, lab in p.fix: p.code[at][6] = lab
        p.code, p.labels = schedule(p.code, p.labels)
        p.fix = [(i, c[6]) for i, c in enumerate(p.code) if OPS[c[0]] in ('JEQ', 'JMP')]
    for at, lab in p.fix:
        p.code[at][5] = p.labels[lab]
    return p


def reads_writes(c):
    """registers (and the accumulator 'acc', memory order 'mem') an op reads and writes"""
    op, d, a, b, k, x, _ = c
    n = OPS[op]
    rd, wr = set(), set()
    uses_a = n not in ('NOP', 'LDC', 'LDI', 'GSTEP', 'LDR', 'MACZ', 'ACCSH', 'JEQ', 'JMP', 'END')
    uses_b = n in ('MULV', 'ADD', 'SUB', 'LWRAP', 'MULU', 'MAC')
    if uses_a: rd.add(a)
    if uses_b: rd.add(b)
    if n in ('MACZ',): wr.add('acc')
    if n == 'MAC': rd.add('acc'); wr.add('acc')
    if n == 'ACCSH': rd.add('acc')
    if n in ('MRD', 'MWR'): rd.add('mem'); wr.add('mem')
    if n not in ('NOP', 'MACZ', 'MAC', 'MWR', 'JEQ', 'JMP', 'END') and d != 0: wr.add(d)
    rd.discard(0)
    return rd, wr


LAT = {'MUL': 4, 'MULV': 4, 'MULU': 4, 'MAC': 4, 'MACZ': 4, 'MRD': 16}


def schedule(code, labels):
    """list-schedule each basic block: reads early, keeping every dependence
    (register, accumulator, memory order); jumps, labels and END stay put"""
    cuts = sorted(set([0, len(code)] + list(labels.values()) +
                      [i + 1 for i, c in enumerate(code) if OPS[c[0]] in ('JEQ', 'JMP', 'END')]))
    out = []
    remap = {}
    start = {}
    for lo, hi in zip(cuts, cuts[1:]):
        start[lo] = len(out)
        blk = list(range(lo, hi))
        tail = [i for i in blk if OPS[code[i][0]] in ('JEQ', 'JMP', 'END')]
        body = [i for i in blk if i not in tail]
        # dependences: an op depends on the last writer of what it reads (RAW),
        # the readers since the last write of what it writes (WAR) and the last writer (WAW)
        deps = {i: set() for i in body}
        last_w, readers = {}, {}
        for i in body:
            rd, wr = reads_writes(code[i])
            for r in rd:
                if r in last_w: deps[i].add(last_w[r])
            for r in wr:
                if r in last_w: deps[i].add(last_w[r])
                for j in readers.get(r, ()):
                    if j != i: deps[i].add(j)
            for r in rd: readers.setdefault(r, set()).add(i)
            for r in wr: last_w[r] = i; readers[r] = set()
        succ = {i: [] for i in body}
        for i in body:
            for j in deps[i]: succ[j].append(i)
        prio = {}
        for i in reversed(body):
            prio[i] = LAT.get(OPS[code[i][0]], 1) + max((prio[j] for j in succ[i]), default=0)
        left = {i: len(deps[i]) for i in body}
        ready = [i for i in body if left[i] == 0]
        order = []
        while ready:
            ready.sort(key=lambda i: (-prio[i], i))
            i = ready.pop(0)
            order.append(i)
            for j in succ[i]:
                left[j] -= 1
                if left[j] == 0: ready.append(j)
        assert len(order) == len(body)
        for i in order + tail:
            remap[i] = len(out)
            out.append(code[i])
    newlabels = {n: start.get(v, len(out)) for n, v in labels.items()}
    return out, newlabels


def word(c):
    op, d, a, b, k, x, _ = c
    return op | d << 6 | a << 15 | b << 24 | k << 33 | (x & 0xffff) << 41


def main():
    p = build()
    out = os.path.dirname(os.path.abspath(__file__))
    nread = sum(1 for c in p.code if c[0] == OP['MRD']); nwrite = sum(1 for c in p.code if c[0] == OP['MWR'])
    with open(os.path.join(out, 'meg_ucode.hex'), 'w') as f:
        for c in p.code:
            f.write('%018x\n' % word(c))
    with open(os.path.join(out, '../../sim/mu50/meg_ucode.h'), 'w') as f:
        f.write('// generated by hdl/mu50/mkmeg.py\n#pragma once\n#include <cstdint>\n')
        f.write('static const unsigned MEG_NREG = %d;\nstatic const uint64_t meg_ucode[] = {\n' % p.hi)
        for c in p.code:
            f.write('  0x%015xULL,\n' % word(c))
        f.write('};\n')
    with open(os.path.join(out, 'meg_ucode.lst'), 'w') as f:
        for i, c in enumerate(p.code):
            f.write('%4d  %-6s d=%3d a=%3d b=%3d k=%3d x=%5d\n' % (i, OPS[c[0]], c[1], c[2], c[3], c[4], c[5] if c[5] < 32768 else c[5] - 65536))
    print('%d words, %d registers, %d memory reads, %d writes (in the text)' % (len(p.code), p.hi, nread, nwrite))


if __name__ == '__main__':
    main()
