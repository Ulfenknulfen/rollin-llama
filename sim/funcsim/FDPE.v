// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// FDPE: behavioral model for the gate-level sims (2-state, GSR ignored).
`timescale 1ps/1ps
module FDPE #(
    parameter [0:0] INIT = 1'b1,
    parameter [0:0] IS_C_INVERTED = 1'b0,
    parameter [0:0] IS_D_INVERTED = 1'b0,
    parameter [0:0] IS_PRE_INVERTED = 1'b0
)(output reg Q, input C, CE, PRE, D);
    wire c   = C ^ IS_C_INVERTED;
    wire pre = PRE ^ IS_PRE_INVERTED;
    initial Q = INIT;
    always @(posedge c or posedge pre)
        if (pre) Q <= 1'b1;
        else if (CE) Q <= D ^ IS_D_INVERTED;
endmodule
