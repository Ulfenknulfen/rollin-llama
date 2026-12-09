#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# gen_decode.py -- generate the MCS-96 decode table consumed by the HDL core.
#
#   sim/mcs96/isa/mcs96_isa.tsv        (+ mcs96_undefined.tsv)
#   sim/mcs96/isa/mcs96_isa_bus8.tsv   (the P8098 8-bit-bus penalty columns)
#        |
#        +--> hdl/mcs96/mcs96_decode_pkg.sv      SystemVerilog package (HDL)
#
# PROVENANCE: the TSVs were transcribed from Intel documents only (see
# isa/NOTES.md).  This generator adds no ISA facts beyond four explicit,
# reviewable maps below (EU_MAP, SIZE_OVERRIDE, FCLS_MAP, BUS8_CYCLES), each of
# which is a restatement of Intel's own mnemonic naming / operation column or,
# for the last one, of a printed sentence about the bus controller.  Nothing
# here is derived from an emulator.
#
# DETERMINISTIC: output depends only on the TSV bytes.  Both outputs carry the
# sha256 of every input file in their header.
#
# Usage:  python3 gen_decode.py [--check]
#         --check  regenerate into memory and diff against the files on disk;
#                  exit 1 if they differ (CI guard against hand edits).

import argparse
import csv
import hashlib
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
ISA_DIR = os.path.join(ROOT, "sim", "mcs96", "isa")
TSV = os.path.join(ISA_DIR, "mcs96_isa.tsv")
UNDEF_TSV = os.path.join(ISA_DIR, "mcs96_undefined.tsv")
BUS8_TSV = os.path.join(ISA_DIR, "mcs96_isa_bus8.tsv")
OUT_SV = os.path.join(ROOT, "hdl", "mcs96", "mcs96_decode_pkg.sv")

# ---------------------------------------------------------------------------
# 1. The three editorial maps.  Each is a mechanical restatement of Intel's
#    own naming, kept here (not in the TSV) because it is HDL structure rather
#    than transcribed datasheet content.
# ---------------------------------------------------------------------------

# Mnemonic -> EU operation.  Intel's own convention: a trailing "B" means the
# byte form of the same operation and a trailing "L" the double-word form
# (HB p.3-1 / DS note 1: "If the mnemonic ends in 'B', a byte operation is
# performed, otherwise a word operation is done").  The size lives in its own
# field, so the EU op is the suffix-stripped operation.  The sixteen
# conditional jumps collapse to EU_JCC; the core selects on opcode[3:0].
EU_MAP = {
    "ADD": "ADD", "ADDB": "ADD",
    "ADDC": "ADDC", "ADDCB": "ADDC",
    "SUB": "SUB", "SUBB": "SUB",
    "SUBC": "SUBC", "SUBCB": "SUBC",
    "CMP": "CMP", "CMPB": "CMP",
    "AND": "AND", "ANDB": "AND",
    "OR": "OR", "ORB": "OR",
    "XOR": "XOR", "XORB": "XOR",
    "LD": "LD", "LDB": "LD",
    "ST": "ST", "STB": "ST",
    "LDBSE": "LDBSE", "LDBZE": "LDBZE",
    "INC": "INC", "INCB": "INC",
    "DEC": "DEC", "DECB": "DEC",
    "NEG": "NEG", "NEGB": "NEG",
    "NOT": "NOT", "NOTB": "NOT",
    "CLR": "CLR", "CLRB": "CLR",
    "EXT": "EXT", "EXTB": "EXT",
    "MUL": "MUL", "MULB": "MUL",
    "MULU": "MULU", "MULUB": "MULU",
    "DIV": "DIV", "DIVB": "DIV",
    "DIVU": "DIVU", "DIVUB": "DIVU",
    "SHL": "SHL", "SHLB": "SHL", "SHLL": "SHL",
    "SHR": "SHR", "SHRB": "SHR", "SHRL": "SHR",
    "SHRA": "SHRA", "SHRAB": "SHRA", "SHRAL": "SHRA",
    "NORML": "NORML",
    "PUSH": "PUSH", "POP": "POP",
    "PUSHF": "PUSHF", "POPF": "POPF",
    "SJMP": "SJMP", "LJMP": "LJMP", "BR": "BR",
    "SCALL": "SCALL", "LCALL": "LCALL", "RET": "RET",
    "DJNZ": "DJNZ", "JBC": "JBC", "JBS": "JBS",
    "JC": "JCC", "JNC": "JCC", "JE": "JCC", "JNE": "JCC",
    "JGE": "JCC", "JLT": "JCC", "JGT": "JCC", "JLE": "JCC",
    "JH": "JCC", "JNH": "JCC", "JV": "JCC", "JNV": "JCC",
    "JVT": "JCC", "JNVT": "JCC", "JST": "JCC", "JNST": "JCC",
    "EI": "EI", "DI": "DI",
    "CLRC": "CLRC", "SETC": "SETC", "CLRVT": "CLRVT",
    "NOP": "NOP", "SKIP": "SKIP", "TRAP": "TRAP", "RST": "RST",
    # 04/14: retained in the TSV for opcode accounting, forced invalid below.
    "XCH": "XCH", "XCHB": "XCH",
}

# Explicit operand-size overrides, (dst, src), for the mnemonics whose TSV
# operand tokens are the generic Dreg/Areg and whose real types therefore come
# from Intel's operation column rather than from the token.  Everything else is
# derived: an explicit wreg/breg/Lreg token wins, otherwise the mnemonic's
# B/L suffix decides.
#   MUL/MULU  Lreg <- wreg x waop      (HB "MUL ... Object Code [Lreg]")
#   MULB/MULUB wreg <- breg x baop
#   DIV/DIVU  Lreg / waop -> Lreg      (quotient:remainder packed in the Lreg)
#   DIVB/DIVUB wreg / baop -> wreg
#   LDBSE/LDBZE  wreg <- baop          (NOTES.md 2.1: immediate form is 1 byte)
SIZE_OVERRIDE = {
    "MUL": ("LONG", "WORD"), "MULU": ("LONG", "WORD"),
    "MULB": ("WORD", "BYTE"), "MULUB": ("WORD", "BYTE"),
    "DIV": ("LONG", "WORD"), "DIVU": ("LONG", "WORD"),
    "DIVB": ("WORD", "BYTE"), "DIVUB": ("WORD", "BYTE"),
    "LDBSE": ("WORD", "BYTE"), "LDBZE": ("WORD", "BYTE"),
}

# Mnemonics whose trailing "B" belongs to the name itself and is NOT Intel's
# BYTE-size suffix.  `SUB` is the only one in the first-generation set -- its
# byte form is `SUBB`.  Without this exception the suffix rule below types
# SUB's operands BYTE, which would be wrong three ways at once: the
# destination write width, the auto-increment step (AO 3.2: 2 for WORD, 1 for
# BYTE) and the width the flags are computed at.
BYTE_SUFFIX_EXCEPT = {"SUB"}

# EU op -> ALU flag-computation family.  The per-flag *update symbols* come
# verbatim from the TSV flags column (emitted separately as flagupd_t); this
# says *how* the touched flags are computed.
FCLS_MAP = {
    "ADD": "ADD", "ADDC": "ADD", "INC": "ADD",
    "SUB": "SUB", "SUBC": "SUB", "CMP": "SUB", "DEC": "SUB", "NEG": "SUB",
    "AND": "LOGIC", "OR": "LOGIC", "XOR": "LOGIC", "NOT": "LOGIC",
    "CLR": "LOGIC", "EXT": "LOGIC", "LDBSE": "NONE", "LDBZE": "NONE",
    "LD": "NONE", "ST": "NONE", "PUSH": "NONE", "POP": "NONE",
    "SHL": "SHIFT", "SHR": "SHIFT", "SHRA": "SHIFT", "NORML": "SHIFT",
    "MUL": "MISC", "MULU": "MISC", "DIV": "MISC", "DIVU": "MISC",
    "PUSHF": "MISC", "POPF": "MISC", "TRAP": "MISC", "RST": "MISC",
    "CLRC": "MISC", "SETC": "MISC", "CLRVT": "MISC",
    "JBC": "NONE", "JBS": "NONE", "JCC": "NONE", "DJNZ": "NONE",
    "SJMP": "NONE", "LJMP": "NONE", "BR": "NONE",
    "SCALL": "NONE", "LCALL": "NONE", "RET": "NONE",
    "EI": "NONE", "DI": "NONE", "NOP": "NONE", "SKIP": "NONE",
    "XCH": "NONE",
}

# The six instructions that always inhibit interrupt acknowledgement until
# after the NEXT instruction has executed.  Intel 8X9X User's Manual,
# Architectural Overview 4.4, p.1-30, verbatim list: "EI, DI -- Enable and
# Disable Interrupts; POPF, PUSHF -- Pop and Push Flags; SIGND -- Prefix to
# perform signed multiply and divide; SOFTWARE TRAP -- Software interrupt".
# The SIGND prefix is handled structurally (the core never takes an interrupt
# between a prefix byte and its opcode), so it needs no table bit.
IRQ_INHIBIT_EU = {"EI", "DI", "POPF", "PUSHF", "TRAP"}

# EUs whose new PC is data-dependent -- it comes from a register, the stack
# or a vector, not from a displacement the harness can read out of the program
# image.  Only the harness table carries this: the HDL derives control flow
# from the EU directly.  (BR [wreg], RET, TRAP, RST.)
PCABS_EU = {"BR", "RET", "TRAP", "RST"}

# Map 4: the access class in mcs96_isa_bus8.tsv -> how many BYTE-WIDE external
# bus cycles that access costs on the 8098's 8-bit bus.  This is a restatement
# of one printed sentence, 8X9X Hardware Design Information 7.6 (users manual
# p.2-27, PDF p.83):
#     "Since 8X9X memory accesses over an 8-bit wide bus are always bytes, only
#      one write strobe is needed for write cycles. ... When a word operation
#      is requested, the bus controller performs two byte-wide bus cycles."
# It is NOT a state-time figure -- the state-time penalties come from the TSV's
# own operand_bus8_penalty / stack_bus8_penalty columns, which are Intel's
# clause 1 and clause 2 (AO p.1-13).  These counts feed the MODELLED prefetch
# queue only: they say how much of the bus an instruction's data traffic takes
# away from instruction fetch.
BUS8_CYCLES = {
    "NONE": 0, "BYTE_RD": 1, "BYTE_WR": 1, "WORD_RD": 2, "WORD_WR": 2,
}

# Encodings deliberately forced invalid regardless of what the TSV says.
# 04/14 (XCH/XCHB): NOTES.md UNCERTAIN-2 --
# 80C196KC-only, no published 8x9x length/state/flag data.  The core
# honest-halts on them.
FORCE_INVALID = {0x04, 0x14}

# ---------------------------------------------------------------------------
# 2. Enumerations emitted into the package
# ---------------------------------------------------------------------------

FMT_CLASSES = [
    # name          operand bytes after the opcode (A / B variant)
    "FC_NONE",      # none
    "FC_IGN8",      # one byte fetched and discarded (SKIP)
    "FC_REL8",      # disp8
    "FC_REL11",     # disp-low; high 3 bits live in opcode[2:0]
    "FC_REL16",     # disp-low, disp-high
    "FC_EA1",       # <ea>                       (PUSH/POP/BR/1-operand ALU)
    "FC_EA2",       # <ea>, Dreg
    "FC_EA3",       # <ea>, Breg, Dreg
    "FC_SHIFT",     # cnt-or-reg byte, Dreg      (shifts, NORML)
    "FC_RREL8",     # Dreg, disp8                (DJNZ, JBC, JBS)
]
MODE_FAMS = ["MF_NONE", "MF_DIRECT", "MF_IMM", "MF_INDIRECT", "MF_INDEXED"]
SIZES = ["SZ_NONE", "SZ_BYTE", "SZ_WORD", "SZ_LONG"]
STVARS = ["STV_FIXED", "STV_MODEBIT", "STV_BRANCH", "STV_SHIFT", "STV_NORML"]
EXTKS = ["EXTK_NONE", "EXTK_OPERAND", "EXTK_STACK"]
FXS = ["FX_NONE", "FX_RESULT", "FX_CLR", "FX_SET", "FX_STICKY", "FX_CLRONLY",
       "FX_UNDEF"]
FCLSS = ["FCLS_NONE", "FCLS_ADD", "FCLS_SUB", "FCLS_LOGIC", "FCLS_SHIFT",
         "FCLS_MISC"]

FX_OF_SYM = {"-": "FX_NONE", "*": "FX_RESULT", "0": "FX_CLR", "1": "FX_SET",
             "^": "FX_STICKY", "v": "FX_CLRONLY", "?": "FX_UNDEF"}

MODE_OF_ADDR = {
    "NONE": "MF_NONE", "DIRECT": "MF_DIRECT", "IMM": "MF_IMM",
    "INDIRECT": "MF_INDIRECT", "INDIRECT_AI": "MF_INDIRECT",
    "INDEXED_S": "MF_INDEXED", "INDEXED_L": "MF_INDEXED",
}
# Which of the two rows sharing an opcode is the bit0==1 variant.
VARIANT_B = {"INDIRECT_AI", "INDEXED_L"}


def die(msg):
    sys.stderr.write("gen_decode: ERROR: %s\n" % msg)
    sys.exit(2)


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


# ---------------------------------------------------------------------------
# 3. Row -> fields
# ---------------------------------------------------------------------------

def fmt_class(operands, addr_mode):
    """Byte layout of the instruction, from the TSV operand tokens."""
    toks = [t for t in operands.split(",") if t != ""]
    if not toks:
        return "FC_NONE"
    if toks == ["ignored8"]:
        return "FC_IGN8"
    if toks == ["offset8"]:
        return "FC_REL8"
    if toks == ["offset11"]:
        return "FC_REL11"
    if toks == ["offset16"]:
        return "FC_REL16"
    if len(toks) == 2 and toks[1] == "cnt":
        return "FC_SHIFT"
    if toks == ["Lreg", "breg"]:            # NORML: same layout as a shift
        return "FC_SHIFT"
    if len(toks) == 2 and toks[1] == "offset8":
        return "FC_RREL8"                   # DJNZ
    if len(toks) == 3 and toks[2] == "offset8":
        return "FC_RREL8"                   # JBC / JBS (bit no. in opcode)
    if len(toks) == 1:
        return "FC_EA1"
    if len(toks) == 2:
        return "FC_EA2"
    if len(toks) == 3:
        return "FC_EA3"
    die("unclassifiable operands %r (%s)" % (operands, addr_mode))


def sizes_of(mnem, operands):
    """(dst, src) operand types."""
    if mnem in SIZE_OVERRIDE:
        return SIZE_OVERRIDE[mnem]
    byte_suffix = mnem.endswith("B") and mnem not in BYTE_SUFFIX_EXCEPT
    default = "LONG" if mnem.endswith("L") and mnem.startswith("SH") else \
              ("BYTE" if byte_suffix else "WORD")
    toks = [t for t in operands.split(",") if t != ""]

    def typ(tok, dflt):
        if tok in ("wreg", "[wreg]", "#data16", "offset16"):
            return "WORD"
        if tok in ("breg", "#data8", "cnt", "ignored8", "offset8"):
            return "BYTE"
        if tok == "Lreg":
            return "LONG"
        return dflt

    if not toks:
        return ("NONE", "NONE")
    dst = typ(toks[0], default)
    src = typ(toks[-1], default) if len(toks) > 1 else "NONE"
    return (dst, src)


RE_TAKEN = re.compile(r"(\d+)\s+taken\s*/\s*(\d+)\s+not-taken")
RE_SHIFT = re.compile(r"(\d+)\s*\+\s*1 per shift;\s*min\s*(\d+)")
RE_NORML = re.compile(r"(\d+)\s*\+\s*1 per shift;\s*max\s*(\d+)")
RE_XSTACK1 = re.compile(r"internal stack (\d+)\s*/\s*external stack (\d+)")
RE_XSTACK2 = re.compile(
    r"internal stack (\d+)/(\d+),\s*external stack (\d+)/(\d+)")
RE_NOTE5 = re.compile(r"(\d+) internal stack / (\d+) external stack")


def parse_int(s, dflt=0):
    s = s.strip()
    return int(s) if s else dflt


class Enc:
    """One encoding = one opcode (plus its optional bit0 variant row)."""

    def __init__(self, idx):
        self.idx = idx
        self.valid = False
        self.rows = {}          # 'A' / 'B' -> row dict

    def add(self, row):
        key = "B" if row["addr_mode"] in VARIANT_B else "A"
        if key in self.rows:
            die("opcode %03x has two %s rows" % (self.idx, key))
        self.rows[key] = row
        self.valid = True


def bus8_rows():
    """(opcode_hex, addr_mode) -> the sibling 8-bit-bus row.

    Keyed exactly the way isa/NOTES.md 9.5 says the file is keyed.  The join
    key, mnemonic and byte count are re-verified against the 16-bit row by
    check_isa.py; this loader re-verifies the two things the HDL depends on:
    that fetch_penalty_max really is Intel's `bytes - 1` ceiling, and that the
    penalty columns really are clause 1 / clause 2 applied to the access class.
    """
    out = {}
    with open(BUS8_TSV, newline="") as f:
        for r in csv.DictReader(f, delimiter="\t"):
            key = (r["opcode_hex"].strip(), r["addr_mode"].strip())
            if key in out:
                die("duplicate bus8 row %r" % (key,))
            nby = int(r["bytes"])
            fmax = int(r["fetch_penalty_max"])
            if fmax != nby - 1:
                die("bus8 %r: fetch_penalty_max %d != bytes-1 %d"
                    % (key, fmax, nby - 1))
            for acc_col, pen_col in (("operand_access", "operand_bus8_penalty"),
                                     ("stack_access", "stack_bus8_penalty")):
                acc = r[acc_col].strip()
                if acc not in BUS8_CYCLES:
                    die("bus8 %r: unknown %s %r" % (key, acc_col, acc))
                # AO p.1-13: word WRITE +2, word READ +1, byte accesses free.
                want = 2 if acc == "WORD_WR" else (1 if acc == "WORD_RD" else 0)
                if int(r[pen_col]) != want:
                    die("bus8 %r: %s %d contradicts %s=%s (Intel's clauses 1-2"
                        " give %d)" % (key, pen_col, int(r[pen_col]), acc_col,
                                       acc, want))
            if r["stack_access"].strip() in ("BYTE_RD", "BYTE_WR"):
                die("bus8 %r: the stack is always word-wide (NOTES.md 3.3)"
                    % (key,))
            out[key] = r
    return out


def build():
    with open(TSV, newline="") as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    b8 = bus8_rows()
    encs = [Enc(i) for i in range(512)]
    for r in rows:
        op = r["opcode_hex"].strip()
        if op.upper().startswith("FE "):
            idx = 256 + int(op.split()[1], 16)
        else:
            idx = int(op, 16)
        encs[idx].add(r)

    with open(UNDEF_TSV, newline="") as f:
        undef = [r for r in csv.DictReader(f, delimiter="\t")]
    undef_ops = set()
    for r in undef:
        undef_ops.add(int(r["opcode_hex"].strip(), 16))

    out = []
    stats = {"valid": 0, "invalid": 0, "xstack": 0, "branch": 0,
             "modebit": 0, "shift": 0, "norml": 0}

    for idx in range(512):
        e = encs[idx]
        base = idx & 0xFF
        fe = idx >= 256
        d = dict(
            valid=0, mn="MN_INVALID", eu="EU_INVALID", fc="FC_NONE",
            mf="MF_NONE", sz_dst="SZ_NONE", sz_src="SZ_NONE", three=0,
            fe=1 if fe else 0, len_a=0, len_b=0, stv="STV_FIXED",
            extk="EXTK_NONE", st_a=0, st_b=0, st_x_a=0, st_x_b=0,
            st_nt=0, st_min=0, st_max=0, has_xs=0, xs_a=0, xs_b=0,
            fcls="FCLS_NONE", irq_inh=0, pcabs=0,
            b8_op_pen_a=0, b8_op_pen_b=0, b8_op_cyc_a=0, b8_op_cyc_b=0,
            b8_stk_pen_a=0, b8_stk_pen_b=0, b8_stk_cyc_a=0, b8_stk_cyc_b=0,
            b8_fmax_a=0, b8_fmax_b=0,
            fu=("FX_NONE",) * 6, name="-")
        if (not e.valid) or (not fe and base in FORCE_INVALID):
            if not fe and base in FORCE_INVALID:
                d["name"] = "invalid(KC-only)"
            elif not fe and base in undef_ops:
                d["name"] = "RESERVED"
            elif not fe and base == 0xFE:
                d["name"] = "SIGND prefix"
            out.append(d)
            stats["invalid"] += 1
            continue

        a = e.rows.get("A")
        b = e.rows.get("B")
        if a is None:
            die("opcode %03x has a B row but no A row" % idx)
        mnem = a["mnemonic"].strip()
        if b is not None and b["mnemonic"].strip() != mnem:
            die("opcode %03x variant rows disagree on mnemonic" % idx)
        eu = EU_MAP.get(mnem) or die("no EU_MAP entry for %s" % mnem)

        d["valid"] = 1
        d["name"] = mnem
        d["mn"] = "MN_" + mnem
        d["eu"] = "EU_" + eu
        d["fc"] = fmt_class(a["operands"], a["addr_mode"])
        d["mf"] = MODE_OF_ADDR[a["addr_mode"]]
        dst, src = sizes_of(mnem, a["operands"])
        d["sz_dst"] = "SZ_" + dst
        d["sz_src"] = "SZ_" + src
        d["three"] = 1 if d["fc"] == "FC_EA3" else 0
        d["fcls"] = "FCLS_" + (FCLS_MAP.get(eu) or die(
            "no FCLS_MAP entry for %s" % eu))
        d["irq_inh"] = 1 if eu in IRQ_INHIBIT_EU else 0
        d["pcabs"] = 1 if eu in PCABS_EU else 0

        # flags column, verbatim
        fl = dict(kv.split("=") for kv in a["flags"].split())
        d["fu"] = tuple(FX_OF_SYM[fl[k]] for k in ("Z", "N", "C", "V", "VT", "ST"))

        # lengths
        d["len_a"] = int(a["bytes"])
        d["len_b"] = int(b["bytes"]) if b is not None else d["len_a"]

        # ---- 8-bit-bus (P8098) columns, from the sibling TSV --------------
        # Per-variant because the two rows of a mode-bit pair can differ in
        # length (INDEXED_S 2 bytes of <ea>, INDEXED_L 3) and therefore in
        # Intel's `bytes - 1` fetch ceiling.  The state-time penalties are the
        # TSV's own numbers, not recomputed here; the bus-cycle counts are
        # BUS8_CYCLES applied to the same access class.
        def b8_fill(row, suffix):
            key = (row["opcode_hex"].strip(), row["addr_mode"].strip())
            r = b8.get(key)
            if r is None:
                die("no mcs96_isa_bus8.tsv row for %r" % (key,))
            d["b8_op_pen" + suffix] = int(r["operand_bus8_penalty"])
            d["b8_op_cyc" + suffix] = BUS8_CYCLES[r["operand_access"].strip()]
            d["b8_stk_pen" + suffix] = int(r["stack_bus8_penalty"])
            d["b8_stk_cyc" + suffix] = BUS8_CYCLES[r["stack_access"].strip()]
            d["b8_fmax" + suffix] = int(r["fetch_penalty_max"])

        b8_fill(a, "_a")
        b8_fill(b if b is not None else a, "_b")
        for suffix, ln in (("_a", d["len_a"]), ("_b", d["len_b"])):
            if d["b8_fmax" + suffix] != ln - 1:
                die("opcode %03x variant%s: bus8 fetch ceiling %d != len-1 %d"
                    % (idx, suffix, d["b8_fmax" + suffix], ln - 1))

        # state times
        sa = parse_int(a["states_internal"])
        xa = parse_int(a["states_external"], sa)
        d["st_a"], d["st_x_a"] = sa, xa
        if b is not None:
            sb = parse_int(b["states_internal"])
            xb = parse_int(b["states_external"], sb)
            d["st_b"], d["st_x_b"] = sb, xb
            d["stv"] = "STV_MODEBIT"
            stats["modebit"] += 1
        else:
            d["st_b"], d["st_x_b"] = sa, xa

        notes = a["states_notes"]
        m = RE_TAKEN.search(notes)
        if m:
            if d["stv"] != "STV_FIXED":
                die("opcode %03x is both mode-variant and branch" % idx)
            if int(m.group(1)) != sa:
                die("opcode %03x taken states %s != states_internal %d"
                    % (idx, m.group(1), sa))
            d["stv"] = "STV_BRANCH"
            d["st_nt"] = int(m.group(2))
            stats["branch"] += 1
        m = RE_SHIFT.search(notes)
        if m:
            d["stv"] = "STV_SHIFT"
            base = int(m.group(1))                       # base, +1 per shift
            d["st_a"] = d["st_b"] = d["st_x_a"] = d["st_x_b"] = base
            d["st_min"] = int(m.group(2))
            stats["shift"] += 1
        m = RE_NORML.search(notes)
        if m:
            d["stv"] = "STV_NORML"
            base = int(m.group(1))                       # base, +1 per shift
            d["st_a"] = d["st_b"] = d["st_x_a"] = d["st_x_b"] = base
            d["st_max"] = int(m.group(2))
            stats["norml"] += 1

        # what does the states_external column mean here?
        if a["states_external"].strip():
            d["extk"] = "EXTK_STACK" if RE_NOTE5.search(notes) \
                else "EXTK_OPERAND"

        # external-stack figures that Intel prints only in the notes
        # RE_XSTACK2 groups are (internal stack / internal operand,
        # internal stack / external operand, EXTERNAL stack / internal
        # operand, EXTERNAL stack / external operand).  xs_a / xs_b are the
        # variant-A / variant-B EXTERNAL-STACK figures, so BOTH take group 3:
        # the external-OPERAND surcharge is a separate axis, left out here
        # along with the whole states_external column.
        # Taking group 4 for xs_b -- as this generator originally did -- mixed
        # the two axes and charged PUSH/POP variant B the external-stack AND
        # external-operand figure at once.
        m = RE_XSTACK2.search(notes)
        if m:
            d["has_xs"] = 1
            d["xs_a"] = d["xs_b"] = int(m.group(3))
            stats["xstack"] += 1
        else:
            m = RE_XSTACK1.search(notes)
            if m:
                d["has_xs"] = 1
                d["xs_a"] = d["xs_b"] = int(m.group(2))
                stats["xstack"] += 1
        if b is not None:
            m = RE_XSTACK2.search(b["states_notes"])
            if m:
                d["xs_b"] = int(m.group(3))

        out.append(d)
        stats["valid"] += 1

    return out, stats


# ---------------------------------------------------------------------------
# 4. Emitters
# ---------------------------------------------------------------------------

def header_lines():
    return [
        "SPDX-License-Identifier: GPL-2.0-or-later",
        "Copyright (C) 2026 Eivind B\u00f8hler",
        "",
        "GENERATED by sim/mcs96/hdlgen/gen_decode.py -- DO NOT EDIT BY HAND.",
        "",
        "Source of truth (Intel documents only -- see sim/mcs96/isa/NOTES.md):",
        "  mcs96_isa.tsv       sha256 %s" % sha256(TSV),
        "  mcs96_undefined.tsv sha256 %s" % sha256(UNDEF_TSV),
        "  mcs96_isa_bus8.tsv  sha256 %s" % sha256(BUS8_TSV),
        "",
        "Regenerate with `python3 sim/mcs96/hdlgen/gen_decode.py --emit-sv`.",
    ]


def emit_sv(tab, stats):
    L = []
    for ln in header_lines():
        L.append(("// " + ln).rstrip())
    L.append("")
    L.append("package mcs96_decode_pkg;")
    L.append("")

    mnems = sorted({d["mn"] for d in tab if d["valid"]})
    eus = sorted({d["eu"] for d in tab if d["valid"]})

    def enum(name, width, vals):
        L.append("  typedef enum logic [%d:0] {" % (width - 1))
        for i, v in enumerate(vals):
            L.append("    %s%s" % (v, "," if i + 1 < len(vals) else ""))
        L.append("  } %s;" % name)
        L.append("")

    def bits(n):
        w = 1
        while (1 << w) < n:
            w += 1
        return w

    enum("mn_e", bits(len(mnems) + 1), ["MN_INVALID"] + mnems)
    enum("eu_e", bits(len(eus) + 1), ["EU_INVALID"] + eus)
    enum("fc_e", bits(len(FMT_CLASSES)), FMT_CLASSES)
    enum("mf_e", bits(len(MODE_FAMS)), MODE_FAMS)
    enum("sz_e", bits(len(SIZES)), SIZES)
    enum("stv_e", bits(len(STVARS)), STVARS)
    enum("extk_e", bits(len(EXTKS)), EXTKS)
    enum("fx_e", bits(len(FXS)), FXS)
    enum("fcls_e", bits(len(FCLSS)), FCLSS)

    L.append("  // Per-flag update symbol, verbatim from the TSV flags column:")
    L.append("  //   FX_NONE '-'  FX_RESULT '*'  FX_CLR '0'  FX_SET '1'")
    L.append("  //   FX_STICKY '^' (set, never cleared)  FX_CLRONLY 'v'")
    L.append("  //   FX_UNDEF '?'")
    L.append("  typedef struct packed {")
    L.append("    fx_e z, n, c, v, vt, st;")
    L.append("  } flagupd_t;")
    L.append("")
    L.append("  // One decode-table entry.  Index = {fe_page, opcode[7:0]}.")
    L.append("  // Variant A = bit0 of the second instruction byte == 0")
    L.append("  //             (register-direct / immediate / indirect /")
    L.append("  //              short-indexed / branch taken / formula base).")
    L.append("  // Variant B = bit0 == 1 (auto-increment / long-indexed).")
    L.append("  typedef struct packed {")
    L.append("    logic       valid;      // 0 => honest-halt (RESERVED, XCH,")
    L.append("                            //      FE prefix, unused FE page)")
    L.append("    mn_e        mn;         // Intel mnemonic")
    L.append("    eu_e        eu;         // EU operation (size-suffix stripped)")
    L.append("    fc_e        fc;         // operand-byte layout class")
    L.append("    mf_e        mf;         // addressing-mode family")
    L.append("    sz_e        sz_dst;     // destination operand type")
    L.append("    sz_e        sz_src;     // source operand type")
    L.append("    logic       three_op;   // FC_EA3")
    L.append("    logic       fe;         // FE (SIGND) page encoding")
    L.append("    logic [3:0] len_a;      // total bytes incl. FE prefix")
    L.append("    logic [3:0] len_b;")
    L.append("    stv_e       stv;        // how st_* combine, see below")
    L.append("    extk_e      extk;       // meaning of st_x_*: operand or stack")
    L.append("    logic [7:0] st_a;       // internal operand+stack, variant A")
    L.append("    logic [7:0] st_b;       //   \"                      variant B")
    L.append("    logic [7:0] st_x_a;     // states_external column, variant A")
    L.append("    logic [7:0] st_x_b;     //   \"                     variant B")
    L.append("    logic [7:0] st_nt;      // STV_BRANCH: not-taken states")
    L.append("    logic [7:0] st_min;     // STV_SHIFT:  floor (7+N, min 8)")
    L.append("    logic [7:0] st_max;     // STV_NORML:  ceiling (11+N, max 42)")
    L.append("    logic       has_xstack; // xs_* carry Intel's external-stack row")
    L.append("    logic [7:0] xs_a, xs_b;")
    L.append("    logic       irq_inhibit; // inhibits IRQ ack until after")
    L.append("                            //   the next instruction (AO 4.4)")
    L.append("    logic       pcabs;      // new PC is data-dependent:")
    L.append("                            //   BR [wreg] / RET / TRAP / RST")
    L.append("    // ---- P8098 8-bit-bus columns (mcs96_isa_bus8.tsv) ----")
    L.append("    // Live only when the core is built BUS16 = 0; see")
    L.append("    // isa/NOTES.md 9.")
    L.append("    logic [1:0] b8_op_pen_a,  b8_op_pen_b;  // AO 1-13 cl.1/2")
    L.append("    logic [1:0] b8_op_cyc_a,  b8_op_cyc_b;  // byte bus cycles")
    L.append("    logic [1:0] b8_stk_pen_a, b8_stk_pen_b;")
    L.append("    logic [1:0] b8_stk_cyc_a, b8_stk_cyc_b;")
    L.append("    logic [2:0] b8_fmax_a,    b8_fmax_b;    // clause 3 ceiling")
    L.append("    fcls_e      fcls;       // ALU flag-computation family")
    L.append("    flagupd_t   fu;         // per-flag update symbols")
    L.append("  } dec_t;")
    L.append("")
    L.append("  localparam int DEC_N = 512;")
    L.append("")
    L.append("  localparam dec_t DEC [DEC_N] = '{")
    for i, d in enumerate(tab):
        f = "'{%s}" % ", ".join(d["fu"])
        row = ("'{1'b%d, %s, %s, %s, %s, %s, %s, 1'b%d, 1'b%d, "
               "4'd%d, 4'd%d, %s, %s, "
               "8'd%d, 8'd%d, 8'd%d, 8'd%d, 8'd%d, 8'd%d, 8'd%d, "
               "1'b%d, 8'd%d, 8'd%d, 1'b%d, 1'b%d, "
               "2'd%d, 2'd%d, 2'd%d, 2'd%d, 2'd%d, 2'd%d, 2'd%d, 2'd%d, "
               "3'd%d, 3'd%d, %s, %s}") % (
            d["valid"], d["mn"], d["eu"], d["fc"], d["mf"], d["sz_dst"],
            d["sz_src"], d["three"], d["fe"], d["len_a"], d["len_b"],
            d["stv"], d["extk"], d["st_a"], d["st_b"], d["st_x_a"],
            d["st_x_b"], d["st_nt"], d["st_min"], d["st_max"], d["has_xs"],
            d["xs_a"], d["xs_b"], d["irq_inh"], d["pcabs"],
            d["b8_op_pen_a"], d["b8_op_pen_b"],
            d["b8_op_cyc_a"], d["b8_op_cyc_b"],
            d["b8_stk_pen_a"], d["b8_stk_pen_b"],
            d["b8_stk_cyc_a"], d["b8_stk_cyc_b"],
            d["b8_fmax_a"], d["b8_fmax_b"], d["fcls"], f)
        tag = "%s%02X %s" % ("FE " if i >= 256 else "", i & 0xFF, d["name"])
        L.append("    %s%s // %s" % (row, "," if i + 1 < len(tab) else "", tag))
    L.append("  };")
    L.append("")
    L.append("  // Decode lookup.  fe=1 selects the SIGND (FE-prefix) page.")
    L.append("  function automatic dec_t mcs96_decode(input logic fe,")
    L.append("                                        input logic [7:0] opc);")
    L.append("    return DEC[{fe, opc}];")
    L.append("  endfunction")
    L.append("")
    L.append("endpackage")
    L.append("")
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true",
                    help="fail if the files on disk differ from the output")
    args = ap.parse_args()

    tab, stats = build()
    sv = emit_sv(tab, stats)

    if args.check:
        bad = 0
        for path, want in ((OUT_SV, sv),):
            got = open(path, encoding="utf-8").read() if os.path.exists(path) else None
            if got != want:
                sys.stderr.write("gen_decode: STALE %s\n" % path)
                bad = 1
        if bad:
            sys.exit(1)
        print("gen_decode: generated files are up to date")
        return

    for path, text in ((OUT_SV, sv),):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        print("gen_decode: wrote %s" % os.path.relpath(path, ROOT))
    print("gen_decode: %d valid encodings, %d invalid; "
          "mode-bit %d, branch %d, shift %d, norml %d, ext-stack rows %d"
          % (stats["valid"], stats["invalid"], stats["modebit"],
             stats["branch"], stats["shift"], stats["norml"],
             stats["xstack"]))


if __name__ == "__main__":
    main()
