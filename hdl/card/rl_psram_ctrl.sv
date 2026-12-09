// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_psram_ctrl.sv — quad-SPI PSRAM pair controller + PHY (first-party, written
// from the AP Memory APS6404L-SQN datasheet rev 4.0; 64 Mbit, 1.8 V, QPI).
// =============================================================================
// TWO chips run as ONE 16 MB memory of 32-bit words: chip 0 holds the EVEN
// halfword of every word (bits [15:0]), chip 1 the ODD one
// (bits [31:16]), both at chip byte address = word_address * 2. A 32-bit read
// drives both chips with the same command/address and takes 4 data clocks
// instead of 8; a 16-bit read or write touches exactly one chip. Halfwords
// are stored high byte first (internal convention; rl_sim_psram preloads
// match it).
//
// Runs entirely on `clk` = clk_ps, an integer multiple of clk_sys from the
// same MMCM, phase-aligned (2x or 3x; rl_clkgen). Requests arrive as a
// 2-phase toggle from the clk_sys-domain bridge with operands held stable;
// completion goes back the same way. The domains are synchronous, so these
// are ordinary STA-timed paths, not CDC.
//
// Wire protocol (QPI mode, entered once at start-up; datasheet 9.5):
//   read   EBh : 2 cmd + 6 addr + 6 wait + data nibbles      (18 clk / 16 bit)
//   write  38h : 2 cmd + 6 addr + data nibbles               (12 clk / 16 bit)
//   burst write (K_WRB, the boot fill): ONE 38h frame on BOTH chips at a word
//   address, then 4 data clocks per 32-bit word (chip 0 takes the even
//   halfword, chip 1 the odd one) for as many words as the bridge streams in
//   (wb_* port, 2-phase toggles per word). The pad clock stops while the next
//   word is not there yet (QPI is static: nothing in the chip runs off CLK),
//   and the frame closes on wb_end, at the 1 KB page end, or when the CE#-low
//   budget runs out (WB_BUDGET_CLKS, well inside tCEM) — the bridge simply
//   opens the next one. The fill path thus drains a word in 4 clocks instead
//   of 2 x 12, which is what lets the bulk link run gapless.
// Start-up, robust to a chip that is ALREADY in QPI mode with live data (a
// persona switch reconfigures the FPGA but the PSRAM keeps running):
//   wait tPU -> QPI-framed F5h (exit quad; 2 clocks — a chip in SPI mode sees
//   two stray bits and drops them when CE# rises) -> [66h, 99h reset, only if
//   INIT_RESET] -> SPI 35h (enter quad). No reset by default: the datasheet
//   does not promise that a reset keeps the array contents.
//
// Pad clocking: CLK is forwarded INVERTED through an ODDR (rises mid-cycle),
// so command/address/data launched on a clk rising edge sit centred on the
// chip's sampling edge (tSP/tHD 2 ns). CLK idles low; CE# falls 1.5 cycles
// before the first rising edge (tCSP 2.5 ns) and rises half a cycle after the
// last (tCHD 3 ns), later for reads so the last nibble is captured first.
//
// Read capture: the chip drives data tACLK (2..5.5 ns) after each FALLING pad
// edge, i.e. after each clk rising edge plus the pad round trip. Input FFs
// run on `clk_cap`, a phase-shifted copy of clk (rl_clkgen PS_CAP_PHASE_DEG),
// and are re-registered into clk; RD_LAT is the whole-cycle part of the round
// trip. Both are board tunables.
//
// Bus direction: the FPGA's drivers turn on when CE# falls — a cycle before
// the first nibble is launched — and turn off after the last driven nibble;
// on reads that is six wait clocks before the chip starts to drive, so there
// is no contention window and the enable path is never timing-critical.
//
// Limits honoured: tCPH >= 18 ns between bursts (CPH_CLKS); tCEM — single
// frames are <= 25 clocks and burst writes are capped at WB_BUDGET_CLKS of
// CE# low (640 = 5.2 us at 122.88 MHz, 6.5 us at 98.304, against the
// datasheet's 8 us); the 1 KB page wrap cannot occur (single frames touch one
// halfword per chip, burst writes stop at the page end).
// =============================================================================
`default_nettype none

module rl_psram_ctrl #(
    parameter integer INIT_WAIT_CLKS = 20000,   // tPU >= 150 us at <= 123 MHz
    parameter bit     INIT_RESET     = 1'b0,    // issue 66h/99h at start-up
    parameter integer RD_LAT         = 2,       // clk cycles from pad-fall edge to usable nibble
    parameter integer CPH_CLKS       = 3,       // CE# high between bursts (>= 18 ns)
    parameter integer WB_BUDGET_CLKS = 640      // burst write: CE# low budget, clk cycles (< tCEM)
) (
    input  wire        clk,            // clk_ps
    input  wire        clk_cap,        // capture clock: clk, phase-shifted
    input  wire        rst,            // clk domain, active high

    // request: 2-phase toggle, operands stable from the toggle until done
    input  wire        req_tgl,
    input  wire [1:0]  req_kind,       // 0 = RD16, 1 = RD32, 2 = WR16, 3 = WRB (burst write)
    input  wire [22:0] req_addr,       // HALFWORD address (16 MB = 8M halfwords)
    input  wire [15:0] req_wdata,
    // RD32 only: linear burst of 1 + req_blen words in ONE frame (EBh, 4 data
    // clocks per extra word, CE# low <= 14 + 4 x 16 clocks, well inside tCEM).
    // The chips wrap inside their 1 KB page, so a burst must not cross one:
    // callers keep bursts 32-byte aligned. Every word (the first included) is
    // published on rb_data with a one-clk rb_valid; rd_word/done_tgl still
    // close the request with the LAST word. (The gs2k sample cache uses
    // bursts; req_blen = 0 is a single-word read.)
    input  wire [3:0]  req_blen,
    output reg         rb_valid,
    output reg  [31:0] rb_data,
    output reg         done_tgl,
    output reg  [31:0] rd_word,        // RD32: full word; RD16: addressed half in [15:0]
    output reg         ready,          // start-up sequence finished

    // burst-write stream (K_WRB): the bridge presents one 32-bit word,
    // {odd halfword, even halfword} of the next word, and flips wb_tgl; the
    // controller flips wb_take_tgl when it has taken it (data may change after
    // that). wb_end (level) closes the frame once nothing is being taken.
    input  wire        wb_tgl,
    input  wire [31:0] wb_data,
    input  wire        wb_end,
    output reg         wb_take_tgl,

    // pads
    output wire [1:0]  ps_clk,
    output wire [1:0]  ps_ce_n,
    inout  wire [3:0]  ps0_sio,
    inout  wire [3:0]  ps1_sio
);
    localparam [1:0] K_RD16 = 2'd0, K_RD32 = 2'd1, K_WR16 = 2'd2, K_WRB = 2'd3;

    // ---- pad registers (IOB) -------------------------------------------------
    (* IOB = "TRUE" *) reg [1:0] ce_n_r = 2'b11;
    (* IOB = "TRUE" *) reg [3:0] so0_r = 4'h0, so1_r = 4'h0;   // same data, one FF set per chip
    (* IOB = "TRUE" *) reg [3:0] st0_r = 4'hF, st1_r = 4'hF;   // 1 = hi-Z, per line
    reg        clk_en = 1'b0;
    wire [3:0] si0, si1;

    assign ps_ce_n = ce_n_r;
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : g_sio
        IBUF  u_i0 (.I(ps0_sio[g]), .O(si0[g]));
        OBUFT u_o0 (.I(so0_r[g]), .T(st0_r[g]), .O(ps0_sio[g]));
        IBUF  u_i1 (.I(ps1_sio[g]), .O(si1[g]));
        OBUFT u_o1 (.I(so1_r[g]), .T(st1_r[g]), .O(ps1_sio[g]));
    end endgenerate
    // inverted forwarded clock, gated glitch-free: D1 (after the rising edge)
    // is 0, D2 (after the falling edge) is the enable captured at that rising
    // edge -> one high phase per enabled cycle, idle low.
    generate for (g = 0; g < 2; g = g + 1) begin : g_clk
        ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) u_ck (
            .Q(ps_clk[g]), .C(clk), .CE(1'b1), .D1(1'b0), .D2(clk_en), .R(1'b0), .S(1'b0));
    end endgenerate

    // ---- read capture: clk_cap IOB FFs -> clk ----------------------------------
    (* IOB = "TRUE" *) reg [3:0] cap0 = 4'h0, cap1 = 4'h0;
    reg [3:0] in0 = 4'h0, in1 = 4'h0;
    always @(posedge clk_cap) begin cap0 <= si0; cap1 <= si1; end
    always @(posedge clk)     begin in0  <= cap0; in1 <= cap1; end

    // ---- sequencer -------------------------------------------------------------
    // A frame = CE# low, `n_tx` driven cycles (nibbles shifted out of txsr MSB
    // first, or single bits on SIO0 for the SPI-mode start-up bytes), then for
    // reads 6 wait + 4 data clocks; `cyc` counts clk edges since CE# fell.
    localparam [2:0] S_PU = 0, S_IDLE = 1, S_RUN = 2, S_CPH = 3, S_INIT = 4, S_WB = 5;
    reg  [2:0]  st = S_PU;
    reg  [15:0] pu_cnt = 16'd0;
    reg  [2:0]  init_step = 3'd0;
    reg  [7:0]  cyc = 8'd0;            // 8 bits: a 16-word burst read runs to cyc 80+
    reg  [3:0]  blen_q = 4'd0;         // extra words in a RD32 burst
    reg  [47:0] txsr = 48'd0;
    reg  [4:0]  n_tx = 5'd0;          // driven clocks (nibbles, or bits when spi)
    reg         spi = 1'b0;           // start-up byte: 1 bit per clock on SIO0 only
    reg         is_rd = 1'b0, both = 1'b0, sel = 1'b0, is_init = 1'b0;
    reg  [3:0]  cph = 4'd0;
    reg         req_seen = 1'b0;
    reg  [15:0] acc0 = 16'd0, acc1 = 16'd0;
    // burst write
    reg         is_wb = 1'b0, wb_stall = 1'b0, wb_seen = 1'b0;
    reg  [1:0]  wcyc = 2'd0;
    reg  [15:0] w0 = 16'd0, w1 = 16'd0;        // even / odd halfword of the word in flight
    reg  [10:0] wb_budget = 11'd0;             // clk cycles since CE# fell
    reg  [9:0]  pg_left = 10'd0;               // words left in the chips' 1 KB page
    wire        wb_avail = (wb_tgl != wb_seen);
    wire        wb_room  = (pg_left != 10'd0) && (wb_budget < WB_BUDGET_CLKS[10:0] - 11'd8);
    task automatic wb_load;                    // take the presented word
        begin
            w0 <= wb_data[15:0]; w1 <= wb_data[31:16];
            wb_seen <= wb_tgl; wb_take_tgl <= ~wb_take_tgl;
            pg_left <= pg_left - 10'd1; wcyc <= 2'd0;
        end
    endtask
    function automatic [3:0] nib(input [15:0] h, input [1:0] i);   // MSB nibble first
        case (i) 2'd0: nib = h[15:12]; 2'd1: nib = h[11:8]; 2'd2: nib = h[7:4]; default: nib = h[3:0]; endcase
    endfunction

    wire [7:0]  n_data  = 8'd4 + {2'b00, blen_q, 2'b00};                 // read data clocks: 4 per word
    wire [7:0]  n_clk   = is_rd ? (8'd0 + n_tx + 8'd6 + n_data) : {3'b0, n_tx};   // pad clocks in the frame
    // last wait clock falls on the edge where cyc == n_tx + 6; nibble 0 is in
    // in0/in1 RD_LAT edges later
    wire [7:0]  rd0_cyc = 8'd0 + n_tx + 8'd6 + RD_LAT[7:0];
    wire [7:0]  end_cyc = is_rd ? (rd0_cyc + n_data) : (n_clk + 8'd1);    // CE# rises here
    wire [22:0] chip_a  = {req_addr[22:1], 1'b0};                         // byte address inside each chip

    task automatic start_frame(input [47:0] bits, input [4:0] n, input f_spi,
                               input f_rd, input f_both, input f_sel, input f_init);
        begin
            txsr <= bits; n_tx <= n; spi <= f_spi; is_rd <= f_rd; both <= f_both;
            sel <= f_sel; is_init <= f_init;
            ce_n_r <= f_both ? 2'b00 : (f_sel ? 2'b01 : 2'b10);
            // drivers ON one cycle before the first nibble: the pad clock is still
            // low, nothing samples yet, and the slow OBUFT enable path gets a whole
            // extra cycle (XDC multicycle on st*_r). Every frame starts by driving.
            st0_r <= f_spi ? 4'b1110 : 4'h0; st1_r <= f_spi ? 4'b1110 : 4'h0;
            cyc <= 8'd0; clk_en <= 1'b1; st <= S_RUN;
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            st <= S_PU; pu_cnt <= 16'd0; init_step <= 3'd0; ready <= 1'b0;
            ce_n_r <= 2'b11; clk_en <= 1'b0; st0_r <= 4'hF; st1_r <= 4'hF;
            req_seen <= req_tgl; done_tgl <= req_tgl; cph <= 4'd0;
            is_wb <= 1'b0; wb_stall <= 1'b0; wb_seen <= wb_tgl; wb_take_tgl <= wb_tgl;
            rb_valid <= 1'b0; blen_q <= 4'd0;
        end else begin
            rb_valid <= 1'b0;
            case (st)
            S_PU: begin                                   // power-up wait, CLK low, CE# high
                pu_cnt <= pu_cnt + 16'd1;
                if (pu_cnt == INIT_WAIT_CLKS[15:0]) st <= S_INIT;
            end
            S_INIT: begin
                case (init_step)
                3'd0: start_frame({8'hF5, 40'd0}, 5'd2, 1'b0, 1'b0, 1'b1, 1'b0, 1'b1);  // QPI exit
                3'd1: if (INIT_RESET) start_frame({8'h66, 40'd0}, 5'd8, 1'b1, 1'b0, 1'b1, 1'b0, 1'b1);
                      else init_step <= 3'd3;
                3'd2: start_frame({8'h99, 40'd0}, 5'd8, 1'b1, 1'b0, 1'b1, 1'b0, 1'b1);
                3'd3: start_frame({8'h35, 40'd0}, 5'd8, 1'b1, 1'b0, 1'b1, 1'b0, 1'b1);  // enter quad
                default: begin ready <= 1'b1; st <= S_IDLE; end
                endcase
            end
            S_IDLE: if (req_tgl != req_seen) begin
                req_seen <= req_tgl;
                blen_q <= (req_kind == K_RD32) ? req_blen : 4'd0;
                case (req_kind)
                K_WR16:  start_frame({8'h38, 1'b0, chip_a, req_wdata}, 5'd12, 1'b0, 1'b0, 1'b0, req_addr[0], 1'b0);
                K_WRB: begin                        // both chips, word address; data streams in S_WB
                    start_frame({8'h38, 1'b0, chip_a, 16'd0}, 5'd8, 1'b0, 1'b0, 1'b1, 1'b0, 1'b0);
                    is_wb <= 1'b1; wb_budget <= 11'd0; wb_stall <= 1'b0;
                    pg_left <= 10'd512 - {1'b0, req_addr[9:1]};
                end
                K_RD32:  start_frame({8'hEB, 1'b0, chip_a, 16'd0},     5'd8,  1'b0, 1'b1, 1'b1, 1'b0,        1'b0);
                default: start_frame({8'hEB, 1'b0, chip_a, 16'd0},     5'd8,  1'b0, 1'b1, 1'b0, req_addr[0], 1'b0);
                endcase
            end
            S_RUN: begin
                cyc <= cyc + 8'd1;
                // drive: launch slot n (n = 0..n_tx-1) on the edge where cyc == n
                if (cyc < {3'b0, n_tx}) begin
                    if (spi) begin
                        so0_r <= {3'b000, txsr[47]}; so1_r <= {3'b000, txsr[47]};
                        st0_r <= 4'b1110;            st1_r <= 4'b1110;
                        txsr  <= {txsr[46:0], 1'b0};
                    end else begin
                        so0_r <= txsr[47:44]; so1_r <= txsr[47:44];
                        st0_r <= 4'h0;        st1_r <= 4'h0;
                        txsr  <= {txsr[43:0], 4'h0};
                    end
                end else begin
                    st0_r <= 4'hF; st1_r <= 4'hF;      // release the bus (wait cycles / read data)
                end
                // pad clock: the ODDR emits a pulse for every edge that sees clk_en = 1
                if (cyc == n_clk - 8'd1) clk_en <= 1'b0;
                // read data: 4 nibbles per chip per word, MSB first; a burst keeps
                // shifting, and every completed word is published on the edge
                // AFTER its 4th nibble (acc still holds it on that edge)
                if (is_rd && cyc >= rd0_cyc && cyc < rd0_cyc + n_data) begin
                    acc0 <= {acc0[11:0], in0};
                    acc1 <= {acc1[11:0], in1};
                end
                if (is_rd && both && cyc > rd0_cyc && cyc <= end_cyc && ((cyc - rd0_cyc) & 8'd3) == 8'd0) begin
                    rb_valid <= 1'b1; rb_data <= {acc1, acc0};
                end
                if (is_wb) wb_budget <= wb_budget + 11'd1;
                // burst write: the last address nibble went out this edge; from here
                // the data phase is S_WB — continuous if the first word is already
                // there, else the pad clock stops (clk_en 0, set above) until it is
                if (is_wb && cyc == {3'b0, n_tx} - 8'd1) begin
                    st <= S_WB;
                    if (wb_avail && wb_room) begin wb_load(); clk_en <= 1'b1; wb_stall <= 1'b0; end
                    else wb_stall <= 1'b1;
                end
                if (!is_wb && cyc == end_cyc) begin
                    ce_n_r <= 2'b11; clk_en <= 1'b0; st0_r <= 4'hF; st1_r <= 4'hF;
                    cph <= 4'd0; st <= S_CPH;
                    if (!is_init) begin                   // publish now; tCPH runs behind it
                        if (is_rd) rd_word <= both ? {acc1, acc0}
                                                   : {16'd0, sel ? acc1 : acc0};
                        done_tgl <= req_seen;             // == req_tgl: closes the 2-phase handshake
                    end
                end
            end
            S_WB: begin                                   // burst write data phase
                wb_budget <= wb_budget + 11'd1;
                if (!wb_stall) begin
                    so0_r <= nib(w0, wcyc); so1_r <= nib(w1, wcyc);   // launch nibble wcyc of both halves
                    st0_r <= 4'h0;          st1_r <= 4'h0;
                    if (wcyc == 2'd3) begin
                        if (wb_avail && !wb_end && wb_room) wb_load();   // next word, no gap
                        else begin clk_en <= 1'b0; wb_stall <= 1'b1; end  // pad clock stops after this nibble
                    end else wcyc <= wcyc + 2'd1;
                end else if (wb_end || !wb_room) begin        // close: CE# up an edge after the last nibble
                    ce_n_r <= 2'b11; clk_en <= 1'b0; st0_r <= 4'hF; st1_r <= 4'hF;
                    cph <= 4'd0; st <= S_CPH; is_wb <= 1'b0;
                    done_tgl <= req_seen;
                end else if (wb_avail) begin                  // resume: clock on, first nibble next edge
                    wb_load(); clk_en <= 1'b1; wb_stall <= 1'b0;
                end
            end
            S_CPH: begin                                  // CE# high for tCPH before the next burst
                cph <= cph + 4'd1;
                if (cph == CPH_CLKS[3:0] - 4'd1) begin
                    if (is_init) begin init_step <= init_step + 3'd1; st <= S_INIT; end
                    else st <= S_IDLE;
                end
            end
            default: st <= S_PU;
            endcase
        end
    end

endmodule

`default_nettype wire
