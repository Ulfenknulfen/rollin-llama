#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Derive `mcs96_isa_bus8.tsv` (8098 / 8-bit external bus) from `mcs96_isa.tsv`.

Intel publishes NO 8-bit-bus state-time table for any MCS-96 part.  What it
publishes instead is a three-clause prose rule, printed twice (two independent
typesettings, verified cell-for-cell):

    "When using an 8-bit bus, some performance degradation is to be expected.
     On the 8X9X, instruction execution times with an 8-bit bus will slow down
     if any of three conditions occur.  First, word writes to external memory
     will cause the executing instruction to take two extra state times to
     complete.  Second, word reads from external memory will cause a one state
     time extension of instruction execution time.  Finally, if the prefetch
     queue is empty when an instruction fetch is requested, instruction
     execution is lengthened by one state time for each byte that must be
     externally acquired (worst case is the number of bytes in the instruction
     minus one.)"
        -- MCS-96 8X9X Architectural Overview, "BUS WIDTH", p. 1-13
           (ref/8x9x_users_manual.pdf PDF p. 19; ref/1991_16bit_handbook.pdf
            PDF p. 24 -- same printed page number in both)

Every number this script emits is therefore DERIVED, not transcribed.  The base
figures come from `mcs96_isa.tsv`, whose state times are explicitly "shown for
16-bit bus" (DS p. 6-59 note 3 / QR p. 3-23 note 8).

The 8098/8398/8798 is permanently in 8-bit-bus mode: "The 8X98 external bus must
be configured as a 16-bit address/8-bit data bus" and "The BUSWIDTH pin is not
available on the 8X98.  CCR.1 must be a 0 on the 8X98." (AO p. 1-13), restated as
difference #1 in the 8098 datasheet itself (270532-008 p. 7-57, PDF p. 16).

Run:  python3 mkbus8.py        (rewrites mcs96_isa_bus8.tsv in place)
"""
import csv
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "mcs96_isa.tsv")
DST = os.path.join(HERE, "mcs96_isa_bus8.tsv")

# --- Intel's three clauses, as integers -------------------------------------
PENALTY = {
    "NONE": 0,
    "BYTE_RD": 0,     # a byte access is one bus cycle on either bus width
    "BYTE_WR": 0,
    "WORD_RD": 1,     # clause 2: "a one state time extension"
    "WORD_WR": 2,     # clause 1: "two extra state times"
}

# --- Which memory access the *data operand* is, in the external-operand case --
# The MCS-96 allows at most ONE indirect/indexed reference per instruction
# (AO Sec. 3.2 / NOTES.md Sec. 3.2), so every row has at most one data access.
#
# Mnemonics whose memory operand is a BYTE.  Note LDBSE/LDBZE: the *source* is a
# byte (that is why their IMMEDIATE form carries #data8 -- NOTES.md Sec. 2.1),
# even though the destination is a word register.
BYTE_OPERAND = {
    "ADDB", "SUBB", "ADDCB", "SUBCB", "CMPB", "ANDB", "ORB", "XORB",
    "LDB", "STB", "LDBSE", "LDBZE",
    "MULB", "MULUB", "DIVB", "DIVUB",
}
# Mnemonics whose memory operand is a WORD.
WORD_OPERAND = {
    "ADD", "SUB", "ADDC", "SUBC", "CMP", "AND", "OR", "XOR",
    "LD", "ST", "MUL", "MULU", "DIV", "DIVU",
    "PUSH", "POP",
}
# Mnemonics that WRITE their memory operand instead of reading it.
OPERAND_IS_WRITE = {"ST", "STB", "POP"}

# --- Stack traffic ----------------------------------------------------------
# The stack is word-wide in every case: PUSH/POP move 16 bits, and 32-bit
# parameters are pushed as two 16-bit values (AO p. 1-25).
STACK_WRITE = {"PUSH", "PUSHF", "LCALL", "SCALL", "TRAP"}
STACK_READ = {"POP", "POPF", "RET"}

# --- Which meaning the 16-bit `states_external` column carries ---------------
# note 5 rows: the printed x/y is internal-stack / external-stack, not
# internal-operand / external-operand (NOTES.md Sec. 2.2).
STACK_COLUMN = {"LCALL", "SCALL", "RET", "TRAP"}

# Addressing modes that actually reach data memory.
MEM_MODES = {"INDIRECT", "INDIRECT_AI", "INDEXED_S", "INDEXED_L"}

# Rows whose 16-bit base is itself flagged in NOTES.md Sec. 7.
LOW_CONFIDENCE = {"XCH", "XCHB", "RST"}


def operand_access(mn, mode):
    """The single data-memory access this encoding makes, or NONE."""
    if mode not in MEM_MODES:
        return "NONE"
    if mn in BYTE_OPERAND:
        width = "BYTE"
    elif mn in WORD_OPERAND:
        width = "WORD"
    else:
        # BR [wreg] is the only INDIRECT row left: its pointer is a register,
        # there is no data-memory reference at all.
        return "NONE"
    return "%s_%s" % (width, "WR" if mn in OPERAND_IS_WRITE else "RD")


def stack_access(mn):
    if mn in STACK_WRITE:
        return "WORD_WR"
    if mn in STACK_READ:
        return "WORD_RD"
    return "NONE"


def main():
    with open(SRC, newline="") as fh:
        rows = list(csv.DictReader(fh, delimiter="\t"))

    out = []
    for r in rows:
        mn, mode = r["mnemonic"], r["addr_mode"]
        si, se = r["states_internal"].strip(), r["states_external"].strip()

        oacc = operand_access(mn, mode)
        sacc = stack_access(mn)
        opnd_pen, stk_pen = PENALTY[oacc], PENALTY[sacc]

        if not se:
            colmeaning = "NONE"
            se8 = ""
        elif mn in STACK_COLUMN:
            colmeaning = "STACK"
            se8 = str(int(se) + stk_pen)
        else:
            colmeaning = "OPERAND"
            se8 = str(int(se) + opnd_pen)

        # Clause 3 is queue-state dependent; Intel gives only the worst case.
        fetch_max = int(r["bytes"]) - 1

        # Clauses 1-3 never fire when the operand is in the register file, the
        # stack is internal and the queue is not starved, so the internal
        # figure is unchanged by construction.
        si8 = si

        notes = []
        conf = "HIGH"

        if mn in LOW_CONFIDENCE:
            conf = "LOW"
        if mn in ("XCH", "XCHB"):
            notes.append("no 8X9X base figures exist (NOTES.md UNCERTAIN-2); "
                         "nothing to derive from")
        if mn == "RST":
            notes.append("base figure itself disputed (NOTES.md UNCERTAIN-1: "
                         "printed 166, recorded 16); no bus traffic, penalty 0")

        if mn in ("PUSH", "POP") and mode in MEM_MODES:
            conf = "MEDIUM"
            notes.append("two memory accesses in one instruction: operand %s "
                         "(+%d) plus stack %s (+%d). The columns here assume an "
                         "INTERNAL stack. For an external stack take the "
                         "external-stack x/y printed in mcs96_isa.tsv "
                         "states_notes and add +%d to x and +%d to y"
                         % (oacc, opnd_pen, sacc, stk_pen,
                            stk_pen, stk_pen + opnd_pen))
        elif mn in ("PUSH", "POP", "PUSHF", "POPF") and colmeaning == "NONE":
            notes.append("external-stack figure lives in mcs96_isa.tsv "
                         "states_notes; add +%d to it for an 8-bit bus"
                         % stk_pen)

        if colmeaning == "STACK":
            notes.append("note-5 row: the 16-bit external column is the "
                         "EXTERNAL-STACK figure, so the penalty applied is the "
                         "stack one")

        if oacc in ("BYTE_RD", "BYTE_WR"):
            notes.append("byte operand: one bus cycle on either bus width, "
                         "so the external figure is unchanged")

        if mn in ("LDBSE", "LDBZE"):
            notes.append("byte SOURCE / word destination; the memory access is "
                         "the byte")

        if mode == "INDIRECT" and mn == "BR":
            notes.append("pointer is a register, not memory: no data access")

        out.append({
            "opcode_hex": r["opcode_hex"],
            "mnemonic": mn,
            "addr_mode": mode,
            "bytes": r["bytes"],
            "ext_col_meaning": colmeaning,
            "operand_access": oacc,
            "operand_bus8_penalty": str(opnd_pen),
            "stack_access": sacc,
            "stack_bus8_penalty": str(stk_pen),
            "fetch_penalty_max": str(fetch_max),
            "states_internal_8bit": si8,
            "states_external_8bit": se8,
            "confidence": conf,
            "bus8_notes": "; ".join(notes),
            "source_page": "DERIVED from AO p.1-13 (8x9x_users_manual.pdf PDF "
                           "p.19; 1991_16bit_handbook.pdf PDF p.24) applied to "
                           "the 16-bit row in mcs96_isa.tsv",
        })

    fields = ["opcode_hex", "mnemonic", "addr_mode", "bytes",
              "ext_col_meaning", "operand_access", "operand_bus8_penalty",
              "stack_access", "stack_bus8_penalty", "fetch_penalty_max",
              "states_internal_8bit", "states_external_8bit",
              "confidence", "bus8_notes", "source_page"]
    with open(DST, "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=fields, delimiter="\t",
                           lineterminator="\n")
        w.writeheader()
        w.writerows(out)
    print("wrote %s (%d rows)" % (os.path.basename(DST), len(out)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
