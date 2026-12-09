#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Copy the Xilinx simulation cells the gate-level sims need from a Vivado
install into sim/funcsim, and edit them so Verilator compiles them.

The cells are Xilinx's own code, so the repo does not carry them; the copies
are gitignored. The behavioral models tracked in sim/funcsim cover the other
cells the netlists use.

Every edit ties GSR or GTS to 0 or drops a check for a floating ('z') input.
The netlists drive every input and never pulse GSR, so the edits do not change
what the cells compute. Each edit must match an exact number of times; a
Vivado release that changed a cell stops the script instead of staging a
half-edited copy. Tested with the Vivado 2025.2 unisims.

usage: stage_xilinx_cells.py [UNISIMS_DIR]
  UNISIMS_DIR defaults to $XILINX_VIVADO/data/verilog/src/unisims
  (settings64.sh sets XILINX_VIVADO).
"""
import os
import re
import sys

GTS = ("tri0 GTS = glbl.GTS;", "tri0 GTS = 1'b0;", 1)
GSR = ("tri0 GSR = glbl.GSR;", "tri0 GSR = 1'b0;", 1)
SRL = [
    ("    deassign data;", "    // VERILATOR-noop (GSR tied 0): deassign data;", 1),
    (" || CE_dly === 1'bz", "", 2),
    (" || CE === 1'bz", "", 2),
]
# Verilator rejects procedural assign/deassign; with GSR tied 0 the block is dead.
RAMB_GSR_BLOCK = re.compile(
    r"always @\(GSR\)\s*if \(GSR\) begin.*?deassign rdaddrecc_out;\s*end\n",
    re.S)
RAMB_GSR_REPL = "// [netlist-sim] GSR force block stripped (GSR tied 0)\n"

# cell -> list of (old, new, expected count); a regex entry is (pattern, repl, count)
EDITS = {
    "BUFG": [],
    "BUFH": [],
    "IBUF": [],
    "INV": [],
    "IOBUF": [GTS],
    "OBUF": [GTS],
    "OBUFT": [GTS],
    "LDCE": [
        ("(CLR !== 1'bz) && (", "(", 2),
        ("(GE === 1'bz) || ", "", 2),
        GSR,
    ],
    "RAM256X1S": [("(WE === 1'bz) || ", "", 2)],
    "SRL16E": SRL,
    "SRLC32E": SRL,
    "RAMB18E1": [GSR, (RAMB_GSR_BLOCK, RAMB_GSR_REPL, 1)],
    "RAMB36E1": [GSR, (RAMB_GSR_BLOCK, RAMB_GSR_REPL, 1)],
}


def main():
    if len(sys.argv) > 2:
        sys.exit(__doc__)
    if len(sys.argv) == 2:
        src = sys.argv[1]
    elif os.environ.get("XILINX_VIVADO"):
        src = os.path.join(os.environ["XILINX_VIVADO"], "data/verilog/src/unisims")
    else:
        sys.exit("no unisims directory given and XILINX_VIVADO is not set\n" + __doc__)
    dst = os.path.dirname(os.path.abspath(__file__))

    staged = {}
    for cell, edits in EDITS.items():
        path = os.path.join(src, cell + ".v")
        if not os.path.isfile(path):
            sys.exit(f"{path}: not found")
        with open(path, encoding="utf-8", errors="surrogateescape", newline="") as f:
            text = f.read()
        for old, new, count in edits:
            if isinstance(old, re.Pattern):
                text, n = old.subn(lambda m: new, text)
                what = old.pattern
            else:
                n = text.count(old)
                text = text.replace(old, new)
                what = old
            if n != count:
                sys.exit(f"{path}: expected {count} match(es) of {what!r}, found {n}; "
                         "this Vivado release differs from the one the edits were written for")
        staged[cell] = text

    for cell, text in staged.items():
        with open(os.path.join(dst, cell + ".v"), "w", encoding="utf-8",
                  errors="surrogateescape", newline="") as f:
            f.write(text)
    print(f"staged {len(staged)} cells from {src}: {' '.join(staged)}")


if __name__ == "__main__":
    main()
