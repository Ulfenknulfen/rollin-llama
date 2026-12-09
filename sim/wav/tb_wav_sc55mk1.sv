// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_wav_sc55mk1.sv — end-to-end WAV render, SC-55 persona: the suite piece in
// DEMO mode (piece 5 + demo bit -> the cycle pacer rate-locks the engine to
// the DAC), through the COMPLETE card top at the pins, 10 s recorded from the
// first non-silent frame off the real I2S pins.
//
// Boot is product-authentic: the suite midi-pack + piece-select pushed over
// the real bulk-link pins (waves + rom2 preloaded in the PSRAM image,
// exercised live by the run). No hash — the deliverable IS the WAV.
// =============================================================================

module tb_wav_sc55mk1;
    parameter int unsigned MIDI_BYTES = 0;    // set by the Makefile (-G)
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
    rl_wav_rec #(.RATE(32_000), .FRAMES(WAV_FRAMES), .FNAME("sc55mk1_suite_10s.wav")) u_rec (
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din), .stop(1'b0), .done(rec_done)
    );

    // ---- bulk-link master BFM ----------------------------------------------
    task automatic clock_nibble(input [3:0] n);
        bl_d = n;  #25.0;
        bl_clk = 1; #25.0;
        bl_clk = 0;
    endtask
    task automatic send_byte(input [7:0] b);
        clock_nibble(b[7:4]); clock_nibble(b[3:0]);
    endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0;
        send_byte(cmd);
        send_byte(addr[23:16]); send_byte(addr[15:8]); send_byte(addr[7:0]);
    endtask
    task automatic frame_end();
        #50.0; bl_cs = 1; #100.0;
    endtask

    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);

    logic [7:0] midi [0:262143];
    initial $readmemh("midi_suite.mem", midi);

    int k;
    initial begin
        if (MIDI_BYTES == 0) begin $display("FATAL: MIDI_BYTES not set"); $fatal(1); end
        #12_000_000;                           // MMCM lock + reset stretcher

        // rom1 first: the boot pushes the H8 CPU ROM to the 0x700000
        // BRAM-fill window (rom1 is not in the bitstream)
        $display("[%0t] pushing rom1 (32768 bytes)", $time);
        frame_start(8'hA5, 24'h700000);
        for (int r = 0; r < 32768; r += 2) begin
            send_byte(rom1_img[r]); send_byte(rom1_img[r+1]);
            #600.0;                            // pace to the bl_hi drain rate
        end
        frame_end();

        $display("[%0t] pushing %0d suite midi bytes", $time, MIDI_BYTES);
        frame_start(8'hA5, 24'h214000);        // piece 5 midi-pack slot
        for (k = 0; k < MIDI_BYTES; k += 2) begin
            send_byte(midi[k]);
            send_byte((k + 1 < MIDI_BYTES) ? midi[k+1] : 8'h00);
            #600.0;
        end
        frame_end();
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)        // piece 5 + demo bit = 0x0D
        send_byte(8'h0D); send_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);
        frame_end();

        wait (dut.boot_done);
        $display("[%0t] boot_done — suite demo starts", $time);

        fork
            begin : progress
                forever begin
                    #1_000_000_000;
                    $display("[%0t] frames=%0d arstate=%0d piece=%0d inj=%0d y_l=%0d y_r=%0d",
                             $time, dut.u_core.cur_frames, dut.u_core.arstate,
                             dut.u_core.piece, dut.u_core.injected,
                             $signed(dut.y_l), $signed(dut.y_r));
                end
            end
            wait (rec_done);
        join_any
        disable progress;
        $display("*** SC55MK1-WAV-DONE: sc55mk1_suite_10s.wav ***");
        $finish;
    end

    // +dumpsdram: capture the model contents shortly after boot for host-side
    // push-integrity diffing, then stop (diagnostic mode).
    initial if ($test$plusargs("dumpsdram")) begin
        wait (dut.boot_done);
        #500_000_000;
        $display("bulk err=%0d wr=%0d", dut.u_bulk.err_cnt, dut.u_bulk.wr_cnt);
        begin
            int fd; fd = $fopen("psram_dump.mem", "w");            // one 32-bit word per line, as before
            for (int w = 0; w < 2097152; w++) $fdisplay(fd, "%08x", ps_word(w));
            $fclose(fd);
        end
        $display("*** PSRAM-DUMPED ***");
        $finish;
    end

    initial begin
        #45_000_000_000;                       // 45 s cap: ~10 s GS-settle lead-in + 10 s recording
        $display("*** SC55MK1-WAV-TIMEOUT *** frames=%0d rolling? see log",
                 dut.u_core.cur_frames);
        $fatal(1, "timeout");
    end
endmodule
