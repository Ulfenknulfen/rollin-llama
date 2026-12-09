// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Generalized dividers for the 32 kHz-NATIVE card configuration
// (BCLK = MCLK/12 = 2.048 MHz, LRCK = MCLK/768 = 32 kHz — PCM5102A Table 11
// SCK-grounded PLL row fs=32k/BCK=64fs; both exact divides of the 24.576 XO).
// There is no resampler: the engines' native 32 kHz frames go straight to
// the DAC, whose internal 8x FIR does the reconstruction. Defaults give a
// 48 kHz configuration (/8, /512).
`timescale 1ns/1ps
// =============================================================================
// rl_i2s_tx.sv — I2S master transmitter for the PCM5102A DAC.
// =============================================================================
// Clocked entirely on MCLK; BCLK/LRCK/DIN are MCLK-domain registered signals.
//
// Philips I2S: LRCK low = LEFT, high = RIGHT; the channel's MSB appears ONE
// BCLK after the LRCK edge; data is MSB-first, 32-bit words in the 32-BCLK
// slot (64 BCLK per frame): word bits [31:1] on slot bits 1..31, slot bit 0
// carries 0 (the word's LSB is always 0 from rl_dac_gain, so nothing spills
// into the next slot). Before the volume stage the words were {s16, 16'b0};
// at unity gain they still are, bit for bit. DIN changes on the BCLK FALLING
// edge so it is stable when the DAC samples it on the BCLK rising edge.
//
// frame_tick pulses one MCLK at each frame boundary (the L/R latch instant):
// the shell pops its next sample pair on it, ready for the following frame.
// =============================================================================
`default_nettype none

module rl_i2s_tx #(
    parameter integer BCLK_DIV = 12,      // MCLK per BCLK (12 -> 2.048 MHz)
    parameter integer FRAME_BCLKS = 64    // BCLK per frame (64fs framing)
) (
    input  wire               mclk,        // 24.576 MHz master clock
    input  wire               reset,       // active high
    input  wire signed [31:0] sample_l,     // full-slot words (rl_dac_gain)
    input  wire signed [31:0] sample_r,
    output wire               bclk,
    output wire               lrck,        // low = left
    output wire               din,
    output wire               frame_tick   // 1-mclk pulse at frame start
);
    localparam integer HALF = BCLK_DIV / 2;

    reg [$clog2(HALF)-1:0]        mdiv;    // mclk sub-count within a half-BCLK
    reg                           bclk_r;
    reg [$clog2(FRAME_BCLKS)-1:0] bcnt;    // BCLK index within the frame
    reg [31:0] lat_l, lat_r;
    reg        sdr;

    wire half_end  = (mdiv == HALF - 1);
    wire bclk_fall = half_end &&  bclk_r;             // this edge ends the high half
    wire bclk_rise = half_end && !bclk_r;

    // bit-in-slot for the NEXT BCLK period (data changes on the falling edge)
    wire [$clog2(FRAME_BCLKS)-1:0] bcnt_n =
        (bcnt == FRAME_BCLKS - 1) ? '0 : bcnt + 1'b1;
    wire [4:0] slot_bit_n = bcnt_n[4:0];              // 0..31 within the slot
    wire       chan_n     = bcnt_n[$clog2(FRAME_BCLKS)-1];  // 0 = left slot

    function automatic logic i2s_bit(input [4:0] bic, input [31:0] d);
        if (bic >= 5'd1) i2s_bit = d[6'd32 - bic];   // bic1 -> d[31] ... bic31 -> d[1]
        else             i2s_bit = 1'b0;             // slot bit 0: always 0
    endfunction

    assign frame_tick = bclk_fall && (bcnt == FRAME_BCLKS - 1);

    always_ff @(posedge mclk) begin
        if (reset) begin
            mdiv <= '0; bclk_r <= 1'b0; bcnt <= '0;
            lat_l <= 32'd0; lat_r <= 32'd0; sdr <= 1'b0;
        end else begin
            mdiv <= half_end ? '0 : mdiv + 1'b1;
            if (half_end) bclk_r <= ~bclk_r;
            if (bclk_fall) begin
                bcnt <= bcnt_n;
                if (bcnt == FRAME_BCLKS - 1) begin    // frame boundary: latch
                    lat_l <= sample_l;
                    lat_r <= sample_r;
                    sdr   <= i2s_bit(slot_bit_n, sample_l);   // slot bit 0 = 0 anyway
                end else
                    sdr <= i2s_bit(slot_bit_n, chan_n ? lat_r : lat_l);
            end
        end
    end

    assign bclk = bclk_r;
    assign lrck = bcnt[$clog2(FRAME_BCLKS)-1];
    assign din  = sdr;

endmodule

`default_nettype wire
