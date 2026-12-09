#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Internal consistency checks for the MCS-96 (first-generation 8x9x) ISA table.

Checks ONLY the three TSVs against themselves - no external reference is
consulted, by design (an independent cross-check against a third-party emulator
is a separate exercise; the point of this file is that it cannot launder outside
data in).

`mcs96_isa_bus8.tsv` (the 8098 / 8-bit-external-bus sibling) is additionally
checked *against* `mcs96_isa.tsv`, since every one of its numbers is derived
from that file plus Intel's three-clause 8-bit-bus rule.  See NOTES.md Sec. 9.

Run:  python3 check_isa.py            (exit 0 = pass)
"""
import csv
import os
import sys
from collections import Counter, defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
ISA = os.path.join(HERE, "mcs96_isa.tsv")
UNDEF = os.path.join(HERE, "mcs96_undefined.tsv")
BUS8 = os.path.join(HERE, "mcs96_isa_bus8.tsv")

PREFIX_OPCODES = {0xFE}  # FE = SIGND, the signed multiply/divide prefix page

ADDR_MODES = {"DIRECT", "IMM", "INDIRECT", "INDIRECT_AI",
              "INDEXED_S", "INDEXED_L", "NONE"}

FLAG_NAMES = ["Z", "N", "C", "V", "VT", "ST"]
FLAG_SYMS = set("*-01^v?")

# Byte cost of each operand token in the `operands` column.
# The instruction length is 1 (opcode) + 1 if FE-prefixed + sum of these.
OPERAND_BYTES = {
    "Dreg": 1, "Breg": 1, "Areg": 1,
    "wreg": 1, "breg": 1, "Lreg": 1,
    "[Areg]": 1, "[Areg]+": 1, "[wreg]": 1,
    "disp8[Areg]": 2, "disp16[Areg]": 3,
    "#data8": 1, "#data16": 2,
    "offset8": 1, "offset11": 1, "offset16": 2,
    "cnt": 1, "ignored8": 1,
}
# Bit-number operands of JBC/JBS are encoded in the opcode itself: zero bytes.
DIGIT_TOKENS = set("01234567")

# Which operand token each addressing mode must contribute.
MODE_TOKEN = {
    "DIRECT": {"Areg", "wreg", "breg", "Lreg", "Dreg"},
    "IMM": {"#data8", "#data16"},
    "INDIRECT": {"[Areg]", "[wreg]"},
    "INDIRECT_AI": {"[Areg]+"},
    "INDEXED_S": {"disp8[Areg]"},
    "INDEXED_L": {"disp16[Areg]"},
}

# ---------------------------------------------------------------------------
# 8-bit-bus (8098) sibling table.  Intel publishes no 8-bit state-time table;
# the three clauses below are the whole published rule (AO p. 1-13).
# ---------------------------------------------------------------------------
BUS8_FIELDS = ["opcode_hex", "mnemonic", "addr_mode", "bytes",
               "ext_col_meaning", "operand_access", "operand_bus8_penalty",
               "stack_access", "stack_bus8_penalty", "fetch_penalty_max",
               "states_internal_8bit", "states_external_8bit",
               "confidence", "bus8_notes", "source_page"]

# access kind -> state times Intel's rule adds when that access goes off-chip
BUS8_PENALTY = {"NONE": 0, "BYTE_RD": 0, "BYTE_WR": 0,
                "WORD_RD": 1, "WORD_WR": 2}
BUS8_OPERAND_ACCESS = set(BUS8_PENALTY)
BUS8_STACK_ACCESS = {"NONE", "WORD_RD", "WORD_WR"}   # the stack is word-wide
BUS8_COL_MEANING = {"OPERAND", "STACK", "NONE"}
BUS8_CONFIDENCE = {"HIGH", "MEDIUM", "LOW"}

errors = []
warnings = []


def err(msg):
    errors.append(msg)


def read_tsv(path):
    with open(path, newline="") as fh:
        rdr = csv.DictReader(fh, delimiter="\t")
        rows = list(rdr)
        return rdr.fieldnames, rows


def parse_opcode(text):
    """'64' -> (None, 0x64); 'FE 6C' -> (0xFE, 0x6C)."""
    parts = text.split()
    if len(parts) == 1:
        return None, int(parts[0], 16)
    if len(parts) == 2:
        return int(parts[0], 16), int(parts[1], 16)
    raise ValueError(text)


def operand_length(operands):
    total = 0
    if operands.strip() == "":
        return 0
    for tok in operands.split(","):
        tok = tok.strip()
        if tok in DIGIT_TOKENS:      # JBC/JBS bit number: lives in the opcode
            continue
        if tok not in OPERAND_BYTES:
            raise KeyError(tok)
        total += OPERAND_BYTES[tok]
    return total


def check_bus8(isa_rows):
    """Validate mcs96_isa_bus8.tsv against mcs96_isa.tsv and Intel's rule.

    Returns (rows, stats) so main() can report counts.
    """
    stats = Counter()
    if not os.path.exists(BUS8):
        err("mcs96_isa_bus8.tsv is missing (regenerate with mkbus8.py)")
        return [], stats

    fields, rows = read_tsv(BUS8)
    if fields != BUS8_FIELDS:
        err("mcs96_isa_bus8.tsv header mismatch: %r" % (fields,))
        return rows, stats

    base = {}
    for r in isa_rows:
        base[(r["opcode_hex"], r["addr_mode"])] = r

    if len(rows) != len(isa_rows):
        err("mcs96_isa_bus8.tsv has %d rows, mcs96_isa.tsv has %d - the 8-bit "
            "table must be keyed row-for-row on the 16-bit one"
            % (len(rows), len(isa_rows)))

    seen = Counter()
    for i, r in enumerate(rows, start=2):
        key = (r["opcode_hex"], r["addr_mode"])
        tag = "bus8 line %d (%s %s %s)" % (i, r["opcode_hex"], r["mnemonic"],
                                           r["addr_mode"])
        seen[key] += 1
        b = base.get(key)
        if b is None:
            err("%s: no such encoding in mcs96_isa.tsv" % tag)
            continue

        # --- the two files must agree on the identity of the encoding -------
        if r["mnemonic"] != b["mnemonic"]:
            err("%s: mnemonic %r != %r in mcs96_isa.tsv"
                % (tag, r["mnemonic"], b["mnemonic"]))
        if r["bytes"] != b["bytes"]:
            err("%s: bytes %r != %r in mcs96_isa.tsv"
                % (tag, r["bytes"], b["bytes"]))

        # --- enum columns ---------------------------------------------------
        cm = r["ext_col_meaning"]
        oacc, sacc = r["operand_access"], r["stack_access"]
        if cm not in BUS8_COL_MEANING:
            err("%s: bad ext_col_meaning %r" % (tag, cm))
        if oacc not in BUS8_OPERAND_ACCESS:
            err("%s: bad operand_access %r" % (tag, oacc))
        if sacc not in BUS8_STACK_ACCESS:
            err("%s: bad stack_access %r" % (tag, sacc))
        if r["confidence"] not in BUS8_CONFIDENCE:
            err("%s: bad confidence %r" % (tag, r["confidence"]))

        # --- the two penalty columns must BE Intel's rule -------------------
        for name, acc in (("operand_bus8_penalty", oacc),
                          ("stack_bus8_penalty", sacc)):
            val = r[name].strip()
            if not val.isdigit():
                err("%s: %s=%r is not a plain integer" % (tag, name, val))
                continue
            if acc in BUS8_PENALTY and int(val) != BUS8_PENALTY[acc]:
                err("%s: %s=%s contradicts Intel's rule for %s (expected %d)"
                    % (tag, name, val, acc, BUS8_PENALTY[acc]))

        # --- clause 3: worst case is "bytes in the instruction minus one" ---
        fp = r["fetch_penalty_max"].strip()
        if not fp.isdigit():
            err("%s: fetch_penalty_max=%r is not a plain integer" % (tag, fp))
        elif int(fp) != int(b["bytes"]) - 1:
            err("%s: fetch_penalty_max=%s but bytes-1=%d"
                % (tag, fp, int(b["bytes"]) - 1))

        si8, se8 = r["states_internal_8bit"].strip(), r["states_external_8bit"].strip()
        si, se = b["states_internal"].strip(), b["states_external"].strip()
        for name, val in (("states_internal_8bit", si8),
                          ("states_external_8bit", se8)):
            if val and not val.isdigit():
                err("%s: %s=%r is not a plain integer" % (tag, name, val))

        # --- an internal operand + internal stack + a fed queue is untouched -
        if si8 != si:
            err("%s: states_internal_8bit=%r != the 16-bit %r; none of Intel's "
                "three clauses fires on an internal operand"
                % (tag, si8, si))

        # --- external column: present exactly where the 16-bit one is -------
        if bool(se8) != bool(se):
            err("%s: states_external_8bit %r vs 16-bit states_external %r - "
                "the two columns must be populated together" % (tag, se8, se))
        if (cm == "NONE") != (not se):
            err("%s: ext_col_meaning=%s but 16-bit states_external is %r"
                % (tag, cm, se))

        if si8 and se8 and int(si8) > int(se8):
            err("%s: states_internal_8bit %s > states_external_8bit %s"
                % (tag, si8, se8))
        if se8 and not si8:
            err("%s: states_external_8bit set but states_internal_8bit empty" % tag)

        # --- the derivation itself ------------------------------------------
        stats[r["confidence"]] += 1
        if se and se8:
            stats["slower" if int(se8) > int(se) else "same"] += 1
            pen = BUS8_PENALTY.get(oacc if cm == "OPERAND" else sacc, None)
            if pen is None:
                pass  # already reported as a bad enum
            elif int(se8) != int(se) + pen:
                err("%s: states_external_8bit=%s but 16-bit %s + %s penalty %d "
                    "= %d" % (tag, se8, se, cm.lower(), pen, int(se) + pen))
            # word traffic must cost strictly more on a byte-wide bus...
            acc = oacc if cm == "OPERAND" else sacc
            if acc.startswith("WORD") and int(se8) <= int(se):
                err("%s: %s over an 8-bit bus must cost more than %s states, "
                    "got %s" % (tag, acc, se, se8))
            # ...and byte traffic must cost exactly the same
            if acc.startswith("BYTE") and int(se8) != int(se):
                err("%s: %s is one bus cycle on either width, so %s must equal "
                    "the 16-bit %s" % (tag, acc, se8, se))

        # --- an addressing mode that reaches memory must declare an access ---
        reaches_memory = r["addr_mode"] in ("INDIRECT", "INDIRECT_AI",
                                            "INDEXED_S", "INDEXED_L")
        if not reaches_memory and oacc != "NONE":
            err("%s: operand_access=%s but addr_mode %s never reaches data "
                "memory" % (tag, oacc, r["addr_mode"]))
        if reaches_memory and oacc == "NONE" and se:
            err("%s: addr_mode %s has an external-operand figure but "
                "operand_access=NONE" % (tag, r["addr_mode"]))

        # --- anything not fully trusted has to say why ----------------------
        if r["confidence"] != "HIGH" and not r["bus8_notes"].strip():
            err("%s: confidence=%s with no bus8_notes explaining it"
                % (tag, r["confidence"]))
        if not r["source_page"].strip():
            err("%s: empty source_page" % tag)

    for k, n in seen.items():
        if n > 1:
            err("bus8: duplicate encoding %s / %s appears %d times"
                % (k[0], k[1], n))
    missing = sorted(set(base) - set(seen))
    if missing:
        err("bus8: %d encoding(s) present in mcs96_isa.tsv but not in the "
            "8-bit table, e.g. %s" % (len(missing), missing[:5]))

    return rows, stats


def main():
    if not (os.path.exists(ISA) and os.path.exists(UNDEF)):
        print("missing TSV(s) next to check_isa.py", file=sys.stderr)
        return 2

    isa_fields, isa = read_tsv(ISA)
    und_fields, und = read_tsv(UNDEF)

    expect_isa = ["opcode_hex", "mnemonic", "operands", "addr_mode", "bytes",
                  "states_internal", "states_external", "states_notes",
                  "flags", "source_page"]
    if isa_fields != expect_isa:
        err("mcs96_isa.tsv header mismatch: %r" % (isa_fields,))
    if und_fields != ["opcode_hex", "status", "notes", "source_page"]:
        err("mcs96_undefined.tsv header mismatch: %r" % (und_fields,))

    base_defined = set()
    fe_defined = set()
    seen_encodings = Counter()

    for i, r in enumerate(isa, start=2):
        tag = "%s line %d (%s %s %s)" % ("isa", i, r["opcode_hex"],
                                         r["mnemonic"], r["addr_mode"])

        # --- opcode field --------------------------------------------------
        try:
            pfx, op = parse_opcode(r["opcode_hex"])
        except ValueError:
            err("%s: unparseable opcode_hex" % tag)
            continue
        if pfx is None:
            base_defined.add(op)
        else:
            if pfx not in PREFIX_OPCODES:
                err("%s: unknown prefix page %02X" % (tag, pfx))
            fe_defined.add(op)

        # --- addressing mode ------------------------------------------------
        mode = r["addr_mode"]
        if mode not in ADDR_MODES:
            err("%s: bad addr_mode %r" % (tag, mode))

        # --- no duplicate (opcode, addr_mode) encodings ---------------------
        seen_encodings[(r["opcode_hex"], mode)] += 1

        # --- byte count vs addressing-mode arithmetic -----------------------
        try:
            declared = int(r["bytes"])
        except ValueError:
            err("%s: non-integer bytes %r" % (tag, r["bytes"]))
            continue
        try:
            computed = 1 + (1 if pfx is not None else 0) + operand_length(r["operands"])
        except KeyError as e:
            err("%s: unknown operand token %s" % (tag, e))
            continue
        if declared != computed:
            err("%s: bytes=%d but opcode+operands imply %d (operands=%r)"
                % (tag, declared, computed, r["operands"]))

        # --- the addressing mode must actually appear in the operand list ---
        if mode in MODE_TOKEN:
            toks = {t.strip() for t in r["operands"].split(",")}
            if not (toks & MODE_TOKEN[mode]):
                err("%s: addr_mode %s not reflected in operands %r"
                    % (tag, mode, r["operands"]))
        elif mode == "NONE":
            toks = {t.strip() for t in r["operands"].split(",")}
            bad = toks & {"[Areg]", "[Areg]+", "disp8[Areg]", "disp16[Areg]",
                          "#data8", "#data16", "Areg"}
            if bad:
                err("%s: addr_mode NONE but operands carry %s" % (tag, sorted(bad)))

        # --- state times ----------------------------------------------------
        si, se = r["states_internal"].strip(), r["states_external"].strip()
        for name, val in (("states_internal", si), ("states_external", se)):
            if val and not val.isdigit():
                err("%s: %s=%r is not a plain integer" % (tag, name, val))
        if si and se:
            if int(si) > int(se):
                err("%s: states_internal %s > states_external %s" % (tag, si, se))
        if se and not si:
            err("%s: states_external set but states_internal empty" % tag)
        if not si and not r["states_notes"].strip():
            err("%s: no states_internal and no states_notes to explain why" % tag)

        # --- flags ----------------------------------------------------------
        fl = r["flags"].strip()
        if fl:
            got = {}
            for part in fl.split():
                if "=" not in part:
                    err("%s: bad flags fragment %r" % (tag, part))
                    continue
                k, v = part.split("=", 1)
                got[k] = v
            for fn in FLAG_NAMES:
                if fn not in got:
                    err("%s: flags column missing %s" % (tag, fn))
                elif got[fn] not in FLAG_SYMS:
                    err("%s: flag %s has bad symbol %r" % (tag, fn, got[fn]))

        if not r["source_page"].strip():
            err("%s: empty source_page" % tag)

    # --- duplicate encodings -----------------------------------------------
    for k, n in seen_encodings.items():
        if n > 1:
            err("duplicate encoding %s / %s appears %d times" % (k[0], k[1], n))

    # --- undefined table ----------------------------------------------------
    und_ops = []
    for i, r in enumerate(und, start=2):
        try:
            pfx, op = parse_opcode(r["opcode_hex"])
        except ValueError:
            err("undefined line %d: unparseable opcode_hex" % i)
            continue
        if pfx is not None:
            err("undefined line %d: prefixed opcode not expected here" % i)
        und_ops.append(op)
        if not r["notes"].strip() or not r["source_page"].strip():
            err("undefined line %d (%02X): missing notes/source_page" % (i, op))
    dupes = [op for op, n in Counter(und_ops).items() if n > 1]
    if dupes:
        err("duplicate undefined opcodes: %s" % ["%02X" % o for o in dupes])
    und_set = set(und_ops)

    # --- every base opcode 0x00-0xFF accounted for exactly once --------------
    overlap = base_defined & und_set
    if overlap:
        err("opcodes both defined and undefined: %s"
            % sorted("%02X" % o for o in overlap))
    pfx_overlap = PREFIX_OPCODES & (base_defined | und_set)
    if pfx_overlap:
        err("prefix opcode(s) also listed as an instruction/undefined: %s"
            % sorted("%02X" % o for o in pfx_overlap))
    accounted = base_defined | und_set | PREFIX_OPCODES
    missing = sorted(set(range(256)) - accounted)
    if missing:
        err("base opcodes unaccounted for: %s" % ["%02X" % o for o in missing])

    # --- structural expectations --------------------------------------------
    # A prefix page opcode must also exist as a base-page unsigned opcode.
    stray = fe_defined - base_defined
    if stray:
        err("FE-page opcodes with no base-page counterpart: %s"
            % sorted("%02X" % o for o in stray))

    # AUTO-INC / LONG-INDEXED share their opcode with NORMAL / SHORT.
    by_op = defaultdict(set)
    for r in isa:
        by_op[r["opcode_hex"]].add(r["addr_mode"])
    for op, modes in by_op.items():
        if "INDIRECT_AI" in modes and "INDIRECT" not in modes:
            err("%s: INDIRECT_AI without the INDIRECT row it shares an opcode with" % op)
        if "INDEXED_L" in modes and "INDEXED_S" not in modes:
            err("%s: INDEXED_L without the INDEXED_S row it shares an opcode with" % op)

    # --- 8-bit-bus sibling ---------------------------------------------------
    bus8, bus8_stats = check_bus8(isa)

    # --- report -------------------------------------------------------------
    print("rows in mcs96_isa.tsv          : %d" % len(isa))
    print("distinct base-page opcodes     : %d" % len(base_defined))
    print("distinct FE-page opcodes       : %d" % len(fe_defined))
    print("distinct defined encodings     : %d" % (len(base_defined) + len(fe_defined)))
    print("undefined (RESERVED) opcodes   : %d" % len(und_set))
    print("prefix opcodes                 : %d (%s)"
          % (len(PREFIX_OPCODES), ",".join("%02X" % o for o in sorted(PREFIX_OPCODES))))
    print("0x00-0xFF accounted for        : %d/256" % len(accounted))
    print("rows in mcs96_isa_bus8.tsv     : %d" % len(bus8))
    print("  8-bit external figures       : %d slower than 16-bit, %d identical"
          % (bus8_stats["slower"], bus8_stats["same"]))
    print("  derivation confidence        : %d HIGH / %d MEDIUM / %d LOW"
          % (bus8_stats["HIGH"], bus8_stats["MEDIUM"], bus8_stats["LOW"]))
    for w in warnings:
        print("WARN: %s" % w)
    if errors:
        print("\nFAIL - %d error(s):" % len(errors))
        for e in errors:
            print("  %s" % e)
        return 1
    print("\nPASS - all internal consistency checks satisfied.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
