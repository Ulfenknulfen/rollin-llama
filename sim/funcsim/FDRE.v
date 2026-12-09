// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// FDRE: behavioral model for the gate-level sims (2-state, GSR ignored).
`timescale 1ps/1ps
module FDRE #(parameter [0:0] INIT = 1'b0,
              parameter [0:0] IS_C_INVERTED = 1'b0,
              parameter [0:0] IS_D_INVERTED = 1'b0,
              parameter [0:0] IS_R_INVERTED = 1'b0)
   (output reg Q, input C, CE, D, R);
    wire c = C ^ IS_C_INVERTED;
    initial Q = INIT;
    always @(posedge c)
        if (R ^ IS_R_INVERTED) Q <= 1'b0;
        else if (CE) Q <= D ^ IS_D_INVERTED;
endmodule
