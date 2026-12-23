// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_psram_bridge.sv — the personas' memory port on the quad-SPI PSRAM pair.
// =============================================================================
// Two client ports:
//
//   CPU port   classic request/flag protocol (single 16-bit access; the flag
//              RISES for one clock, then the client drops its request). Writes
//              are POSTED: write_flag pulses as soon as the operands are
//              latched, the write completes in the background, ordering is
//              preserved because the next op only dispatches afterwards.
//   wave port  level request, gnt pulse on acceptance, rvalid pulse with the
//              addressed halfword AND the full 32-bit word it lives in (the
//              per-voice caches bank both halves).
//
// Arbitration: a pending wave read beats a waiting CPU op, but at
// most WVB_PRI_MAX times in a row.
//
// Write combining (the boot fill): a posted write to an EVEN halfword is
// completed to the client at once but held back; when the write to the next
// halfword follows, the pair goes to the controller as one 32-bit word of a
// BURST WRITE frame (K_WRB), which stays open across consecutive words. The
// frame closes when anything else comes along (a read, a wave read, a
// non-sequential write), when the port goes quiet for WB_IDLE_CLKS, or when
// the controller runs out of page or CE#-low budget — the next word simply
// opens a new one. "Non-sequential" is checked against the frame's running
// word address (wb_next) when a held word is presented: a complete word that
// is not the frame's next word closes the frame first and is then streamed
// into a fresh one at its own address (sim/psram's base-register test
// covers this). Ordering is kept: a held halfword or an open frame is
// flushed before any read is dispatched. Sequential halfword streams (the
// ROM push) drain at 4 clk_ps per word instead of 2 x 12.
//
// Address space: 8M halfwords = 16 MB (address[22:0]; [24:23] must be 0).
// Halfword a lives in chip a[0] at chip byte address a[22:1]*2 — see
// rl_psram_ctrl. `base` (rl_bulk_rx's PSRAM base register, 64 K-halfword
// units) is added to address[22:16] of BOTH ports at request capture, carry
// dropped: the persona's whole map lands `base` x 128 KB up, the fill and
// every run-time access alike, so all four personas can stay resident
// (design/psram-design.md, "Resident map"). Applied at capture so everything
// downstream — the held halfword, the burst frame's sequential-address test,
// op_addr — works in PHYSICAL addresses; a base change between two raw-
// sequential writes is therefore a non-sequential write and closes the
// frame like any other. base 0 leaves addresses unshifted. Nothing to
// refresh: enable_refresh is accepted and ignored, refresh_mode is constant 0.
//
// Everything here runs on clk_sys. rl_psram_ctrl runs on clk_ps (2x or 3x
// clk_sys, same MMCM, phase-aligned); requests and completions cross as
// 2-phase toggles with operands held stable — synchronous, STA-timed paths.
// =============================================================================
`default_nettype none

module rl_psram_bridge #(
    parameter bit     POSTED_WRITES  = 1'b1,
    parameter integer INIT_WAIT_CLKS = 20000,
    parameter bit     INIT_RESET     = 1'b0,
    parameter integer RD_LAT         = 2,
    parameter integer CPH_CLKS       = 3,
    parameter integer WB_BUDGET_CLKS = 640,     // burst write CE#-low budget (clk_ps)
    parameter integer WB_IDLE_CLKS   = 32       // close a burst / flush a held half after this many quiet clocks
) (
    // ---- CPU port (clk_sys) ---------------------------------------------------
    input  wire         clock,
    input  wire         reset,
    input  wire [24:0]  address,         // halfword address (raw: the persona's map)
    input  wire [6:0]   base,            // + base x 64 K halfwords, both ports
    input  wire [15:0]  data_in,
    output reg  [15:0]  data_out,
    input  wire         write_request,
    input  wire         read_request,
    input  wire         enable_refresh,  // ignored (PSRAM refreshes itself)
    output reg          write_flag,
    output reg          read_flag,
    output wire         refresh_mode,    // constant 0
    output wire         idle,

    // ---- wave read port (clk_sys) ----------------------------------------------
    input  wire         wvb_rd_req,
    input  wire [23:0]  wvb_rd_addr,     // halfword address
    output reg          wvb_rd_gnt,
    output reg          wvb_rd_rvalid,
    output reg  [15:0]  wvb_rd_rdata,
    output reg  [31:0]  wvb_rd_word,
    output wire [7:0]   wvb_wdog_cnt,    // no hang mode on this path: constant 0

    // ---- burst read port (clk_sys): the gs2k engine's sample cache -----------------
    // Level request with a 64-byte-ALIGNED even halfword address (a burst must
    // not cross the chips' 1 KB page) and blen = extra words (0..15); gnt pulses
    // on acceptance, then every word of the burst (1 + blen) comes out in order
    // as one gsb_rd_rvalid pulse each, through a 32-word FIFO that the clk_ps
    // side fills. Arbitration: after a wave read, before a CPU op (same
    // WVB_PRI_MAX cap against a waiting CPU op). The client must drain the FIFO
    // promptly: two bursts in flight cannot overflow it, three could.
    input  wire         gsb_rd_req,
    input  wire [22:0]  gsb_rd_addr,     // halfword address
    input  wire [3:0]   gsb_rd_blen,
    output reg          gsb_rd_gnt,
    output reg          gsb_rd_rvalid,
    output reg  [31:0]  gsb_rd_word,

    output wire         mem_ready,       // PSRAM start-up sequence finished

    // ---- PSRAM side --------------------------------------------------------------
    input  wire         clk_ps,
    input  wire         clk_ps_cap,
    output wire [1:0]   ps_clk,
    output wire [1:0]   ps_ce_n,
    inout  wire [3:0]   ps0_sio,
    inout  wire [3:0]   ps1_sio
);
    assign refresh_mode = 1'b0;
    assign wvb_wdog_cnt = 8'd0;
    wire _unused = &{1'b0, enable_refresh, address[24:23], wvb_rd_addr[23]};
    wire [22:0] phys_addr = {address[22:16] + base,     address[15:0]};
    wire [22:0] phys_wvb  = {wvb_rd_addr[22:16] + base, wvb_rd_addr[15:0]};
    wire [22:0] phys_gsb  = {gsb_rd_addr[22:16] + base, gsb_rd_addr[15:0]};

    // ---- engine handshake -----------------------------------------------------
    localparam [1:0] K_RD16 = 2'd0, K_RD32 = 2'd1, K_WR16 = 2'd2, K_WRB = 2'd3;
    reg         op_tgl;
    reg  [1:0]  op_kind;
    reg  [22:0] op_addr;
    reg  [15:0] op_wdata;
    reg  [3:0]  op_blen;
    wire        done_tgl;
    wire        rb_valid;
    wire [31:0] rb_data;
    wire [31:0] ps_word;
    wire        ps_ready;
    reg         done_seen;
    assign mem_ready = ps_ready;
    // burst-write stream
    reg         wb_tgl, wb_end;
    reg  [31:0] wb_data;
    wire        wb_take_tgl;

    rl_psram_ctrl #(
        .INIT_WAIT_CLKS(INIT_WAIT_CLKS), .INIT_RESET(INIT_RESET),
        .RD_LAT(RD_LAT), .CPH_CLKS(CPH_CLKS), .WB_BUDGET_CLKS(WB_BUDGET_CLKS)
    ) u_ctrl (
        .clk(clk_ps), .clk_cap(clk_ps_cap), .rst(reset),
        .req_tgl(op_tgl), .req_kind(op_kind), .req_addr(op_addr), .req_wdata(op_wdata), .req_blen(op_blen), .rb_valid(rb_valid), .rb_data(rb_data),
        .done_tgl(done_tgl), .rd_word(ps_word), .ready(ps_ready),
        .wb_tgl(wb_tgl), .wb_data(wb_data), .wb_end(wb_end), .wb_take_tgl(wb_take_tgl),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );

    // ---- burst-read word FIFO (clk_ps write side, clk_sys read side) ------------
    reg         serving_gsb;            // clk_sys: a burst op is in flight (K side below)
    reg  [31:0] gsb_fifo [0:31];
    reg  [4:0]  gsb_wp;                 // clk_ps
    reg  [4:0]  gsb_rp;                 // clk_sys
    always @(posedge clk_ps) begin
        if (reset) gsb_wp <= 5'd0;
        // only a burst's words: every 32-bit read publishes its word on rb_valid,
        // so a wave-port read (the MU50's effects memory) put a stray word in
        // here, which a burst granted right after took as its first one (the
        // MU50's ROM and wave caches got shifted lines on the card). serving_gsb
        // (clk_sys, 2:1 related) is set with the op and cleared after its last word.
        else if (rb_valid && serving_gsb) begin gsb_fifo[gsb_wp] <= rb_data; gsb_wp <= gsb_wp + 5'd1; end
    end
    always @(posedge clock) begin
        if (reset) begin gsb_rp <= 5'd0; gsb_rd_rvalid <= 1'b0; gsb_rd_word <= 32'd0; end
        else begin
            gsb_rd_rvalid <= 1'b0;
            if (gsb_wp != gsb_rp) begin gsb_rd_rvalid <= 1'b1; gsb_rd_word <= gsb_fifo[gsb_rp]; gsb_rp <= gsb_rp + 5'd1; end
        end
    end

    // ---- CPU-port FSM ---------------------------------------------------------
    reg         req;                 // an access is requested (to the K side)
    reg         req_kind;            // 1 = write
    reg  [22:0] req_addr;            // physical
    reg  [15:0] req_wdata;
    reg         done;                // K side: the access completed
    reg  [15:0] rd_capture;

    localparam [2:0] B_IDLE=0, B_SETUP=1, B_REQ=2, B_FLAG=3, B_DROP=4;
    reg  [2:0] b_state;
    reg        rd_got, wflag_sent;
    assign idle = (b_state == B_IDLE);

    always @(posedge clock) begin
        if (reset) begin
            b_state <= B_IDLE; req <= 1'b0; write_flag <= 1'b0; read_flag <= 1'b0;
            data_out <= 16'h0; rd_got <= 1'b0; wflag_sent <= 1'b0;
        end else begin
            write_flag <= 1'b0;
            read_flag  <= 1'b0;
            case (b_state)
                B_IDLE: if (write_request) begin
                    req_kind <= 1'b1; req_addr <= phys_addr; wflag_sent <= 1'b0;
                    b_state  <= B_SETUP;          // write data is registered: one clock late
                end else if (read_request) begin
                    req_kind <= 1'b0; req_addr <= phys_addr; req <= 1'b1;
                    rd_got   <= 1'b0; b_state <= B_REQ;
                end
                B_SETUP: begin
                    req_wdata <= data_in; req <= 1'b1; b_state <= B_REQ;
                end
                B_REQ: begin
                    if (done && !rd_got) begin data_out <= rd_capture; rd_got <= 1'b1; end
                    if (req_kind) begin
                        if (POSTED_WRITES && !wflag_sent) begin
                            write_flag <= 1'b1; wflag_sent <= 1'b1;
                        end
                        if (done) b_state <= POSTED_WRITES ? B_DROP : B_FLAG;
                    end else if (rd_got) b_state <= B_FLAG;
                end
                B_FLAG: begin
                    if (req_kind) write_flag <= 1'b1; else read_flag <= 1'b1;
                    b_state <= B_DROP;
                end
                B_DROP: begin
                    req <= 1'b0;
                    // posted write: the old command is gone once READY was issued, so only
                    // the K-side unwind matters (a back-to-back op may already be asserted)
                    if ((req_kind && POSTED_WRITES) ? !done
                                    : (!write_request && !read_request && !done))
                        b_state <= B_IDLE;
                end
                default: b_state <= B_IDLE;
            endcase
        end
    end

    // ---- arbiter + engine-side FSM ----------------------------------------------
    localparam [3:0] WVB_PRI_MAX = 4'd15;
    localparam [2:0] K_IDLE = 0, K_WAIT = 1, K_FIN = 2, K_WB_WAIT = 3;
    reg  [2:0] k_state;
    reg        serving_wvb;             // (serving_gsb: above, with the burst FIFO)
    reg        wvb_half;
    reg  [3:0] wvb_pri_cnt;
    reg        op_bside;             // the op in flight completes a client op (done pulse)
    // write combining: the word at pend_addr (even), halves held back
    reg         pend_lo_v, pend_hi_v;
    reg  [22:0] pend_addr;
    reg  [15:0] pend_lo, pend_hi;
    reg         burst_open;
    reg  [22:0] wb_next;             // the open frame's next word address (physical)
    reg         pend_hi_owed;        // the held hi half is the client's op in flight (done still owed)
    reg  [5:0]  idle_cnt;
    wire        pend_any       = pend_lo_v | pend_hi_v;
    wire        wb_outstanding = (wb_tgl != wb_take_tgl);
    wire        ctrl_done      = (done_tgl != done_seen);
    wire        pairs_held     = req_kind && pend_lo_v && !pend_hi_v && (req_addr == pend_addr + 23'd1);
    wire        starts_word    = req_kind && !pend_any && !req_addr[0];

    // one single write of whatever is held (lo first), client side long done
    task automatic flush_single;
        begin
            op_kind <= K_WR16; op_bside <= 1'b0; op_tgl <= ~op_tgl; k_state <= K_WAIT;
            if (pend_lo_v) begin op_addr <= pend_addr;          op_wdata <= pend_lo; pend_lo_v <= 1'b0; end
            else           begin op_addr <= pend_addr + 23'd1;  op_wdata <= pend_hi; pend_hi_v <= 1'b0; end
        end
    endtask
    // stream the held word; opens a burst frame at its address when none is
    // open. An open frame that is NOT at this word's address is closed first
    // (the word stays held, with the client's done still owed if it was the
    // client's op) and the next K_IDLE pass streams it into a fresh frame.
    task automatic present_word(input bside);
        begin
            if (burst_open && pend_addr != wb_next) begin
                wb_end <= 1'b1; op_bside <= 1'b0; k_state <= K_WAIT; pend_hi_owed <= bside;
            end else begin
                wb_data <= {pend_hi_v ? pend_hi : req_wdata, pend_lo}; wb_tgl <= ~wb_tgl;
                if (!burst_open) begin
                    op_kind <= K_WRB; op_addr <= pend_addr; op_tgl <= ~op_tgl; burst_open <= 1'b1;
                    wb_next <= pend_addr;
                end
                op_bside <= bside; k_state <= K_WB_WAIT; pend_hi_owed <= 1'b0;
            end
        end
    endtask

    always @(posedge clock) begin
        if (reset) begin
            k_state <= K_IDLE; serving_wvb <= 1'b0; serving_gsb <= 1'b0; gsb_rd_gnt <= 1'b0; op_blen <= 4'd0; wvb_pri_cnt <= 4'd0;
            op_tgl <= 1'b0; done_seen <= 1'b0; done <= 1'b0; rd_capture <= 16'h0;
            wvb_rd_gnt <= 1'b0; wvb_rd_rvalid <= 1'b0; wvb_rd_rdata <= 16'h0;
            op_kind <= K_RD16; op_addr <= 23'd0; op_wdata <= 16'd0; op_bside <= 1'b0;
            pend_lo_v <= 1'b0; pend_hi_v <= 1'b0; pend_addr <= 23'd0; pend_lo <= 16'd0; pend_hi <= 16'd0;
            burst_open <= 1'b0; idle_cnt <= 6'd0; wb_next <= 23'd0; pend_hi_owed <= 1'b0;
            wb_tgl <= 1'b0; wb_end <= 1'b0; wb_data <= 32'd0;
        end else begin
            wvb_rd_gnt    <= 1'b0;
            wvb_rd_rvalid <= 1'b0;
            gsb_rd_gnt    <= 1'b0;
            case (k_state)
                K_IDLE: if (ps_ready) begin
                    if (burst_open && ctrl_done) begin
                        // the controller closed the frame itself (page end / CE# budget)
                        done_seen <= done_tgl; burst_open <= 1'b0; wb_end <= 1'b0; idle_cnt <= 6'd0;
                    end else if (wvb_rd_req && (!req || wvb_pri_cnt < WVB_PRI_MAX)) begin
                        if (burst_open) begin wb_end <= 1'b1; op_bside <= 1'b0; k_state <= K_WAIT; end
                        else if (pend_lo_v && pend_hi_v) present_word(pend_hi_owed);
                        else if (pend_any) flush_single();
                        else begin
                            serving_wvb <= 1'b1; wvb_half <= wvb_rd_addr[0];
                            op_kind <= K_RD32; op_addr <= phys_wvb; op_bside <= 1'b0;
                            op_tgl  <= ~op_tgl; wvb_rd_gnt <= 1'b1;
                            wvb_pri_cnt <= req ? (wvb_pri_cnt + 4'd1) : 4'd0;
                            k_state <= K_WAIT;
                        end
                    end else if (gsb_rd_req && (!req || wvb_pri_cnt < WVB_PRI_MAX)) begin
                        if (burst_open) begin wb_end <= 1'b1; op_bside <= 1'b0; k_state <= K_WAIT; end
                        else if (pend_lo_v && pend_hi_v) present_word(pend_hi_owed);
                        else if (pend_any) flush_single();
                        else begin
                            serving_gsb <= 1'b1;
                            op_kind <= K_RD32; op_addr <= phys_gsb; op_blen <= gsb_rd_blen; op_bside <= 1'b0;
                            op_tgl  <= ~op_tgl; gsb_rd_gnt <= 1'b1;
                            wvb_pri_cnt <= req ? (wvb_pri_cnt + 4'd1) : 4'd0;
                            k_state <= K_WAIT;
                        end
                    end else if (req && !done) begin
                        idle_cnt <= 6'd0;
                        if (pairs_held) begin                        // the odd half: stream the word
                            pend_hi <= req_wdata; pend_hi_v <= 1'b1;
                            present_word(1'b1);
                        end else if (starts_word) begin              // even half: hold it, complete it now
                            pend_lo_v <= 1'b1; pend_addr <= req_addr; pend_lo <= req_wdata;
                            done <= 1'b1; k_state <= K_FIN;
                        end else if (burst_open) begin               // anything else closes the frame first
                            wb_end <= 1'b1; op_bside <= 1'b0; k_state <= K_WAIT;
                        end else if (pend_lo_v && pend_hi_v) present_word(pend_hi_owed);
                        else if (pend_any) flush_single();
                        else begin                                   // plain single op
                            serving_wvb <= 1'b0;
                            op_kind <= req_kind ? K_WR16 : K_RD16;
                            op_addr <= req_addr; op_wdata <= req_wdata; op_bside <= 1'b1;
                            op_tgl  <= ~op_tgl; wvb_pri_cnt <= 4'd0;
                            k_state <= K_WAIT;
                        end
                    end else if (burst_open || pend_any) begin       // quiet port: close / flush after a while
                        if (idle_cnt == WB_IDLE_CLKS[5:0]) begin
                            idle_cnt <= 6'd0;
                            if (burst_open) begin wb_end <= 1'b1; op_bside <= 1'b0; k_state <= K_WAIT; end
                            else if (pend_lo_v && pend_hi_v) present_word(pend_hi_owed);
                            else flush_single();
                        end else idle_cnt <= idle_cnt + 6'd1;
                    end
                end
                K_WAIT: if (ctrl_done) begin
                    done_seen <= done_tgl;
                    if (wb_end) begin wb_end <= 1'b0; burst_open <= 1'b0; k_state <= K_IDLE; end
                    else if (serving_gsb) begin serving_gsb <= 1'b0; op_blen <= 4'd0; k_state <= K_IDLE; end   // words went through the FIFO
                    else if (serving_wvb) begin
                        wvb_rd_rvalid <= 1'b1;
                        wvb_rd_word   <= ps_word;
                        wvb_rd_rdata  <= wvb_half ? ps_word[31:16] : ps_word[15:0];
                        serving_wvb   <= 1'b0;
                        k_state       <= K_IDLE;
                    end else if (op_bside) begin
                        rd_capture <= ps_word[15:0];
                        done       <= 1'b1;
                        k_state    <= K_FIN;
                    end else k_state <= K_IDLE;            // a flushed single: client was done long ago
                end
                K_WB_WAIT: begin
                    if (!wb_outstanding) begin               // taken: the word is in the chips' frame
                        pend_lo_v <= 1'b0; pend_hi_v <= 1'b0; wb_next <= wb_next + 23'd2;
                        if (op_bside) begin done <= 1'b1; k_state <= K_FIN; end else k_state <= K_IDLE;
                    end else if (ctrl_done) begin            // frame closed under it: word stays held
                        done_seen <= done_tgl; burst_open <= 1'b0;
                        if (op_bside) begin done <= 1'b1; k_state <= K_FIN; end else k_state <= K_IDLE;
                    end
                end
                K_FIN: if (!req) begin done <= 1'b0; k_state <= K_IDLE; end
                default: k_state <= K_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
