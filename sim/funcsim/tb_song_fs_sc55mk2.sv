// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_song_fs_sc55mk2.sv — a MIDI file through the SHIPPING sc55mk2 netlist.
// =============================================================================
// As close to the silicon as a zero-delay gate simulation gets:
//   - dut = sc55mk2_card_funcsim.v, the placed-and-routed shipping build's own
//     netlist (no generic overrides: RD_LAT 3, 100 ms telemetry, real tPU wait)
//   - two behavioural APS6404L behind the routed design's PAD DELAYS
//     (rl_sim_psram_pads; +dout/+din pick the corner), full datasheet output
//     window (tACLK 5.5 / tKOH 1.5), protocol/timing checkers live
//   - boot as the RP2040 does it: rom1 + rom_sm over the bulk link, LIVE mode;
//     +rompush also sends the whole wave/rom2 image over the link (350 ns
//     per halfword, or +pushgap=0 for gapless 200 ns) and verifies it in the chips
//     (default: the image is preloaded — the push is ~0.6 s of sim time)
//   - after boot the firmware's Master Tune DT1 and ready probe, then the song as MIDI bytes on
//     the uart_rx pin at 4.096 Mbaud, at the SMF's wall-clock times (the pack's
//     steps are 5000/3 per ms; build it with --no-gs-reset)
//   - audio is decoded off the I2S pins into a WAV (33,103 Hz), flushed per frame
// The same testbench compiles against the RTL (make song-mk2-rtl): identical
// stimulus, so the netlist's WAV can be compared sample for sample.
// =============================================================================
module tb_song_fs_sc55mk2;
    parameter string       WAV_NAME   = "song_fs_sc55mk2.wav";   // -G: one file per build
    // run-time: +midi=<pack.mem> +midi_bytes=<N> [+tail_ms=<N>] [+dout= +din=] [+rompush]
    int unsigned MIDI_BYTES = 0;
    int          TAIL_MS    = 1000;             // decay after the last event
    string       midi_file  = "midi_song.mem";
    localparam int PAYB = 40;

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;
    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;
    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire i2s_bck, i2s_lrck, i2s_din;

    rl_top_sc55mk2 dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    bit rompush = 0;
    int psbase = 0;                            // +psbase=<n>: PSRAM base register, 64 K-halfword units (resident map)
    real a_dout = 2.69, a_din = 1.04;          // slow corner unless told otherwise
    rl_sim_psram_pads #(.HALF(0), .INIT_FILE("sdram_mk2.mem"), .T_ACLK(5.5)) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.HALF(1), .INIT_FILE("sdram_mk2.mem"), .T_ACLK(5.5)) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    logic [31:0] img [0:2097151];              // the same image, for the push + verify
    int img_top = 0;
    initial begin
        rompush = $test$plusargs("rompush");
        void'($value$plusargs("psbase=%d", psbase));
        void'($value$plusargs("dout=%f", a_dout));
        void'($value$plusargs("din=%f",  a_din));
        u_ps0.d_out = a_dout; u_ps1.d_out = a_dout; u_ps0.d_in = a_din; u_ps1.d_in = a_din;
        for (int i = 0; i < 2097152; i++) img[i] = 32'h0;
        $readmemh("sdram_mk2.mem", img);
        for (int i = 0; i < 2097152; i++) if (img[i] != 32'h0) img_top = i + 1;
        if (rompush) begin                       // start from blank chips
            #1;
            for (int i = 0; i < 2 * img_top; i++) begin u_ps0.chip.mem[i] = 8'h00; u_ps1.chip.mem[i] = 8'h00; end
        end
    end
    function automatic [31:0] ps_word(input int w);   // physical word index
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction
    // with a base, the image must land base x 0x8000 words up — and the core
    // must then play from there (the WAV is the proof)
    function automatic int pw(input int w); return (w + psbase * 32'h8000) % 32'h400000; endfunction

    reg  rec_stop = 0;
    wire rec_done;
    rl_wav_rec #(.RATE(33_103), .FRAMES(4_000_000), .FNAME(WAV_NAME)) u_rec (
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din), .stop(rec_stop), .done(rec_done));

    int errors = 0;

    task automatic clock_nibble(input [3:0] n);
        bl_d = n;  #25.0;
        bl_clk = 1; #25.0;
        bl_clk = 0;
    endtask
    task automatic send_byte(input [7:0] b);
        clock_nibble(b[7:4]);
        clock_nibble(b[3:0]);
    endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0;
        send_byte(cmd);
        send_byte(addr[23:16]); send_byte(addr[15:8]); send_byte(addr[7:0]);
    endtask
    task automatic frame_end();
        #50.0; bl_cs = 1; #100.0;
    endtask

    // service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)

    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;

    // Free-running receiver: a real UART never stops listening, so it keeps
    // byte alignment on a busy line (audio packets stream continuously).
    // recv_byte pops its queue; hunting for a start edge on demand would land
    // mid-byte and never realign.
    logic [7:0] urx_q [$];
    initial begin : urx_proc
        logic [7:0] b; int i;
        forever begin
            @(negedge uart_tx_o);
            #(UBIT_NS / 2.0);
            if (uart_tx_o !== 1'b0) continue;
            for (i = 0; i < 8; i++) begin #(UBIT_NS); b[i] = uart_tx_o; end
            #(UBIT_NS);
            if (uart_tx_o === 1'b1) urx_q.push_back(b);   // framing error: drop
        end
    end
    task automatic recv_byte(output [7:0] b, output bit ok);
        while (urx_q.size() == 0) #(UBIT_NS);
        b = urx_q.pop_front(); ok = 1;
    endtask
    function automatic logic [15:0] ucrc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        ucrc16 = x;
    endfunction
    // Re-align the byte stream on a CRC-good audio packet: a unit that fails
    // its CRC is rescanned from its second byte, so a false sync inside
    // packet data cannot skip a real boundary.
    task automatic uart_align();
        logic [7:0] b, pk [0:136], tmp [$]; bit bok; int n, k; logic [15:0] c;
        forever begin
            recv_byte(b, bok);
            if (b != 8'hA6 && b != 8'hA7) continue;
            n = (b == 8'hA6) ? 137 : 31;
            pk[0] = b; c = ucrc16(16'hFFFF, b);
            for (k = 1; k < n; k++) begin
                recv_byte(pk[k], bok);
                if (k < n - 2) c = ucrc16(c, pk[k]);
            end
            if ({pk[n-1], pk[n-2]} == c) return;
            tmp.delete();
            for (k = 1; k < n; k++) tmp.push_back(pk[k]);
            urx_q = {tmp, urx_q};
        end
    endtask
    task automatic recv_frame(output [7:0] fr [$], output bit ok);
        int k; logic [7:0] b; bit bok; logic [7:0] sum;
        fr.delete(); sum = 0; ok = 1;
        // LIVE state wanted: drop the receiver's backlog, then re-align on a
        // CRC-good audio packet (the cut may land mid-unit), then hunt for
        // the next telemetry frame, skipping the audio-capture packets
        // (0xA6 = 137 B, 0xA7 = 31 B) rl_uart interleaves with it.
        urx_q.delete();
        uart_align();
        recv_byte(b, bok);
        while (b == 8'hA6 || b == 8'hA7) begin
            repeat ((b == 8'hA6) ? 136 : 30) recv_byte(b, bok);
            recv_byte(b, bok);
        end
        if (!bok) ok = 0;
        fr.push_back(b); sum += b;
        for (k = 1; k < PAYB + 3; k++) begin
            recv_byte(b, bok);
            if (!bok) ok = 0;
            fr.push_back(b); sum += b;
        end
        if (fr[0] !== 8'hA5) ok = 0;
        if (sum !== 8'd0)    ok = 0;
    endtask


    // "voiced" as the firmware defines it: the DAC-bound stream carries a non-zero
    // sample. u_rec decodes every I2S frame whether or not it is recording yet.
    wire i2s_nz = u_rec.have_prev && (u_rec.prev_l != 16'sd0 || u_rec.prev_r != 16'sd0);
    int  n_probe = 0;

    // MIDI byte on the uart_rx pin, 4.096 Mbaud 8N1
    task automatic midi_byte(input [7:0] b);
        uart_rx_i = 0; #(UBIT_NS);
        for (int i = 0; i < 8; i++) begin uart_rx_i = b[i]; #(UBIT_NS); end
        uart_rx_i = 1; #(UBIT_NS);
    endtask
    // halfword push at the firmware's pacing: 200 ns of nibbles + a gap
    // (+pushgap=<ns>; 150 = the shipping gap 6, 0 = the link's gapless maximum)
    real push_gap_ns = 150.0;
    initial void'($value$plusargs("pushgap=%f", push_gap_ns));
    task automatic push_hw(input [15:0] h);
        send_byte(h[7:0]); send_byte(h[15:8]); #(push_gap_ns);
    endtask

    logic [7:0] midi [0:262143];
    initial begin
        void'($value$plusargs("midi=%s", midi_file));
        void'($value$plusargs("midi_bytes=%d", MIDI_BYTES));
        void'($value$plusargs("tail_ms=%d", TAIL_MS));
        $readmemh(midi_file, midi);
    end
    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1_mk2.hex", rom1_img);
    logic [31:0] romsm_img [0:1023];
    initial $readmemh("rom_sm.mem", romsm_img);

    logic [7:0] fr [$];
    bit fok;
    int k, ev, n_ev, bad;
    realtime t0, due;
    logic [31:0] step;
    task automatic show_telem(input string tag);
        string hex;
        recv_frame(fr, fok);
        hex = "";
        for (k = 2; k < 42 && k < fr.size(); k++) hex = {hex, $sformatf("%02x ", fr[k])};
        $display("[%0t] telemetry %s ok=%0d: %s", $time, tag, fok, hex);
    endtask

    initial begin
        #12_000_000;                            // MMCM lock + reset stretcher
        if (MIDI_BYTES == 0) begin $display("FATAL: +midi_bytes not set"); $finish; end
        n_ev = MIDI_BYTES / 8;
        $display("[%0t] boot: corner dout=%0.2f din=%0.2f rompush=%0d (gap %0.0f ns) image words=%0d", $time, a_dout, a_din, rompush, push_gap_ns, img_top);
        if (rompush) begin
            if (psbase != 0) begin                // the firmware's base-register write, first
                frame_start(8'hA5, 24'hFFFF02);
                push_hw(16'(psbase));
                frame_end();
                $display("[%0t] psram base register = 0x%02x (image lands at word 0x%06x)", $time, psbase, pw(0));
            end
            frame_start(8'hA5, 24'h000000);
            for (k = 0; k < img_top; k++) begin push_hw(img[k][15:0]); push_hw(img[k][31:16]); end
            frame_end();
            #100_000;
            bad = 0;
            for (k = 0; k < img_top; k++) if (ps_word(pw(k)) !== img[k]) begin
                if (bad < 5) $display("PUSHMISMATCH word %06x got=%08x want=%08x", k, ps_word(pw(k)), img[k]);
                bad++;
            end
            if (psbase != 0 && ps_word(0) === img[0] && img[0] != 32'h0) begin
                $display("PUSHMISMATCH: image also at word 0 — the base was not applied"); bad++;
            end
            $display("[%0t] rom push: %0d words over the link, %0d mismatches in the chips", $time, img_top, bad);
            errors += (bad != 0);
        end
        frame_start(8'hA5, 24'h700000);          // rom1 -> BRAM fill
        for (k = 0; k < 32768; k += 2) begin send_byte(rom1_img[k]); send_byte(rom1_img[k+1]); #150.0; end
        frame_end();
        frame_start(8'hA5, 24'h710000);          // rom_sm -> BRAM fill
        for (k = 0; k < 1024; k++) begin
            send_byte(romsm_img[k][7:0]);   send_byte(romsm_img[k][15:8]);  #150.0;
            send_byte(romsm_img[k][23:16]); send_byte(romsm_img[k][31:24]); #150.0;
        end
        frame_end();
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte(8'h10); send_byte(8'h00);     // LIVE mode
        frame_end();
        frame_start(8'h5A, 24'h0);              // DONE
        frame_end();

        // What the firmware does after a LIVE mk2 boot (core/persona.c): the core's
        // SRAM sweep leaves Master Tune zeroed (a semitone flat), and a full GS
        // Reset would cost ~4.65 s during which the SM drops every note — so it
        // sends this Master Tune DT1 instead. The pack must NOT carry a GS reset.
        #200_000_000;                           // mk2 is up in ~45 ms
        begin
            static logic [7:0] dt1 [0:13] = '{8'hF0, 8'h41, 8'h10, 8'h42, 8'h12, 8'h40, 8'h00, 8'h00,
                                              8'h00, 8'h04, 8'h00, 8'h00, 8'h3C, 8'hF7};
            for (k = 0; k < 14; k++) midi_byte(dt1[k]);
        end
        // ...then the firmware's READY PROBE: reverb send off, a probe note every
        // 100 ms until the DAC-bound audio goes non-zero (here: a non-zero frame on
        // the I2S pins), kill it (note off, All Sound Off, All Notes Off), restore
        // the reverb send, and hold MIDI until 150 ms of digital silence (1.5 s cap).
        // Notes sent before the SM voices are DROPPED — without this the song
        // loses its first bars. (On the card the DAC is muted meanwhile; the WAV
        // here carries the probe blip.)
        begin
            realtime tp, tq, tk;
            midi_byte(8'hB0); midi_byte(8'd91); midi_byte(8'd0);
            tp = $realtime - 100_000_000.0; tk = $realtime;
            while (!i2s_nz && $realtime - tk < 10_000_000_000.0) begin
                if ($realtime - tp >= 100_000_000.0) begin
                    midi_byte(8'h90); midi_byte(8'h3C); midi_byte(8'h40);
                    tp = $realtime; n_probe++;
                end
                #1_000_000;
            end
            $display("[%0t] probe voiced after %0d probe note(s)", $time, n_probe); $fflush();
            midi_byte(8'h80); midi_byte(8'h3C); midi_byte(8'h00);
            midi_byte(8'hB0); midi_byte(8'd120); midi_byte(8'd0);
            midi_byte(8'hB0); midi_byte(8'd123); midi_byte(8'd0);
            midi_byte(8'hB0); midi_byte(8'd91); midi_byte(8'd40);
            tk = $realtime; tq = $realtime;
            while ($realtime - tq < 150_000_000.0 && $realtime - tk < 1_500_000_000.0) begin
                if (i2s_nz) tq = $realtime;
                #1_000_000;
            end
            $display("[%0t] silence after the kill: %0.0f ms", $time, ($realtime - tk) / 1.0e6); $fflush();
        end
        t0 = $realtime;                         // song time 0 (the pack adds its own 300 ms offset)
        $display("[%0t] booted, Master Tune sent; %0d MIDI events follow on the UART pin", $time, n_ev);
        $fflush();
        for (ev = 0; ev < n_ev; ev++) begin
            step = {midi[ev*8+3], midi[ev*8+2], midi[ev*8+1], midi[ev*8+0]};
            due  = t0 + real'(step) * 600.0;    // 5000/3 steps per ms -> 600 ns per step
            if ($realtime < due) #(due - $realtime);
            midi_byte(midi[ev*8+4]);
        end
        $display("[%0t] all events sent; %0d ms tail", $time, TAIL_MS);
        #(TAIL_MS * 1_000_000.0);
        rec_stop = 1;
        show_telem("at end");
        if (u_ps0.chip.errors + u_ps1.chip.errors != 0) begin
            $display("FAIL: PSRAM model protocol/timing errors: %0d / %0d", u_ps0.chip.errors, u_ps1.chip.errors);
            errors++;
        end
        $display("psram: chip0 reads %0d writes %0d, chip1 reads %0d writes %0d, resets %0d",
                 u_ps0.chip.reads, u_ps0.chip.writes, u_ps1.chip.reads, u_ps1.chip.writes,
                 u_ps0.chip.reset_count + u_ps1.chip.reset_count);
        #1000;
        if (errors == 0) $display("*** SC55MK2-SONG-FUNCSIM-DONE: %0d frames recorded ***", u_rec.rec);
        else             $display("*** SC55MK2-SONG-FUNCSIM-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    initial forever begin                       // progress (flushed: the log is usually a file)
        #50_000_000;
        $display("[%0t] ev=%0d/%0d rec=%0d psram reads=%0d errs=%0d", $time, ev, n_ev, u_rec.rec,
                 u_ps0.chip.reads, u_ps0.chip.errors + u_ps1.chip.errors);
        $fflush();
    end
endmodule
