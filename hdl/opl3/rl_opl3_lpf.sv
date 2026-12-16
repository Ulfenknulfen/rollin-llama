// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_opl3_lpf.sv: the Sound Blaster 16's output filter for the OPL3 persona,
// switchable. A recording of an SB16 with a real YMF262 against the OPL3
// persona, both playing the same MIDI file, differs above 6 kHz by an
// analogue second-order low-pass at 9.8 kHz (+4 dB at 11 kHz, +10 dB at
// 18 kHz): the card's output stage after its DAC, which the core does not
// model. This is that filter (Butterworth, Q 0.707) at 48 kHz, matched to the
// analogue magnitude (M. Vicanek, "Matched Second Order Digital Filters",
// 2016) rather than bilinear: a bilinear one would put a zero at 24 kHz and
// cut 18 kHz by 20 dB instead of 10. Within 0.5 dB of the analogue curve up
// to 18 kHz.
//
// Direct form I in the system clock, one multiplier used five times per
// channel: y = b0 x + b1 x1 + b2 x2 - a1 y1 - a2 y2, coefficients in Q14
// (DC gain exactly 1: b0 + b1 + b2 = 2^14 + a1 + a2), the result rounded and
// saturated to 16 bits. A frame in, both channels done 12 clocks later, a
// frame out. The filter always runs, so switching it on starts from a
// settled state; en picks its output or the frame as it came.
// =============================================================================
`default_nettype none

module rl_opl3_lpf #(
    parameter signed [15:0] B0 = 16'sd8563,
    parameter signed [15:0] B1 = 16'sd2342,
    parameter signed [15:0] B2 = 16'sd0,
    parameter signed [15:0] A1 = -16'sd8149,
    parameter signed [15:0] A2 = 16'sd2670
) (
    input  wire               clk,
    input  wire               rst,
    input  wire               en,
    input  wire               in_tick,
    input  wire signed [15:0] in_l, in_r,
    output reg                out_tick,
    output reg  signed [15:0] out_l, out_r
);
    reg signed [15:0] xl, xr;                 // the frame being filtered
    reg signed [15:0] x1 [0:1], x2 [0:1], y1 [0:1], y2 [0:1];
    reg signed [15:0] y0 [0:1];
    reg signed [36:0] acc;
    reg        [3:0]  step;                   // 0 idle, 1..5 MACs, 6 result; per channel
    reg               ch;
    reg               busy;

    wire signed [15:0] x0 = ch ? xr : xl;
    reg  signed [15:0] cm, dm;                // coefficient, data of this step
    always @* begin
        case (step)
            4'd1: begin cm = B0;  dm = x0;     end
            4'd2: begin cm = B1;  dm = x1[ch]; end
            4'd3: begin cm = B2;  dm = x2[ch]; end
            4'd4: begin cm = -A1; dm = y1[ch]; end
            default: begin cm = -A2; dm = y2[ch]; end
        endcase
    end
    wire signed [31:0] prod = cm * dm;
    // round (Q14 -> integer) and saturate
    wire signed [36:0] rnd = acc + 37'sd8192;
    wire signed [22:0] q   = rnd[36:14];
    wire signed [15:0] sat = (q > 23'sd32767) ? 16'sd32767 : (q < -23'sd32768) ? -16'sd32768 : q[15:0];

    integer i;
    always @(posedge clk) begin
        out_tick <= 1'b0;
        if (rst) begin
            busy <= 1'b0; step <= 4'd0; ch <= 1'b0;
            for (i = 0; i < 2; i = i + 1) begin x1[i] <= 0; x2[i] <= 0; y1[i] <= 0; y2[i] <= 0; y0[i] <= 0; end
        end else if (!busy) begin
            if (in_tick) begin
                xl <= in_l; xr <= in_r;
                busy <= 1'b1; ch <= 1'b0; step <= 4'd1; acc <= 0;
            end
        end else if (step <= 4'd5) begin
            acc  <= acc + prod;
            step <= step + 4'd1;
        end else begin                        // step 6: this channel's result
            y0[ch] <= sat;
            x2[ch] <= x1[ch]; x1[ch] <= x0;
            y2[ch] <= y1[ch]; y1[ch] <= sat;
            acc <= 0;
            if (!ch) begin
                ch <= 1'b1; step <= 4'd1;
            end else begin
                busy <= 1'b0; step <= 4'd0;
                out_tick <= 1'b1;
                out_l <= en ? y0[0] : xl;
                out_r <= en ? sat   : xr;
            end
        end
    end
endmodule

`default_nettype wire
