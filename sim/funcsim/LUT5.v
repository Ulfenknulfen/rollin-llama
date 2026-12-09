// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// LUT5: behavioral model for the gate-level sims.
`timescale 1ps/1ps
module LUT5 #(parameter [32-1:0] INIT = 0) (output O, input I0, input I1, input I2, input I3, input I4);
    assign O = INIT[{I4,I3,I2,I1,I0}];
endmodule
