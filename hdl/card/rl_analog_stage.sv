// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_analog_stage.sv — optional "vintage output stage" (design/analog-stage.md).
// =============================================================================
// A digital model of the original unit's analog output path (DAC hold +
// the service-manual low-pass stages; tools/rl_mkanalog.py fits two biquads
// per persona and generates rl_analog_coef.sv). Sits in the I2S clock
// domain between the persona's frame pop (s16 L/R, updated one clock after
// frame_tick) and rl_dac_gain. OFF (reset default) is a bit-exact bypass:
// out = in, re-timed only. The filter runs in both modes so a switch finds
// it warm (no thump), and the output is updated at the same clock either
// way, so the DAC word timing is mode-independent.
//
// Arithmetic (per channel, per stage, direct form I):
//   x   = in << 7                                     (Q18.7, 25-bit, exact)
//   acc = b0 x + b1 x1 + b2 x2 + (-a1) y1 + (-a2) y2  (coef Q3.15 x data Q18.7)
//   y   = sat25((acc + 2^14) >>> 15)                  (round half up, Q18.7)
//   out = sat16((y_last + 64) >>> 7)
// One sequential multiply-accumulate (25 x 18, DSP48E1), 20 MACs per frame,
// output valid ~40 clocks after frame_tick (the mk2's frame is 256 clocks).
// Peak gain of the MT-32/CM-32L model is +5 dB near 12-13 kHz (the real
// filter's), so a full-scale tone there saturates — as the original's
// analog stage would at full level.
//
// Mode register: rl_bulk_rx `an_mode`/`an_tgl` (clk_sys domain; toggle
// handshake into this clock, value stable around toggles):
//   bit 0  stage on
//   bit 1  capture tap after the stage (the tops mux rl_audio_stream's
//          input; default = the pre-stage tap every bit-exact proof uses)
// =============================================================================
`default_nettype none

module rl_analog_stage #(
    parameter string PERSONA = "mt32"
) (
    input  wire               clk,           // the I2S transmitter's clock
    input  wire               reset,         // active high, same domain
    input  wire               frame_tick,    // rl_i2s_tx frame boundary pulse
    input  wire signed [15:0] in_l,          // frame pop (updates 1 clk after frame_tick)
    input  wire signed [15:0] in_r,
    input  wire        [1:0]  mode_sys,      // clk_sys-domain register value
    input  wire               mode_tgl_sys,  // clk_sys-domain toggle, flips per write
    output reg  signed [15:0] out_l,         // to rl_dac_gain
    output reg  signed [15:0] out_r,
    output reg                out_valid,     // 1-clk pulse: out_* updated (every frame)
    output reg                post_tgl,      // flips with out_valid (CDC of the post tap)
    output wire               enabled,       // synced mode bit 0
    output wire               tap_post       // synced mode bit 1
);
    localparam integer CB = 18, CF = 15, DB = 25, DF = 7;

    // ---- mode CDC (toggle handshake) ----------------------------------------
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg t1 = 1'b0, t2 = 1'b0;
    reg t3 = 1'b0;
    reg [1:0] mode = 2'b00;
    always @(posedge clk) begin
        if (reset) begin
            t1 <= 1'b0; t2 <= 1'b0; t3 <= 1'b0; mode <= 2'b00;
        end else begin
            t1 <= mode_tgl_sys; t2 <= t1; t3 <= t2;
            if (t2 ^ t3) mode <= mode_sys;
        end
    end
    assign enabled  = mode[0];
    assign tap_post = mode[1];

    // ---- coefficients -------------------------------------------------------
    wire [10*CB-1:0] coef_flat;
    rl_analog_coef #(.PERSONA(PERSONA)) u_coef (.coef(coef_flat));
    function automatic logic signed [CB-1:0] cf(input [3:0] idx);   // idx = stage*5 + k
        cf = coef_flat[CB*idx +: CB];
    endfunction

    // ---- history: [ch*2 + stage] x {x1, x2, y1, y2} -------------------------
    reg signed [DB-1:0] hx1 [0:3], hx2 [0:3], hy1 [0:3], hy2 [0:3];
    integer i;

    // ---- sequencer ------------------------------------------------------------
    // Per frame: sample inputs (frame_tick + 2), then for slot s = 0..3
    // (L stage 0, L stage 1, R stage 0, R stage 1): 5 MAC terms, 2 pipeline
    // clocks, round/saturate, write history. Slot 1 reads slot 0's y, slot 3
    // slot 2's y, as its input.
    reg [1:0]  slot;           // 0..3
    reg [2:0]  term;           // 0..4 feeding the multiplier
    reg [3:0]  st;             // state
    localparam [3:0] S_IDLE = 4'd0, S_WAIT = 4'd1, S_MAC = 4'd2, S_P1 = 4'd3,
                     S_P2 = 4'd4, S_ROUND = 4'd5, S_NEXT = 4'd6, S_OUT = 4'd7;
    reg signed [15:0] cap_l, cap_r;          // inputs captured for this frame
    reg signed [DB-1:0] xin;                 // the current slot's input (Q18.7)
    reg signed [DB-1:0] y0_l, y0_r, y1_l, y1_r;   // stage outputs this frame

    // multiplier operands for the current term
    reg signed [DB-1:0] mul_a;
    reg signed [CB-1:0] mul_b;
    reg                 mul_first;           // this product starts the sum
    reg                 mul_v;               // product valid (pipeline)
    reg signed [DB+CB-1:0] prod;
    reg                 prod_v, prod_first;
    reg signed [47:0]   acc;
    reg                 acc_v;               // acc holds the full sum

    wire [1:0] hidx = slot;                  // history index = ch*2 + stage = slot
    wire signed [DB-1:0] x1 = hx1[hidx], x2 = hx2[hidx], y1 = hy1[hidx], y2 = hy2[hidx];
    wire [3:0] cbase = slot[0] ? 4'd5 : 4'd0;

    // round half up to Q18.7 and saturate to 25 bits
    wire signed [47:0] acc_r = acc + 48'sd16384;
    wire signed [47:0] acc_s = acc_r >>> CF;
    wire signed [DB-1:0] y_sat = (acc_s > 48'sd16777215)  ? 25'sd16777215 :
                                 (acc_s < -48'sd16777216) ? -25'sd16777216 : acc_s[DB-1:0];
    // final output: Q18.7 -> s16, round half up, saturate
    function automatic logic signed [15:0] to_s16(input logic signed [DB-1:0] y);
        logic signed [DB-1:0] r;
        begin
            r = y + 25'sd64;
            r = r >>> DF;
            to_s16 = (r > 25'sd32767) ? 16'sd32767 : (r < -25'sd32768) ? -16'sd32768 : r[15:0];
        end
    endfunction

    always @(posedge clk) begin
        out_valid <= 1'b0;
        mul_v     <= 1'b0;
        if (reset) begin
            st <= S_IDLE; slot <= 2'd0; term <= 3'd0;
            out_l <= 16'sd0; out_r <= 16'sd0; post_tgl <= 1'b0;
            prod_v <= 1'b0; acc_v <= 1'b0; prod_first <= 1'b0; mul_first <= 1'b0;
            for (i = 0; i < 4; i = i + 1) begin
                hx1[i] <= '0; hx2[i] <= '0; hy1[i] <= '0; hy2[i] <= '0;
            end
        end else begin
            // ---- MAC pipeline (free running; valid flags gate the use) ----
            prod       <= mul_a * mul_b;
            prod_v     <= mul_v;
            prod_first <= mul_first;
            if (prod_v) acc <= prod_first ? {{(48-DB-CB){prod[DB+CB-1]}}, prod} : acc + {{(48-DB-CB){prod[DB+CB-1]}}, prod};
            acc_v      <= prod_v;

            case (st)
                S_IDLE: if (frame_tick) st <= S_WAIT;          // inputs update next clock
                S_WAIT: begin                                  // frame_tick + 2: capture
                    cap_l <= in_l; cap_r <= in_r;
                    xin   <= {{(DB-16-DF){in_l[15]}}, in_l, {DF{1'b0}}};
                    slot  <= 2'd0; term <= 3'd0;
                    st    <= S_MAC;
                end
                S_MAC: begin                                   // feed one term per clock
                    case (term)
                        3'd0: begin mul_a <= xin; mul_b <= cf(cbase + 4'd0); end
                        3'd1: begin mul_a <= x1;  mul_b <= cf(cbase + 4'd1); end
                        3'd2: begin mul_a <= x2;  mul_b <= cf(cbase + 4'd2); end
                        3'd3: begin mul_a <= y1;  mul_b <= cf(cbase + 4'd3); end
                        default: begin mul_a <= y2; mul_b <= cf(cbase + 4'd4); end
                    endcase
                    mul_v     <= 1'b1;
                    mul_first <= (term == 3'd0);
                    if (term == 3'd4) begin term <= 3'd0; st <= S_P1; end
                    else term <= term + 3'd1;
                end
                S_P1: st <= S_P2;                              // last product forming
                S_P2: st <= S_ROUND;                           // last product accumulating
                S_ROUND: begin                                 // acc complete: write history
                    hx2[hidx] <= x1; hx1[hidx] <= xin;
                    hy2[hidx] <= y1; hy1[hidx] <= y_sat;
                    case (slot)
                        2'd0: begin y0_l <= y_sat; xin <= y_sat; end
                        2'd1: begin y1_l <= y_sat; xin <= {{(DB-16-DF){cap_r[15]}}, cap_r, {DF{1'b0}}}; end
                        2'd2: begin y0_r <= y_sat; xin <= y_sat; end
                        default: y1_r <= y_sat;
                    endcase
                    st <= S_NEXT;
                end
                S_NEXT: begin
                    if (slot == 2'd3) st <= S_OUT;
                    else begin slot <= slot + 2'd1; st <= S_MAC; end
                end
                S_OUT: begin
                    out_l     <= mode[0] ? to_s16(y1_l) : cap_l;
                    out_r     <= mode[0] ? to_s16(y1_r) : cap_r;
                    out_valid <= 1'b1;
                    post_tgl  <= ~post_tgl;
                    st        <= S_IDLE;
                end
                default: st <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
