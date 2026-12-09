// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// LUT1: behavioral model for the gate-level sims.
`timescale 1ps/1ps
module LUT1 #(parameter [2-1:0] INIT = 0) (output O, input I0);
    assign O = INIT[{I0}];
endmodule
