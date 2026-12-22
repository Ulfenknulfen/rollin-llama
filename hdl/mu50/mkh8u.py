#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""mkh8u.py: microcode for uh8_core.sv, a compact H8/300H, from MAME's h8.lst.

mkh8.py turned every handler into its own logic: exact, and far too big for
the FPGA. This one compiles the same handlers (same parsing, folding and
division rewrite: mkh8.py's) into micro-operations for one small datapath:
eight 32-bit temporaries, the H8's registers, one ALU, the register file
with an index taken from an operand, the flag helpers of h8.cpp, the bus,
the divider. Every statement keeps MAME's order, every memory access is a
micro-op of its own and costs two states, internal(n) n+1: the timing on the
bus is MAME's by construction, as before; how many clocks a micro-op takes
does not matter to it.

Outputs next to this script:
  uh8_ucode.hex  micro-ops, 64 bits each (see the field list below)
  uh8_dec.hex    decode: inst_state -> micro-op address (two levels)
  uh8_core.lst   the micro-code, readable
Arithmetic is 32-bit unsigned everywhere, as mkh8.py's expressions (and the
lockstep with MAME) have it; the one signed test, divxs's q < 0, has its op.
"""
import os, re, sys, itertools, importlib.util

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('mkh8', os.path.join(HERE, 'mkh8.py'))
mk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mk)

# ------------------------------------------------------------------ operands and ops
SRC = {f'T{i}': i for i in range(8)}
SRC.update(PC=8, NPC=9, TMP1=10, TMP2=11, PIR=12, IR0=13, IR1=14, IR2=15, IR3=16, IR4=17,
           CCR=18, TVEC=19, Q=20, R=21, BUSD=22, DQ=23, DR=24, IMM=25, SYSCR=26, ZERO=27, BUSD8=28)
DST_NONE = 31
OPS = ['NOP', 'MOV', 'ADD', 'SUB', 'AND', 'OR', 'XOR', 'SHL', 'SHR', 'MUL', 'NOT', 'LNOT', 'NEG',
       'EQ', 'NE', 'LTU', 'GTU', 'LEU', 'GEU', 'LAND', 'LOR', 'S8', 'S16', 'U8', 'U16', 'SLT',
       'RD8', 'RD16', 'RD32', 'WR8', 'WR16', 'WR32', 'HELP', 'NZV', 'BZ', 'J', 'BUS', 'VCY',
       'DIVU', 'DIVS', 'FIN', 'STATE', 'IRQACK', 'FILT', 'IRQSETUP', 'ILL', 'DONE']
OP = {n: i for i, n in enumerate(OPS)}
HELP = {n: i for i, n in enumerate(mk.HELPERS)}
NZV = {'set_nzv8': 0, 'set_nzv16': 1, 'set_nzv32': 2, 'set_nz16': 3, 'set_nz32': 4}
# word: [63:58] op, [57:53] dst, [52:48] a, [47:43] b, [42:32] spare, [31:0] imm
def word(op, dst=DST_NONE, a=SRC['ZERO'], b=SRC['ZERO'], imm=0):
    return (OP[op] << 58) | (dst << 53) | (a << 48) | (b << 43) | (imm & 0xffffffff)


class Unsupported(Exception):
    pass

# ------------------------------------------------------------------ C expressions
TOK = re.compile(r'\s*(0x[0-9a-fA-F]+(?:ULL|U|L)*|\d+(?:ULL|U|L)*|m_IR\[\d\]|[A-Za-z_]\w*|<<|>>|==|!=|<=|>=|&&|\|\||[-+*/%&|^~!<>?:(),])')
PREC = {'||': 1, '&&': 2, '|': 3, '^': 4, '&': 5, '==': 6, '!=': 6, '<': 7, '>': 7, '<=': 7, '>=': 7,
        '<<': 8, '>>': 8, '+': 9, '-': 9, '*': 10, '/': 10, '%': 10}

def tokenize(s):
    out = []; pos = 0; s = s.strip()
    while pos < len(s):
        m = TOK.match(s, pos)
        if not m:
            raise Unsupported('token at %r' % s[pos:])
        out.append(m.group(1)); pos = m.end()
    return out

def parse_expr(s):
    for k, v in mk.FOLD.items():
        s = s.replace(k, v)
    for f, v in mk.FLAGS.items():
        s = re.sub(r'\b' + f + r'\b', str(v), s)
    toks = tokenize(s); p = [0]
    def peek(): return toks[p[0]] if p[0] < len(toks) else None
    def take(t=None):
        x = toks[p[0]]
        if t and x != t:
            raise Unsupported('expected %s got %s in %s' % (t, x, s))
        p[0] += 1; return x
    def primary():
        t = take()
        if t == '(':
            e = ternary(); take(')'); return e
        if t in ('-', '~', '!'):
            return ('un', t, primary())
        if re.match(r'^(0x|\d)', t):
            return ('num', int(re.sub(r'[ULul]+$', '', t), 0) & 0xffffffff)
        if t.startswith('m_IR['):
            return ('var', 'IR' + t[5])
        if peek() == '(':
            take('('); args = []
            if peek() != ')':
                args.append(ternary())
                while peek() == ',':
                    take(','); args.append(ternary())
            take(')'); return ('call', t, args)
        return ('var', t)
    def binary(minp):
        lhs = primary()
        while True:
            op = peek()
            if op not in PREC or PREC[op] < minp:
                return lhs
            take(); rhs = binary(PREC[op] + 1)
            lhs = ('bin', op, lhs, rhs)
    def ternary():
        c = binary(1)
        if peek() == '?':
            take('?'); a = ternary(); take(':'); b = ternary()
            return ('tern', c, a, b)
        return c
    e = ternary()
    if p[0] != len(toks):
        raise Unsupported('trailing %r in %s' % (toks[p[0]:], s))
    return e

VARS = {'m_PC': 'PC', 'm_NPC': 'NPC', 'm_TMP1': 'TMP1', 'm_TMP2': 'TMP2', 'm_PIR': 'PIR', 'm_CCR': 'CCR',
        'm_taken_irq_vector': 'TVEC', 'q': 'Q', 'r': 'R', 'DQ': 'DQ', 'DR': 'DR'}
BINOP = {'+': 'ADD', '-': 'SUB', '&': 'AND', '|': 'OR', '^': 'XOR', '<<': 'SHL', '>>': 'SHR', '*': 'MUL',
         '==': 'EQ', '!=': 'NE', '<': 'LTU', '>': 'GTU', '<=': 'LEU', '>=': 'GEU', '&&': 'LAND', '||': 'LOR'}
def cfold(op, a, b):
    M = 0xffffffff
    return {'ADD': (a + b) & M, 'SUB': (a - b) & M, 'AND': a & b, 'OR': a | b, 'XOR': a ^ b,
            'SHL': (a << b) & M if b < 32 else 0, 'SHR': a >> b if b < 32 else 0, 'MUL': (a * b) & M,
            'EQ': int(a == b), 'NE': int(a != b), 'LTU': int(a < b), 'GTU': int(a > b), 'LEU': int(a <= b),
            'GEU': int(a >= b), 'LAND': int(bool(a) and bool(b)), 'LOR': int(bool(a) or bool(b))}[op]

# ------------------------------------------------------------------ code generation
class Code:
    def __init__(self):
        self.w = []            # (op, dst, a, b, imm, label_target or None, comment)
        self.labels = {}
        self.nlab = 0
    def emit(self, op, dst=DST_NONE, a='ZERO', b='ZERO', imm=0, target=None, c=''):
        self.w.append([op, dst, a, b, imm, target, c])
    def label(self):
        self.nlab += 1; return 'L%d' % self.nlab
    def place(self, l):
        self.labels[l] = len(self.w)

class HGen:
    """one handler -> micro-ops"""
    def __init__(self, code, name):
        self.c = code; self.name = name; self.free = list(range(8))
    def tmp(self):
        if not self.free:
            raise Unsupported('out of temporaries')
        return 'T%d' % self.free.pop(0)
    def rel(self, o):
        if isinstance(o, str) and re.match(r'^T\d$', o) and int(o[1]) not in self.free:
            self.free.insert(0, int(o[1]))

    # an operand: a source name, or ('imm', v)
    def ev(self, e):
        k = e[0]
        if k == 'num':
            return ('imm', e[1])
        if k == 'var':
            v = e[1]
            if v.startswith('IR'):
                return v
            if v in VARS:
                return VARS[v]
            raise Unsupported('variable ' + v)
        if k == 'un':
            a = self.ev(e[2])
            if isinstance(a, tuple):
                v = a[1]
                return ('imm', {'-': (-v) & 0xffffffff, '~': (~v) & 0xffffffff, '!': int(v == 0)}[e[1]])
            t = self.tmp(); self.c.emit({'-': 'NEG', '~': 'NOT', '!': 'LNOT'}[e[1]], t, self.opnd(a)); self.rel(a); return t
        if k == 'bin':
            op = BINOP.get(e[1])
            if op is None:
                raise Unsupported('operator ' + e[1])
            # divxs: q < 0 is the C int test
            if e[1] == '<' and e[2] == ('var', 'q') and e[3] == ('num', 0):
                op = 'SLT'
            a = self.ev(e[2]); b = self.ev(e[3])
            if isinstance(a, tuple) and isinstance(b, tuple):
                return ('imm', cfold(op, a[1], b[1]))
            return self.alu(op, a, b)
        if k == 'tern':
            cnd = self.ev(e[1])
            if isinstance(cnd, tuple):
                return self.ev(e[2] if cnd[1] else e[3])
            t = self.tmp(); l_else = self.c.label(); l_end = self.c.label()
            self.br_z(cnd, l_else); self.rel(cnd)
            x = self.ev(e[2]); self.mov(t, x); self.rel(x)
            self.c.emit('J', target=l_end); self.c.place(l_else)
            y = self.ev(e[3]); self.mov(t, y); self.rel(y)
            self.c.place(l_end)
            return t
        if k == 'call':
            f, args = e[1], e[2]
            if f in ('s8', 's16', 'u8', 'u16'):
                a = self.ev(args[0])
                if isinstance(a, tuple):
                    v = a[1]
                    v = {'s8': (v & 0xff) - ((v & 0x80) << 1), 's16': (v & 0xffff) - ((v & 0x8000) << 1), 'u8': v & 0xff, 'u16': v & 0xffff}[f]
                    return ('imm', v & 0xffffffff)
                t = self.tmp(); self.c.emit(f.upper(), t, self.opnd(a)); self.rel(a); return t
            if f in ('r8_r', 'r16_r', 'r32_r'):
                src, sh = self.rindex(args[0])
                t = self.tmp(); self.c.emit({'r8_r': 'RD8', 'r16_r': 'RD16', 'r32_r': 'RD32'}[f], t, src, imm=sh)
                self.rel(src); return t
            if f in HELP:
                a = self.ev(args[0]); b = self.ev(args[1]) if len(args) > 1 else ('imm', 0)
                t = self.tmp(); self.help(f, t, a, b); return t
            if f == 'RDBUS16':
                return 'BUSD'
            if f == 'RDBUS8':
                return 'BUSD8'
            raise Unsupported('call ' + f)
        raise Unsupported('node %r' % (e,))

    def opnd(self, o):
        return 'IMM' if isinstance(o, tuple) else o
    def imm_of(self, *os_):
        im = [o[1] for o in os_ if isinstance(o, tuple)]
        return im[0] if im else 0
    def alu(self, op, a, b, dst=None):
        if isinstance(a, tuple) and isinstance(b, tuple):
            raise Unsupported('two immediates')
        t = dst or self.tmp()
        self.c.emit(op, t, self.opnd(a), self.opnd(b), self.imm_of(a, b))
        if t != a: self.rel(a)
        if t != b: self.rel(b)
        return t
    def mov(self, d, s):
        self.c.emit('MOV', d, self.opnd(s), imm=self.imm_of(s))
    def br_z(self, cnd, label):
        if isinstance(cnd, tuple):
            if cnd[1] == 0:
                self.c.emit('J', target=label)
            return
        self.c.emit('BZ', a=cnd, target=label)
    def help(self, f, t, a, b):
        if isinstance(a, tuple) and isinstance(b, tuple):
            x = self.tmp(); self.mov(x, a); a = x
        self.c.emit('HELP', t, self.opnd(a), self.opnd(b), (HELP[f] << 24) | (self.imm_of(a, b) & 0xffffff))
        if isinstance(a, tuple) or isinstance(b, tuple):
            if self.imm_of(a, b) >> 24:
                raise Unsupported('helper immediate too wide')
        self.rel(a); self.rel(b)
    def rindex(self, e):
        """register index: IRk or IRk >> n directly, else a value"""
        if e[0] == 'var' and e[1].startswith('IR'):
            return e[1], 0
        if e[0] == 'bin' and e[1] == '>>' and e[2][0] == 'var' and e[2][1].startswith('IR') and e[3][0] == 'num':
            return e[2][1], e[3][1]
        v = self.ev(e)
        if isinstance(v, tuple):
            t = self.tmp(); self.mov(t, v); v = t
        return v, 0

    # statements
    def assign(self, dst, e):
        v = self.ev(e)
        w = self.c.w
        # the expression's last op wrote a fresh temporary: let it write dst itself
        if (isinstance(v, str) and re.match(r'^T\d$', v) and w and w[-1][1] == v
                and len(w) not in self.c.labels.values() and w[-1][0] not in ('HELP',)):
            w[-1][1] = dst
        else:
            self.mov(dst, v)
        self.rel(v)

    def statement(self, s, rd=None):
        """rd: this statement completes a read (RDBUS16 / RDBUS8 stands for the data)"""
        s = s.rstrip(';').strip()
        if s.startswith('int '):
            s = s[4:]
            if ',' in s and '=' not in s:
                return
        m = re.match(r'^(r8_w|r16_w|r32_w)\((.*)\)$', s)
        if m:
            a = mk.split_args(m.group(2))
            src, sh = self.rindex(parse_expr(a[0]))
            v = self.ev(parse_expr(a[1]))
            if isinstance(v, tuple):
                t = self.tmp(); self.mov(t, v); v = t
            self.c.emit({'r8_w': 'WR8', 'r16_w': 'WR16', 'r32_w': 'WR32'}[m.group(1)], a=src, b=v, imm=sh)
            self.rel(src); self.rel(v); return
        m = re.match(r'^(set_nzv8|set_nzv16|set_nzv32|set_nz16|set_nz32)\((.*)\)$', s)
        if m:
            v = self.ev(parse_expr(m.group(2)))
            if isinstance(v, tuple):
                t = self.tmp(); self.mov(t, v); v = t
            self.c.emit('NZV', a=v, imm=NZV[m.group(1)]); self.rel(v); return
        if any(re.match(r'^' + h + r'\(', s) for h in mk.HELPERS):
            e = parse_expr(s)                           # cmp: the flags alone
            a = self.ev(e[2][0]); b = self.ev(e[2][1]) if len(e[2]) > 1 else ('imm', 0)
            self.help(e[1], DST_NONE, a, b); return
        if s in ('prefetch_done()', 'prefetch_done_notrace()'):
            self.c.emit('DONE', imm=0); return          # MAME decides here: the interrupt or the prefetched word
        if s == 'prefetch_done_noirq()':
            self.c.emit('DONE', imm=1); return
        m = re.match(r'^prefetch_switch\((.*)\)$', s)
        if m:
            a = mk.split_args(m.group(1))
            x = parse_expr(a[0])
            self.assign('NPC', ('bin', '&', x, ('num', 0xffffff)))
            self.assign('PC', ('bin', '+', x, ('num', 2)))
            self.assign('PIR', parse_expr(a[1]))
            return
        m = re.match(r'^m_inst_state\s*=\s*(.*)$', s)
        if m:
            v = self.ev(parse_expr(m.group(1)))
            self.c.emit('STATE', a=self.opnd(v), imm=self.imm_of(v)); self.rel(v); return
        if s == 'update_irq_filter()':
            self.c.emit('FILT'); return
        if s == 'irq_setup()':
            self.c.emit('IRQSETUP'); return
        if s == 'interrupt_taken()':
            self.c.emit('IRQACK'); return
        if s.startswith('debugger_exception_hook') or s.startswith('m_EXR'):
            return
        m = re.match(r'^internal\((.*)\)$', s)
        if m:
            v = self.ev(parse_expr(m.group(1)))
            if not isinstance(v, tuple):
                raise Unsupported('internal(variable)')
            self.c.emit('VCY', imm=v[1] + 1); return
        m = re.match(r'^(m_\w+|m_IR\[\d\]|[qr])\s*(=|\+=|-=|\|=|&=|\^=)\s*(.*)$', s)
        if m:
            lhs, op, rhs = m.groups()
            d = 'IR' + lhs[5] if lhs.startswith('m_IR[') else VARS.get(lhs)
            if d is None:
                raise Unsupported('lhs ' + lhs)
            e = parse_expr(rhs.replace('RDBUS16', 'RDBUS16()').replace('RDBUS8', 'RDBUS8()'))
            if op != '=':
                e = ('bin', op[0], ('var', {'IR0': 'm_IR[0]'}.get(d, lhs) if not d.startswith('IR') else d), e)
                if d.startswith('IR'):
                    e = ('bin', op[0], ('var', d), e[3])
            self.assign(d, e); return
        raise Unsupported('statement: ' + s)


def compile_handler(name, source, code):
    if name.startswith('divx'):
        source = mk.div_rewrite(name, source)
    for line in source:
        for u in mk.UNSUP:
            if u in line and not line.strip().startswith('//'):
                raise Unsupported(u)
    tree = mk.fold(mk.parse(source))
    g = HGen(code, name)
    def run(t, depth):
        for n in t:
            if n[0] == 'if':
                c = g.ev(parse_expr(n[1]))
                l_else = code.label(); l_end = code.label()
                g.br_z(c, l_else); g.rel(c)
                run(n[2], depth + 1)
                if n[3]:
                    code.emit('J', target=l_end)
                code.place(l_else)
                run(n[3], depth + 1)
                code.place(l_end)
                continue
            s = n[1]
            acc = mk.ACCESS.search(s)
            if acc:
                if depth:
                    raise Unsupported('access inside a condition: ' + s)
                s2 = s.rstrip(';').strip()
                kind = acc.group(1)
                a0, b0, args = mk.find_call(s2, kind)
                if kind.startswith('write'):
                    ar = mk.split_args(args)
                    ad = g.ev(parse_expr(ar[0])); dt = g.ev(parse_expr(ar[1]))
                    if isinstance(ad, tuple):
                        t = g.tmp(); g.mov(t, ad); ad = t
                    if isinstance(dt, tuple):
                        t = g.tmp(); g.mov(t, dt); dt = t
                    code.emit('BUS', a=ad, b=dt, imm=2 if kind == 'write16' else 3); g.rel(ad); g.rel(dt)
                else:
                    ad = g.ev(parse_expr(args))
                    if isinstance(ad, tuple):
                        t = g.tmp(); g.mov(t, ad); ad = t
                    code.emit('BUS', a=ad, imm=1 if kind == 'read8' else 0); g.rel(ad)
                    rest = s2[:a0] + ('RDBUS8' if kind == 'read8' else 'RDBUS16') + s2[b0:]
                    if rest.strip() not in ('RDBUS16', 'RDBUS8'):
                        g.statement(rest)
                continue
            if s.startswith('__DIV__'):
                if depth:
                    raise Unsupported('division inside a condition')
                code.emit('DIVS' if 'signed' in s and 'unsigned' not in s else 'DIVU', a='TMP1', b='TMP2')
                continue
            g.statement(s)
    run(tree, 0)
    code.emit('FIN', c='end of handler')


def decode_table(ol, hid_of):
    """inst_state -> handler name, exactly as mkh8.decode_function's case tree:
    case (st[15:8] & mask) over enum_vals labels, then case (st[7:0] & mask2)"""
    tab = {}
    def hid(nm): return nm if nm in hid_of else None
    for i in range(0, len(ol.dispatch_info) + 2):
        if i == 1:
            for sta in ol.states_info:
                if sta.enabled:
                    tab[(1, (sta.val >> 8) & 0xff, sta.val & 0xff)] = hid('state_' + sta.name)
            continue
        if not (i == 0 or ol.dispatch_info[i - 2].enabled):
            continue
        h = ol.get(i)
        for hi in range(256):
            hk = hi & h.mask
            for val, h2 in sorted(h.d.items()):
                if not h2.enabled or hk not in mk.enum_vals(val, h2.premask | (h.mask ^ 0xff)):
                    continue
                if h2.mask == 0x00:
                    n = h2.d[0]
                    nm = ('dispatch_' + n.name) if n.is_dispatch() else n.function_name()
                    for lo in range(256):
                        tab.setdefault((i, hi, lo), hid(nm))
                else:
                    mpos = 1 if i == 0 else ol.dispatch_info[i - 2].pos + 1
                    for val2, n in sorted(h2.d.items()):
                        if not n.enabled:
                            continue
                        fm = (h2.mask ^ 0xff) | (n.mask if n.is_dispatch() else n.mask[mpos])
                        labs = set(mk.enum_vals(val2, fm))
                        nm = ('dispatch_' + n.name) if n.is_dispatch() else n.function_name()
                        for lo in range(256):
                            if (lo & h2.mask) in labs:
                                tab.setdefault((i, hi, lo), hid(nm))
                break                                   # the first matching label wins, as in a case
    return tab


def main():
    ol = mk.h8make.OpcodeList(os.path.join(HERE, 'mame', 'h8.lst'), 1)
    ol.build_dispatch()
    handlers = [(o.function_name(), o.source) for o in ol.opcode_info if o.enabled]
    handlers += [('state_' + s.name, s.source) for s in ol.states_info if s.enabled]
    handlers += [('dispatch_' + d.name, d.source()) for d in ol.dispatch_info if d.enabled]
    code = Code()
    code.emit('ILL', c='illegal instruction')           # address 0
    entry = {}; skipped = []
    for name, src in handlers:
        start = len(code.w); nl = dict(code.labels)
        try:
            entry[name] = start
            compile_handler(name, src, code)
        except Unsupported as e:
            del code.w[start:]; code.labels = nl; entry.pop(name, None)
            skipped.append((name, str(e)))
    # peephole: fold the fetch pattern into the BUS op (flags in imm: [2] PC += 2 after, [3] NPC = PC & 0xffffff
    # at issue; dst takes the data). Only where no label points inside the pattern.
    targets = set(code.labels.values()) | set(entry.values())
    out = []; remap = {}; i = 0; W = code.w
    def at(k): return W[k] if k < len(W) else None
    while i < len(W):
        remap[i] = len(out)
        w = W[i]
        if (w[0] == 'AND' and w[1] == 'NPC' and w[2] == 'PC' and w[3] == 'IMM' and w[4] == 0xffffff and
                at(i + 1) and at(i + 1)[0] == 'BUS' and at(i + 1)[2] == 'PC' and at(i + 1)[4] == 0 and
                at(i + 2) and at(i + 2)[0] == 'MOV' and at(i + 2)[2] == 'BUSD' and
                at(i + 3) and at(i + 3)[0] == 'ADD' and at(i + 3)[1:5] == ['PC', 'PC', 'IMM', 2] and
                not ({i + 1, i + 2, i + 3} & targets)):
            out.append(['BUS', W[i + 2][1], 'PC', 'ZERO', 0 | 4 | 8, None, 'fetch'])
            for k in (1, 2, 3): remap[i + k] = len(out) - 1
            i += 4; continue
        if (w[0] == 'BUS' and w[4] in (0, 1) and at(i + 1) and at(i + 1)[0] == 'MOV' and at(i + 1)[2] in ('BUSD', 'BUSD8')
                and (at(i + 1)[2] == 'BUSD') == (w[4] == 0) and not ({i + 1} & targets)):
            nw = ['BUS', W[i + 1][1], w[2], w[3], w[4], None, 'read']
            j = i + 2
            if (w[2] == 'PC' and at(j) and at(j)[0] == 'ADD' and at(j)[1:5] == ['PC', 'PC', 'IMM', 2] and j not in targets):
                nw[4] |= 4; remap[j] = len(out); j += 1
            remap[i + 1] = len(out)
            out.append(nw); i = j; continue
        if w[0] == 'DONE' and at(i + 1) and at(i + 1)[0] == 'FIN' and (i + 1) not in targets:
            out.append(['FIN', DST_NONE, 'ZERO', 'ZERO', 2 | w[4], None, 'prefetch_done, end'])
            remap[i + 1] = len(out) - 1; i += 2; continue
        out.append(list(w)); i += 1
    remap[len(W)] = len(out)
    code.w = out
    code.labels = {l: remap[a] for l, a in code.labels.items()}
    entry = {n: remap[a] for n, a in entry.items()}
    # resolve and write
    words = []; lst = []
    rev = {}
    for n, a in entry.items(): rev.setdefault(a, []).append(n)
    for i, (op, dst, a, b, imm, tgt, c) in enumerate(code.w):
        if tgt is not None:
            imm = code.labels[tgt]
        d = DST_NONE if dst == DST_NONE else SRC[dst]
        words.append(word(op, d, SRC[a], SRC[b], imm))
        for n in rev.get(i, []): lst.append('%s:' % n)
        lst.append('  %4d  %-8s %-5s %-5s %-5s %08x %s' % (i, op, dst if dst != DST_NONE else '-', a, b, imm & 0xffffffff, c))
    assert len(words) <= 4096, len(words)
    with open(os.path.join(HERE, 'uh8_ucode.hex'), 'w') as f:
        for w in words + [0] * (4096 - len(words)):
            f.write('%016x\n' % w)
    # decode: L1[page(5) hi(8)] = {kind, value}: kind 0 = handler address, 1 = L2 table number
    tab = decode_table(ol, entry)
    pages = sorted({k[0] for k in tab})
    pmap = [31] * 32                                    # page -> compact page (31: none)
    for i, pg in enumerate(pages):
        pmap[pg] = i
    assert len(pages) < 31
    # L1[cpage, hi]: bit 15 clear: the handler's micro-op address (0 = illegal); set: L2 at
    # base [7:0] + the lo bits under mask number [10:8] packed (pext). Encodings MAME
    # leaves illegal are don't-cares here: only real code is decoded.
    def fits(row, m):
        d = {}
        for lo, v in enumerate(row):
            if v and d.setdefault(lo & m, v) != v:
                return False
        return True
    def pext(lo, m):
        r = 0; k = 0
        for bit in range(8):
            if m >> bit & 1:
                r |= (lo >> bit & 1) << k; k += 1
        return r
    l1 = [0] * 8192; l2 = []; masks = []
    for pg in pages:
        for hi in range(256):
            row = [entry.get(tab.get((pg, hi, lo))) or 0 for lo in range(256)]
            vals = {v for v in row if v}
            if len(vals) <= 1:
                l1[pmap[pg] * 256 + hi] = vals.pop() if vals else 0
                continue
            best = None
            for k in range(1, 9):
                for bits in itertools.combinations(range(8), k):
                    m = sum(1 << x for x in bits)
                    if fits(row, m):
                        best = m; break
                if best is not None:
                    break
            if best not in masks:
                masks.append(best)
            sub = [0] * (1 << bin(best).count('1'))
            for lo, v in enumerate(row):
                if v:
                    sub[pext(lo, best)] = v
            base = len(l2); l2 += sub
            assert base < 256 and len(masks) <= 8
            l1[pmap[pg] * 256 + hi] = 0x8000 | (masks.index(best) << 8) | base
    assert len(pages) * 256 <= 8192 and len(l2) <= 256
    with open(os.path.join(HERE, 'uh8_dec1.hex'), 'w') as f:
        for v in l1:
            f.write('%04x\n' % v)
    with open(os.path.join(HERE, 'uh8_dec2.hex'), 'w') as f:
        for v in l2 + [0] * (256 - len(l2)):
            f.write('%03x\n' % v)
    with open(os.path.join(HERE, 'uh8_dec.svh'), 'w') as f:
        f.write('// GENERATED by mkh8u.py: decode page map and pext masks\n')
        f.write('function automatic [4:0] pagemap(input [7:0] p);\n    case (p)\n')
        for pg in pages:
            f.write("        8'd%d: pagemap = 5'd%d;\n" % (pg, pmap[pg]))
        f.write("        default: pagemap = 5'd31;\n    endcase\nendfunction\n")
        f.write('function automatic [7:0] decmask(input [2:0] i);\n    case (i)\n')
        for i, m in enumerate(masks):
            f.write("        3'd%d: decmask = 8'h%02x;\n" % (i, m))
        f.write("        default: decmask = 8'h00;\n    endcase\nendfunction\n")
    print('decode: %d pages, %d L2 entries, masks %s' % (len(pages), len(l2), ' '.join('%02x' % m for m in masks)))
    with open(os.path.join(HERE, 'uh8_core.lst'), 'w') as f:
        f.write('\n'.join(lst) + '\n')
    # the helper dispatch for uh8_core.sv
    with open(os.path.join(HERE, 'uh8_help.svh'), 'w') as f:
        f.write('// GENERATED by mkh8u.py: HELP micro-op -> h8h_helpers.svh task (ids in mkh8.HELPERS order)\n')
        f.write('case (hsel)\n')
        for n, i in HELP.items():
            two = n.startswith(('do_add', 'do_sub', 'do_inc', 'do_dec'))
            f.write("    6'd%d: %s(ha, %shres);\n" % (i, n, 'hb, ' if two else ''))
        f.write('    default: hres = 32\'d0;\nendcase\n')
        f.write('// NZV: 0 set_nzv8, 1 set_nzv16, 2 set_nzv32, 3 set_nz16, 4 set_nz32\n')
    print('%d micro-ops, %d handlers, L2 entries %d; skipped %d: %s' % (len(words), len(entry), len(l2) // 256, len(skipped),
          ', '.join(n for n, _ in skipped)))
    print('reset at %d' % entry['state_reset'])


if __name__ == '__main__':
    main()
