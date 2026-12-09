// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// ODDR — behavioural SAME_EDGE model, IDENTICAL to rl_sim_prims: D1 and D2
// are both captured on the rising edge; Q shows D1 after it and the captured
// D2 after the falling edge. (D1=1, D2=0 is plain clock forwarding; D1=0,
// D2=en is the PSRAM's gated, inverted pad clock.) The stock model is not
// used: it needs glbl/GSR plumbing the funcsim flow does not carry.
`timescale 1 ps / 1 ps
module ODDR #(
    parameter DDR_CLK_EDGE = "OPPOSITE_EDGE",
    parameter INIT         = 1'b0,
    parameter IS_C_INVERTED = 1'b0,
    parameter IS_D1_INVERTED = 1'b0,
    parameter IS_D2_INVERTED = 1'b0,
    parameter SRTYPE       = "SYNC"
) (
    output wire Q,
    input  wire C, CE, D1, D2, R, S
);
    wire c_i = C ^ IS_C_INVERTED;
    reg q = INIT, d2r = 1'b0;
    always @(posedge c_i) if (CE) begin q <= D1 ^ IS_D1_INVERTED; d2r <= D2 ^ IS_D2_INVERTED; end
    always @(negedge c_i) if (CE) q <= d2r;
    assign Q = q;
endmodule
