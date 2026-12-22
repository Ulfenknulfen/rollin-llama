#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""mkh8.py: generate h8h_core.sv, an H8/300H core, from MAME's h8.lst.

MAME describes every H8 instruction as a list of C++ statements, one per line,
where every memory access is a statement of its own and costs two states
(internal(n) costs n+1). mame/h8make.py (MAME's own generator, unchanged)
parses the list and builds the decode tree; this script turns each handler
into a small state machine: the statements up to a memory access run in one
clock, the access goes out on the bus, the next step starts by finishing the
statement with the data that came back. So the order and timing of every
access is MAME's by construction.

Statements are translated textually: the subset h8.lst uses (assignments,
if/else, the register and flag helpers) maps one to one; the divisions of
DIVXU/DIVXS go to a sequential divider. Constant facts of the 300H in MAME
(advanced mode, no EXR, no MAC, half-carry) are folded. Handlers that need
anything else (DMA/DTC states, SLEEP, EEPMOV, TRAPA) become illegal.

Writes h8h_core.sv next to this script.
"""
import os, re, sys, importlib.util

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('h8make', os.path.join(HERE, 'mame', 'h8make.py'))
h8make = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h8make)

FOLD = {'m_mode_advanced': '1', 'exr_in_stack()': '0', 'm_has_hc': '1', 'm_has_mac': '0', 'm_has_exr': '0', 'm_has_trace': '0'}
FLAGS = {'F_I': 0x80, 'F_UI': 0x40, 'F_H': 0x20, 'F_U': 0x10, 'F_N': 0x08, 'F_Z': 0x04, 'F_V': 0x02, 'F_C': 0x01}
HELPERS = ['do_addx8', 'do_subx8', 'do_inc8', 'do_inc16', 'do_inc32', 'do_add8', 'do_add16', 'do_add32',
           'do_dec8', 'do_dec16', 'do_dec32', 'do_sub8', 'do_sub16', 'do_sub32',
           'do_shal8', 'do_shal16', 'do_shal32', 'do_shar8', 'do_shar16', 'do_shar32',
           'do_shll8', 'do_shll16', 'do_shll32', 'do_shlr8', 'do_shlr16', 'do_shlr32',
           'do_rotl8', 'do_rotl16', 'do_rotl32', 'do_rotr8', 'do_rotr16', 'do_rotr32',
           'do_rotxl8', 'do_rotxl16', 'do_rotxl32', 'do_rotxr8', 'do_rotxr16', 'do_rotxr32']
UNSUP = ['m_dma', 'm_dtc', 'while(', 'eat-all-cycles', 'suspend(', 'm_standby', 'trapa_setup', 'notify_standby', 'm_current_dma', 'm_current_dtc']


class Unsupported(Exception):
    pass


# ------------------------------------------------------------------ parsing
def strip(line):
    line = line.split('//')[0].strip()
    return line


def parse(lines):
    """statement tree: list of ('s', text) / ('if', cond, then, else)"""
    lines = [l for l in (strip(x) for x in lines) if l]
    pos = 0

    def block():
        nonlocal pos
        out = []
        while pos < len(lines):
            l = lines[pos]
            if l == '}' or l.startswith('} else'):
                return out
            out.append(stmt())
        return out

    def stmt():
        nonlocal pos
        l = lines[pos]
        if l.startswith('if('):
            cond = l[2:]
            brace = cond.endswith('{')
            if brace:
                cond = cond[:-1].strip()
            cond = cond[1:-1] if cond.startswith('(') and cond.endswith(')') else cond
            pos += 1
            if brace:
                th = block()
                l2 = lines[pos]
                if l2 == '}':
                    pos += 1
                    el = []
                    if pos < len(lines) and lines[pos] == 'else':
                        pos += 1
                        el = [stmt()]
                elif l2.startswith('} else'):
                    pos += 1
                    if l2.endswith('{'):
                        el = block()
                        assert lines[pos] == '}'
                        pos += 1
                    else:
                        el = [stmt()]
                return ('if', cond, th, el)
            th = [stmt()]
            el = []
            if pos < len(lines) and lines[pos] == 'else':
                pos += 1
                el = [stmt()]
            elif pos < len(lines) and lines[pos] == 'else {':
                pos += 1
                el = block(); assert lines[pos] == '}'; pos += 1
            return ('if', cond, th, el)
        if l in ('else', 'else {'):
            raise Unsupported('dangling else')
        pos += 1
        return ('s', l)

    t = block()
    if pos != len(lines):
        raise Unsupported('unparsed: %r' % lines[pos:])
    return t


def fold_cond(c):
    for k, v in FOLD.items():
        c = c.replace(k, v)
    cs = c.replace(' ', '')
    if cs in ('1', 'true', '!0'):
        return True
    if cs in ('0', 'false', '!1'):
        return False
    return None


def fold(tree):
    out = []
    for n in tree:
        if n[0] == 'if':
            v = fold_cond(n[1])
            if v is True:
                out += fold(n[2])
            elif v is False:
                out += fold(n[3])
            else:
                out.append(('if', n[1], fold(n[2]), fold(n[3])))
        else:
            out.append(n)
    return out


# ------------------------------------------------------------------ expressions
def find_call(s, name):
    """(start, end, argtext) of the first call name(...) in s, or None"""
    m = re.search(r'\b' + name + r'\(', s)
    if not m:
        return None
    i = m.end(); depth = 1
    while depth:
        if s[i] == '(':
            depth += 1
        elif s[i] == ')':
            depth -= 1
        i += 1
    return m.start(), i, s[m.end():i - 1]


def split_args(a):
    out = []; depth = 0; cur = ''
    for ch in a:
        if ch == ',' and depth == 0:
            out.append(cur.strip()); cur = ''; continue
        if ch == '(':
            depth += 1
        if ch == ')':
            depth -= 1
        cur += ch
    out.append(cur.strip())
    return out


def expr(e):
    """C expression -> SystemVerilog over the step's locals (all 32 bits)"""
    for k, v in FOLD.items():
        e = e.replace(k, v)
    e = re.sub(r'm_IR\[(\d)\]', r"32'(t_IR\1)", e)
    for r in ('PC', 'NPC', 'TMP1', 'TMP2', 'PPC'):
        e = re.sub(r'\bm_' + r + r'\b', 't_' + r, e)
    e = re.sub(r'\bm_PIR\b', "32'(t_PIR)", e)
    e = re.sub(r'\bm_CCR\b', "32'(t_CCR)", e)
    e = re.sub(r'\bm_taken_irq_vector\b', "32'(t_tvec)", e)
    e = re.sub(r'\bDQ\b', 'd_q', e)
    e = re.sub(r'\bDR\b', 'd_r', e)
    e = re.sub(r'(?<![\w])q(?![\w])', 't_q', e)
    e = re.sub(r'(?<![\w])r(?![\w])', 't_r', e)
    for f, v in FLAGS.items():
        e = re.sub(r'\b' + f + r'\b', "32'h%02x" % v, e)
    e = re.sub(r'\b0x([0-9a-fA-F]+)ULL\b', r"32'h\1", e)
    e = re.sub(r'\b0x([0-9a-fA-F]+)\b', r"32'h\1", e)
    e = re.sub(r'(?<![\w\'])(\d+)\b(?!\')', r"32'd\1", e)
    if 'm_' in e:
        raise Unsupported('member in expression: ' + e)
    e = e.replace("t_q < 32'd0", "$signed(t_q) < 0")   # q is a C int
    return e


class Gen:
    def __init__(self):
        self.ntmp = 0
        self.maxtmp = 0

    def hoist(self, s, pre):
        """move helper calls out of statement s into pre (task calls with an output)"""
        for h in HELPERS:
            while True:
                c = find_call(s, h)
                if not c:
                    break
                a, b, args = c
                t = 'h_t%d' % self.ntmp
                self.ntmp += 1
                self.maxtmp = max(self.maxtmp, self.ntmp)
                pre.append('%s(%s, %s);' % (h, ', '.join(expr(x) for x in split_args(args)), t))
                s = s[:a] + t + s[b:]
        return s

    def statement(self, s):
        """one C statement (no memory access) -> list of SV statements"""
        s = s.rstrip(';').strip()
        pre = []
        s = self.hoist(s, pre)
        out = list(pre)
        if s.startswith('int '):
            s = s[4:]
            if ',' in s and '=' not in s:
                return out                              # int q, r;
        m = re.match(r'^(r8_w|r16_w|r32_w)\((.*)\)$', s)
        if m:
            a = split_args(m.group(2))
            out.append('%s(%s, %s);' % (m.group(1), expr(a[0]), expr(a[1])))
            return out
        m = re.match(r'^(set_nzv8|set_nzv16|set_nzv32|set_nz16|set_nz32)\((.*)\)$', s)
        if m:
            out.append('%s(%s);' % (m.group(1), expr(m.group(2))))
            return out
        if re.match(r'^h_t\d+$', s):
            return out                                  # a helper whose value is unused (cmp)
        if s == 'prefetch_done()':
            out.append('done_irq = 1;'); return out
        if s in ('prefetch_done_noirq()',):
            out.append('done_noirq = 1;'); return out
        if s == 'prefetch_done_notrace()':
            out.append('done_irq = 1;'); return out
        m = re.match(r'^prefetch_switch\((.*)\)$', s)
        if m:
            a = split_args(m.group(1))
            out.append("t_NPC = %s & 32'hffffff; t_PC = %s + 32'd2; t_PIR = 16'(%s);" % (expr(a[0]), expr(a[0]), expr(a[1])))
            return out
        m = re.match(r'^m_inst_state\s*=\s*(.*)$', s)
        if m:
            out.append('done_state = 1; t_state = %s;' % expr(m.group(1)))
            return out
        if s == 'update_irq_filter()':
            out.append('filt_upd_s = 1;'); return out
        if s == 'irq_setup()':
            out.append("t_CCR = t_CCR | (syscr[3] ? 8'h80 : 8'hc0);"); return out
        if s == 'interrupt_taken()':
            out.append('irq_ack_s = 1;'); return out
        if s.startswith('debugger_exception_hook') or s.startswith('m_EXR'):
            return out
        m = re.match(r'^internal\((.*)\)$', s)
        if m:
            n = int(expr(m.group(1)).replace("32'd", '')) if "?" not in m.group(1) else None
            if n is None:
                c, a, b = re.match(r'(.*)\?(.*):(.*)', m.group(1)).groups()
                n = int(b) if fold_cond(c) is False else int(a)
            out.append("t_vcyc = t_vcyc + 64'd%d;" % (n + 1))
            return out
        m = re.match(r'^(m_\w+|m_IR\[\d\]|[qr])\s*(=|\+=|-=|\|=|&=|\^=)\s*(.*)$', s)
        if m:
            lhs, op, rhs = m.groups()
            if lhs in ('q', 'r'):
                l = 't_' + lhs
            elif lhs.startswith('m_IR['):
                l = 't_IR' + lhs[5]
            else:
                l = {'m_PC': 't_PC', 'm_NPC': 't_NPC', 'm_TMP1': 't_TMP1', 'm_TMP2': 't_TMP2',
                     'm_CCR': 't_CCR', 'm_PIR': 't_PIR', 'm_taken_irq_vector': 't_tvec'}.get(lhs)
                if l is None:
                    raise Unsupported('lhs ' + lhs)
            r = expr(rhs)
            if op != '=':
                r = '%s %s (%s)' % ('32\'(' + l + ')', op[0], r)
            width = {'t_CCR': 8, 't_PIR': 16}.get(l, 16 if l.startswith('t_IR') else 32)
            out.append('%s = %d\'(%s);' % (l, width, r))
            return out
        raise Unsupported('statement: ' + s)


ACCESS = re.compile(r'\b(read16i|read16|read8|write16|write8)\(')
DIV = re.compile(r'(?<![/\*])/(?![/\*])|%')


def div_rewrite(name, source):
    """DIVXU/DIVXS: one u32 division of the operands (DIVXS: their magnitudes)
    before the zero test; the q and r statements then take its quotient (DQ)
    and remainder (DR), negated where MAME negates"""
    out = []
    for line in source:
        st = strip(line)
        if st == 'if(!m_TMP2) {':
            out.append('\t__DIV__ %s;' % ('signed' if name.startswith('divxs') else 'unsigned'))
        m = re.match(r'^(int )?([qr])\s*=\s*(.*);$', st)
        if m and ('/' in st or '%' in st):
            rhs = m.group(3)
            v = 'DQ' if m.group(2) == 'q' else 'DR'
            line = '\t%s = %s%s;' % (m.group(2), '-' if rhs.startswith('-(') else '', v)
        out.append(line)
    return out


def compile_handler(name, source, gen):
    """-> list of steps; a step is (sv_lines, access) with access = None or
    (kind, addr_sv, data_sv, completion_sv_lines)"""
    if name.startswith('divx'):
        source = div_rewrite(name, source)
    tree = fold(parse(source))
    for line in source:
        for u in UNSUP:
            if u in line and not line.strip().startswith('//'):
                if not (u == 'm_dma' and False):
                    raise Unsupported(u)
    steps = []
    cur = []

    def emit_tree(t, depth):
        nonlocal cur
        for n in t:
            if n[0] == 'if':
                th = []; el = []
                saved = cur
                cur = th; emit_tree(n[2], depth + 1)
                cur = el; emit_tree(n[3], depth + 1)
                cur = saved
                cond = expr(n[1])
                cur.append('if ((%s) != 0) begin' % cond)
                cur += ['  ' + x for x in th]
                if el:
                    cur.append('end else begin')
                    cur += ['  ' + x for x in el]
                cur.append('end')
            else:
                s = n[1]
                if ACCESS.search(s):
                    if depth:
                        raise Unsupported('access inside a condition: ' + s)
                    steps.append((cur, access(s, gen)))
                    cur = []
                elif s.startswith('__DIV__'):
                    if depth:
                        raise Unsupported('division inside a condition')
                    steps.append((cur, ('div', s)))
                    cur = []
                else:
                    cur += gen.statement(s)
    emit_tree(tree, 0)
    steps.append((cur, None))
    return steps


def access(s, gen):
    s = s.rstrip(';').strip()
    c = ACCESS.search(s)
    kind = c.group(1)
    a, b, args = find_call(s, kind)
    if kind.startswith('write'):
        ar = split_args(args)
        return ('w16' if kind == 'write16' else 'w8', expr(ar[0]), expr(ar[1]), [])
    rest = s[:a] + ('RD16' if kind != 'read8' else 'RD8') + s[b:]
    comp = gen.statement(rest)
    comp = [x.replace('RD16', "32'(bus_rdata)").replace('RD8', "32'(bus_rdata[7:0])") for x in comp]
    return ('r16' if kind != 'read8' else 'r8', expr(args), None, comp)


# ------------------------------------------------------------------ decode
def enum_vals(val, fmask):
    out = []
    s = 0
    while s < 0x100:
        out.append(val | s)
        s += 1
        while s & fmask:
            s += s & fmask
    return out


def decode_function(ol, hid_of):
    """SV function: inst_state -> handler number, MAME's do_exec switch, case for case"""
    L = []
    def hid(nm):
        return str(hid_of[nm]) if nm in hid_of else 'H_ILLEGAL'
    L.append('    function automatic [9:0] decode(input [31:0] st);')
    L.append('        decode = H_ILLEGAL;')
    L.append('        case (st[23:16])')
    for i in range(0, len(ol.dispatch_info) + 2):
        if i == 1:
            L.append("        8'h01: case (st[15:0])")
            for sta in ol.states_info:
                if sta.enabled:
                    L.append("            16'h%04x: decode = %s;" % (sta.val & 0xffff, hid('state_' + sta.name)))
            L.append('            default: ;')
            L.append('        endcase')
            continue
        if not (i == 0 or ol.dispatch_info[i - 2].enabled):
            continue
        h = ol.get(i)
        L.append("        8'h%02x: case (st[15:8] & 8'h%02x)" % (i, h.mask))
        for val, h2 in sorted(h.d.items()):
            if not h2.enabled:
                continue
            labels = ', '.join("8'h%02x" % v for v in enum_vals(val, h2.premask | (h.mask ^ 0xff)))
            if h2.mask == 0x00:
                n = h2.d[0]
                nm = ('dispatch_' + n.name) if n.is_dispatch() else n.function_name()
                L.append('            %s: decode = %s;' % (labels, hid(nm)))
            else:
                L.append("            %s: case (st[7:0] & 8'h%02x)" % (labels, h2.mask))
                mpos = 1 if i == 0 else ol.dispatch_info[i - 2].pos + 1
                for val2, n in sorted(h2.d.items()):
                    if not n.enabled:
                        continue
                    fm = h2.mask ^ 0xff
                    fm = fm | (n.mask if n.is_dispatch() else n.mask[mpos])
                    nm = ('dispatch_' + n.name) if n.is_dispatch() else n.function_name()
                    L.append('                %s: decode = %s;' % (', '.join("8'h%02x" % v for v in enum_vals(val2, fm)), hid(nm)))
                L.append('                default: ;')
                L.append('            endcase')
        L.append('            default: ;')
        L.append('        endcase')
    L.append('        default: ;')
    L.append('        endcase')
    L.append('    endfunction')
    return L


# ------------------------------------------------------------------ output
def main():
    ol = h8make.OpcodeList(os.path.join(HERE, 'mame', 'h8.lst'), 1)
    ol.build_dispatch()
    handlers = []
    for o in ol.opcode_info:
        if o.enabled:
            handlers.append((o.function_name(), o.source))
    for s in ol.states_info:
        if s.enabled:
            handlers.append(('state_' + s.name, s.source))
    for d in ol.dispatch_info:
        if d.enabled:
            handlers.append(('dispatch_' + d.name, d.source()))
    gen = Gen()
    compiled = []
    skipped = []
    for name, src in handlers:
        gen.ntmp = 0
        try:
            compiled.append((name, compile_handler(name, src, gen)))
        except Unsupported as e:
            skipped.append((name, str(e)))
    hid_of = {n: i for i, (n, _) in enumerate(compiled)}
    maxsteps = max(len(s) for _, s in compiled)

    L = []
    L.append('// SPDX-License-Identifier: GPL-2.0-or-later AND BSD-3-Clause')
    L.append('// GENERATED by hdl/mu50/mkh8.py from MAME\'s src/devices/cpu/h8/h8.lst (Olivier Galibert): do not edit.')
    L.append('// %d handlers; skipped (illegal here): %s' % (len(compiled), ', '.join(n for n, _ in skipped)))
    L.append('`include "h8h_core_body.svh"')
    L.append('    localparam [9:0] H_ILLEGAL = 10\'d1023;')
    L.append('    localparam [9:0] H_IRQ = 10\'d%d, H_RESET = 10\'d%d;' % (hid_of['state_irq'], hid_of['state_reset']))
    L += decode_function(ol, hid_of)
    L.append('    // ---- the handlers: one step per memory access')
    L.append('    task automatic run_step(input [9:0] hid, input [3:0] step);')
    L.append('        case (hid)')
    for i, (name, steps) in enumerate(compiled):
        L.append('        10\'d%d: case (step) // %s' % (i, name))
        for k, (lines, acc) in enumerate(steps):
            L.append('            4\'d%d: begin' % k)
            if k > 0:
                pacc = steps[k - 1][1]
                if pacc[0] == 'div':
                    L.append('                // %s' % pacc[1])
                    L += ['                ' + x for x in div_completion(pacc[1])]
                else:
                    L += ['                ' + x for x in pacc[3]]
            L += ['                ' + x for x in lines]
            if acc is None:
                L.append('                fin = 1;')
            elif acc[0] == 'div':
                L += ['                ' + x for x in div_issue(acc[1])]
            else:
                kind, ad, dt, _ = acc
                L.append("                bus_go = 1; b_kind_s = 2'd%d; b_addr_s = 24'(%s); b_wdata_s = %s;" % (
                    {'r16': 0, 'r8': 1, 'w16': 2, 'w8': 3}[kind], ad, "16'(%s)" % dt if dt else "16'd0"))
            L.append('            end')
        L.append('            default: ;')
        L.append('            endcase')
    L.append('        default: illegal_op = 1;')
    L.append('        endcase')
    L.append('    endtask')
    L.append('endmodule')
    L.append('`default_nettype wire')
    with open(os.path.join(HERE, 'h8h_core.sv'), 'w') as f:
        f.write('\n'.join(L) + '\n')
    print('%d handlers, up to %d steps, %d helper temporaries; skipped %d:' % (len(compiled), maxsteps, gen.maxtmp, len(skipped)))
    for n, e in skipped:
        print('   %-28s %s' % (n, e))


def div_issue(s):
    """__DIV__ signed|unsigned: start the divider on TMP1 / TMP2"""
    if 'unsigned' in s:
        return ['div_go = 1; d_a = t_TMP1; d_b = t_TMP2;']
    return ["div_go = 1; d_a = t_TMP1[31] ? -t_TMP1 : t_TMP1; d_b = t_TMP2[31] ? -t_TMP2 : t_TMP2;"]


def div_completion(s):
    return []


if __name__ == '__main__':
    main()
