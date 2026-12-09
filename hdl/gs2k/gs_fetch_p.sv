// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
`default_nettype none
// gs_fetch_p.sv — the per-slot sample cache and decoder for the pipelined
// engine. The window is four DECODE ORDINALS, served from a 64-entry ring
// per slot (PCM p-1 after a wrap = the pre-loop tail). Three machines share
// the memories, all clk_sys:
//   W  window server: pops the engine's request FIFO (one per active slot per
//      frame, carrying the NEXT frame's ordinals), reads the slot's ndec/tail
//      and the 128-bit ring words (8 ordinals each) that hold the window:
//      o0's and o3's, plus o1's when o0 is not consecutive (the PCM tail /
//      a one-shot's clamp) and o1 falls in a third word. Writes the window
//      BRAM (frame parity, starved, s0..s3) and the slot's decode target.
//      4-5 clk per request.
//   D  free-running round-robin decoder: per visit up to CAP samples at one
//      sample per clock (addr -> line read -> decode), from the slot's two
//      32-byte lines; a miss or the next-line prefetch queues a burst.
//      Key-on (ld) resets the slot via a small FIFO; ld_pending makes W
//      answer starved until the reset has happened.
//   R  burst requester: queue of line requests, one outstanding per slot.
module gs_fetch_p #(parameter NS = 128, parameter SW = 7, parameter CAP = 4, parameter MARGIN = 8) (
    input  wire        clk, rst,
    // key-on load (engine key stage) / slot idle
    input  wire        ld, input wire [SW-1:0] ld_slot,
    input  wire [1:0]  ld_fmt, input wire [2:0] ld_scale, input wire [1:0] ld_mode,
    input  wire [24:0] ld_base, input wire [23:0] ld_pre, ld_loop, input wire ld_oneshot, ld_backwards,
    input  wire        off, input wire [SW-1:0] off_slot,
    // window requests (engine advance stage)
    input  wire        rq_v, input wire [SW-1:0] rq_slot, input wire [25:0] rq_o0, rq_o1, rq_o2, rq_o3, input wire rq_par,
    // window read (engine stage 0): data the next cycle
    input  wire [SW-1:0] wnd_rd_slot,
    output reg  [65:0] wnd_rd_q,          // {par, starved, s0, s1, s2, s3}
    // bridge burst port
    output reg         gsb_rd_req, output reg [22:0] gsb_rd_addr, output wire [3:0] gsb_rd_blen,
    input  wire        gsb_rd_gnt, gsb_rd_rvalid, input wire [31:0] gsb_rd_word,
    // diagnostics
    output reg  [15:0] starve_cnt, burst_cnt, rq_drop_cnt, ld_drop_cnt,
    output wire        w_idle            // request FIFO empty and the window server drained
);
    assign gsb_rd_blen = 4'd7;
    // ---- memories ------------------------------------------------------------------
    (* ram_style = "block" *) reg [90:0]  zone_r [0:NS-1];          // {fmt2, sc3, md2, pre25, n25, os, bk, rlo32}: written at ld, read by D
    reg [26:0]  wpre_r [0:NS-1];          // {fmt2, pre25}: W's copy
    (* ram_style = "block" *) reg [124:0] dst_r  [0:NS-1];          // {ndec26, kcur25, tail16, tail_v, end, s3 16, dl20, rm20}: D read/write, W read
    // ring: 8 lane memories (ordinal[2:0] picks the lane, {slot, ordinal[5:3]} the word); D writes one lane,
    // W reads a whole 128-bit word (one read port, registered)
    reg [SW+2:0] ring_ra; reg [127:0] ring_rq;
    reg ring_we; reg [SW+2:0] ring_wa; reg [2:0] ring_wl; reg [15:0] ring_wd;
    genvar gl;
    generate for (gl = 0; gl < 8; gl = gl + 1) begin : g_ring
        (* ram_style = "block" *) reg [15:0] lm [0:NS*8-1];
        always_ff @(posedge clk) begin
            if (ring_we && ring_wl == gl[2:0]) lm[ring_wa] <= ring_wd;
            ring_rq[gl*16 +: 16] <= lm[ring_ra];
        end
    end endgenerate
    (* ram_style = "block" *) reg [65:0]  wnd_r  [0:NS-1];
    reg [51:0]  tgt_r  [0:NS-1];          // {target26, lim26} written by W
    (* ram_style = "block" *) reg [31:0]  line_a [0:NS*16-1];
    (* ram_style = "block" *) reg [31:0]  line_b [0:NS*16-1];   // two copies (two read ports for D)
    reg [22:0]  tag_r [0:2*NS-1]; reg [2*NS-1:0] val_r;
    reg [NS-1:0] want_v, on_r, ld_pend;
    // ---- FIFOs ---------------------------------------------------------------------
    localparam RQW = SW + 4*26 + 1;
    reg [RQW-1:0] rq_fifo [0:255]; reg [7:0] rq_wp, rq_rp;
    reg [SW-1:0] ld_fifo [0:31]; reg [4:0] ld_wp, ld_rp;
    reg [SW+1+23-1:0] lq_fifo [0:255]; reg [7:0] lq_wp, lq_rp;   // line requests {slot, line, tag}
    integer ii;
    reg lq_push; reg [SW+1+23-1:0] lq_d; reg r_busy, r_done; reg [SW-1:0] r_slot; reg r_line; reg [22:0] r_tag; reg [2:0] r_w;
    reg [SW-1:0] d_s; reg d_ld_clr;

    // ---- helpers -----------------------------------------------------------------
    function automatic [31:0] bit_of(input [1:0] f, input signed [31:0] rlo, input [24:0] k);
        case (f)
            2'd0: bit_of = rlo + {3'b0, k, 4'b0000};
            2'd1: bit_of = rlo + {4'b0, k, 3'b000} + {5'b0, k, 2'b00};
            default: bit_of = rlo + {4'b0, k, 3'b000};
        endcase
    endfunction
    function automatic signed [15:0] clampv(input signed [23:0] v, input [2:0] s);
        logic signed [23:0] lim; lim = 24'sh007fff - ((24'sh000001 << s) - 24'sh000001);
        if (v < -24'sh008000) return -16'sh8000; if (v > lim) return lim[15:0]; return v[15:0];
    endfunction
    function automatic [55:0] dstep(input [7:0] din, input [2:0] sc, input [1:0] md, input signed [15:0] s3, input signed [19:0] delta, input signed [19:0] rem);
        logic [1:0] e; logic [8:0] mag; logic signed [9:0] expv; logic signed [23:0] acc, dsum, dsamp; logic signed [15:0] dc;
        logic signed [19:0] added, y, nd, nr; logic [2:0] m;
        e = din[6:5];
        case (e) 2'd0: mag = {4'b0, din[4:0]}; 2'd1: mag = {3'b0, din[4:0], 1'b0} + 9'h020;
                 2'd2: mag = {2'b0, din[4:0], 2'b0} + 9'h060; default: mag = {1'b0, din[4:0], 3'b0} + 9'h0e0; endcase
        expv = din[7] ? -$signed({1'b0, mag}) : $signed({1'b0, mag});
        acc = $signed({{8{s3[15]}}, s3}) >>> sc; dsum = acc + delta + expv; dsamp = dsum <<< sc; dc = clampv(dsamp, sc);
        added = ($signed({{8{dc[15]}}, dc}) >>> sc) - acc;
        case (md)
            2'd0: begin y = added * 7 + rem; m = y[2:0]; nd = y >>> 3; nr = (m != 0) ? $signed({17'b0, m}) - 20'sd8 : 20'sd0; end
            2'd1: begin y = added * 3 + rem; m = {1'b0, y[1:0]}; nd = y >>> 2; nr = (m != 0) ? $signed({17'b0, m}) - 20'sd4 : 20'sd0; end
            2'd2: begin y = added + rem; m = {2'b0, y[0]}; nd = y >>> 1; nr = (m != 0) ? $signed({17'b0, m}) - 20'sd2 : 20'sd0; end
            default: begin nd = 20'sd0; nr = 20'sd0; end
        endcase
        dstep = {dc, nd, nr};
    endfunction
    function automatic ringok(input [25:0] o, input [25:0] nd);
        logic [25:0] d; d = nd - o; return (d != 26'd0) && (d <= 26'd64);
    endfunction
    wire [22:0] tag0 = tag_r[{d_s, 1'b0}], tag1 = tag_r[{d_s, 1'b1}];
    wire val0 = val_r[{d_s, 1'b0}], val1 = val_r[{d_s, 1'b1}];
    function automatic [1:0] line_hit(input [27:0] b);   // {hit, which} for the slot in flight
        if (val0 && tag0 == b[27:5]) return 2'b10;
        if (val1 && tag1 == b[27:5]) return 2'b11;
        return 2'b00;
    endfunction
    function automatic [7:0] byte_of(input [31:0] w, input [1:0] o);
        case (o) 2'd0: byte_of = w[7:0]; 2'd1: byte_of = w[15:8]; 2'd2: byte_of = w[23:16]; default: byte_of = w[31:24]; endcase
    endfunction
    function automatic [15:0] lane(input [127:0] w, input [2:0] i); lane = w[i*16 +: 16]; endfunction

    // ---- ld / off / request intake ---------------------------------------------------
    always_ff @(posedge clk) begin
        if (rst) begin
            rq_wp <= '0; ld_wp <= '0; rq_drop_cnt <= '0; ld_drop_cnt <= '0;
            on_r <= '0; ld_pend <= '0;
        end else begin
            if (ld) begin
                zone_r[ld_slot] <= {ld_fmt, ld_scale, ld_mode, {1'b0, ld_pre}, {1'b0, ld_pre} + {1'b0, ld_loop}, ld_oneshot | ld_backwards, ld_backwards,
                                    $signed({2'b00, ld_base, 5'b00000}) - $signed((ld_fmt == 2'd0) ? {4'b0, ld_pre, 4'b0000} : (ld_fmt == 2'd1) ? ({5'b0, ld_pre, 3'b000} + {6'b0, ld_pre, 2'b00}) : {5'b0, ld_pre, 3'b000})};
                wpre_r[ld_slot] <= {ld_fmt, 1'b0, ld_pre};
                on_r[ld_slot] <= 1'b1; ld_pend[ld_slot] <= 1'b1;
                if (ld_wp + 5'd1 != ld_rp) begin ld_fifo[ld_wp] <= ld_slot; ld_wp <= ld_wp + 5'd1; end else ld_drop_cnt <= ld_drop_cnt + 16'd1;
            end
            if (off) on_r[off_slot] <= 1'b0;
            if (rq_v) begin
                if (rq_wp + 8'd1 != rq_rp) begin rq_fifo[rq_wp] <= {rq_slot, rq_o0, rq_o1, rq_o2, rq_o3, rq_par}; rq_wp <= rq_wp + 8'd1; end
                else rq_drop_cnt <= rq_drop_cnt + 16'd1;
            end
            if (d_ld_clr) ld_pend[d_s] <= 1'b0;
        end
    end
    always_ff @(posedge clk) wnd_rd_q <= wnd_r[wnd_rd_slot];
    assign w_idle = (rq_wp == rq_rp) && !vA && !vB;

    // ---- W: window server, pipelined: one request every 3 clocks (the three ring
    // word reads o0 / o3 / o1 on the single read port), latency 5 ------------------
    reg [1:0] wph; reg vA, vB; reg [SW-1:0] sA, sB; reg [25:0] oA [0:3]; reg [25:0] oB [0:3]; reg parA, parB;
    reg [124:0] w_d; reg [26:0] w_z; reg [127:0] w_wa, w_wb;
    reg okA, tailA, endA, okB, tailB, endB; reg [15:0] w_tailA, w_tailB;
    wire [25:0] w_nd = w_d[124:99]; wire [15:0] w_tail = w_d[73:58]; wire w_tail_v = w_d[57], w_endf = w_d[56];
    wire [24:0] w_pre = w_z[24:0]; wire [1:0] w_fmt = w_z[26:25];
    wire [RQW-1:0] rq_head = rq_fifo[rq_rp]; wire [SW-1:0] head_slot = rq_head[RQW-1 -: SW]; wire [25:0] head_o0 = rq_head[RQW-SW-1 -: 26];
    wire use_tail_c = (w_fmt != 2'd3) && w_tail_v && (oA[0] == {1'b0, w_pre} - 26'd1);
    function automatic [15:0] pick(input [25:0] o, input [25:0] o0, input [25:0] o3, input [127:0] wa, input [127:0] wb, input [127:0] wc);
        pick = (o[5:3] == o0[5:3]) ? lane(wa, o[2:0]) : (o[5:3] == o3[5:3]) ? lane(wb, o[2:0]) : lane(wc, o[2:0]);
    endfunction
    always_ff @(posedge clk) begin
        if (rst) begin wph <= 2'd0; vA <= 1'b0; vB <= 1'b0; rq_rp <= '0; starve_cnt <= '0; end
        else begin
            wph <= (wph == 2'd2) ? 2'd0 : wph + 2'd1;
            case (wph)
            2'd0: begin                                                   // pop A, read its state and o0's word; B gets o3's word
                vA <= (rq_wp != rq_rp);
                if (rq_wp != rq_rp) begin
                    {sA, oA[0], oA[1], oA[2], oA[3], parA} <= rq_head; rq_rp <= rq_rp + 8'd1;
                    w_d <= dst_r[head_slot]; w_z <= wpre_r[head_slot]; ring_ra <= {head_slot, head_o0[5:3]};
                end
                w_wb <= ring_rq;
            end
            2'd1: begin                                                   // A: checks, o3's word; B: write (o1's word arrives now)
                okA <= (ringok(oA[0], w_nd) || use_tail_c) && ringok(oA[1], w_nd) && ringok(oA[2], w_nd) && ringok(oA[3], w_nd);
                tailA <= use_tail_c; w_tailA <= w_tail; endA <= w_endf;
                ring_ra <= {sA, oA[3][5:3]};
                if (vB) begin
                    wnd_r[sB] <= {parB, (!okB && !endB) || ld_pend[sB],
                                  tailB ? w_tailB : pick(oB[0], oB[0], oB[3], w_wa, w_wb, ring_rq), pick(oB[1], oB[0], oB[3], w_wa, w_wb, ring_rq),
                                  pick(oB[2], oB[0], oB[3], w_wa, w_wb, ring_rq), pick(oB[3], oB[0], oB[3], w_wa, w_wb, ring_rq)};
                    if ((!okB && !endB) || ld_pend[sB]) starve_cnt <= starve_cnt + 16'd1;
                    tgt_r[sB] <= {oB[3] + MARGIN, oB[1] + 26'd62};
                end
            end
            default: begin                                                // A: o1's word, o0's word arrives; A -> B
                ring_ra <= {sA, oA[1][5:3]}; w_wa <= ring_rq;
                vB <= vA; sB <= sA; oB[0] <= oA[0]; oB[1] <= oA[1]; oB[2] <= oA[2]; oB[3] <= oA[3]; parB <= parA;
                okB <= okA; tailB <= tailA; w_tailB <= w_tailA; endB <= endA;
            end
            endcase
        end
    end

    // ---- D: decoder ----------------------------------------------------------------
    typedef enum logic [3:0] {D_NEXT, D_LD0, D_LD1, D_RD, D_PLAN, D_RUN, D_DRAIN, D_WB} dst_t;
    dst_t dst;
    reg [90:0] d_z; reg [124:0] d_d; reg [51:0] d_t;
    wire [1:0] z_fmt = d_z[90:89]; wire [2:0] z_sc = d_z[88:86]; wire [1:0] z_md = d_z[85:84]; wire [24:0] z_pre = d_z[83:59], z_n = d_z[58:34]; wire z_os = d_z[33], z_bk = d_z[32]; wire signed [31:0] z_rlo = d_z[31:0];
    reg [25:0] d_nd, d_i; reg [24:0] d_k; reg [15:0] d_tail; reg d_tail_v, d_end; reg signed [15:0] d_s3; reg signed [19:0] d_dl, d_rm;
    reg [2:0] d_cnt;                                   // samples issued this visit
    // stage A -> L -> X pipeline registers
    reg a_v; reg [25:0] a_i; reg [24:0] a_k; reg [27:0] a_ba, a_ba2; reg a_nib; reg [1:0] a_ls;
    reg l_v; reg [25:0] l_i; reg l_nib; reg [1:0] l_bo0, l_bo1; reg [31:0] lw0, lw1;
    wire [7:0] l_b0 = byte_of(lw0, l_bo0), l_b1 = byte_of(lw1, l_bo1);
    wire [31:0] bitaddr = bit_of(z_fmt, z_rlo, d_k);
    wire [27:0] ba_c = bitaddr[30:3], ba2_c = bitaddr[30:3] + 28'd1;
    wire [1:0] hit0 = line_hit(ba_c), hit1 = line_hit(ba2_c);
    wire two = (z_fmt == 2'd0 || z_fmt == 2'd1);
    wire miss = !hit0[1] || (two && !hit1[1]);
    wire stream_end = z_os && (d_i >= {1'b0, z_n});
    wire need = (d_i < 26'd12) || (($signed(d_t[51:26] - d_i) >= 0) && ($signed(d_t[25:0] - d_i) >= 0));   // initial fill, then W's target within the ring cap
    wire [24:0] k_next = z_bk ? d_k - 25'd1 : ((d_k + 25'd1 >= z_n) ? z_pre : d_k + 25'd1);
    // stage L line reads (block RAM: address from stage A's registers, raw words registered)
    always_ff @(posedge clk) begin lw0 <= line_a[{d_s, a_ls[0], a_ba[4:2]}]; lw1 <= line_b[{d_s, a_ls[1], a_ba2[4:2]}]; end
    // stage X decode
    wire [11:0] n12 = l_nib ? {l_b1[7:0], l_b0[7:4]} : {l_b1[3:0], l_b0};
    wire signed [15:0] pcm = (z_fmt == 2'd0) ? $signed({l_b1, l_b0}) : (z_fmt == 2'd1) ? $signed({n12, 4'b0}) : $signed({l_b0, 8'b0});
    wire signed [15:0] pcm_sc = clampv($signed({{8{pcm[15]}}, pcm}) <<< z_sc, z_sc);
    wire [55:0] dres = dstep(l_b0, z_sc, z_md, d_s3, d_dl, d_rm);
    wire signed [15:0] xval = (z_fmt == 2'd3) ? dres[55:40] : pcm_sc;
    reg [27:0] d_last_ba; reg d_miss_q;
    always_ff @(posedge clk) begin
        d_ld_clr <= 1'b0; a_v <= 1'b0; l_v <= 1'b0; lq_push <= 1'b0;
        if (rst) begin dst <= D_NEXT; d_s <= '0; ld_rp <= '0; want_v <= '0; val_r <= '0; ring_we <= 1'b0; end
        else begin
            // stage L: bytes from the words read for stage A
            if (a_v) begin l_v <= 1'b1; l_i <= a_i; l_nib <= a_nib; l_bo0 <= a_ba[1:0]; l_bo1 <= a_ba2[1:0]; end
            // stage X: decode, ring write, state
            ring_we <= l_v; ring_wa <= {d_s, l_i[5:3]}; ring_wl <= l_i[2:0]; ring_wd <= xval;
            if (l_v) begin
                if (z_fmt == 2'd3) begin d_s3 <= dres[55:40]; d_dl <= dres[39:20]; d_rm <= dres[19:0]; end
                else if (l_i + 26'd1 == {1'b0, z_pre}) begin d_tail <= pcm_sc; d_tail_v <= 1'b1; end
                d_nd <= l_i + 26'd1;
            end
            case (dst)
            D_NEXT: begin
                if (ld_rp != ld_wp) begin d_s <= ld_fifo[ld_rp]; ld_rp <= ld_rp + 5'd1; dst <= D_LD0; end
                else begin
                    d_s <= d_s + 1'b1;
                    if (on_r[d_s + 1'b1]) dst <= D_RD;
                end
            end
            D_LD0: begin d_z <= zone_r[d_s]; dst <= D_LD1; end
            D_LD1: begin                                            // reset the slot's decode state
                dst_r[d_s] <= {26'd0, z_bk ? z_n - 25'd1 : 25'd0, 16'd0, 1'b0, 1'b0, 16'd0, 20'd0, 20'd0};
                val_r[{d_s, 1'b0}] <= 1'b0; val_r[{d_s, 1'b1}] <= 1'b0; want_v[d_s] <= 1'b0; d_ld_clr <= 1'b1;
                dst <= D_NEXT;
            end
            D_RD: begin d_z <= zone_r[d_s]; d_d <= dst_r[d_s]; d_t <= tgt_r[d_s]; dst <= D_PLAN; end
            D_PLAN: begin
                {d_nd, d_k, d_tail, d_tail_v, d_end, d_s3, d_dl, d_rm} <= d_d; d_i <= d_d[124:99]; d_cnt <= 3'd0; d_miss_q <= 1'b0;
                dst <= D_RUN;
            end
            D_RUN: begin                                            // stage A: one sample per clock while possible
                if (d_end || stream_end || !need || d_cnt == CAP[2:0] || want_v[d_s]) begin
                    if (stream_end) d_end <= 1'b1;
                    dst <= D_DRAIN;
                end else if (miss) begin
                    if (!want_v[d_s]) begin
                        want_v[d_s] <= 1'b1; lq_push <= 1'b1;
                        lq_d <= {d_s, hit0[1] ? ~hit0[0] : (val_r[{d_s, 1'b0}] ? (val_r[{d_s, 1'b1}] ? ~hit0[0] : 1'b1) : 1'b0), hit0[1] ? ba2_c[27:5] : ba_c[27:5]};
                    end
                    d_miss_q <= 1'b1; dst <= D_DRAIN;
                end else begin
                    a_v <= 1'b1; a_i <= d_i; d_i <= d_i + 26'd1; a_ba <= ba_c; a_ba2 <= ba2_c; a_nib <= bitaddr[2]; a_ls <= {hit1[0], hit0[0]};
                    d_last_ba <= ba_c; d_k <= k_next; d_cnt <= d_cnt + 3'd1;
                end
            end
            D_DRAIN: if (!a_v && !l_v) begin                        // pipeline empty: prefetch, write back
                if (!want_v[d_s] && !d_end && !d_miss_q && d_cnt != 3'd0) begin
                    if (!(val_r[{d_s, 1'b0}] && tag_r[{d_s, 1'b0}] == d_last_ba[27:5] + 23'd1) && !(val_r[{d_s, 1'b1}] && tag_r[{d_s, 1'b1}] == d_last_ba[27:5] + 23'd1)) begin
                        want_v[d_s] <= 1'b1; lq_push <= 1'b1;
                        lq_d <= {d_s, (val_r[{d_s, 1'b0}] && tag_r[{d_s, 1'b0}] == d_last_ba[27:5]) ? 1'b1 : 1'b0, d_last_ba[27:5] + 23'd1};
                    end
                end
                dst <= D_WB;
            end
            D_WB: begin
                dst_r[d_s] <= {d_nd, d_k, d_tail, d_tail_v, d_end, d_s3, d_dl, d_rm};
                dst <= D_NEXT;
            end
            default: dst <= D_NEXT;
            endcase
            // burst completion marks the line (R below)
            if (r_done) begin tag_r[{r_slot, r_line}] <= r_tag; val_r[{r_slot, r_line}] <= 1'b1; want_v[r_slot] <= 1'b0; end
        end
    end

    // ---- R: burst requester ------------------------------------------------------
    always_ff @(posedge clk) begin
        r_done <= 1'b0;
        if (rst) begin lq_wp <= '0; lq_rp <= '0; r_busy <= 1'b0; gsb_rd_req <= 1'b0; burst_cnt <= '0; end
        else begin
            if (lq_push) begin lq_fifo[lq_wp] <= lq_d; lq_wp <= lq_wp + 8'd1; end
            if (!r_busy) begin
                if (lq_wp != lq_rp) begin
                    {r_slot, r_line, r_tag} <= lq_fifo[lq_rp]; lq_rp <= lq_rp + 8'd1;
                    r_busy <= 1'b1; r_w <= 3'd0; gsb_rd_req <= 1'b1; gsb_rd_addr <= {lq_fifo[lq_rp][22:0], 4'b0000};
                end
            end else begin
                if (gsb_rd_gnt) gsb_rd_req <= 1'b0;
                if (gsb_rd_rvalid) begin
                    line_a[{r_slot, r_line, r_w}] <= gsb_rd_word; line_b[{r_slot, r_line, r_w}] <= gsb_rd_word; r_w <= r_w + 3'd1;
                    if (r_w == 3'd7) begin r_busy <= 1'b0; r_done <= 1'b1; burst_cnt <= burst_cnt + 16'd1; end
                end
            end
        end
    end
endmodule

`default_nettype wire
