// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// audio_hash.sv — bit-exactness instrument for the acceptance tops.
// Accumulates an order-sensitive 64-bit hash over every emitted audio frame
// plus a frame counter; the host computes the same hash from the oracle's
// S records and compares. One samp_tick may carry two
// frames (oversampling): frame 0 folds first, then frame 1 — matching the
// tb/oracle emission order.
//
//   fold(h, l, r, n) = rotl64(h, 1) ^ ({l, r} + n)
//
// (rotate-xor-add: cheap, order-sensitive, trivial to mirror on the host)

module audio_hash (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clear,

    input  logic        samp_tick,
    input  logic [1:0]  samp_n,
    input  logic signed [31:0] samp_l0, samp_r0, samp_l1, samp_r1,

    output logic [63:0] hash,
    output logic [31:0] frame_count
);

    function automatic logic [63:0] fold(input logic [63:0] h,
                                         input logic [31:0] l,
                                         input logic [31:0] r,
                                         input logic [31:0] n);
        fold = {h[62:0], h[63]} ^ ({l, r} + {32'd0, n});
    endfunction

    // `clear` is a synchronous term. Putting it in the async-reset if makes
    // Vivado treat combo clear as a second async pin; sim treated it as sync.
    // The LA tops only assert clear while the hash is still zero, so the
    // goldens match either way — until someone clears after the first fold.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hash <= 64'd0;
            frame_count <= 32'd0;
        end else if (clear) begin
            hash <= 64'd0;
            frame_count <= 32'd0;
        end else if (samp_tick && samp_n != 2'd0) begin
            if (samp_n == 2'd2) begin
                hash <= fold(fold(hash, samp_l0, samp_r0, frame_count),
                             samp_l1, samp_r1, frame_count + 32'd1);
                frame_count <= frame_count + 32'd2;
            end else begin
                hash <= fold(hash, samp_l0, samp_r0, frame_count);
                frame_count <= frame_count + 32'd1;
            end
        end
    end

endmodule
