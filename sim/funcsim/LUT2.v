// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// LUT2: behavioral model for the gate-level sims.
`timescale 1ps/1ps
module LUT2 #(parameter [4-1:0] INIT = 0) (output O, input I0, input I1);
    assign O = INIT[{I1,I0}];
endmodule
