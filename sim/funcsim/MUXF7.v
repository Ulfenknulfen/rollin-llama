// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// MUXF7: behavioral model for the gate-level sims.
`timescale 1ps/1ps
module MUXF7 (output O, input I0, I1, S);
    assign O = S ? I1 : I0;
endmodule
