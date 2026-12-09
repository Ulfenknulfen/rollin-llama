// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_dac_gain.sv — DAC volume stage.
// =============================================================================
// Sits between the persona's frame pop (s16 L/R) and rl_i2s_tx. Each sample
// is multiplied by a Q1.15 coefficient from rl_vol_rom (128 steps, 0.5 dB
// each, 127 = unity, 0 = mute) and the FULL product is handed to the
// transmitter as a 32-bit word: attenuation moves signal bits down into the
// slot's low padding bits, nothing is truncated. At unity
// the word is exactly {sample, 16'b0} — the pre-volume wire pattern — so
// volume 127 is a bit-exact bypass.
//
// Click suppression: the applied coefficient walks linearly toward the
// target by RAMP_STEP per I2S frame (8/32768 = 0.002 dB per frame; a full
// 0 dB -> mute move takes 4096 frames = 128 ms at 32 kHz).
//
// Volume value: written on the bulk link (rl_bulk_rx `vol_idx`/`vol_tgl`,
// clk_sys domain). Toggle handshake into this clock: 2-FF sync of the
// toggle, capture the (long-stable) 7-bit value on the synchronised edge.
//
// Latency: the tops update sample_l/r one clock after frame_tick and
// rl_i2s_tx latches the word at the NEXT frame_tick (>= 256 clocks later on
// every persona); the multiply pipeline is 2 clocks, so no frame of latency
// is added and every frame is scaled by exactly one coefficient value.
//
// Clock: whatever drives rl_i2s_tx — 24.576 MHz on sc55mk1/mt32/cm32l,
// 8.4745 MHz (clk_aud) on sc55mk2.
// =============================================================================
`default_nettype none

module rl_dac_gain #(
    parameter integer RAMP_STEP = 8          // Q1.15 units per frame
) (
    input  wire               clk,           // the I2S transmitter's clock
    input  wire               reset,         // active high, same domain
    input  wire               frame_tick,    // rl_i2s_tx frame boundary pulse
    input  wire signed [15:0] sample_l,
    input  wire signed [15:0] sample_r,
    input  wire        [6:0]  vol_sys,       // clk_sys-domain value (stable around toggles)
    input  wire               vol_tgl_sys,   // clk_sys-domain toggle, flips per write
    output reg  signed [31:0] word_l,        // full-slot DAC words
    output reg  signed [31:0] word_r,
    output wire        [15:0] coef_applied,  // tb / diagnostics
    output wire        [6:0]  vol_applied    // tb / diagnostics
);
    // ---- volume value CDC (toggle handshake) --------------------------------
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg t1 = 1'b0, t2 = 1'b0;
    reg t3 = 1'b0;
    reg [6:0] vol_idx = 7'd127;
    always @(posedge clk) begin
        if (reset) begin
            t1 <= 1'b0; t2 <= 1'b0; t3 <= 1'b0;
            vol_idx <= 7'd127;
        end else begin
            t1 <= vol_tgl_sys; t2 <= t1; t3 <= t2;
            if (t2 ^ t3) vol_idx <= vol_sys;
        end
    end

    // ---- coefficient target + linear ramp per frame -------------------------
    wire [15:0] coef_rom;
    rl_vol_rom u_rom (.idx(vol_idx), .coef(coef_rom));

    localparam [15:0] STEP = RAMP_STEP[15:0];
    reg  [15:0] coef_tgt = 16'd32768;
    reg  [15:0] coef_cur = 16'd32768;
    wire [15:0] up_gap   = coef_tgt - coef_cur;   // valid when cur < tgt
    wire [15:0] dn_gap   = coef_cur - coef_tgt;   // valid when cur > tgt
    always @(posedge clk) begin
        if (reset) begin
            coef_tgt <= 16'd32768;
            coef_cur <= 16'd32768;
        end else begin
            coef_tgt <= coef_rom;
            if (frame_tick) begin
                if (coef_cur < coef_tgt)
                    coef_cur <= (up_gap > STEP) ? coef_cur + STEP : coef_tgt;
                else if (coef_cur > coef_tgt)
                    coef_cur <= (dn_gap > STEP) ? coef_cur - STEP : coef_tgt;
            end
        end
    end

    // ---- multiply (DSP48E1) -> full-slot word --------------------------------
    // 16 x 17 signed; |coef| <= 32768 so the product fits in 32 bits
    // (-32768 * 32768 = -2^30). word = product << 1: with coef 32768 that is
    // {sample, 16'b0}. The word's LSB is always 0.
    wire signed [16:0] coef_s = $signed({1'b0, coef_cur});
    reg  signed [32:0] prod_l = '0, prod_r = '0;
    always @(posedge clk) begin
        prod_l <= sample_l * coef_s;
        prod_r <= sample_r * coef_s;
        word_l <= {prod_l[30:0], 1'b0};
        word_r <= {prod_r[30:0], 1'b0};
    end

    assign coef_applied = coef_cur;
    assign vol_applied  = vol_idx;

endmodule

`default_nettype wire
