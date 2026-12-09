// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_s7_cfg_model.sv — behavioral Spartan-7 slave-serial config port.
//
// Enough of UG470's handshake to verify the firmware's sequencing: PROG_B
// low clears (INIT_B/DONE drop), INIT_B rises T_CLEAR after release, DIN is
// captured MSB-first on CCLK rising edges, DONE rises after NBITS. The
// model keeps a byte-sum of the received bitstream so the test can verify
// content integrity end-to-end.
// =============================================================================

module rl_s7_cfg_model #(
    parameter int NBITS   = 4096,      // fake-bitstream length in bits
    parameter realtime T_CLEAR = 1000.0
) (
    input  wire        prog_b,
    input  wire        cclk,
    input  wire        din,
    output logic       init_b,
    output logic       done,
    output int         bit_cnt,
    output logic [31:0] hash
);
    // FNV-1a over the received bytes, not an 8-bit sum: a sum misses a
    // corrupted stream 1 time in 256, and the test asks whether the bytes
    // arriving are the bytes that went in.
    localparam logic [31:0] FNV_OFFSET = 32'h811C9DC5;
    localparam logic [31:0] FNV_PRIME  = 32'h01000193;

    logic [7:0] sr;

    initial begin
        init_b = 1; done = 0; bit_cnt = 0; hash = FNV_OFFSET; sr = 0;
    end

    always @(negedge prog_b) begin
        init_b <= 0; done <= 0; bit_cnt <= 0; hash <= FNV_OFFSET; sr <= 0;
    end
    always @(posedge prog_b)
        init_b <= #(T_CLEAR) 1;

    always @(posedge cclk) begin
        if (prog_b && init_b && !done) begin
            sr = {sr[6:0], din};
            bit_cnt = bit_cnt + 1;
            if (bit_cnt % 8 == 0)
                hash = (hash ^ {24'd0, sr}) * FNV_PRIME;
            if (bit_cnt == NBITS)
                done <= 1;
        end
    end
endmodule
