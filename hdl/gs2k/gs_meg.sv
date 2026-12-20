// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_meg.sv — the gs2k effects DSP: a microcoded multiply-accumulate machine. Program,
// coefficients, delay offsets and LFO registers are all written by the CPU over the bulk link (the window below), so nothing
// program- or ROM-specific lives here; the firmware loads the MU2000-shaped reverb + chorus from the GS pack.
//
// Per frame: the six engine buses in; R0..R3 <- sat24(reverb send L/R, chorus send L/R: 24.6), R6 <- 0, the rings' frame counters
// advance, microwords 0..ULEN-1 issue one per clock, then out = sat16(dry + R4/R5, rounded from 24.6) and the LFO counters advance.
// Pipeline (instruction issued at S0 = cycle t): S0 microword fetch (BRAM, uq at t+1), S1 decode, register / coefficient / offset
// reads, address, memory and sine read addresses; S2 multiply (BRAM data at t+3); S3 accumulate + finish, memory decode, LFO value;
// S4 register-file and memory write at the end of t+4. A result of slot i is readable by slot i + 4.
// Number formats: 24-bit data, sum of products truncated toward zero once per result, 16-bit float delay words, kept
// with a 2-bit ring generation in the BRAM's spare bits: a clear bumps the generation (the ring reads 0 at once, the contract's
// instant clear) and an idle-time sweep turns the old generation's words into current-generation zeros.
//
// Register window (halfword offsets): 0x000-0x0FF K, 0x100-0x13F OFF, 0x140-0x143 LFO cfg, 0x144-0x14B LFO increment (lo, hi),
// 0x14C/0x14D SCALE (lo, hi), 0x14E reverb ring size, 0x14F program length, 0x150 clear (bit 0 reverb, bit 1 chorus),
// 0x400 + 3i (hi, mid, lo: commits on lo) microword i.
module gs_meg #(parameter SINE_HEX = "meg_sine.hex", parameter integer MEM_NR = 49152, parameter integer MEM_NC = 4096) (
    input  wire        clk, rst,
    input  wire        wr_v, input wire [11:0] wr_off, input wire [15:0] wr_data,
    input  wire        in_v,
    input  wire signed [29:0] bus_l, bus_r, bus_rl, bus_rr, bus_cl, bus_cr,
    output reg         out_v,
    output reg  signed [15:0] out_l, out_r,
    output wire        busy
);
    localparam [2:0] OP_NOP = 3'd0, OP_MAC = 3'd1, OP_LD = 3'd2, OP_LFO = 3'd3, OP_IDXI = 3'd4, OP_IDXF = 3'd5;
    localparam [15:0] NC16 = MEM_NC[15:0], NR16 = MEM_NR[15:0];
    // ---- helpers ------------------------------------------------------------------------------------------------
    function automatic signed [23:0] sat24(input signed [49:0] v);
        sat24 = (v > 50'sd8388607) ? 24'sd8388607 : (v < -50'sd8388608) ? -24'sd8388608 : v[23:0];
    endfunction
    function automatic signed [15:0] sat16(input signed [24:0] v);
        sat16 = (v > 25'sd32767) ? 16'sd32767 : (v < -25'sd32768) ? -16'sd32768 : v[15:0];
    endfunction
    function automatic signed [15:0] rnd16(input signed [29:0] d, input signed [23:0] r);   // 24.6 + 24.6, to the nearest
        logic signed [30:0] t; t = 31'(d) + 31'(r) + 31'sd32; rnd16 = sat16(t[30:6]);
    endfunction
    function automatic [15:0] mem_enc(input signed [23:0] x);    // sign, e, m: |x| = m (e = 0) or (m | 0x800) << (e - 1), truncated
        reg [23:0] a; reg [3:0] e; integer k;
        a = x[23] ? (~x + 24'd1) : x; e = 4'd0;
        for (k = 1; k <= 13; k = k + 1) if ((a >> (k - 1)) >= 24'h800) e = k[3:0];
        mem_enc = {x[23], e, (e == 4'd0) ? a[10:0] : 11'((a >> (e - 1)) & 24'h7ff)};
    endfunction
    function automatic signed [23:0] mem_dec(input [15:0] w);
        reg [3:0] e; reg [23:0] a;
        e = w[14:11]; a = (e == 4'd0) ? {13'd0, w[10:0]} : ({12'd0, 1'b1, w[10:0]} << (e - 4'd1));
        mem_dec = w[15] ? -$signed(a) : $signed(a);
    endfunction

    // ---- the CPU-visible state ----------------------------------------------------------------------------------
    (* ram_style = "distributed" *) reg [15:0] K [0:255];
    (* ram_style = "distributed" *) reg [15:0] OFF [0:63];
    reg [15:0] lcfg [0:3]; reg [29:0] linc [0:3]; reg [29:0] lctr [0:3];
    reg [17:0] scale; reg [15:0] nr_size; reg [9:0] ulen;
    reg [15:0] w_lo, w_slo, w_uhi, w_umid;
    reg [1:0] gen_r, gen_c; reg clr_r, clr_c, rst_sw_r, rst_sw_c;
    wire done_r, done_c;                                              // the sweep finished a ring (pulse)
    reg u_we; reg [8:0] u_wa; reg [47:0] u_wd;
    wire [11:0] uoff = wr_off - 12'h400;
    integer ii;
    always_ff @(posedge clk) begin
        u_we <= 1'b0; rst_sw_r <= 1'b0; rst_sw_c <= 1'b0;
        if (rst) begin
            for (ii = 0; ii < 4; ii = ii + 1) begin lcfg[ii] <= '0; linc[ii] <= '0; end
            scale <= 18'd71332; nr_size <= NR16; ulen <= '0; gen_r <= '0; gen_c <= '0; clr_r <= 1'b0; clr_c <= 1'b0;
        end else begin
            if (done_r) clr_r <= 1'b0;
            if (done_c) clr_c <= 1'b0;
            if (wr_v) begin
                if (wr_off < 12'h100) K[wr_off[7:0]] <= wr_data;
                else if (wr_off < 12'h140) OFF[wr_off[5:0]] <= wr_data;
                else if (wr_off < 12'h144) lcfg[wr_off[1:0]] <= wr_data;
                else if (wr_off < 12'h14C) begin
                    if (!wr_off[0]) w_lo <= wr_data; else linc[3'(wr_off - 12'h145) >> 1] <= {wr_data[13:0], w_lo};
                end
                else if (wr_off == 12'h14C) w_slo <= wr_data;
                else if (wr_off == 12'h14D) scale <= {wr_data[1:0], w_slo};
                else if (wr_off == 12'h14E) nr_size <= (wr_data > NR16) ? NR16 : (wr_data == 16'd0 ? 16'd1 : wr_data);
                else if (wr_off == 12'h14F) ulen <= (wr_data > 16'd512) ? 10'd512 : wr_data[9:0];
                else if (wr_off == 12'h150) begin
                    if (wr_data[0]) begin gen_r <= gen_r + 2'd1; clr_r <= 1'b1; rst_sw_r <= 1'b1; end
                    if (wr_data[1]) begin gen_c <= gen_c + 2'd1; clr_c <= 1'b1; rst_sw_c <= 1'b1; end
                end
                else if (wr_off >= 12'h400 && wr_off < 12'h400 + 12'd1536) begin
                    if (uoff % 12'd3 == 12'd0) w_uhi <= wr_data;
                    else if (uoff % 12'd3 == 12'd1) w_umid <= wr_data;
                    else begin u_we <= 1'b1; u_wa <= 9'(uoff / 12'd3); u_wd <= {w_uhi, w_umid, wr_data}; end
                end
            end
        end
    end

    // ---- sequencing (frame state machine) ----------------------------------------------------------------------
    typedef enum logic [2:0] {ST_IDLE, ST_IN, ST_RUN, ST_DRAIN, ST_OUT1, ST_OUT2} st_t;
    st_t st; assign busy = (st != ST_IDLE);
    reg [2:0] in_i; reg [9:0] pc; reg [3:0] drain; reg issue0;
    reg signed [29:0] xl, xr, xrl, xrr, xcl, xcr, ret_l;
    reg [15:0] n_r; reg [11:0] n_c;
    reg in_we; reg [6:0] in_wa; reg signed [23:0] in_wd;

    // ---- memories -------------------------------------------------------------------------------------------------
    reg [47:0] U [0:511]; reg [47:0] uq;
    always_ff @(posedge clk) begin
        if (u_we) U[u_wa] <= u_wd;
        uq <= U[pc[8:0]];
    end
    // reverb ring: {generation, 16-bit float word}, banked by hand into 2K x 18 blocks (one RAMB36 each; inferred whole, Vivado
    // sliced the 48K x 18 array by width into 36 tiles); the bank of a read is registered with it and selects the output
    localparam integer NB = MEM_NR / 2048;
    (* ram_style = "block" *) reg [17:0] mc [0:MEM_NC-1];             // chorus ring
    reg [15:0] mr_ra; reg [11:0] mc_ra; reg [17:0] mc_q; reg [4:0] mr_rb;
    wire mr_we, mc_we; wire [15:0] mr_wa; wire [11:0] mc_wa; wire [17:0] mr_wd, mc_wd;
    wire [18*NB-1:0] mr_all;
    genvar gb;
    generate for (gb = 0; gb < NB; gb = gb + 1) begin : g_mr
        (* ram_style = "block" *) reg [17:0] m [0:2047];
        reg [17:0] q;
        always_ff @(posedge clk) begin
            if (mr_we && mr_wa[15:11] == gb[4:0]) m[mr_wa[10:0]] <= mr_wd;
            q <= m[mr_ra[10:0]];
        end
        assign mr_all[18 * gb +: 18] = q;
    end endgenerate
    wire [17:0] mr_q = mr_all[18 * mr_rb +: 18];
    always_ff @(posedge clk) begin
        mr_rb <= mr_ra[15:11];
        if (mc_we) mc[mc_wa] <= mc_wd; mc_q <= mc[mc_ra];
    end
    reg [15:0] sine_rom [0:1023];
    initial $readmemh(SINE_HEX, sine_rom);
    reg [9:0] sn_a0, sn_a1; reg [15:0] sn_q0, sn_q1;
    always_ff @(posedge clk) begin sn_q0 <= sine_rom[sn_a0]; sn_q1 <= sine_rom[sn_a1]; end
    // register file: two read ports (x operand; coefficient / index source), one write port
    (* ram_style = "distributed" *) reg signed [23:0] RA [0:127];
    (* ram_style = "distributed" *) reg signed [23:0] RB [0:127];
    wire r_we; wire [6:0] r_wa; wire signed [23:0] r_wd;
    always_ff @(posedge clk) if (r_we) begin RA[r_wa] <= r_wd; RB[r_wa] <= r_wd; end

    // ---- S1: decode (uq and issue0 belong to the same instruction) -------------------------------------------------
    wire s1_v = issue0;
    wire [2:0] op1 = uq[47:45]; wire first1 = uq[44], last1 = uq[43]; wire [1:0] csel1 = uq[42:41]; wire neg1 = uq[40];
    wire [7:0] ci1 = uq[39:32]; wire [6:0] xi1 = uq[31:25]; wire [1:0] g1 = uq[24:23]; wire [6:0] dst1 = uq[22:16];
    wire mw1 = uq[15], ring1 = uq[14]; wire [5:0] wi1 = uq[13:8]; wire [1:0] add1 = uq[7:6];
    wire signed [23:0] ra1 = RA[xi1];
    wire signed [23:0] rb1 = RB[(op1 == OP_MAC) ? ci1[6:0] : xi1];
    wire signed [15:0] kq1 = K[ci1];
    wire signed [17:0] c_raw1 = (csel1 == 2'd0) ? 18'(kq1) : (csel1 == 2'd1) ? 18'sd32768 : $signed({3'd0, rb1[14:0]});
    wire signed [17:0] c1 = neg1 ? -c_raw1 : c_raw1;
    wire [5:0] oi1 = (op1 == OP_LD) ? ci1[5:0] : wi1;
    wire signed [24:0] addv1 = (op1 == OP_LD && add1 != 2'd0) ? (25'(rb1) + $signed({23'd0, add1 - 2'd1})) : 25'sd0;
    wire [15:0] nsz1 = ring1 ? NC16 : nr_size;
    wire signed [24:0] a_raw1 = $signed({9'd0, OFF[oi1]}) + addv1 - $signed({9'd0, ring1 ? {4'd0, n_c} : n_r});
    wire signed [24:0] a_w1 = (a_raw1 < 0) ? a_raw1 + $signed({9'd0, nsz1}) : (a_raw1 >= $signed({9'd0, nsz1})) ? a_raw1 - $signed({9'd0, nsz1}) : a_raw1;
    // LFO phase: base = ((ctr >> 13) << shift) + offset, 17 bits
    wire [1:0] lch1 = ci1[1:0]; wire [15:0] lc1 = lcfg[lch1];
    reg [16:0] lofs1;
    always_comb case (lc1[15:12])
        4'd0: lofs1 = 17'h00000; 4'd1: lofs1 = 17'h02aaa; 4'd2: lofs1 = 17'h04000; 4'd3: lofs1 = 17'h05555;
        4'd4: lofs1 = 17'h08000; 4'd5: lofs1 = 17'h0aaaa; 4'd6: lofs1 = 17'h0c000; 4'd7: lofs1 = 17'h0d555;
        4'd8: lofs1 = 17'h10000; 4'd9: lofs1 = 17'h12aaa; 4'd10: lofs1 = 17'h14000; 4'd11: lofs1 = 17'h15555;
        4'd12: lofs1 = 17'h18000; 4'd13: lofs1 = 17'h1aaaa; 4'd14: lofs1 = 17'h1c000; default: lofs1 = 17'h1d555;
    endcase
    wire [19:0] lsh1 = {3'd0, lctr[lch1][29:13]} << lc1[9:8];
    wire [16:0] base1 = lsh1[16:0] + lofs1;
    // the idle-time sweep owns the memory read ports while no frame runs
    reg sw_on, sw_ring, sw_p1, sw_p1_ring, sw_chk, sw_chk_ring; reg [15:0] sw_a, sw_p1_a, sw_chk_a;   // read at t, data at t + 2
    wire sw_rd = (st == ST_IDLE) && !in_v && sw_on;

    // ---- S1 -> S2 ---------------------------------------------------------------------------------------------------
    reg s2_v; reg [2:0] op2; reg first2, last2, mw2, ring2; reg [1:0] g2, lt2; reg [6:0] dst2; reg [15:0] wa2;
    reg signed [17:0] c2; reg signed [23:0] x2; reg [6:0] bf2;
    always_ff @(posedge clk) begin
        s2_v <= s1_v; op2 <= op1; first2 <= first1; last2 <= last1; mw2 <= mw1 && (op1 == OP_MAC) && last1; ring2 <= ring1; g2 <= g1; dst2 <= dst1;
        wa2 <= a_w1[15:0];
        c2 <= (op1 == OP_IDXI || op1 == OP_IDXF) ? $signed(scale) : c1; x2 <= ra1;
        bf2 <= base1[6:0]; lt2 <= lc1[11:10];
        sn_a0 <= base1[16:7]; sn_a1 <= base1[16:7] + 10'd1;
        if (s1_v && op1 == OP_LD) begin if (ring1) mc_ra <= a_w1[11:0]; else mr_ra <= a_w1[15:0]; end
        else if (sw_rd) begin if (sw_ring) mc_ra <= sw_a[11:0]; else mr_ra <= sw_a; end
    end

    // ---- S2: multiply ---------------------------------------------------------------------------------------------
    wire signed [41:0] p2 = c2 * x2;
    reg s3_v; reg [2:0] op3; reg first3, last3, mw3, ring3; reg [1:0] g3, lt3; reg [6:0] dst3; reg [15:0] wa3; reg signed [41:0] p3;
    reg [6:0] bf3; reg [16:0] lbase3;
    always_ff @(posedge clk) begin
        s3_v <= s2_v; op3 <= op2; first3 <= first2; last3 <= last2; mw3 <= mw2; ring3 <= ring2; g3 <= g2; dst3 <= dst2; wa3 <= wa2;
        p3 <= p2; bf3 <= bf2; lt3 <= lt2; lbase3 <= {sn_a0, bf2};     // the 17-bit phase again (sine index + fraction)
    end

    // ---- S3: accumulate / finish, memory decode, LFO value ----------------------------------------------------------
    reg signed [47:0] acc;
    wire signed [47:0] sum3 = (first3 ? 48'sd0 : acc) + 48'(p3);
    wire signed [49:0] sh3 = 50'(sum3) <<< g3;
    wire signed [49:0] tz3 = sh3[49] ? -((-sh3) >>> 15) : (sh3 >>> 15);
    wire [17:0] mq3 = ring3 ? mc_q : mr_q;                                 // the LD's BRAM data (address registered at S1)
    wire signed [23:0] ld3 = (mq3[17:16] == (ring3 ? gen_c : gen_r)) ? mem_dec(mq3[15:0]) : 24'sd0;
    wire signed [17:0] sdf3 = $signed({2'b0, sn_q1}) - $signed({2'b0, sn_q0});
    wire signed [25:0] sip3 = sdf3 * $signed({1'b0, bf3});
    wire signed [25:0] sine3 = $signed({10'd0, sn_q0}) + (sip3 >>> 7);
    wire [16:0] tri_u3 = lbase3 + 17'h08000;
    wire [16:0] tri3 = tri_u3[16] ? (tri_u3 ^ 17'h1ffff) : tri_u3;
    wire [16:0] lres3 = (lt3 == 2'd0) ? sine3[16:0] : (lt3 == 2'd1) ? tri3 : (lt3 == 2'd2) ? {1'b0, lbase3[16:1]} : {1'b0, ~lbase3[16:1]};
    reg s4_v, s4_w, mw4, ring4; reg [6:0] dst4; reg signed [23:0] res4; reg [15:0] wa4;
    always_ff @(posedge clk) begin
        s4_v <= s3_v; s4_w <= 1'b0; mw4 <= 1'b0; dst4 <= dst3; ring4 <= ring3; wa4 <= wa3;
        if (s3_v) case (op3)
            OP_MAC:  begin acc <= sum3; if (last3) begin res4 <= sat24(tz3); s4_w <= (dst3 != 7'd6); mw4 <= mw3; end end
            OP_LD:   begin res4 <= ld3; s4_w <= 1'b1; end
            OP_LFO:  begin res4 <= $signed({lres3, 7'd0}); s4_w <= 1'b1; end
            OP_IDXI: begin res4 <= 24'($signed(p3[41:24])); s4_w <= 1'b1; end         // full >> 24
            OP_IDXF: begin res4 <= $signed({9'd0, p3[23:9]}); s4_w <= 1'b1; end        // (full >> 9) & 0x7fff
            default: ;
        endcase
    end

    // ---- S4: writes ------------------------------------------------------------------------------------------------
    wire pipe_rw = s4_v && s4_w, pipe_mw = s4_v && mw4;
    assign r_we = pipe_rw || in_we; assign r_wa = pipe_rw ? dst4 : in_wa; assign r_wd = pipe_rw ? res4 : in_wd;
    // the sweep's write: when its read data is out (two clocks after the address), an old-generation word becomes a current-generation zero
    wire sw_wr_r = sw_chk && !sw_chk_ring && (mr_q[17:16] != gen_r), sw_wr_c = sw_chk && sw_chk_ring && (mc_q[17:16] != gen_c);
    assign mr_we = (pipe_mw && !ring4) || sw_wr_r; assign mr_wa = (pipe_mw && !ring4) ? wa4 : sw_chk_a; assign mr_wd = (pipe_mw && !ring4) ? {gen_r, mem_enc(res4)} : {gen_r, 16'd0};
    assign mc_we = (pipe_mw && ring4) || sw_wr_c; assign mc_wa = (pipe_mw && ring4) ? wa4[11:0] : sw_chk_a[11:0]; assign mc_wd = (pipe_mw && ring4) ? {gen_c, mem_enc(res4)} : {gen_c, 16'd0};

    // ---- frame state machine and the sweep ----------------------------------------------------------------------
    assign done_r = sw_rd && !sw_ring && (sw_a == nr_size - 16'd1);
    assign done_c = sw_rd && sw_ring && (sw_a == NC16 - 16'd1);
    always_ff @(posedge clk) begin
        out_v <= 1'b0; in_we <= 1'b0; issue0 <= 1'b0;
        sw_p1 <= sw_rd; sw_p1_a <= sw_a; sw_p1_ring <= sw_ring; sw_chk <= sw_p1; sw_chk_a <= sw_p1_a; sw_chk_ring <= sw_p1_ring;
        if (rst) begin
            st <= ST_IDLE; n_r <= '0; n_c <= '0; sw_on <= 1'b0; sw_a <= '0; sw_ring <= 1'b0; pc <= '0;
            for (ii = 0; ii < 4; ii = ii + 1) lctr[ii] <= '0;
        end else begin
            // the sweep: restart a ring when it is cleared again; walk it one word per idle clock
            if ((rst_sw_r && sw_on && !sw_ring) || (rst_sw_c && sw_on && sw_ring)) sw_a <= '0;
            else if (!sw_on) begin if (clr_r || clr_c) begin sw_on <= 1'b1; sw_ring <= !clr_r; sw_a <= '0; end end
            else if (sw_rd) begin
                if (done_r) begin sw_ring <= 1'b1; sw_a <= '0; sw_on <= clr_c; end
                else if (done_c) begin sw_on <= 1'b0; sw_a <= '0; end
                else sw_a <= sw_a + 16'd1;
            end
            case (st)
                ST_IDLE: if (in_v) begin
                    xl <= bus_l; xr <= bus_r; xrl <= bus_rl; xrr <= bus_rr; xcl <= bus_cl; xcr <= bus_cr; in_i <= 3'd0; st <= ST_IN;
                    n_r <= (n_r + 16'd1 >= nr_size) ? 16'd0 : n_r + 16'd1; n_c <= n_c + 12'd1;
                end
                ST_IN: begin                                             // R0..R3 inputs, R6 = 0
                    in_we <= 1'b1;
                    case (in_i)
                        3'd0: begin in_wa <= 7'd0; in_wd <= sat24(50'(xrl)); end
                        3'd1: begin in_wa <= 7'd1; in_wd <= sat24(50'(xrr)); end
                        3'd2: begin in_wa <= 7'd2; in_wd <= sat24(50'(xcl)); end
                        3'd3: begin in_wa <= 7'd3; in_wd <= sat24(50'(xcr)); end
                        default: begin in_wa <= 7'd6; in_wd <= 24'sd0; end
                    endcase
                    in_i <= in_i + 3'd1;
                    if (in_i == 3'd4) begin pc <= '0; drain <= 4'd0; st <= (ulen == 10'd0) ? ST_DRAIN : ST_RUN; end
                end
                ST_RUN: begin                                           // the microword of pc is fetched this clock; S1 next clock
                    issue0 <= 1'b1; pc <= pc + 10'd1;
                    if (pc + 10'd1 == ulen) begin st <= ST_DRAIN; drain <= 4'd0; end
                end
                ST_DRAIN: begin drain <= drain + 4'd1; if (drain == 4'd6) st <= ST_OUT1; end
                ST_OUT1: begin ret_l <= RA[7'd4]; st <= ST_OUT2; end
                ST_OUT2: begin
                    out_l <= rnd16(xl, ret_l); out_r <= rnd16(xr, RA[7'd5]); out_v <= 1'b1; st <= ST_IDLE;
                    for (ii = 0; ii < 4; ii = ii + 1) lctr[ii] <= lctr[ii] + linc[ii];
                end
                default: st <= ST_IDLE;
            endcase
        end
    end
endmodule

`default_nettype wire
