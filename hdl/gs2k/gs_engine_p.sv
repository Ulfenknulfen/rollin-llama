// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_engine_p.sv — the NS-slot voice engine, PIPELINED: one slot enters per
// clock, ~11 stages, state in BRAM-style arrays read at stage 0 and written
// back by the stage that last touches it (each slot is visited once per
// frame, so no hazards). The window for a frame is requested from the
// fetch (gs_fetch_p) right after the advance of the previous frame and read
// at stage 0 with a frame-parity tag (stale = starved). Stages:
//  c0 reads  c1 key events (+fetch ld)  c2 sine  c3 tick (+EG/LFO writeback)
//  c4 pitch/exp2/ftab/interp issue  c5 coefs  c6..c11 SVF (six stages, one
//  multiply each)  c12 VCA (+svf writeback)  c13 mixer products, advance,
//  flags/pos writeback, trace, window request.
module gs_engine_p #(parameter NS = 128, parameter SW = 7,
    parameter SINE_HEX = "sine.hex", parameter EXP2_HEX = "exp2.hex", parameter COEF_HEX = "coef.hex",
    parameter FTAB_HEX = "ftab.hex", parameter QTAB_HEX = "qtab.hex") (
    input  wire        clk, rst,
    input  wire        wr_v, input wire [SW-1:0] wr_slot, input wire [5:0] wr_off, input wire [15:0] wr_data,
    input  wire        frame,
    output reg         frame_v,
    output reg  signed [29:0] bus_l, bus_r, bus_rl, bus_rr, bus_cl, bus_cr,      // dry, reverb send L/R, chorus send L/R: 24.6
    output wire        busy,
    output reg         slot_v, output reg [SW-1:0] slot_id, output reg signed [15:0] slot_out, output reg [31:0] slot_step, output reg slot_starved,
    output wire        gsb_rd_req, output wire [22:0] gsb_rd_addr, output wire [3:0] gsb_rd_blen,
    input  wire        gsb_rd_gnt, gsb_rd_rvalid, input wire [31:0] gsb_rd_word,
    output reg  [15:0] starve_cnt, output wire [15:0] fetch_starve_cnt, burst_cnt, output reg [15:0] pass_clks,
    output wire        fetch_idle, output reg [7:0] active_cnt
);
    localparam signed [15:0] SILENT = 16'sd16384, E_MAX = 16'sd8726, E_BYP = 16'sd9920;   // cutoff clamp = the chip's top (f = 1); register >= E_BYP = bypass
    // ---- memories --------------------------------------------------------------------
    // register file: one small memory per halfword offset (46 used), so the
    // whole image is read in one cycle (distributed RAM, 1 write port each)
    localparam NHW = 46;
    wire [1023:0] rf_rd;
    genvar gk;
    generate for (gk = 0; gk < NHW; gk = gk + 1) begin : g_rf
        (* ram_style = "distributed" *) reg [15:0] col [0:NS-1];
        reg [15:0] q;
        always_ff @(posedge clk) begin
            if (wr_v && wr_off == gk[5:0]) col[wr_slot] <= wr_data;
            q <= col[s[SW-1:0]];
        end
        assign rf_rd[gk*16 +: 16] = q;
    end endgenerate
    assign rf_rd[1023:NHW*16] = '0;
    (* ram_style = "block" *) reg [115:0] egl_st [0:NS-1];          // {aeg28, peg28, feg28, lfo32}
    (* ram_style = "block" *) reg [82:0]  pos_st [0:NS-1];          // {pos78, fctr5}
    (* ram_style = "block" *) reg [63:0]  svf_st [0:NS-1];
    reg [1:0] kp_v [0:NS-1]; reg on_v [0:NS-1], armed_v [0:NS-1], ended_v [0:NS-1];
    reg [15:0] sine_rom [0:1023]; reg [15:0] ftab [0:1279]; reg [15:0] qtab [0:31];
    initial begin $readmemh(SINE_HEX, sine_rom); $readmemh(FTAB_HEX, ftab); $readmemh(QTAB_HEX, qtab); end
    function automatic [15:0] hw(input [1023:0] r, input [5:0] i); hw = r[i*16 +: 16]; endfunction
    function automatic signed [15:0] sx4(input [7:0] b); sx4 = {{4{b[7]}}, b, 4'b0}; endfunction   // PEG levels: signed byte x 16 (1/64 octave = 18.75 cents: the chip's 256-per-octave target unit)
    function automatic signed [15:0] sx7(input [7:0] b); sx7 = {{2{b[7]}}, b, 6'b0}; endfunction   // FEG levels: signed byte x 64 (1/16 octave per element step)
    integer ii;

    // ---- pass control ----------------------------------------------------------------
    reg [SW+4:0] s; reg running; reg par; reg [15:0] clk_cnt; reg [7:0] act_acc;
    reg [8:0] f10; reg p10;                                          // global frame count mod 480 (10 ms) and this pass's FEG-tick flag
    assign busy = running;
    wire issue = running && (s < NS);
    // ---- fetch -----------------------------------------------------------------------
    wire [65:0] wnd_q; reg f_ld; reg [SW-1:0] f_ld_slot; reg [1:0] f_fmt, f_mode; reg [2:0] f_scale; reg [24:0] f_base; reg [23:0] f_pre, f_loop; reg f_os, f_bk;
    reg f_off; reg [SW-1:0] f_off_slot; reg rq_v; reg [SW-1:0] rq_slot; reg [25:0] rq_o0, rq_o1, rq_o2, rq_o3; reg rq_par;
    wire [15:0] rq_drop_cnt, ld_drop_cnt;
    gs_fetch_p #(.NS(NS), .SW(SW)) u_fetch(.clk, .rst, .ld(f_ld), .ld_slot(f_ld_slot), .ld_fmt(f_fmt), .ld_scale(f_scale), .ld_mode(f_mode), .ld_base(f_base), .ld_pre(f_pre), .ld_loop(f_loop), .ld_oneshot(f_os), .ld_backwards(f_bk),
        .off(f_off), .off_slot(f_off_slot), .rq_v, .rq_slot, .rq_o0, .rq_o1, .rq_o2, .rq_o3, .rq_par, .wnd_rd_slot(s[SW-1:0]), .wnd_rd_q(wnd_q),
        .gsb_rd_req, .gsb_rd_addr, .gsb_rd_blen, .gsb_rd_gnt, .gsb_rd_rvalid, .gsb_rd_word, .starve_cnt(fetch_starve_cnt), .burst_cnt, .rq_drop_cnt, .ld_drop_cnt, .w_idle(fetch_idle));

    // ---- c0 -> c1: reads ---------------------------------------------------------------
    reg v1; reg [SW-1:0] s1; reg [115:0] egl1; reg [82:0] pos1; reg [63:0] svf1;
    wire [1023:0] R1 = rf_rd;                                  // the column memories register their own read
    always_ff @(posedge clk) begin
        v1 <= issue; s1 <= s[SW-1:0];
        egl1 <= egl_st[s[SW-1:0]]; pos1 <= pos_st[s[SW-1:0]]; svf1 <= svf_st[s[SW-1:0]];
    end
    // ---- c1: key events ------------------------------------------------------------------
    wire [15:0] h01 = hw(R1, 6'h01), h03 = hw(R1, 6'h03), h05 = hw(R1, 6'h05), h09 = hw(R1, 6'h09), h0a = hw(R1, 6'h0a), h0f = hw(R1, 6'h0f), h10 = hw(R1, 6'h10), h12 = hw(R1, 6'h12), h13 = hw(R1, 6'h13), h15 = hw(R1, 6'h15), h18 = hw(R1, 6'h18);
    wire [15:0] h24 = hw(R1, 6'h24), h25 = hw(R1, 6'h25), h26 = hw(R1, 6'h26), h2b = hw(R1, 6'h2b), h2c = hw(R1, 6'h2c), h2d = hw(R1, 6'h2d), h17 = hw(R1, 6'h17);
    wire [23:0] r1_pre = {h03[7:0], hw(R1, 6'h02)}, r1_loop = {h05[7:0], hw(R1, 6'h04)};
    wire [1:0] kp1 = kp_v[s1]; wire on1 = on_v[s1], armed1 = armed_v[s1], ended1 = ended_v[s1];
    wire [77:0] p1 = pos1[82:5]; wire pdone1 = p1[0];
    wire ko = v1 && (kp1 == 2'd1);
    wire os_end = (on1 || armed1) && pdone1 && !ended1;
    wire kf = v1 && !ko && (kp1[1] || os_end);
    wire fast = kp1[1] ? (kp1 == 2'd3) : os_end;
    wire active1 = v1 && (ko || on1 || armed1);
    wire wpar_ok = (wnd_q[65] == par); wire starved1 = ko || !wpar_ok || wnd_q[64];
    wire tick1 = active1 && !ko && !(starved1 && armed1);
    wire start1 = armed1 && !starved1 && !ko;
    // EG/LFO/pos at key
    wire signed [15:0] a_S1 = {2'b0, h10[7:0], 6'b0}, a_T1_1 = {2'b0, h0f[7:0], 6'b0}, a_T2_1 = {2'b0, h0f[15:8], 6'b0};
    wire [27:0] aeg_k, peg_k, feg_k; wire [31:0] lfo_k; wire [77:0] pos_k;
    gs_eg_f #(.ATK_BOOST(1)) u_aeg_k(.st_in(egl1[115:88]), .key_on(ko), .key_off(kf), .fast(fast), .tick(1'b0), .S(a_S1), .T0(16'sd0), .T1(a_T1_1), .T2(a_T2_1), .T3(SILENT), .R0(16'd0), .R1(16'd0), .R2(16'd0), .R3(16'd0), .st_out(aeg_k), .level());
    gs_eg_f #(.ATK_BOOST(0)) u_peg_k(.st_in(egl1[87:60]), .key_on(ko), .key_off(kf), .fast(fast), .tick(1'b0), .S(sx4(h24[7:0])), .T0(16'sd0), .T1(16'sd0), .T2(16'sd0), .T3(16'sd0), .R0(16'd0), .R1(16'd0), .R2(16'd0), .R3(16'd0), .st_out(peg_k), .level());
    gs_eg_f #(.ATK_BOOST(0)) u_feg_k(.st_in(egl1[59:32]), .key_on(ko), .key_off(kf), .fast(fast), .tick(1'b0), .S(sx7(h2b[7:0])), .T0(16'sd0), .T1(16'sd0), .T2(16'sd0), .T3(16'sd0), .R0(16'd0), .R1(16'd0), .R2(16'd0), .R3(16'd0), .st_out(feg_k), .level());
    gs_lfo_f u_lfo_k(.st_in(egl1[31:0]), .key_on(ko), .tick(1'b0), .inc(16'd0), .delay(16'd0), .ph0(h17), .wave(2'd0), .dp(16'd0), .da(16'd0), .dc(16'd0), .sine_tab(16'd0), .st_out(lfo_k), .mod_p(), .mod_a(), .mod_c());
    gs_pos_f u_pos_k(.st_in(p1), .ld(ko), .adv(1'b0), .pre(r1_pre), .loop(r1_loop), .oneshot(h03[15]), .backwards(h03[14]), .delta(h01[15:14] == 2'd3), .adj(h03[13:8]), .step(32'd0), .st_out(pos_k), .phase(), .k0(), .k1(), .k2(), .k3(), .zmask(), .done());
    // send gains (exp2, 2 cycles: valid at c3): per side, the pan byte already added by the CPU (0x0A reverb, 0x18 chorus: R[15:8] L[7:0])
    wire [15:0] g_rl, g_rr, g_cl, g_cr;
    gs_exp2 #(.EXP2_HEX(EXP2_HEX)) u_grl(.clk, .atten({2'b0, h0a[7:0], 6'b0}), .gain(g_rl));
    gs_exp2 #(.EXP2_HEX(EXP2_HEX)) u_grr(.clk, .atten({2'b0, h0a[15:8], 6'b0}), .gain(g_rr));
    gs_exp2 #(.EXP2_HEX(EXP2_HEX)) u_gcl(.clk, .atten({2'b0, h18[7:0], 6'b0}), .gain(g_cl));
    gs_exp2 #(.EXP2_HEX(EXP2_HEX)) u_gcr(.clk, .atten({2'b0, h18[15:8], 6'b0}), .gain(g_cr));
    // ---- c1 -> c2 --------------------------------------------------------------------------
    (* srl_style = "register" *) reg v2, tick2, start2, ko2, starved2, on2, armed2, ended2; reg [SW-1:0] s2; reg [27:0] aeg2, peg2, feg2; reg [31:0] lfo2; reg [77:0] pos2; reg [63:0] svf2; reg [4:0] fctr2; reg [1023:0] R2; reg [63:0] wnd2; reg [31:0] pan2; reg [3:0] mute2;
    always_ff @(posedge clk) begin
        v2 <= active1; s2 <= s1; tick2 <= tick1; start2 <= start1; ko2 <= ko; starved2 <= starved1; on2 <= on1 && !ko; armed2 <= armed1 || ko; ended2 <= (ended1 || os_end) && !ko;
        // a voice's filter state starts at zero. svf_st is written back only on ticking passes, and the key-on
        // pass does not tick, so the start pass clears the state again. make -C sim/gs2ktop retrigger checks this.
        aeg2 <= aeg_k; peg2 <= peg_k; feg2 <= feg_k; lfo2 <= lfo_k; pos2 <= pos_k; svf2 <= (ko || start1) ? 64'd0 : svf1; fctr2 <= ko ? 5'd0 : pos1[4:0];
        R2 <= R1; wnd2 <= wnd_q[63:0]; pan2 <= {h09, h15}; mute2 <= {h18[15:8] == 8'hff, h18[7:0] == 8'hff, h0a[15:8] == 8'hff, h0a[7:0] == 8'hff};
        // fetch ld / key consume
        f_ld <= ko; f_ld_slot <= s1; f_fmt <= h01[15:14]; f_scale <= h01[13:11]; f_mode <= h01[10:9]; f_base <= {h01[8:0], hw(R1, 6'h00)}; f_pre <= r1_pre; f_loop <= r1_loop; f_os <= h03[15]; f_bk <= h03[14];
    end
    // ---- c2: sine ---------------------------------------------------------------------------
    (* srl_style = "register" *) reg v3, tick3, start3, ko3, starved3, on3, armed3, ended3; reg [SW-1:0] s3; reg [27:0] aeg3i, peg3i, feg3i; reg [31:0] lfo3i; reg [77:0] pos3; reg [63:0] svf3; reg [4:0] fctr3; reg [1023:0] R3; reg [63:0] wnd3; reg [31:0] pan3; reg [3:0] mute3; reg [15:0] sine3;
    always_ff @(posedge clk) begin
        v3 <= v2; s3 <= s2; tick3 <= tick2; start3 <= start2; ko3 <= ko2; starved3 <= starved2; on3 <= on2; armed3 <= armed2; ended3 <= ended2;
        aeg3i <= aeg2; peg3i <= peg2; feg3i <= feg2; lfo3i <= lfo2; pos3 <= pos2; svf3 <= svf2; fctr3 <= fctr2; R3 <= R2; wnd3 <= wnd2; pan3 <= pan2; mute3 <= mute2;
        sine3 <= sine_rom[lfo2[31:22]];
    end
    // ---- c3: tick ---------------------------------------------------------------------------
    wire [15:0] g01 = hw(R3, 6'h01), g03 = hw(R3, 6'h03), g05 = hw(R3, 6'h05), g0f = hw(R3, 6'h0f), g10 = hw(R3, 6'h10), g12 = hw(R3, 6'h12), g13 = hw(R3, 6'h13), g16 = hw(R3, 6'h16);
    wire [15:0] g24 = hw(R3, 6'h24), g25 = hw(R3, 6'h25), g26 = hw(R3, 6'h26), g2b = hw(R3, 6'h2b), g2c = hw(R3, 6'h2c), g2d = hw(R3, 6'h2d);
    wire tick_ctl3 = tick3 && (fctr3 == 5'd0);
    wire tick_feg3 = tick3 && p10;                                   // the FEG steps on the global 10 ms grid (the MU2000's service period)
    wire [27:0] aeg_t, peg_t, feg_t; wire [31:0] lfo_t; wire signed [15:0] aeg_l, peg_l, feg_l, lmp, lma, lmc;
    gs_eg_f #(.ATK_BOOST(1)) u_aeg_t(.st_in(aeg3i), .key_on(1'b0), .key_off(1'b0), .fast(1'b0), .tick(tick3), .S(16'sd0), .T0(16'sd0), .T1({2'b0, g0f[7:0], 6'b0}), .T2({2'b0, g0f[15:8], 6'b0}), .T3(SILENT),
        .R0(hw(R3, 6'h0b)), .R1(hw(R3, 6'h0c)), .R2(hw(R3, 6'h0d)), .R3(hw(R3, 6'h0e)), .st_out(aeg_t), .level(aeg_l));
    gs_eg_f #(.ATK_BOOST(0)) u_peg_t(.st_in(peg3i), .key_on(1'b0), .key_off(1'b0), .fast(1'b0), .tick(tick_ctl3), .S(16'sd0), .T0(sx4(g24[15:8])), .T1(sx4(g25[7:0])), .T2(sx4(g25[15:8])), .T3(sx4(g26[7:0])),
        .R0(hw(R3, 6'h20)), .R1(hw(R3, 6'h21)), .R2(hw(R3, 6'h22)), .R3(hw(R3, 6'h23)), .st_out(peg_t), .level(peg_l));
    gs_eg_f #(.ATK_BOOST(0), .RSH(8)) u_feg_t(.st_in(feg3i), .key_on(1'b0), .key_off(1'b0), .fast(1'b0), .tick(tick_feg3), .S(16'sd0), .T0(sx7(g2b[15:8])), .T1(sx7(g2c[7:0])), .T2(sx7(g2c[15:8])), .T3(sx7(g2d[7:0])),
        .R0(hw(R3, 6'h27)), .R1(hw(R3, 6'h28)), .R2(hw(R3, 6'h29)), .R3(hw(R3, 6'h2a)), .st_out(feg_t), .level(feg_l));
    gs_lfo_f u_lfo_t(.st_in(lfo3i), .key_on(1'b0), .tick(tick3), .inc(hw(R3, 6'h14)), .delay({g13[15:8], 8'b0}), .ph0(16'd0), .wave(g16[6:5]), .dp({8'b0, g12[7:0]}), .da({2'b0, g12[15:8], 6'b0}), .dc({5'b0, g13[7:0], 3'b0}), .sine_tab(sine3), .st_out(lfo_t), .mod_p(lmp), .mod_a(lma), .mod_c(lmc));
    // ---- c3 -> c4 ---------------------------------------------------------------------------
    (* srl_style = "register" *) reg v4, tick4, start4, ko4, starved4, on4, armed4, ended4; reg [SW-1:0] s4; reg [27:0] aeg4; reg signed [15:0] peg_l4, feg_l4, mp4, ma4, mc4; reg [77:0] pos4; reg [63:0] svf4; reg [4:0] fctr4; reg [63:0] wnd4; reg [31:0] pan4; reg [15:0] grl4, grr4, gcl4, gcr4;
    (* srl_style = "register" *) reg [31:0] step4; reg signed [15:0] atten4, cut4; reg [4:0] res4; reg signed [7:0] lfine4; reg [23:0] pre4, loop4; reg [5:0] adj4; reg os4, bk4, delta4; reg [6:0] pan_i4; reg [7:0] rev4, cho4;
    always_ff @(posedge clk) begin
        v4 <= v3; s4 <= s3; tick4 <= tick3; start4 <= start3; ko4 <= ko3; starved4 <= starved3; on4 <= on3; armed4 <= armed3; ended4 <= ended3;
        aeg4 <= aeg_t; peg_l4 <= peg_t[27:12]; feg_l4 <= feg_t[27:12]; mp4 <= lmp; ma4 <= lma; mc4 <= lmc; pos4 <= pos3; svf4 <= svf3; fctr4 <= fctr3; wnd4 <= wnd3; pan4 <= pan3;
        grl4 <= mute3[0] ? 16'd0 : g_rl; grr4 <= mute3[1] ? 16'd0 : g_rr; gcl4 <= mute3[2] ? 16'd0 : g_cl; gcr4 <= mute3[3] ? 16'd0 : g_cr;
        step4 <= {hw(R3, 6'h07), hw(R3, 6'h06)}; atten4 <= hw(R3, 6'h08); cut4 <= hw(R3, 6'h11); res4 <= g16[4:0]; lfine4 <= g05[15:8];
        pre4 <= {g03[7:0], hw(R3, 6'h02)}; loop4 <= {g05[7:0], hw(R3, 6'h04)}; adj4 <= g03[13:8]; os4 <= g03[15]; bk4 <= g03[14]; delta4 <= (g01[15:14] == 2'd3);
        if (v3) egl_st[s3] <= {aeg_t, peg_t, feg_t, lfo_t};          // EG/LFO writeback
    end
    // ---- c4: pitch / gain / filter coefs / interp issue ------------------------------------------
    wire in_loop4 = !pos4[77];
    wire signed [15:0] px4 = peg_l4 + mp4 + (in_loop4 ? {{8{lfine4[7]}}, lfine4} : 16'sd0);
    wire [31:0] step_mod; gs_pitch #(.EXP2_HEX(EXP2_HEX)) u_pitch(.clk, .step(step4), .x(px4), .step_out(step_mod));   // valid at c7
    wire signed [17:0] asum4 = {{2{atten4[15]}}, atten4} + {{2{aeg4[27]}}, aeg4[27:12]} + {{2{ma4[15]}}, ma4};
    wire signed [15:0] att4 = (asum4 < 0) ? 16'sd0 : (asum4 > 18'sd32767) ? 16'sd32767 : asum4[15:0];
    wire [15:0] gain6; gs_exp2 #(.EXP2_HEX(EXP2_HEX)) u_gain(.clk, .atten(att4), .gain(gain6));                          // valid at c6
    wire signed [15:0] fe4 = cut4 + feg_l4 + mc4; wire signed [15:0] ec4 = (fe4 < 0) ? 16'sd0 : (fe4 > E_MAX) ? E_MAX : fe4;
    wire [9:0] phase4; wire [3:0] zmask4;
    gs_pos_f u_pos_w(.st_in(pos4), .ld(1'b0), .adv(1'b0), .pre(pre4), .loop(loop4), .oneshot(os4), .backwards(bk4), .delta(delta4), .adj(adj4), .step(32'd0), .st_out(), .phase(phase4), .k0(), .k1(), .k2(), .k3(), .zmask(zmask4), .done());
    wire iv; wire signed [15:0] isamp;
    wire signed [15:0] ws0 = (zmask4[0] || starved4) ? 16'sd0 : wnd4[63:48], ws1 = (zmask4[1] || starved4) ? 16'sd0 : wnd4[47:32], ws2 = (zmask4[2] || starved4) ? 16'sd0 : wnd4[31:16], ws3 = (zmask4[3] || starved4) ? 16'sd0 : wnd4[15:0];
    gs_interp #(.COEF_HEX(COEF_HEX)) u_int(.clk, .in_v(v4), .phase(phase4), .s0(ws0), .s1(ws1), .s2(ws2), .s3(ws3), .out_v(iv), .out(isamp));   // valid at c6
    // ---- c4 -> c5 -> c6: filter coefficients; then the 6-stage SVF (c6..c12), VCA c12, mixer/advance c13, request c14 ----
    // per-slot context carried beside the datapath: packed, shifted one stage per clock
    localparam CW = 1+1+SW+78+3+5+1+1+1+1+1+32+16+16+16+16+24+24+6+1+1+1;
    function automatic [CW-1:0] ctx_pack(input v, input tick, input [SW-1:0] sl, input [77:0] pos, input [2:0] aseg, input [4:0] fctr, input start, input starved, input on, input armed, input ended,
                                         input [31:0] pan, input [63:0] gs4, input [23:0] pre, input [23:0] loop, input [5:0] adj, input os, input bk, input delta);
        ctx_pack = {v, tick, sl, pos, aseg, fctr, start, starved, on, armed, ended, pan, gs4, pre, loop, adj, os, bk, delta};
    endfunction
    (* srl_style = "register" *) reg [CW-1:0] ctx [5:13];              // ctx[k] = the slot in stage k (flops, not BRAM SRLs: DRC AVAL-88)
    reg signed [15:0] f5, q5; reg byp5; reg [63:0] svf5;
    reg signed [15:0] f6, q6; reg byp6; reg [63:0] svf6;
    // gain6 from u_gain above
    (* srl_style = "register" *) reg [15:0] gain_c [7:12]; (* srl_style = "register" *) reg [31:0] step_c [8:13];     // [k] valid during stage k
    integer kk;
    always_ff @(posedge clk) begin
        ctx[5] <= ctx_pack(v4, tick4, s4, pos4, aeg4[3:1], fctr4, start4, starved4, on4, armed4, ended4, pan4, {grl4, grr4, gcl4, gcr4}, pre4, loop4, adj4, os4, bk4, delta4);
        f5 <= ftab[ec4[13:3]]; q5 <= qtab[res4]; byp5 <= (cut4 >= E_BYP); svf5 <= svf4;
        ctx[6] <= ctx[5]; f6 <= f5; q6 <= q5; byp6 <= byp5; svf6 <= svf5;
        for (kk = 7; kk <= 13; kk = kk + 1) ctx[kk] <= ctx[kk - 1];
        gain_c[7] <= gain6; for (kk = 8; kk <= 12; kk = kk + 1) gain_c[kk] <= gain_c[kk - 1];
        step_c[8] <= step_mod; for (kk = 9; kk <= 13; kk = kk + 1) step_c[kk] <= step_c[kk - 1];
    end
    // c6: SVF pipe in (isamp and gain6 valid), out at c12
    wire [63:0] svf_o; wire signed [21:0] fy12;
    gs_svf_pipe u_svf(.clk, .st_in(svf6), .x(isamp), .f(f6), .q(q6), .byp(byp6), .st_out(svf_o), .y(fy12));
    wire [CW-1:0] c12 = ctx[12]; wire v12 = c12[CW-1], tick12 = c12[CW-2]; wire [SW-1:0] s12 = c12[CW-3 -: SW];
    // c12: svf writeback, VCA
    // 16.6 from here to the effects' inputs: cut to 16 bits per voice, the truncation noise of many
    // voices added up in the reverb to an audible hiss
    wire signed [38:0] vca12 = fy12 * $signed({1'b0, gain_c[12]}); wire signed [23:0] vs12 = vca12[38:15];
    wire signed [21:0] vout12 = !tick12 ? 22'sd0 : (vs12 > 24'sd2097151) ? 22'sh1FFFFF : (vs12 < -24'sd2097152) ? 22'sh200000 : vs12[21:0];
    reg signed [21:0] out13;
    always_ff @(posedge clk) begin
        out13 <= vout12;
        if (v12 && tick12) svf_st[s12] <= svf_o;
    end
    // c13: mixer products, advance, writebacks, trace, request
    wire [CW-1:0] c13 = ctx[13];
    wire v13 = c13[CW-1], tick13 = c13[CW-2]; wire [SW-1:0] s13 = c13[CW-3 -: SW];
    wire [77:0] pos13 = c13[CW-3-SW -: 78]; wire [2:0] aseg13 = c13[CW-3-SW-78 -: 3]; wire [4:0] fctr13 = c13[CW-3-SW-81 -: 5];
    wire start13 = c13[CW-3-SW-86], starved13 = c13[CW-3-SW-87], on13 = c13[CW-3-SW-88], armed13 = c13[CW-3-SW-89], ended13 = c13[CW-3-SW-90];
    wire [31:0] pan13 = c13[CW-3-SW-91 -: 32];
    wire [15:0] grl13 = c13[CW-3-SW-123 -: 16], grr13 = c13[CW-3-SW-139 -: 16], gcl13 = c13[CW-3-SW-155 -: 16], gcr13 = c13[CW-3-SW-171 -: 16];
    wire [23:0] pre13 = c13[CW-3-SW-187 -: 24], loop13 = c13[CW-3-SW-211 -: 24]; wire [5:0] adj13 = c13[CW-3-SW-235 -: 6]; wire os13 = c13[2], bk13 = c13[1], delta13 = c13[0];
    wire [31:0] step13 = step_c[13];
    wire signed [38:0] m_l = out13 * $signed({1'b0, pan13[31:16]}), m_r = out13 * $signed({1'b0, pan13[15:0]});
    wire signed [38:0] m_rl = out13 * $signed({1'b0, grl13}), m_rr = out13 * $signed({1'b0, grr13}), m_cl = out13 * $signed({1'b0, gcl13}), m_cr = out13 * $signed({1'b0, gcr13});
    wire [77:0] pos_a; gs_pos_f u_pos_a(.st_in(pos13), .ld(1'b0), .adv(tick13), .pre(pre13), .loop(loop13), .oneshot(os13), .backwards(bk13), .delta(delta13), .adj(adj13), .step(step13), .st_out(pos_a), .phase(), .k0(), .k1(), .k2(), .k3(), .zmask(), .done());
    wire [25:0] rk0, rk1, rk2, rk3;
    gs_pos_f u_pos_r(.st_in(pos_a), .ld(1'b0), .adv(1'b0), .pre(pre13), .loop(loop13), .oneshot(os13), .backwards(bk13), .delta(delta13), .adj(adj13), .step(32'd0), .st_out(), .phase(), .k0(rk0), .k1(rk1), .k2(rk2), .k3(rk3), .zmask(), .done());
    wire on_n13 = (on13 || start13) && (aseg13 != 3'd4);
    always_ff @(posedge clk) begin
        slot_v <= 1'b0; rq_v <= 1'b0; f_off <= 1'b0;
        if (rst) begin
            starve_cnt <= '0;
            for (ii = 0; ii < NS; ii = ii + 1) begin on_v[ii] <= 1'b0; armed_v[ii] <= 1'b0; ended_v[ii] <= 1'b0; end
        end else if (!running && frame) begin bus_l <= '0; bus_r <= '0; bus_rl <= '0; bus_rr <= '0; bus_cl <= '0; bus_cr <= '0; end
        else if (v13) begin
            pos_st[s13] <= {pos_a, fctr13 + {4'b0, tick13}};
            on_v[s13] <= on_n13; armed_v[s13] <= armed13 && !start13; ended_v[s13] <= ended13;
            if ((on13 || start13) && !on_n13) begin f_off <= 1'b1; f_off_slot <= s13; end
            if (on_n13 || (armed13 && !start13)) begin rq_v <= 1'b1; rq_slot <= s13; rq_o0 <= rk0; rq_o1 <= rk1; rq_o2 <= rk2; rq_o3 <= rk3; rq_par <= ~par; end
            if (tick13) begin
                bus_l <= bus_l + {{6{m_l[38]}}, m_l[38:15]}; bus_r <= bus_r + {{6{m_r[38]}}, m_r[38:15]};
                bus_rl <= bus_rl + {{6{m_rl[38]}}, m_rl[38:15]}; bus_rr <= bus_rr + {{6{m_rr[38]}}, m_rr[38:15]};
                bus_cl <= bus_cl + {{6{m_cl[38]}}, m_cl[38:15]}; bus_cr <= bus_cr + {{6{m_cr[38]}}, m_cr[38:15]};
                slot_v <= 1'b1; slot_id <= s13; slot_out <= out13[21:6]; slot_step <= step13; slot_starved <= starved13;
                if (starved13) starve_cnt <= starve_cnt + 16'd1;
            end
        end
    end
    // ---- pass sequencing, key consume, register writes --------------------------------------------------
    always_ff @(posedge clk) begin
        frame_v <= 1'b0;
        if (rst) begin
            running <= 1'b0; s <= '0; par <= 1'b0; clk_cnt <= '0; act_acc <= '0; active_cnt <= '0; f10 <= '0; p10 <= 1'b0;
            for (ii = 0; ii < NS; ii = ii + 1) kp_v[ii] <= 2'd0;
        end else begin
            if (!running) begin
                if (frame) begin running <= 1'b1; s <= '0; clk_cnt <= 16'd1; p10 <= (f10 == 9'd0); f10 <= (f10 == 9'd479) ? 9'd0 : f10 + 9'd1; end
            end else begin
                clk_cnt <= clk_cnt + 16'd1;
                if (s <= NS + 15) s <= s + 1'b1;
                if (s == NS + 15) begin running <= 1'b0; frame_v <= 1'b1; par <= ~par; pass_clks <= clk_cnt; active_cnt <= act_acc; act_acc <= '0; end   // last slot's c10 done
            end
            if (v1) kp_v[s1] <= 2'd0;                           // consumed at c1 (a write below wins)
            if (v13 && tick13) act_acc <= act_acc + 8'd1;
            if (wr_v && wr_off == 6'h1f) kp_v[wr_slot] <= wr_data[1:0];
        end
    end
endmodule

`default_nettype wire
