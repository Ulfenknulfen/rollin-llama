// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_blocks_f.sv — the per-slot blocks in STATE-PORT form for the multiplexed
// engine: each takes the slot's state in, the registers and the tick
// controls, and gives the next state out, combinationally (the engine keeps
// the state in BRAM and runs one slot at a time).

// ---- envelope: state = {lv[23:0] (16.8), seg[2:0], fast} = 28 bits -----------
module gs_eg_f #(parameter ATK_BOOST = 1, parameter RSH = 0) (   // RSH: rate << RSH (the FEG: 8 = whole units per 10 ms tick)
    input  wire [27:0] st_in,
    input  wire        key_on, key_off, fast, tick,
    input  wire signed [15:0] S, T0, T1, T2, T3,
    input  wire [15:0] R0, R1, R2, R3,
    output wire [27:0] st_out,
    output wire signed [15:0] level
);
    wire signed [23:0] lv = st_in[27:4]; wire [2:0] seg = st_in[3:1]; wire fast_q = st_in[0];
    assign level = lv[23:8];
    localparam signed [25:0] FAST_RATE = 26'sd524288;
    wire signed [15:0] tgt = (seg == 3'd0) ? T0 : (seg == 3'd1) ? T1 : (seg == 3'd2) ? T2 : T3;
    wire [15:0] rate_raw = (seg == 3'd0) ? R0 : (seg == 3'd1) ? R1 : (seg == 3'd2) ? R2 : R3;
    wire [4:0]  bsh = (lv[23]) ? 5'd0 : lv[22:18];
    wire [47:0] boosted = {32'b0, rate_raw} << bsh;
    wire [25:0] rate_sh = {10'b0, rate_raw} << RSH;
    wire signed [25:0] rate = (seg == 3'd3 && fast_q) ? FAST_RATE
                            : (ATK_BOOST && seg == 3'd0) ? ((boosted > 48'd16777215) ? 26'sd16777215 : $signed({2'b0, boosted[23:0]}))
                            : $signed(rate_sh);
    wire signed [25:0] lvx = $signed({{2{lv[23]}}, lv});
    wire signed [25:0] tg  = $signed({{2{tgt[15]}}, tgt, 8'b0});
    wire signed [25:0] up = lvx + rate, dn = lvx - rate;
    wire signed [23:0] nxt = (lvx < tg) ? ((up > tg) ? tg[23:0] : up[23:0])
                           : (lvx > tg) ? ((dn < tg) ? tg[23:0] : dn[23:0]) : lv;
    wire [2:0] nseg = (nxt == tg[23:0]) ? ((seg == 3'd0) ? 3'd1 : (seg == 3'd1) ? 3'd2 : (seg == 3'd3) ? 3'd4 : seg) : seg;
    assign st_out = key_on  ? {S, 8'b0, 3'd0, 1'b0}
                  : key_off ? {lv, (seg != 3'd4) ? 3'd3 : seg, fast}
                  : (tick && seg != 3'd4) ? {nxt, nseg, fast_q}
                  : st_in;
endmodule

// ---- LFO: state = {phase[15:0], dcnt[15:0]}; outputs for THIS tick (from the state before it) ----
module gs_lfo_f #(parameter SINE_HEX = "sine.hex") (
    input  wire [31:0] st_in,
    input  wire        key_on, tick,
    input  wire [15:0] inc, delay, ph0,     // ph0: start phase loaded at key-on (random for free-running element LFOs)
    input  wire [1:0]  wave,                // 0 triangle, 1 sine, 2 saw (the chip's type 0)
    input  wire [15:0] dp, da, dc,
    input  wire [15:0] sine_tab,            // rom[phase[15:6]], looked up by the engine (BRAM port)
    output wire [31:0] st_out,
    output wire signed [15:0] mod_p, mod_a, mod_c
);
    wire [15:0] phase = st_in[31:16], dcnt = st_in[15:0];
    wire on = (dcnt >= delay);
    wire signed [16:0] t2 = {1'b0, phase} << 1;
    wire signed [17:0] triw = (phase < 16'h4000) ? {1'b0, t2} : (phase < 16'hC000) ? (18'sd65536 - {1'b0, t2}) : ({1'b0, t2} - 18'sd131072);
    wire signed [15:0] triws = (triw > 18'sd32767) ? 16'sd32767 : (triw < -18'sd32768) ? -16'sd32768 : triw[15:0];
    wire signed [15:0] saww = $signed(phase ^ 16'h8000);     // phase - 0x8000: -1 at phase 0, rising
    wire signed [15:0] w = !on ? 16'sd0 : (wave == 2'd2) ? saww : (wave == 2'd1) ? $signed(sine_tab) : triws;
    // amplitude tap: the triangle a quarter period late (-1 at key-on, rising): the chip's amp LFO is unipolar attenuation
    // starting at none; the CPU splits its peak into half in the slot attenuation and half here (SWP30 measured, S-MU2000 38)
    wire [15:0] pha = phase + 16'hC000;
    wire signed [16:0] t2a = {1'b0, pha} << 1;
    wire signed [17:0] triwa = (pha < 16'h4000) ? {1'b0, t2a} : (pha < 16'hC000) ? (18'sd65536 - {1'b0, t2a}) : ({1'b0, t2a} - 18'sd131072);
    wire signed [15:0] triwas = (triwa > 18'sd32767) ? 16'sd32767 : (triwa < -18'sd32768) ? -16'sd32768 : triwa[15:0];
    wire signed [15:0] wa = !on ? 16'sd0 : (wave == 2'd2) ? saww : triwas;   // saw: both taps the same ramp (the chip's state for type 0)
    wire signed [31:0] pp = w * $signed({16'b0, dp}), pa = wa * $signed({16'b0, da}), pc = w * $signed({16'b0, dc});
    assign mod_p = tick ? pp[30:15] : 16'sd0; assign mod_a = tick ? pa[30:15] : 16'sd0; assign mod_c = tick ? pc[30:15] : 16'sd0;
    assign st_out = key_on ? {ph0, 16'd0} : tick ? {phase + inc, on ? dcnt : dcnt + 16'd1} : st_in;
endmodule

// ---- position: state = {pos[50:0], lapoff[25:0], done} = 78 bits ------------------
// lapoff = laps x loop (mod 2^26): the ordinal space is modular so a held
// loop never overflows it (an 8-bit lap count broke the flute after 256 laps).
module gs_pos_f (
    input  wire [77:0] st_in,
    input  wire        ld, adv,
    input  wire [23:0] pre, loop,
    input  wire        oneshot, backwards, delta,
    input  wire [5:0]  adj,
    input  wire [31:0] step,
    output wire [77:0] st_out,
    output wire [9:0]  phase,
    output wire [25:0] k0, k1, k2, k3,
    output wire [3:0]  zmask,
    output wire        done
);
    wire signed [50:0] pos = st_in[77:27]; wire [25:0] lapoff = st_in[26:1]; assign done = st_in[0];
    wire signed [26:0] p = pos[50:24];
    wire signed [27:0] n = {4'b0, pre} + {4'b0, loop};
    wire os_q = oneshot | backwards;
    assign phase = pos[23:14];
    function automatic [26:0] fold(input signed [27:0] k);
        logic [25:0] o;
        if (k < 0) fold = {1'b1, lapoff};                 // a zeroed tap; its ordinal = this lap's loop start, which the fetch's
                                                           // 64-sample ring still holds (0 starved every wrap of a loop from sample 0)
        else begin
            if (backwards) o = k[25:0];
            else if (delta && lapoff != 26'd0) o = k[25:0] + lapoff;
            else if (k < {4'b0, pre}) o = k[25:0];
            else o = k[25:0] + lapoff;
            if ((os_q || done) && k >= n) o = n[25:0] - 26'd1;
            fold = {1'b0, o};
        end
    endfunction
    wire signed [27:0] kb = {{1{p[26]}}, p} + {4'b0, pre};
    wire [26:0] f0 = fold(kb - 28'sd1), f1 = fold(kb), f2 = fold(kb + 28'sd1), f3 = fold(kb + 28'sd2);
    assign {zmask[0], k0} = f0; assign {zmask[1], k1} = f1; assign {zmask[2], k2} = f2; assign {zmask[3], k3} = f3;
    wire signed [50:0] nxt = pos + $signed({19'b0, step});
    wire signed [26:0] nxt_p = nxt[50:24];
    wire wrap = (nxt_p >= $signed({3'b0, loop}));
    wire signed [50:0] pos_end = $signed({3'b0, loop, 24'b0}) - 51'sd16777216;
    wire signed [50:0] pos_wrap = nxt - $signed({3'b0, loop, 24'b0}) + $signed({21'b0, adj, 18'b0});
    assign st_out = ld ? {-$signed({3'b0, pre, 24'b0}), 26'd0, 1'b0}
                  : (adv && !done) ? (wrap ? (os_q ? {pos_end, lapoff, 1'b1} : {pos_wrap, lapoff + {2'b0, loop}, 1'b0}) : {nxt, lapoff, 1'b0})
                  : st_in;
endmodule

// ---- SVF, PIPELINED: one iteration per frame in three working stages (one
// multiply + saturating add each) and three delay stages, for the
// one-slot-per-clock engine. Bypass passes
// {x<<12, 0} through and y = x. Latency 6, no handshake (pure pipeline).
module gs_svf_pipe (
    input  wire        clk,
    input  wire [63:0] st_in,             // {low, band}
    input  wire signed [15:0] x,
    input  wire signed [15:0] f, q,       // Q2.14, Q3.13
    input  wire        byp,
    output wire [63:0] st_out,
    output wire signed [21:0] y           // 16.6, the chip's width here
);
    function automatic signed [31:0] sat32(input signed [34:0] v);
        sat32 = (v > 35'sd2147483647) ? 32'sd2147483647 : (v < -35'sd2147483648) ? -32'sd2147483648 : v[31:0];
    endfunction
    // stage registers: s1..s6 carry {low, band, high, xi, f, q, byp, x}
    (* srl_style = "register" *) reg signed [31:0] lo [1:6], ba [1:6], hi [1:6], xi [1:6];
    (* srl_style = "register" *) reg signed [15:0] fq [1:6], qq [1:6], xx [1:6]; (* srl_style = "register" *) reg bp [1:6];
    wire signed [31:0] xi0 = {{4{x[15]}}, x, 12'b0};
    wire signed [31:0] low0 = st_in[63:32], band0 = st_in[31:0];
    // products per stage (combinational on the previous stage's registers)
    // the SWP30's recurrence, once per frame: h = x - l - d b; b += f h; l += f b (the new b). Three working
    // stages; s4..s6 only delay (the engine's stage plan keeps six)
    wire signed [47:0] p1 = q * band0;            wire signed [34:0] p1s = p1 >>> 13;
    wire signed [47:0] p2 = fq[1] * hi[1];        wire signed [34:0] p2s = p2 >>> 14;
    wire signed [47:0] p3 = fq[2] * ba[2];        wire signed [34:0] p3s = p3 >>> 14;
    integer k;
    always_ff @(posedge clk) begin
        // s1: high
        hi[1] <= sat32({{3{xi0[31]}}, xi0} - {{3{low0[31]}}, low0} - p1s); lo[1] <= low0; ba[1] <= band0; xi[1] <= xi0; fq[1] <= f; qq[1] <= q; bp[1] <= byp; xx[1] <= x;
        // s2: band
        ba[2] <= sat32({{3{ba[1][31]}}, ba[1]} + p2s); lo[2] <= lo[1]; hi[2] <= hi[1]; xi[2] <= xi[1]; fq[2] <= fq[1]; qq[2] <= qq[1]; bp[2] <= bp[1]; xx[2] <= xx[1];
        // s3: low (from the new band)
        lo[3] <= sat32({{3{lo[2][31]}}, lo[2]} + p3s); ba[3] <= ba[2]; xi[3] <= xi[2]; fq[3] <= fq[2]; qq[3] <= qq[2]; bp[3] <= bp[2]; xx[3] <= xx[2];
        for (k = 4; k <= 6; k = k + 1) begin lo[k] <= lo[k - 1]; ba[k] <= ba[k - 1]; xi[k] <= xi[k - 1]; bp[k] <= bp[k - 1]; xx[k] <= xx[k - 1]; end
    end
    wire signed [31:0] low_o = bp[6] ? xi[6] : lo[6], band_o = bp[6] ? 32'sd0 : ba[6];
    assign st_out = {low_o, band_o};
    wire signed [19:0] lo20 = low_o[31:12];
    assign y = bp[6] ? {xx[6], 6'b0} : (lo20 > 20'sd32767) ? 22'sh1FFFFF : (lo20 < -20'sd32768) ? 22'sh200000 : low_o[27:6];
endmodule

`default_nettype wire
