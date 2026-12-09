// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// pcm_core.sv — PCM engine behind the pcm_core interface.
//
// A pure port-rename shim around pcm_engine.sv from the sc55-hdl submodule
// (ext/sc55-hdl, github.com/eivindbohler/sc55-hdl, rtl/pcm_engine.sv), read
// in place at build time. The submodule commit pins the version. Fixes to
// the engine go to sc55-hdl, never here.
//
// Both generations are implemented: MK1=1 is the sc55mk1 (mk1) personality,
// MK1=0 the sc55mk2, both corpora-proven.
// =============================================================================
module pcm_core
#(parameter bit MK1 = 1'b1)
(
    input  logic        clk,
    input  logic        rst_n,
    input  logic [1:0]  cmd,
    input  logic [5:0]  addr,
    input  logic [7:0]  wdata,
    input  logic        rom_we,
    input  logic [1:0]  rom_sel,
    input  logic [20:0] rom_addr,
    input  logic [7:0]  rom_data,
    output logic [7:0]  rdata,
    output logic [63:0] pcm_cycles,
    output logic signed [31:0] samp_l0, samp_r0,
    output logic signed [31:0] samp_l1, samp_r1,
    output logic [1:0]  samp_n,
    output logic [63:0] state_hash,
    input  logic [4:0]  dbg_slot,
    input  logic [3:0]  dbg_idx,
    output logic [31:0] dbg_r1,
    output logic [15:0] dbg_r2,
    output logic signed [31:0] dbg_accl, dbg_accr, dbg_rc0, dbg_rc1,
    output logic        irq_line,
    output logic        tick_done,
    output logic        wv_req,
    output logic [23:0] wv_a,
    output logic [4:0]  wv_slot,
    input  logic [7:0]  wv_data,
    input  logic        wv_ack,
    output logic        cmd_busy,
    output logic [1:0]  dbg_section
);
`default_nettype none

    pcm_engine #(.MK1(MK1)) u_cr (
        .clk         (clk),
        .rst_n       (rst_n),
        .cmd         (cmd),
        .addr        (addr),
        .wdata       (wdata),
        .rdata       (rdata),
        .cmd_busy    (cmd_busy),
        .tick_done   (tick_done),
        .irq_line    (irq_line),
        .cycle_count (pcm_cycles),
        .samp_l0     (samp_l0),
        .samp_r0     (samp_r0),
        .samp_l1     (samp_l1),
        .samp_r1     (samp_r1),
        .samp_n      (samp_n),
        .wv_req      (wv_req),
        .wv_a        (wv_a),
        .wv_slot     (wv_slot),
        .wv_data     (wv_data),
        .wv_ack      (wv_ack),
        .rom_we      (rom_we),
        .rom_sel     (rom_sel),
        .rom_addr    (rom_addr),
        .rom_data    (rom_data),
        .state_hash  (state_hash),
        .dbg_slot    (dbg_slot),
        .dbg_idx     (dbg_idx),
        .dbg_state32 (dbg_r1),
        .dbg_state16 (dbg_r2),
        .dbg_mix_l   (dbg_accl),
        .dbg_mix_r   (dbg_accr),
        .dbg_fx0     (dbg_rc0),
        .dbg_fx1     (dbg_rc1),
        .dbg_section (dbg_section)
    );

endmodule

`default_nettype wire
