// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_live_sc55mk1.sv — TIER-2 end-to-end: timing-scheduled LIVE MIDI driven into
// the real uart_rx pin at 4.096 Mbaud, through the COMPLETE card top in LIVE mode
// (sel 0x10: replayer silenced, real-time pacing, runs indefinitely), WAV
// recorded off the real I2S pins. This is the full product path: exactly what
// the RP2040 does when forwarding USB-MIDI.
//
// Boot: waves + rom2 preloaded in the model image; piece-select + DONE over
// the bulk link (no midi-pack needed — live mode). After the firmware boots,
// the tb plays a small C-major test tune (GS reset, arpeggio, chord, bass)
// with millisecond scheduling.
// =============================================================================

module tb_live_sc55mk1;
    localparam int WAV_FRAMES = 320_000;      // 10 s @ 32 kHz

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;

    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire        i2s_bck, i2s_lrck, i2s_din;

    rl_top_sc55mk1 #(.TELEM_PERIOD_CLKS(3_686_400), .PS_INIT_WAIT(200)) dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    // PSRAM pair behind typical FPGA pad delays (the shipping capture phase and
    // PS_RD_LAT are tuned for a real round trip, not zero-delay pads), preloaded
    // from a 32-bit word image: chip 0 holds the even halfword of every word,
    // chip 1 the odd one
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("sdram_sc55mk1.mem")) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("sdram_sc55mk1.mem")) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    function automatic [31:0] ps_word(input int w);   // backdoor: 32-bit word w of the preloaded image
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction

    wire rec_done;
    rl_wav_rec #(.RATE(32_000), .FRAMES(WAV_FRAMES), .FNAME("sc55mk1_live_10s.wav")) u_rec (
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din), .stop(1'b0), .done(rec_done)
    );

    // ---- bulk-link master BFM ----------------------------------------------
    task automatic clock_nibble(input [3:0] n);
        bl_d = n;  #25.0;
        bl_clk = 1; #25.0;
        bl_clk = 0;
    endtask
    task automatic bl_byte(input [7:0] b);
        clock_nibble(b[7:4]); clock_nibble(b[3:0]);
    endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0;
        bl_byte(cmd);
        bl_byte(addr[23:16]); bl_byte(addr[15:8]); bl_byte(addr[7:0]);
    endtask
    task automatic frame_end();
        #50.0; bl_cs = 1; #100.0;
    endtask

    // ---- 4.096 Mbaud MIDI sender on the real uart_rx pin (the card UART
    // rate, rl_top_sc55mk1 BAUD; 2 stop bits as in sim/sc55mk1top) ---------
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    task automatic midi_byte(input [7:0] b);
        int i;
        uart_rx_i = 0; #(UBIT_NS);            // start
        for (i = 0; i < 8; i++) begin
            uart_rx_i = b[i]; #(UBIT_NS);     // LSB first
        end
        uart_rx_i = 1; #(2.0 * UBIT_NS);      // stop
    endtask
    task automatic note_on(input [7:0] ch, input [7:0] n, input [7:0] v);
        midi_byte(8'h90 | ch); midi_byte(n); midi_byte(v);
    endtask
    task automatic note_off(input [7:0] ch, input [7:0] n);
        midi_byte(8'h80 | ch); midi_byte(n); midi_byte(8'h40);
    endtask

    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);

    initial begin
        #12_000_000;                           // MMCM lock + reset stretcher

        // rom1 first: the boot pushes the H8 CPU ROM to the 0x700000
        // BRAM-fill window (rom1 is not in the bitstream)
        $display("[%0t] pushing rom1 (32768 bytes)", $time);
        frame_start(8'hA5, 24'h700000);
        for (int r = 0; r < 32768; r += 2) begin
            bl_byte(rom1_img[r]); bl_byte(rom1_img[r+1]);
            #600.0;                            // pace to the bl_hi drain rate
        end
        frame_end();

        // ---- boot: no midi-pack; sel = LIVE (0x10); DONE -------------------
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        bl_byte(8'h10); bl_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);
        frame_end();

        wait (dut.boot_done);
        $display("[%0t] boot_done — LIVE mode, waiting for fw boot", $time);
        #5_000_000_000;                        // paced fw boot (~4.2 s) + margin

        // ---- the test tune over the wire -----------------------------------
        $display("[%0t] sending GS reset", $time);
        midi_byte(8'hF0); midi_byte(8'h41); midi_byte(8'h10); midi_byte(8'h42);
        midi_byte(8'h12); midi_byte(8'h40); midi_byte(8'h00); midi_byte(8'h7F);
        midi_byte(8'h00); midi_byte(8'h41); midi_byte(8'hF7);
        #300_000_000;                          // 300 ms GS-reset settle

        $display("[%0t] playing tune", $time);
        note_on(0, 8'h3C, 8'h64); #500_000_000;                 // C4
        note_off(0, 8'h3C); note_on(0, 8'h40, 8'h64); #500_000_000;  // E4
        note_off(0, 8'h40); note_on(0, 8'h43, 8'h64); #500_000_000;  // G4
        note_off(0, 8'h43); note_on(0, 8'h48, 8'h64); #500_000_000;  // C5
        note_off(0, 8'h48);
        note_on(0, 8'h3C, 8'h64); note_on(0, 8'h40, 8'h64); note_on(0, 8'h43, 8'h64);
        #2_000_000_000;                        // 2 s chord
        note_off(0, 8'h3C); note_off(0, 8'h40); note_off(0, 8'h43);
        note_on(0, 8'h30, 8'h70); #2_000_000_000;               // 2 s low C
        note_off(0, 8'h30);
        $display("[%0t] tune sent", $time);
    end

    initial begin
        wait (rec_done);
        $display("*** SC55MK1-LIVE-DONE: sc55mk1_live_10s.wav ***");
        $finish;
    end

    initial begin
        #35_000_000_000;
        $display("*** SC55MK1-LIVE-TIMEOUT *** frames=%0d", dut.u_core.cur_frames);
        $fatal(1, "timeout");
    end
endmodule
