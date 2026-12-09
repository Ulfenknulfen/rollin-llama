// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_fw.sv: firmware testbench, SC-55 persona. The RP2040 firmware
// CORE (compiled natively, on its own thread via hal_sim.c) drives the whole
// Verilated sc55mk1 card through the real pins. See rl_fw_driver.svh for the
// control-inversion mechanics.
//
//   +test=N  runs scenario N of fw_tests.c (fw_main); the Makefile has one
//            target per scenario (boot, midi, rompush, persona, manifest,
//            cycle, codecrefuse, pushhash, resident, residentshared,
//            upperflash, solo)
// =============================================================================

module tb_rl_fw;
    // XO only — everything else comes from the top's (behavioral) MMCM
    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;
    logic cfg_prog_b = 1, cfg_cclk = 0, cfg_din = 0;
    wire  cfg_init_b, cfg_done;
    int          cfg_bits;
    logic [31:0] cfg_hash;
    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire i2s_bck, i2s_lrck, i2s_din;

    rl_top_sc55mk1 #(
        .TELEM_PERIOD_CLKS(73_728),        // 2 ms rotation: fast health check
        .PS_INIT_WAIT(200)
    ) dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    // PSRAM pair behind typical FPGA pad delays (the shipping capture phase and
    // RD_LAT are tuned for a real round trip, not zero-delay pads), preloaded from sdram_init.mem: chip 0 holds the
    // even halfword of every 32-bit word, chip 1 the odd one
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("sdram_init.mem")) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("sdram_init.mem")) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    function automatic [31:0] ps_word(input int w);   // backdoor: 32-bit word w, as the two chips store it
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction

    // ext-MIDI bytes actually reaching the persona core
    int ext_midi_cnt = 0;
    always @(posedge dut.u_core.clk)
        if (dut.u_core.ext_midi_wr) ext_midi_cnt++;

    // A real reconfiguration starts the new bitstream from GSR: every
    // clk_sys register — the bulk receiver's counters, hash and boot_done
    // among them — comes up reset. The config model is beside the DUT, not
    // around it, so emulate that here: PROG_B low restarts the top's reset
    // stretcher (rl_clkgen rst_cnt), which holds rst_sys for 2^18 clocks —
    // inside the firmware's 15 ms post-config wait. Without this the second
    // boot of a test ran on a card whose boot_done was still sticky from the
    // first, and read_push_hash (which waits for boot_done LOW) timed out.
    always @(negedge cfg_prog_b) begin
        dut.u_clkgen.rst_cnt = '0;
        // ...and the bulk receiver's bl_clk-domain state, which no clk_sys
        // reset touches (it relies on GSR + the CS frame reset on silicon):
        // the fifo write pointer (a stale DONE token replayed otherwise),
        // the counters and the running hash (a warm switch expects them at 0).
        dut.u_bulk.u_fifo.wbin = '0; dut.u_bulk.u_fifo.wgray = '0; dut.u_bulk.u_fifo.wfull_r = 1'b0;
        dut.u_bulk.u_fifo.rgray_w1 = '0; dut.u_bulk.u_fifo.rgray_w2 = '0;
        dut.u_bulk.wr_cnt_bl = '0; dut.u_bulk.drop_cnt_bl = '0; dut.u_bulk.hash_bl = '0;
    end

    rl_s7_cfg_model u_cfg (
        .prog_b(cfg_prog_b), .cclk(cfg_cclk), .din(cfg_din),
        .init_b(cfg_init_b), .done(cfg_done),
        .bit_cnt(cfg_bits), .hash(cfg_hash)
    );

    function longint status_peek(input longint id);
        case (id)
            0: return longint'(dut.boot_done);
            2: return longint'(cfg_bits);
            3: return longint'(cfg_hash);
            1: return longint'(ext_midi_cnt);
            default: return -1;
        endcase
    endfunction

    // PSRAM halfword peek (PHYSICAL address): model word index = hw_addr[22:1], low half first
    function longint mem_peek(input longint hw_addr);
        logic [31:0] w;
        w = ps_word(hw_addr[22:1]);
        return hw_addr[0] ? longint'(w[31:16]) : longint'(w[15:0]);
    endfunction

    `include "rl_fw_driver.svh"
endmodule
