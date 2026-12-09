// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// sm37450_core.sv — M37450 sub-MCU behind the sm37450_core interface.
//
// Wraps sm37450_cpu.sv from the sc55-hdl submodule (ext/sc55-hdl,
// github.com/eivindbohler/sc55-hdl, rtl/sm37450_cpu.sv), read in place at
// build time. The submodule commit pins the version. It takes about 8 clocks
// per slot, a third of the 48-clock slot budget on the card's cached ROM
// server. Fixes to the CPU go to sc55-hdl, never here.
//
// The wrapper owns:
//   - the program ROM (re-parented, decision (a)): inferred BRAM, empty in
//     the bitstream, boot-filled over rom_sm_w* (bulk-link 0x710000 window),
//     served over the module's pm_* fetch port with a one-cycle latency and
//     a byte-lane select on the 32-bit word;
//   - the H[0xF5]/H[0xF6] read mux to 0xFF (decision (b) hazard): the
//     contract-compliant module returns the port LATCH there, and with no
//     front panel fitted an unwritten latch reads 0x00 = every key held
//     down in matrix polarity. 0xFF is the truth of a panel that is not
//     there, and it belongs here, not in the module;
//   - dbg_pc assembly: the module's read-back port yields one byte per
//     cycle, so the wrapper alternates PC-low/PC-high selectors and
//     registers the pair for the card's telemetry.
// =============================================================================
module sm37450_core (
    input  wire        clk,
    input  wire        rst_n,

    // boot-time program-ROM fill (32-bit words from the 0x710000 window)
    input  wire        rom_sm_we,
    input  wire [9:0]  rom_sm_waddr,
    input  wire [31:0] rom_sm_wdata,

    input  wire        h8_req,
    input  wire        h8_we,
    input  wire [7:0]  h8_addr,
    input  wire [7:0]  h8_wdata,
    output logic [7:0] h8_rdata,
    output logic       h8_ack,

    input  wire        uart_avail,
    input  wire [7:0]  uart_byte,
    output logic       uart_consume,
    output logic       u1_rxen,

    output logic       ga5,

    input  wire        step,
    output logic       busy,
    output logic       retire,
    output logic [15:0] dbg_pc,
    output logic [63:0] dbg_cycles
);
`default_nettype none

    // ---- imported CPU ------------------------------------------------------
    logic        pm_req;
    logic [11:0] pm_addr;
    logic [7:0]  pm_data;
    logic        pm_ack;
    logic        h_ack;
    logic [7:0]  h_rdata;
    logic [2:0]  dbg_sel;
    logic [7:0]  dbg_idx;
    logic [7:0]  dbg_rdata;
    logic        dbg_did_exec;

    sm37450_cpu u_cpu (
        .clk         (clk),
        .rst_n       (rst_n),
        .pm_req      (pm_req),
        .pm_addr     (pm_addr),
        .pm_data     (pm_data),
        .pm_ack      (pm_ack),
        .step        (step),
        .busy        (busy),
        .retire      (retire),
        .did_exec    (dbg_did_exec),
        .h_req       (h8_req),
        .h_we        (h8_we),
        .h_addr      (h8_addr),
        .h_wdata     (h8_wdata),
        .h_rdata     (h_rdata),
        .h_ack       (h_ack),
        .rx_valid    (uart_avail),
        .rx_data     (uart_byte),
        .rx_take     (uart_consume),
        .rx_enabled  (u1_rxen),
        .req_out     (ga5),
        .p0_out      (),                 // no front panel fitted: latches
        .p0_dir      (),                 // exist per contract, go nowhere
        .p1_out      (),
        .p1_dir      (),
        .sw_valid    (),                 // observability, unused on the card
        .sw_addr     (),
        .sw_data     (),
        .clk_count   (dbg_cycles),
        .dbg_sel     (dbg_sel),
        .dbg_idx     (dbg_idx),
        .dbg_rdata   (dbg_rdata)
    );

    // ---- window: pass the module's boundary-deferred ack through, with the
    //      no-panel read mux for the two port-latch offsets -------------------
    assign h8_ack   = h_ack;
    always_comb begin
        h8_rdata = h_rdata;
        if (!h8_we && (h8_addr == 8'hF5 || h8_addr == 8'hF6))
            h8_rdata = 8'hFF;
    end

    // ---- program ROM server (re-parented) ----------------------------------
    // One cached 32-bit word with a COMBINATIONAL ack on hit (a zero-latency
    // server is explicitly legal, contract §3.2): instruction bytes cluster
    // in the same word, so most fetches cost zero stall cycles. A miss takes
    // the two-cycle registered-ROM fill and then hits. Without the cache the
    // naive 2-cycles-per-byte server throttled the whole card to ~40% of the
    // stock rate (gated).
    logic [31:0] rom_q;
    logic [9:0]  rom_a;
    logic [31:0] cache_w;
    logic [9:0]  cache_a;
    logic        cache_v;
    logic        fill_p1, fill_p2;
    wire         hit = cache_v && (pm_addr[11:2] == cache_a);
    // Hold the miss address from the fill_p1 launch. rom_q is a registered
    // ROM read of rom_a, so at fill_p2 it is the word for that launch
    // address; resampling rom_a every cycle would tag cycle-1's address
    // with cycle-0's data (safe only while the CPU holds pm_addr).
    wire         fill_go = pm_req && !hit && !fill_p1 && !fill_p2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fill_p1 <= 1'b0;
            fill_p2 <= 1'b0;
            cache_v <= 1'b0;
            cache_a <= 10'd0;
            cache_w <= 32'd0;
            rom_a   <= 10'd0;
        end else begin
            fill_p1 <= fill_go;
            fill_p2 <= fill_p1;                 // rom_q updates during p1
            if (fill_go)
                rom_a <= pm_addr[11:2];
            if (fill_p2) begin
                cache_w <= rom_q;
                cache_a <= rom_a;
                cache_v <= 1'b1;
            end
        end
    end
    assign pm_ack  = pm_req && hit;
    assign pm_data = cache_w[{pm_addr[1:0], 3'b000} +: 8];

    // Program ROM: 1024 x 32, inferred BRAM, synthesized EMPTY and filled
    // at boot through the rom_sm_w* port (bulk-link 0x710000 window) — no
    // Roland data in the bitstream. One write + one read port (TDP).
    (* ram_style = "block" *) logic [31:0] rom32 [0:1023] /*verilator public_flat_rw*/;
    always_ff @(posedge clk) begin
        if (rom_sm_we) rom32[rom_sm_waddr] <= rom_sm_wdata;
    end
    always_ff @(posedge clk) rom_q <= rom32[rom_a];

    // ---- telemetry pc: alternate the read-back selectors, register the pair
    logic pc_phase;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc_phase <= 1'b0;
            dbg_pc   <= 16'h0000;
        end else begin
            pc_phase <= ~pc_phase;
            if (pc_phase) dbg_pc[15:8] <= dbg_rdata;
            else          dbg_pc[7:0]  <= dbg_rdata;
        end
    end
    assign dbg_sel = 3'd4;
    assign dbg_idx = pc_phase ? 8'd6 : 8'd5;


endmodule

`default_nettype wire
