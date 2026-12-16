// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_opl3.sv: the OPL3 persona's core. A Yamaha YMF262 (OPL3) from
// gtaylormb/opl3_fpga (hdl/opl3/vendor, LGPL-3.0-or-later: see
// hdl/opl3/README.md), run at 48 kHz on the card's audio clock.
// =============================================================================
// Only the core's synthesis part is used: `channels` (the 36 operators, the
// channel mixer and the output). Its host interface (address/data ports) and
// its sample-clock divider are replaced here.
//
// Clocks: the chip runs on clk_opl, the card's 24.576 MHz audio clock (the
// I2S side's clk_mclk), not on the 40.96 MHz system clock: the core was
// written for a ~12.7 MHz clock and stacks long combinational paths, and the
// audio clock also gives it the DAC's exact frame rate. It computes one
// stereo frame per sample_clk_en, here one per DAC frame (frame_tick, every
// 512 audio clocks), in well under 512 cycles, so a frame is ready long
// before the DAC's next frame_tick: the elastic FIFO behind it runs at a
// fixed, one-frame lead, with no pacing of its own. The original chip makes
// a frame every 288 cycles of 14.318 MHz (49.716 kHz); the core's pitch and
// envelope rates follow the frame rate, so the driver computes its F-numbers
// for 48 kHz (notes are in tune) and the envelopes run 3.5 % slower than on
// a real chip.
//
// Register writes (system clock): one per wr_valid, {bank, address, data} as
// the chip takes them after its address and data port writes (bank 1 = the
// 0x1xx registers), through a small async FIFO into the chip's clock domain.
// rl_top_bb maps the bulk link's halfword writes at 0x800000..0x8001FF onto
// it: address [8] bank, [7:0] register, data [7:0] the value. The GM driver
// on the RP2040 (fw/rp2040/core/opl3_ctl.c) writes them. The FIFO drains one
// write per audio clock, far faster than the link can fill it; a write that
// finds it full is dropped and counted.
//
// The SB16's output filter (rl_opl3_lpf.sv) sits behind the chip, off after
// a reset. The RP2040 switches it with a write to bank 1, register 0xFF
// (bulk address 0x8001FF), which the YMF262 does not have: data bit 0 = on.
// That write stays here and never reaches the chip's FIFO.
//
// Frames back to the system clock: the chip's output holds for a whole
// frame, so a toggle through a 2FF synchronizer marks each new one and the
// system side takes the held sample (sys <-> clk245 are declared async, with
// the datapaths bounded, in board/rl_sc55_common.xdc).
// =============================================================================
`default_nettype none

module rl_opl3
    import opl3_pkg::*;
(
    input  wire        clk,                 // system clock
    input  wire        rst,
    input  wire        run,                 // make frames (boot_done, OPL3 mode)
    // register writes (system clock)
    input  wire        wr_valid,
    input  wire        wr_bank,
    input  wire [7:0]  wr_addr,
    input  wire [7:0]  wr_data,
    // the chip's clock: the DAC's frame clock domain
    input  wire        clk_opl,
    input  wire        rst_opl,
    input  wire        frame_tick,          // clk_opl: the DAC starts a frame
    // audio out (system clock): one frame per aud_tick, after the SB16 filter
    output wire        aud_tick,
    output wire signed [15:0] aud_l, aud_r,
    // diagnostics (system clock)
    output reg  [31:0] frames,
    output reg  [63:0] hash,
    output reg  [15:0] wr_cnt,
    output reg  [7:0]  wr_drops
);
    // ---- the filter switch: bank 1 register 0xFF, kept on this side -------------
    wire ctl_wr = wr_valid && wr_bank && wr_addr == 8'hFF;
    reg  lpf_en;
    always_ff @(posedge clk)
        if (rst) lpf_en <= 1'b0;
        else if (ctl_wr) lpf_en <= wr_data[0];

    // ---- register writes: sys -> clk_opl ------------------------------------------
    wire        wf_full, rf_empty;
    wire [16:0] rf_data;
    rl_afifo #(.WIDTH(17), .LOG2DEPTH(4)) u_wfifo (
        .wclk(clk), .wrst(rst), .wpush(wr_valid && !ctl_wr), .wdata({wr_bank, wr_addr, wr_data}), .wfull(wf_full),
        .rclk(clk_opl), .rrst(rst_opl), .rpop(!rf_empty), .rdata(rf_data), .rempty(rf_empty)
    );
    always_ff @(posedge clk) begin
        if (rst) begin wr_cnt <= '0; wr_drops <= '0; end
        else if (wr_valid && !ctl_wr) begin
            if (wf_full) begin if (wr_drops != 8'hFF) wr_drops <= wr_drops + 8'd1; end
            else wr_cnt <= wr_cnt + 16'd1;
        end
    end

    opl3_reg_wr_t reg_wr;
    always_ff @(posedge clk_opl) begin
        reg_wr.valid    <= !rf_empty && !rst_opl;
        reg_wr.bank_num <= rf_data[16];
        reg_wr.address  <= rf_data[15:8];
        reg_wr.data     <= rf_data[7:0];
    end

    // ---- one frame per DAC frame ---------------------------------------------------
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *) reg run_m1 = 1'b0, run_m2 = 1'b0;
    always_ff @(posedge clk_opl) begin run_m1 <= run; run_m2 <= run_m1; end
    reg sample_clk_en = 1'b0;
    always_ff @(posedge clk_opl) sample_clk_en <= frame_tick && run_m2 && !rst_opl;

    // ---- the chip ---------------------------------------------------------------------
    wire               s_valid;
    wire signed [15:0] s_l, s_r;
    channels u_channels (
        .clk(clk_opl), .reset(rst_opl), .clk_dac(clk_opl),
        .opl3_reg_wr(reg_wr), .sample_clk_en(sample_clk_en),
        .sample_valid(s_valid), .sample_l(s_l), .sample_r(s_r)
    );

    // ---- frames: clk_opl -> sys ---------------------------------------------------------
    reg signed [15:0] hold_l = '0, hold_r = '0;
    reg               tgl = 1'b0;
    always_ff @(posedge clk_opl)
        if (s_valid) begin hold_l <= s_l; hold_r <= s_r; tgl <= ~tgl; end
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *) reg t_s1 = 1'b0, t_s2 = 1'b0;
    reg t_s3 = 1'b0;
    reg               raw_tick;
    reg signed [15:0] raw_l, raw_r;
    always_ff @(posedge clk) begin
        t_s1 <= tgl; t_s2 <= t_s1; t_s3 <= t_s2;
        raw_tick <= 1'b0;
        if (t_s2 != t_s3 && run && !rst) begin
            raw_tick <= 1'b1; raw_l <= hold_l; raw_r <= hold_r;
        end
    end

    // ---- the SB16's output filter: 12 clocks, then the frame goes out -------------
    rl_opl3_lpf u_lpf (
        .clk(clk), .rst(rst), .en(lpf_en),
        .in_tick(raw_tick), .in_l(raw_l), .in_r(raw_r),
        .out_tick(aud_tick), .out_l(aud_l), .out_r(aud_r)
    );

    // the hash is of the chip's frames, before the filter: the regression
    // baseline (sim/bbtop) holds with the filter on or off
    always_ff @(posedge clk) begin
        if (rst) begin
            frames <= '0; hash <= '0;
        end else if (raw_tick) begin
            frames <= frames + 32'd1;
            hash <= {hash[62:0], hash[63]} ^ {32'd0, raw_l, raw_r};
        end
    end
endmodule

`default_nettype wire
