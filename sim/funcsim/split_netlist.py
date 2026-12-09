#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""Netlist module dropper for RTL-swap bisection.

Removes the named modules AND, inside remaining modules, strips `.lopt*()`
pin connections from instantiations OF dropped modules (Vivado threads
optimization nets through ports; self-contained RTL replacements neither
need nor declare them).

    split_netlist.py in.v out.v MOD1,MOD2,...

Compile out.v with the RTL of the dropped modules to find which module a
gate-level/RTL difference lives in.
"""
import re, sys
src, out = sys.argv[1], sys.argv[2]
drop = set(sys.argv[3].split(','))
lines = open(src).readlines()
keep, cur = [], None
in_drop = False
inst_of_dropped = False
dropped = set()
for ln in lines:
    if ln.startswith('module '):
        cur = ln.split()[1].split('(')[0]
        in_drop = cur in drop
    if in_drop:
        if ln.startswith('endmodule'):
            dropped.add(cur)
            in_drop = False
        continue
    # detect start of an instantiation of a dropped module: "  <mod> <inst>"
    m = re.match(r'^\s+(\w+)\s+\S+\s*$', ln)
    if m and m.group(1) in drop:
        inst_of_dropped = True
    if inst_of_dropped and re.match(r'^\s*\.lopt\w*\(', ln):
        # drop the pin line; if it was the last (ends with ');'), keep closer
        if ln.rstrip().endswith(');'):
            # previous kept line owns the closer now: strip its trailing comma
            prev = keep.pop()
            keep.append(re.sub(r',\s*$', ');\n', prev))
        continue
    if inst_of_dropped and ln.rstrip().endswith(');'):
        inst_of_dropped = False
    keep.append(ln)
open(out, 'w').writelines(keep)
print(f"dropped: {sorted(dropped)}")
