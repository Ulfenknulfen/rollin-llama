// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// tables: Vivado reads $readmemh files from its run directory (the build script stages them there)
`ifndef AWE_TAB
`ifdef SYNTHESIS
`define AWE_TAB(f) f
`else
`define AWE_TAB(f) {TDIR, f}
`endif
`endif
// =============================================================================
// emu8k_fxu.sv: the EMU8000's effects and output stage, bit-exact against
// sim/awe32/emu8k_fx.c (the end of emufx_frame): the fitted reverb (eight
// combs and four allpasses a channel plus 17 early reflections, or one of the
// two echo presets), the triangle-LFO chorus, the bass and treble shelves and
// the output level. One frame on `go` from the voice sums of emu8k_voice;
// `done` with out_l, out_r.
//
// Memory: the reverb in one 32 K x 18 block (rooms: combs, allpasses,
// reflections; echoes: their two histories), the chorus in 4 K x 18. Words
// are 18 bits with 2 fraction bits, saturated. A preset change clears the
// reverb memory, 1024 words a frame, the return silent meanwhile (32 frames).
//
// Set-up (cfg_v, cfg_what, cfg_val): what emufx_fxcfg takes; the firmware
// sends it from the driver's init words (FX_REVERB 0..7, FX_CHO_FB,
// FX_CHO_DELAY, FX_CHO_DEPTH, FX_CHO_RIGHT, FX_CHO_LFO, FX_EQ_BASS,
// FX_EQ_TREBLE 0..11).
// =============================================================================
module emu8k_fxu #(parameter string TDIR = "") (
    input  wire        clk, rst,
    input  wire        cfg_v,
    input  wire [2:0]  cfg_what,
    input  wire [31:0] cfg_val,
    input  wire        go,
    input  wire signed [31:0] in_l, in_r, in_rev, in_cho,
    output reg         done,
    output wire        busy,
    output reg signed [15:0] out_l, out_r
);
    `include "awe_fx_consts.svh"
    reg signed [31:0] EQC [0:191];
    initial $readmemh(`AWE_TAB("awe_eq.hex"), EQC);

    (* ram_style = "block" *) reg [17:0] rvm [0:32767];
    (* ram_style = "block" *) reg [17:0] chm [0:4095];
    initial begin
        for (int i = 0; i < 32768; i++) rvm[i] = 0;
        for (int i = 0; i < 4096; i++) chm[i] = 0;
    end

    function automatic signed [31:0] sat18(input signed [63:0] v);
        sat18 = (v > 131071) ? 131071 : (v < -131072) ? -131072 : 32'(v);
    endfunction
    // Q15 multiply with rounding; a fits 25 bits, b 16 (one DSP)
    function automatic signed [31:0] mq15(input signed [24:0] a, input signed [15:0] b);
        reg signed [40:0] p;
        p = a * b;
        mq15 = 32'((p + 41'sd16384) >>> 15);
    endfunction
    function automatic signed [31:0] tdiv(input signed [31:0] v, input integer sh);   // C integer division by 2^sh
        tdiv = (v < 0) ? -((-v) >>> sh) : (v >>> sh);
    endfunction
    function automatic signed [31:0] ext18(input [17:0] w); ext18 = {{14{w[17]}}, w}; endfunction

    // ------------------------------------------------------------- set-up
    reg [2:0]  preset;
    reg [7:0]  cho_fb, cho_depth;
    reg [12:0] cho_delay;
    reg [20:0] cho_right;
    reg [31:0] cho_lfo;
    reg [3:0]  eq_bass, eq_treble;
    reg [5:0]  mute;                          // frames of clearing left
    reg signed [15:0] P_FB, P_DAMP, P_IN, P_OUT, P_ER;
    always @* case (preset)
        3'd0: begin P_FB = RVP0_FB; P_DAMP = RVP0_DAMP; P_IN = RVP0_IN; P_OUT = RVP0_OUT; P_ER = RVP0_ER; end
        3'd1: begin P_FB = RVP1_FB; P_DAMP = RVP1_DAMP; P_IN = RVP1_IN; P_OUT = RVP1_OUT; P_ER = RVP1_ER; end
        3'd2: begin P_FB = RVP2_FB; P_DAMP = RVP2_DAMP; P_IN = RVP2_IN; P_OUT = RVP2_OUT; P_ER = RVP2_ER; end
        3'd3: begin P_FB = RVP3_FB; P_DAMP = RVP3_DAMP; P_IN = RVP3_IN; P_OUT = RVP3_OUT; P_ER = RVP3_ER; end
        3'd4: begin P_FB = RVP4_FB; P_DAMP = RVP4_DAMP; P_IN = RVP4_IN; P_OUT = RVP4_OUT; P_ER = RVP4_ER; end
        3'd5: begin P_FB = RVP5_FB; P_DAMP = RVP5_DAMP; P_IN = RVP5_IN; P_OUT = RVP5_OUT; P_ER = RVP5_ER; end
        3'd6: begin P_FB = RVP6_FB; P_DAMP = RVP6_DAMP; P_IN = RVP6_IN; P_OUT = RVP6_OUT; P_ER = RVP6_ER; end
        default: begin P_FB = RVP7_FB; P_DAMP = RVP7_DAMP; P_IN = RVP7_IN; P_OUT = RVP7_OUT; P_ER = RVP7_ER; end
    endcase
    wire        echo = preset[2] & preset[1];          // 6, 7
    wire [13:0] e_per = preset[0] ? 14'(ECHO1_PER) : 14'(ECHO0_PER);
    wire [13:0] e_d0  = preset[0] ? 14'(ECHO1_D0) : 14'(ECHO0_D0);
    wire [13:0] e_d1  = preset[0] ? 14'(ECHO1_D1) : 14'(ECHO0_D1);
    wire signed [15:0] e_fb = preset[0] ? ECHO1_FB : ECHO0_FB;
    wire signed [15:0] e_g0 = preset[0] ? ECHO1_G0 : ECHO0_G0;
    wire signed [15:0] e_g1 = preset[0] ? ECHO1_G1 : ECHO0_G1;

    // the reverb layout (rooms)
    function automatic [14:0] comb_base(input [3:0] k);   // k = c * 8 + i
        case (k)
        0: comb_base = 0;     1: comb_base = 1116;  2: comb_base = 2304;  3: comb_base = 3581;
        4: comb_base = 4937;  5: comb_base = 6359;  6: comb_base = 7850;  7: comb_base = 9407;
        8: comb_base = 11024; 9: comb_base = 12163; 10: comb_base = 13374; 11: comb_base = 14674;
        12: comb_base = 16053; 13: comb_base = 17498; 14: comb_base = 19012; default: comb_base = 20592;
        endcase
    endfunction
    function automatic [10:0] comb_len(input [3:0] k);
        case (k[2:0])
        0: comb_len = 1116; 1: comb_len = 1188; 2: comb_len = 1277; 3: comb_len = 1356;
        4: comb_len = 1422; 5: comb_len = 1491; 6: comb_len = 1557; default: comb_len = 1617;
        endcase
        if (k[3]) comb_len = comb_len + 11'd23;
    endfunction
    function automatic [14:0] ap_base(input [2:0] k);     // k = c * 4 + i
        case (k)
        0: ap_base = 22232; 1: ap_base = 22788; 2: ap_base = 23229; 3: ap_base = 23570;
        4: ap_base = 23795; 5: ap_base = 24374; 6: ap_base = 24838; default: ap_base = 25202;
        endcase
    endfunction
    function automatic [9:0] ap_len(input [2:0] k);
        case (k[1:0]) 0: ap_len = 556; 1: ap_len = 441; 2: ap_len = 341; default: ap_len = 225; endcase
        if (k[2]) ap_len = ap_len + 10'd23;
    endfunction
    localparam [14:0] ER_BASE = 25450;
    function automatic [11:0] er_tap(input c, input [4:0] t);
        case (t)
        0: er_tap = c ? ER_T1_0 : ER_T0_0;   1: er_tap = c ? ER_T1_1 : ER_T0_1;   2: er_tap = c ? ER_T1_2 : ER_T0_2;
        3: er_tap = c ? ER_T1_3 : ER_T0_3;   4: er_tap = c ? ER_T1_4 : ER_T0_4;   5: er_tap = c ? ER_T1_5 : ER_T0_5;
        6: er_tap = c ? ER_T1_6 : ER_T0_6;   7: er_tap = c ? ER_T1_7 : ER_T0_7;   8: er_tap = c ? ER_T1_8 : ER_T0_8;
        9: er_tap = c ? ER_T1_9 : ER_T0_9;   10: er_tap = c ? ER_T1_10 : ER_T0_10; 11: er_tap = c ? ER_T1_11 : ER_T0_11;
        12: er_tap = c ? ER_T1_12 : ER_T0_12; 13: er_tap = c ? ER_T1_13 : ER_T0_13; 14: er_tap = c ? ER_T1_14 : ER_T0_14;
        15: er_tap = c ? ER_T1_15 : ER_T0_15; default: er_tap = c ? ER_T1_16 : ER_T0_16;
        endcase
    endfunction
    function automatic signed [15:0] er_w(input [4:0] t);
        case (t)
        0: er_w = ER_W0; 1: er_w = ER_W1; 2: er_w = ER_W2; 3: er_w = ER_W3; 4: er_w = ER_W4; 5: er_w = ER_W5;
        6: er_w = ER_W6; 7: er_w = ER_W7; 8: er_w = ER_W8; 9: er_w = ER_W9; 10: er_w = ER_W10; 11: er_w = ER_W11;
        12: er_w = ER_W12; 13: er_w = ER_W13; 14: er_w = ER_W14; 15: er_w = ER_W15; default: er_w = ER_W16;
        endcase
    endfunction

    // ------------------------------------------------------------ state
    reg [10:0] cpos [0:15];
    reg [9:0]  apos [0:7];
    reg signed [31:0] store [0:15];
    reg [11:0] erpos;
    reg [13:0] epos;
    reg [11:0] chw;
    reg [31:0] chph;
    reg signed [63:0] eqz [0:7];                 // [shelf][channel][z0, z1]

    // the reverb memory port
    reg [14:0] ra; reg [17:0] rd; reg rwe; reg [17:0] rwd;
    always @(posedge clk) begin
        if (rwe) rvm[ra] <= rwd;
        rd <= rvm[ra];
    end
    reg [11:0] ca; reg [17:0] cd; reg cwe; reg [17:0] cwd;
    always @(posedge clk) begin
        if (cwe) chm[ca] <= cwd;
        cd <= chm[ca];
    end

    typedef enum logic [4:0] { F_IDLE, F_CLR, F_IN, F_ERW, F_ERF, F_ERR, F_ERR2, F_COMB, F_COMB2, F_AP, F_AP2, F_OUTC,
                               F_ECHO, F_ECHO2, F_ECHO3, F_ECHO4, F_CHO, F_CHO1, F_CHO2, F_EQ, F_EQ2, F_DONE } fst_t;
    fst_t fs;
    assign busy = (fs != F_IDLE);
    reg signed [31:0] in, scaled, acc, er0, er1, o0, o1, cho_in;
    reg signed [39:0] es0, es1;
    reg signed [31:0] cs;
    reg signed [63:0] ep0, ep1, ep2, ep3, ep4;
    reg [2:0] eqs;
    reg [4:0] t;                                 // tap / step
    reg       ch;
    reg [3:0] ki;
    reg [10:0] clr;
    reg signed [31:0] tp [0:3];
    reg signed [31:0] xa, za;
    reg [1:0] eqc;
    reg [27:0] cdl, cr0, cr1;
    reg signed [39:0] ex_x, ex_y;

    always @(posedge clk) begin
        done <= 1'b0; rwe <= 1'b0; cwe <= 1'b0;
        if (rst) begin
            fs <= F_IDLE; preset <= 3'd4; mute <= 0; cho_fb <= 0; cho_depth <= 0; cho_delay <= 0; cho_right <= 0; cho_lfo <= 0;
            eq_bass <= 4'd5; eq_treble <= 4'd9; erpos <= 0; epos <= 0; chw <= 0; chph <= 0;
            for (int i = 0; i < 16; i++) begin cpos[i] <= 0; store[i] <= 0; end
            for (int i = 0; i < 8; i++) begin apos[i] <= 0; eqz[i] <= 0; end
        end else begin
            if (cfg_v) case (cfg_what)
                3'd0: if (cfg_val < 8 && cfg_val[2:0] != preset) begin
                    preset <= cfg_val[2:0]; mute <= 6'd32; clr <= 0;
                    erpos <= 0; epos <= 0;
                    for (int i = 0; i < 16; i++) begin cpos[i] <= 0; store[i] <= 0; end
                    for (int i = 0; i < 8; i++) apos[i] <= 0;
                end
                3'd1: cho_fb <= cfg_val[7:0];
                3'd2: cho_delay <= cfg_val[12:0];
                3'd3: cho_depth <= cfg_val[7:0];
                3'd4: cho_right <= cfg_val[20:0];
                3'd5: cho_lfo <= cfg_val;
                3'd6: if (cfg_val < 12) eq_bass <= cfg_val[3:0];
                3'd7: if (cfg_val < 12) eq_treble <= cfg_val[3:0];
            endcase
            case (fs)
            F_IDLE: if (go) begin
                o0 <= in_l; o1 <= in_r; cho_in <= in_cho;      // all inputs latched: the voices may run on
                in <= sat18(64'(in_rev) * 4);
                if (mute != 0) begin fs <= F_CLR; t <= 0; end
                else fs <= F_IN;
            end
            F_CLR: begin                          // 1024 words this frame, then on to the chorus
                rwe <= 1'b1; ra <= {mute[4:0] - 5'd1, clr[9:0]}; rwd <= 0;
                clr <= clr + 11'd1;
                if (clr[9:0] == 10'd1023) begin mute <= mute - 6'd1; clr <= 0; fs <= F_CHO; end
            end
            F_IN: begin
                scaled <= mq15(25'(in), P_IN);
                if (echo) begin
                    ra <= (epos - e_per) & 14'h3FFF;       // x[old]
                    t <= 0; fs <= F_ECHO;
                end else if (P_ER != 0) begin
                    rwe <= 1'b1; ra <= ER_BASE + 15'(erpos); rwd <= in[17:0];
                    es0 <= 0; es1 <= 0; t <= 0; ch <= 0; fs <= F_ERR;
                end else begin er0 <= 0; er1 <= 0; ki <= 0; ch <= 0; acc <= 0; fs <= F_COMB; end
            end
            // ---- early reflections: 34 reads
            F_ERR: begin : err
                reg signed [12:0] p;
                p = $signed({1'b0, erpos}) - $signed({1'b0, er_tap(ch, t)});
                if (p < 0) p = p + 13'sd2400;
                ra <= ER_BASE + 15'(p[11:0]);
                fs <= F_ERR2;
            end
            F_ERR2: fs <= F_ERW;                      // the read lands
            F_ERW: begin : erw
                reg signed [33:0] pr;
                pr = $signed(rd) * er_w(t);
                if (!ch) es0 <= es0 + 40'(pr); else es1 <= es1 + 40'(pr);
                if (t == 16) begin
                    t <= 0;
                    if (ch) fs <= F_ERF; else begin ch <= 1; fs <= F_ERR; end
                end else begin t <= t + 5'd1; fs <= F_ERR; end
            end
            F_ERF: begin
                er0 <= mq15(25'((es0 + 40'sd16384) >>> 15), P_ER);
                er1 <= mq15(25'((es1 + 40'sd16384) >>> 15), P_ER);
                erpos <= (erpos == 12'd2399) ? 12'd0 : erpos + 12'd1;
                ki <= 0; ch <= 0; acc <= 0; fs <= F_COMB;
            end
            // ---- combs: read, then store and write back
            F_COMB: begin ra <= comb_base({ch, ki[2:0]}) + 15'(cpos[{ch, ki[2:0]}]); fs <= F_COMB2; t <= 0; end
            F_COMB2: if (t == 0) t <= 1;
            else if (t == 1) begin : cb                   // the damped store
                reg signed [34:0] p0, p1; reg [3:0] k;
                k = {ch, ki[2:0]};
                p0 = $signed(rd) * $signed({1'b0, 17'(18'sd32768 - 18'(P_DAMP))});
                p1 = $signed(store[k][17:0]) * P_DAMP;
                cs <= 32'((36'(p0) + 36'(p1) + 36'sd16384) >>> 15);
                t <= 2;
            end else begin : cw                          // the line write, ra still holds the address
                reg [3:0] k;
                k = {ch, ki[2:0]};
                store[k] <= cs;
                rwe <= 1'b1; rwd <= 18'(sat18(64'(scaled) + 64'(mq15(25'(cs), P_FB))));
                cpos[k] <= (cpos[k] == comb_len(k) - 11'd1) ? 11'd0 : cpos[k] + 11'd1;
                acc <= acc + ext18(rd);
                if (ki == 7) begin ki <= 0; t <= 0; fs <= F_AP; end else begin ki <= ki + 4'd1; fs <= F_COMB; end
            end
            F_AP: begin
                if (ki == 0 && t != 2) begin acc <= tdiv(acc, 3); t <= 2; end     // the comb sum / 8, once
                else begin ra <= ap_base({ch, ki[1:0]}) + 15'(apos[{ch, ki[1:0]}]); t <= 0; fs <= F_AP2; end
            end
            F_AP2: if (t == 0) t <= 1; else begin : apb
                reg signed [31:0] b; reg [2:0] k;
                k = {ch, ki[1:0]};
                b = ext18(rd);
                rwe <= 1'b1; rwd <= 18'(sat18(64'(acc) + 64'(tdiv(b, 1))));
                apos[k] <= (apos[k] == ap_len(k) - 10'd1) ? 10'd0 : apos[k] + 10'd1;
                acc <= b - acc;
                if (ki == 3) fs <= F_OUTC; else begin ki <= ki + 4'd1; t <= 2; fs <= F_AP; end
            end
            F_OUTC: begin : oc
                reg signed [31:0] r;
                r = tdiv(mq15(25'(acc), P_OUT) + (ch ? er1 : er0), 2);
                if (!ch) o0 <= o0 + r; else o1 <= o1 + r;
                if (ch) fs <= F_CHO; else begin ch <= 1; ki <= 0; acc <= 0; fs <= F_COMB; end
            end
            // ---- echo presets
            F_ECHO: fs <= F_ECHO2;                       // x[old] lands next
            F_ECHO2: begin xa <= ext18(rd); ra <= 15'h4000 | ((epos - e_per) & 14'h3FFF); fs <= F_ECHO3; t <= 0; end
            F_ECHO3: if (t == 0) t <= 1; else begin : e3
                reg signed [31:0] z;
                z = sat18(64'(mq15(25'(xa + ext18(rd)), e_fb)));
                rwe <= 1'b1; ra <= 15'h4000 | 15'(epos); rwd <= z[17:0];
                t <= 0; ch <= 0; fs <= F_ECHO4;
            end
            F_ECHO4: case (t)
                0: begin rwe <= 1'b1; ra <= 15'(epos); rwd <= in[17:0]; t <= 1; end
                1: begin ra <= 15'((epos - (ch ? e_d1 : e_d0)) & 14'h3FFF); t <= 2; end
                2: begin ra <= 15'h4000 | 15'((epos - (ch ? e_d1 : e_d0)) & 14'h3FFF); t <= 3; end
                3: begin xa <= ext18(rd); t <= 4; end
                4: t <= 5;
                default: begin : e4
                    reg signed [31:0] r;
                    r = tdiv(mq15(25'(xa + ext18(rd)), ch ? e_g1 : e_g0), 2);
                    if (!ch) o0 <= o0 + r; else o1 <= o1 + r;
                    if (ch) begin epos <= epos + 14'd1; fs <= F_CHO; end else begin ch <= 1; t <= 1; end
                end
            endcase
            // ---- chorus
            F_CHO: begin : ch0                        // the left delay, in 16.16 samples
                reg signed [31:0] trv;
                trv = (chph < 32'h80000000) ? $signed({14'd0, chph[31:14]}) - 32'sd65536 : 32'sd196608 - $signed({14'd0, chph[31:14]});
                cdl <= 28'($signed({1'b0, cho_delay, 16'd0}) + trv * $signed({24'd0, cho_depth}));
                fs <= F_CHO1;
            end
            F_CHO1: begin                             // the two read positions (only the low 12.16 bits matter)
                cr0 <= {chw, 16'd0} - cdl;
                cr1 <= {chw, 16'd0} - (cdl - {cho_right[19:0], 8'd0});
                t <= 0; fs <= F_CHO2;
            end
            F_CHO2: begin : chs
                reg [27:0] R;
                R = t[2] ? cr1 : cr0;
                case (t[1:0])
                0: begin ca <= R[27:16]; t[1:0] <= 1; end
                1: begin ca <= R[27:16] + 12'd1; t[1:0] <= 2; end
                2: begin tp[0] <= ext18(cd); t[1:0] <= 3; end
                default: begin : tc
                    reg signed [31:0] a, b, v; reg signed [35:0] pd;
                    a = tp[0]; b = ext18(cd);
                    pd = $signed(19'(b - a)) * $signed({1'b0, R[15:0]});
                    v = a + 32'(pd >>> 16);
                    if (!t[2]) begin tp[2] <= v; t <= 5'd4; end
                    else begin
                        tp[3] <= v;
                        cwe <= 1'b1; ca <= chw; cwd <= 18'(sat18(64'(cho_in) + ((64'(tp[2]) * $signed({56'd0, cho_fb}) + 64'sd128) >>> 8)));
                        chw <= chw + 12'd1; chph <= chph + (cho_lfo << 8);
                        o0 <= o0 + tp[2]; o1 <= o1 + v;
                        eqc <= 0; eqs <= 0; ex_x <= 40'(64'(o0 + tp[2]) * 256); fs <= F_EQ;
                    end
                end
                endcase
            end
            // ---- equaliser and level: per channel, per shelf, y then the two stores
            F_EQ: begin : eq                          // eqs = {shelf, step}
                reg [7:0] b0; reg [2:0] zi;
                b0 = 8'((eqs[2] ? 12 + 32'(eq_treble) : 32'(eq_bass)) * 8);
                zi = {eqs[2], eqc[0], 1'b0};
                case (eqs[1:0])
                2'd0: begin ep0 <= 64'(EQC[b0]) * 64'(ex_x); eqs[1:0] <= 2'd1; end
                2'd1: begin ex_y <= 40'((ep0 + eqz[zi] + 64'sd8388608) >>> 24); eqs[1:0] <= 2'd2; end
                2'd2: begin
                    ep1 <= 64'(EQC[b0 + 1]) * 64'(ex_x); ep2 <= 64'(EQC[b0 + 2]) * 64'(ex_x);
                    ep3 <= 64'(EQC[b0 + 3]) * 64'(ex_y); ep4 <= 64'(EQC[b0 + 4]) * 64'(ex_y);
                    eqs[1:0] <= 2'd3;
                end
                default: begin
                    eqz[zi]        <= ep1 - ep3 + eqz[zi | 3'd1];
                    eqz[zi | 3'd1] <= ep2 - ep4;
                    ex_x <= ex_y;
                    if (!eqs[2]) eqs <= 3'd4; else begin eqs <= 0; fs <= F_EQ2; end
                end
                endcase
            end
            F_EQ2: begin : lv
                reg signed [63:0] x, y;
                x = (64'(ex_x) + 64'sd128) >>> 8;
                y = (x * 64'sd57737) >>> 16;
                if (y > 32767) y = 32767; else if (y < -32768) y = -32768;
                if (!eqc[0]) begin out_l <= 16'(y); eqc <= 1; ex_x <= 40'(64'(o1) * 256); fs <= F_EQ; end
                else begin out_r <= 16'(y); fs <= F_DONE; end
            end
            F_DONE: begin done <= 1'b1; fs <= F_IDLE; end
            default: fs <= F_IDLE;
            endcase
        end
    end
endmodule
