// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Simulator-friendly PULLUP: weak-1 driver approximated as constant 1
// (adequate for funcsim: the netlist uses it on always-driven-or-sensed nets)
`timescale 1 ps / 1 ps
module PULLUP (output O);
    assign O = 1'b1;
endmodule
