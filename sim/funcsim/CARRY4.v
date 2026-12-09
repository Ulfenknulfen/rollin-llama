// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// CARRY4: behavioral model for the gate-level sims.
`timescale 1ps/1ps
module CARRY4 (output [3:0] CO, output [3:0] O,
               input CI, CYINIT, input [3:0] DI, input [3:0] S);
    wire [3:0] c;
    assign c  = {CO[2:0], CI | CYINIT};
    assign O  = S ^ c;
    assign CO = (S & c) | (~S & DI);
endmodule
