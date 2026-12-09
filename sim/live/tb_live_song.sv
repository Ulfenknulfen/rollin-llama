// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_live_song.sv — FULL-SONG live render: a whole MIDI pack (midi_song.mem,
// written by `make song-data`) played into the sc55mk1 persona over the real
// uart_rx pin at 4.096 Mbaud, card top in LIVE mode, the whole song recorded off
// the real I2S pins as the DAC hears it (32 kHz native, the engine rate).
//
// Timing: the pack's event steps are RETIRE-count timestamps (the replayer's
// native unit; no exact wall-clock conversion exists). This tb therefore
// watches the DUT's OWN retire counter and sends each byte when its step
// comes due, the replayer's exact trigger condition, delivered over the
// physical UART pin (which adds only ~2.7 us/byte of wire latency). The tb
// starts sending once the firmware arms its receiver, after the live-mode
// turbo boot. The pack's GS reset and ~15 s settle gap come first; the
// recorder's onset trigger skips the gap.
//
// End of song: after the last event and a 4 s reverb/decay tail, the
// recorder is STOPPED and the WAV finalized at the actual length.
//
// +bytes=N gives the pack size in bytes (the Makefile passes it).
// =============================================================================

module tb_live_song;
    localparam int WAV_FRAMES = 19_200_000;   // 600 s cap @ 32 kHz (stop ends earlier)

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

    reg  rec_stop = 0;
    wire rec_done;
    rl_wav_rec #(.RATE(32_000), .FRAMES(WAV_FRAMES), .FNAME("sc55mk1_song.wav")) u_rec (
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din), .stop(rec_stop),
        .done(rec_done)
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
        uart_rx_i = 0; #(UBIT_NS);
        for (i = 0; i < 8; i++) begin
            uart_rx_i = b[i]; #(UBIT_NS);
        end
        uart_rx_i = 1; #(2.0 * UBIT_NS);
    endtask

    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);

    // the pack: records {step:u32 LE, b:u8, pad[3]}, up to 512K events
    logic [7:0] midi [0:4194303];
    initial $readmemh("midi_song.mem", midi);

    int ev, n_ev, n_bytes;
    logic [31:0] step;
    logic [7:0]  b;
    initial begin
        if (!$value$plusargs("bytes=%d", n_bytes) || n_bytes == 0) begin
            $display("FATAL: +bytes=N not given"); $fatal(1);
        end
        n_ev = n_bytes / 8;
        #12_000_000;

        // rom1 first: the boot pushes the H8 CPU ROM to the 0x700000
        // BRAM-fill window (rom1 is not in the bitstream)
        $display("[%0t] pushing rom1 (32768 bytes)", $time);
        frame_start(8'hA5, 24'h700000);
        for (int r = 0; r < 32768; r += 2) begin
            bl_byte(rom1_img[r]); bl_byte(rom1_img[r+1]);
            #600.0;                            // pace to the bl_hi drain rate
        end
        frame_end();

        // ---- boot: LIVE mode (0x10), no midi-pack --------------------------
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        bl_byte(8'h10); bl_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);
        frame_end();

        wait (dut.boot_done);
        // Live mode runs the firmware's boot delay loop unpaced (turbo) until
        // the firmware arms its receiver. Bytes sent before that are lost, so
        // wait for it; events due earlier (the GS reset) go out at once.
        wait (dut.fw_ready_sticky);
        $display("[%0t] fw ready at retire %0d — streaming %0d events retire-scheduled",
                 $time, dut.u_core.u_replay.retires, n_ev);

        // ---- retire-scheduled delivery of the whole blob -------------------
        for (ev = 0; ev < n_ev; ev++) begin
            step = {midi[ev*8+3], midi[ev*8+2], midi[ev*8+1], midi[ev*8+0]};
            b    = midi[ev*8+4];
            while (dut.u_core.u_replay.retires < step) #10_000;   // 10 us poll
            midi_byte(b);
        end
        $display("[%0t] all %0d events sent — 4 s tail", $time, n_ev);
        #4_000_000_000;
        rec_stop = 1;
    end

    // progress: once per 5 s of sim time
    initial forever begin
        #5_000_000_000;
        $display("[%0t] ev=%0d/%0d frames=%0d rec=%0d",
                 $time, ev, n_ev, dut.u_core.cur_frames, u_rec.rec);
    end

    initial begin
        wait (rec_done);
        $display("*** SC55MK1-SONG-DONE: sc55mk1_song.wav ***");
        $finish;
    end

    initial begin
        #660_000_000_000;                      // 660 s sim cap
        $display("*** SC55MK1-SONG-TIMEOUT *** ev=%0d frames=%0d",
                 ev, dut.u_core.cur_frames);
        $fatal(1, "timeout");
    end
endmodule
