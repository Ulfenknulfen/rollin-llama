// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mcs96_top.sv -- mcs96_core + mcs96_sfr, i.e. the whole chip minus the bus
// controller and the board around it.
//
// Every core port is passed
// straight through under its own name, so nothing above it has to
// change except the type name and the hierarchical path to `regfile`
// (`mcs96_top__DOT__u_core__DOT__regfile`).  The only port that DISAPPEARS is
// the core's `irq_pending` input: INT_PENDING is SFR 09H and now lives in
// mcs96_sfr
// instead of driving the register directly.

module mcs96_top #(
    // 1 = C8095-90 / 8X9X with a 16-bit external bus (the gen-1 MT-32 board),
    // 0 = P8098, permanently 8-bit (the CM-32L / LAPC-I board).  Passed
    // straight through to the core; it changes state-time CHARGING only, never
    // architectural semantics.
    parameter bit          BUS16         = 1'b1,
    parameter logic [15:0] RESET_PC      = 16'h2080,
    parameter logic [15:0] VECTOR_BASE   = 16'h2000,
    parameter int          AD_STATES     = 168,
    parameter int          OSC_PER_STATE = 3,
    parameter bit          HAS_P1        = 1'b0,
    parameter logic [7:0]  P0_MASK       = 8'hFF,
    parameter bit          SER_TESTIF    = 1'b1,
    // BH-era reset sequence: read the Chip Configuration Byte at
    // VECTOR_BASE+18H and charge the ten-state reset sequence.  0 on the
    // 809X-90 (which has no CCR); 1 / 10 on the CM-32L's P8098.  See
    // mcs96_core.sv's parameter comment.
    parameter bit          CCB_RESET_READ = 1'b0,
    parameter int          RESET_STATES   = 0
) (
    input  logic        clk,
    input  logic        rst_n,

    // ---- program / data bus ----------------------------------------------
    output logic [15:0] bus_addr,
    output logic        bus_rd,
    output logic        bus_wr,
    output logic        bus_size,
    output logic [15:0] bus_wdata,
    input  logic [15:0] bus_rdata,
    input  logic        bus_rdy,

    // ---- peripheral timebase ---------------------------------------------
    input  logic        st_tick,

    // ---- pins -------------------------------------------------------------
    input  logic [7:0]  p0_in,
    input  logic [79:0] ach,
    input  logic        extint,
    input  logic        t2_clk,
    input  logic        t2_rst,
    input  logic [3:0]  hsi_in,
    output logic [5:0]  hso_out,
    output logic [5:0]  hso_oe,
    output logic        pwm_out,
    input  logic [7:0]  p1_in,
    output logic [7:0]  p1_out,
    input  logic [7:0]  p2_in,
    output logic [7:0]  p2_out,
    input  logic        rxd,
    output logic        txd,
    output logic        wdt_reset,

    // ---- serial byte-level test interface --------------------------------
    input  logic        ser_rx_stb,
    input  logic [7:0]  ser_rx_byte,
    output logic        ser_rx_overrun,
    output logic        hsi_overflow,
    output logic        ser_mode_unimpl,

    // ---- force-in ---------------------------------------------------------
    input  logic        force_valid,
    input  logic [15:0] force_pc,
    input  logic [15:0] force_psw,
    input  logic [31:0] force_st_cycles,
    input  logic        force_reg_we,
    input  logic [7:0]  force_reg_addr,
    input  logic [7:0]  force_reg_data,

    // ---- lockstep / debug -------------------------------------------------
    output logic [15:0] dbg_pc,
    output logic        dbg_unimpl,
    output logic        dbg_halt,
    output logic [31:0] st_cycles,
    output logic [7:0]  dbg_ccb,      // the CCB this part read at reset
    output logic        dbg_ccb_v     // ... and whether it read one at all
);

    // core <-> SFR-block bus (internal)
    logic [7:0]  sfr_addr;
    logic        sfr_rd, sfr_wr, sfr_size;
    logic [15:0] sfr_wdata, sfr_rdata;
    // interrupt state between core and SFR block (internal)
    logic [7:0]  irq_pending;
    logic        irq_ack;
    logic [2:0]  irq_ack_level;

    mcs96_core #(
        .BUS16       (BUS16),
        .RESET_PC    (RESET_PC),
        .VECTOR_BASE (VECTOR_BASE),
        .CCB_RESET_READ (CCB_RESET_READ),
        .RESET_STATES   (RESET_STATES)
    ) u_core (
        .clk            (clk),
        .rst_n          (rst_n),
        .bus_addr       (bus_addr),
        .bus_rd         (bus_rd),
        .bus_wr         (bus_wr),
        .bus_size       (bus_size),
        .bus_wdata      (bus_wdata),
        .bus_rdata      (bus_rdata),
        .bus_rdy        (bus_rdy),
        .sfr_addr       (sfr_addr),
        .sfr_rd         (sfr_rd),
        .sfr_wr         (sfr_wr),
        .sfr_size       (sfr_size),
        .sfr_wdata      (sfr_wdata),
        .sfr_rdata      (sfr_rdata),
        .irq_pending    (irq_pending),
        .irq_ack        (irq_ack),
        .irq_ack_level  (irq_ack_level),
        .force_valid    (force_valid),
        .force_pc       (force_pc),
        .force_psw      (force_psw),
        .force_st_cycles(force_st_cycles),
        .force_reg_we   (force_reg_we),
        .force_reg_addr (force_reg_addr),
        .force_reg_data (force_reg_data),
        .dbg_pc         (dbg_pc),
        .dbg_unimpl     (dbg_unimpl),
        .dbg_halt       (dbg_halt),
        .st_cycles      (st_cycles),
        .dbg_ccb        (dbg_ccb),
        .dbg_ccb_v      (dbg_ccb_v)
    );

    mcs96_sfr #(
        .AD_STATES     (AD_STATES),
        .OSC_PER_STATE (OSC_PER_STATE),
        .HAS_P1        (HAS_P1),
        .P0_MASK       (P0_MASK),
        .SER_TESTIF    (SER_TESTIF)
    ) u_sfr (
        .clk            (clk),
        .rst_n          (rst_n),
        .sfr_addr       (sfr_addr),
        .sfr_rd         (sfr_rd),
        .sfr_wr         (sfr_wr),
        .sfr_size       (sfr_size),
        .sfr_wdata      (sfr_wdata),
        .sfr_rdata      (sfr_rdata),
        .st_tick        (st_tick),
        .irq_pending    (irq_pending),
        .irq_ack        (irq_ack),
        .irq_ack_level  (irq_ack_level),
        .p0_in          (p0_in),
        .ach            (ach),
        .extint         (extint),
        .t2_clk         (t2_clk),
        .t2_rst         (t2_rst),
        .hsi_in         (hsi_in),
        .hso_out        (hso_out),
        .hso_oe         (hso_oe),
        .pwm_out        (pwm_out),
        .p1_in          (p1_in),
        .p1_out         (p1_out),
        .p2_in          (p2_in),
        .p2_out         (p2_out),
        .rxd            (rxd),
        .txd            (txd),
        .wdt_reset      (wdt_reset),
        .ser_rx_stb     (ser_rx_stb),
        .ser_rx_byte    (ser_rx_byte),
        .ser_tx_stb     (),              // tb_sfr harness taps; unused here
        .ser_tx_byte    (),
        .dbg_irq_set    (8'h00),
        .ser_rx_overrun (ser_rx_overrun),
        .hsi_overflow   (hsi_overflow),
        .ser_mode_unimpl(ser_mode_unimpl)
    );

endmodule
