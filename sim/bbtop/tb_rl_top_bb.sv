// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_top_bb.sv: card-top gate, BB_BTS / BB_Beep / OPL3 personas (rl_top_bb).
//
// rl_top_bb at the pins. The bulk BFM pushes a few halfwords through the
// PSRAM write path (the cold-fill path every top must carry), writes the
// select register (+mode=1 BB_Beep, 0 BB_BTS, 2 OPL3, 4 FB01 with the test
// program of sim/fb01/mktestrom.py in its ROM) and sends DONE. After
// boot_done a short MIDI phrase goes in over the service UART pins at the
// RP2040's pacing (325 us per byte, 4.096 Mbaud), as the firmware's MIDI
// drain sends it. In OPL3 mode the RP2040 sends register writes over the
// bulk link instead: the phrase is a few OPL3 notes as the GM driver
// (fw/rp2040/core/opl3_ctl.c) would write them, and the MIDI phrase still
// goes over the UART to check that bb_core ignores it.
//
// Checks: the core comes up ready (telemetry [37] = 0x03, fmt 0x70, the mode
// echoed in [1], no bulk errors); every MIDI byte reached the MCUs (OPL3:
// every register write reached the chip, and bb_core took no MIDI); the
// output is not silent once the notes play; the FIFO pops the frames in the
// order they were written; the I2S pins carry the DAC words. Prints a
// 64-bit FNV-1a hash of the first NFR frames after boot_done (+expect=<hex>
// checks it). +raw=<file> writes those frames as s16le stereo at 48 kHz.
// =============================================================================
module tb_rl_top_bb #(
    parameter int NFR = 4800
);
    localparam int PAYB = 40;
    logic clk24m = 0; always #20.345 clk24m = ~clk24m;
    logic bl_clk = 0, bl_cs = 1; logic [3:0] bl_d = 0;
    logic uart_rx_i = 1; wire uart_tx_o;
    wire [1:0] ps_clk, ps_ce_n; wire [3:0] ps0_sio, ps1_sio; wire i2s_bck, i2s_lrck, i2s_din;
    rl_top_bb #(.TELEM_PERIOD_CLKS(73_728), .PS_INIT_WAIT(200), .READY_CYC(16000),
                .FW_MEM("bb_fw.mem"), .FIR_MEM("bb_fir.mem")) dut (
        .clk24m(clk24m), .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0)) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1)) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));

    int errors = 0;
    // ---- bulk-link master BFM ----------------------------------------------------
    task automatic clock_nibble(input [3:0] n); bl_d = n; #25.0; bl_clk = 1; #25.0; bl_clk = 0; endtask
    task automatic send_byte(input [7:0] b); clock_nibble(b[7:4]); clock_nibble(b[3:0]); endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0; send_byte(cmd); send_byte(addr[23:16]); send_byte(addr[15:8]); send_byte(addr[7:0]);
    endtask
    task automatic frame_end(); #50.0; bl_cs = 1; #100.0; endtask
    task automatic push_hw(input [23:0] addr, input [15:0] d);
        frame_start(8'hA5, addr); send_byte(d[7:0]); send_byte(d[15:8]); frame_end();
    endtask
    // ---- service UART: MIDI out to the card, telemetry in -------------------------
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    task automatic uart_send(input [7:0] b);
        int i;
        uart_rx_i = 0; #(UBIT_NS);
        for (i = 0; i < 8; i++) begin uart_rx_i = b[i]; #(UBIT_NS); end
        uart_rx_i = 1; #(UBIT_NS);
    endtask
    logic [7:0] urx_q [$];
    initial begin : urx_proc
        logic [7:0] b; int i;
        forever begin
            @(negedge uart_tx_o); #(UBIT_NS / 2.0);
            if (uart_tx_o !== 1'b0) continue;
            for (i = 0; i < 8; i++) begin #(UBIT_NS); b[i] = uart_tx_o; end
            #(UBIT_NS); if (uart_tx_o === 1'b1) urx_q.push_back(b);
        end
    end
    task automatic recv_byte(output [7:0] b); while (urx_q.size() == 0) #(UBIT_NS); b = urx_q.pop_front(); endtask
    function automatic logic [15:0] ucrc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        ucrc16 = x;
    endfunction
    task automatic uart_align();
        logic [7:0] b, pk [0:136], tmp [$]; int n, k; logic [15:0] c;
        forever begin
            recv_byte(b);
            if (b != 8'hA6 && b != 8'hA7) continue;
            n = (b == 8'hA6) ? 137 : 31; pk[0] = b; c = ucrc16(16'hFFFF, b);
            for (k = 1; k < n; k++) begin recv_byte(pk[k]); if (k < n - 2) c = ucrc16(c, pk[k]); end
            if ({pk[n-1], pk[n-2]} == c) return;
            tmp.delete(); for (k = 1; k < n; k++) tmp.push_back(pk[k]); urx_q = {tmp, urx_q};
        end
    endtask
    task automatic recv_frame(output [7:0] fr [$], output bit ok);
        int k; logic [7:0] b, sum;
        fr.delete(); sum = 0; ok = 1; urx_q.delete(); uart_align(); recv_byte(b);
        while (b == 8'hA6 || b == 8'hA7) begin repeat ((b == 8'hA6) ? 136 : 30) recv_byte(b); recv_byte(b); end
        fr.push_back(b); sum += b;
        for (k = 1; k < PAYB + 3; k++) begin recv_byte(b); fr.push_back(b); sum += b; end
        if (fr[0] !== 8'hA5 || sum !== 8'd0) ok = 0;
    endtask
    logic [15:0] fb_rom [0:16383]; int fb_bad = 0;
    int disp_pk = 0; always @(posedge dut.clk_sys) if (dut.dsp_ready && dut.dsp_byte == 8'hA9 && dut.u_disp.idx == 0) disp_pk++;
    // the battery: RAM dump packets as they leave for rl_uart (0xAA, 69 bytes)
    byte unsigned dmp_pk [$]; byte unsigned dmp_mem [0:16383]; int dmp_ok = 0, dmp_bad = 0;
    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        return x;
    endfunction
    always @(posedge dut.clk_sys) if (dut.dmp_ready) begin
        dmp_pk.push_back(dut.dmp_byte);
        if (dmp_pk.size() == 69) begin
            logic [15:0] c; c = 16'hFFFF;
            for (int i = 0; i < 67; i++) c = crc16(c, dmp_pk[i]);
            if (dmp_pk[0] == 8'hAA && c == {dmp_pk[68], dmp_pk[67]}) begin
                for (int i = 0; i < 64; i++) dmp_mem[dmp_pk[2] * 64 + i] = dmp_pk[3 + i];
                dmp_ok++;
            end else dmp_bad++;
            dmp_pk.delete();
        end
    end
    // ---- the core's output -----------------------------------------------------------
    wire clk_sys = dut.clk_sys;
    int nfr = NFR, nout = 0, nz = 0, peak = 0, raw_fd = 0;
    longint unsigned h = 64'hcbf29ce484222325;
    function automatic longint unsigned fnv_byte(input longint unsigned x, input logic [7:0] b);
        fnv_byte = (x ^ {56'd0, b}) * 64'h00000100000001b3;
    endfunction
    always @(posedge clk_sys) begin
        if (dut.boot_done && dut.aud_tick && nout < nfr) begin
            h = fnv_byte(h, dut.aud_l[7:0]); h = fnv_byte(h, dut.aud_l[15:8]);
            h = fnv_byte(h, dut.aud_r[7:0]); h = fnv_byte(h, dut.aud_r[15:8]);
            if (nout >= nfr / 2 && (dut.aud_l != 0 || dut.aud_r != 0)) nz++;
            if ($signed(dut.aud_l) > peak) peak = $signed(dut.aud_l);
            if (-$signed(dut.aud_l) > peak) peak = -$signed(dut.aud_l);
            if (raw_fd != 0) $fwrite(raw_fd, "%c%c%c%c", dut.aud_l[7:0], dut.aud_l[15:8], dut.aud_r[7:0], dut.aud_r[15:8]);
            nout++;
        end
    end
    logic [31:0] fifo_seq [$], dac_q [$], dec_q [$]; int pop_errs = 0, i2s_checked = 0, i2s_errs = 0;
    // OPL3: the chip makes one frame per DAC frame, a frame ahead: once the
    // DAC has popped its first frame it must never find the FIFO empty, and
    // the chip must finish each frame well inside the 512 audio clocks.
    int zw = 0; always @(posedge dut.clk_sys) if (dut.u_fb01.wr && !dut.u_fb01.mreq_n && dut.u_fb01.a[15]) zw++;
    int underruns = 0, opl_cyc = 0, opl_cyc_max = 0; bit popped = 0;
    always @(posedge dut.clk_mclk) begin
        if (dut.frame_tick && (dut.opl_mode || dut.fb_mode)) begin
            if (popped && dut.fifo_empty) underruns++;
            if (!dut.fifo_empty) popped = 1;
        end
        if (dut.u_opl3.sample_clk_en) opl_cyc = 0; else opl_cyc++;
        if (dut.u_opl3.s_valid && opl_cyc > opl_cyc_max) opl_cyc_max = opl_cyc;
    end
    always @(posedge clk_sys) if (dut.aud_tick && !dut.fifo_full) fifo_seq.push_back({dut.aud_l, dut.aud_r});
    always @(posedge dut.clk_mclk) begin
        if (dut.frame_tick && !dut.fifo_empty) begin
            if (fifo_seq.size() == 0 || dut.fifo_q !== fifo_seq[0]) begin pop_errs++; if (pop_errs <= 4) $display("  FIFO pop %08x != written %08x", dut.fifo_q, fifo_seq.size() ? fifo_seq[0] : 32'hxxxxxxxx); end
            else void'(fifo_seq.pop_front());
        end
        if (dut.frame_tick) dac_q.push_back({dut.dac_l[31:16], dut.dac_r[31:16]});
    end
    logic [31:0] wl, wr; int bit_n = 0; logic lr_q = 0;
    always @(posedge i2s_bck) begin
        if (i2s_lrck != lr_q) begin
            lr_q = i2s_lrck; bit_n = 0;
            if (i2s_lrck == 1'b0) dec_q.push_back({wl[30:15], wr[30:15]});
        end else bit_n++;
        if (bit_n >= 1 && bit_n <= 32) begin
            if (i2s_lrck) wr = {wr[30:0], i2s_din}; else wl = {wl[30:0], i2s_din};
        end
    end
    task automatic check_i2s();
        int a = -1, b = -1, k;
        for (k = 0; k < dac_q.size(); k++) if (dac_q[k] != 32'd0) begin a = k; break; end
        for (k = 0; k < dec_q.size(); k++) if (dec_q[k] != 32'd0) begin b = k; break; end
        if (a < 0 || b < 0) begin $display("FAIL: no non-zero frame on the DAC/I2S side"); errors++; return; end
        for (k = 0; a + k < dac_q.size() && b + k < dec_q.size(); k++) begin
            i2s_checked++;
            if (dac_q[a + k] !== dec_q[b + k]) begin i2s_errs++; if (i2s_errs <= 4) $display("  I2S frame %0d: pins %08x != dac word %08x", k, dec_q[b + k], dac_q[a + k]); end
        end
    endtask
    // ---- stimulus ----------------------------------------------------------------------
    // A phrase: program 0 on ch 1, a C major chord, a bass note on ch 2 (program 33),
    // a kick and a snare on ch 10, a pitch-bent note. 325 us per byte, as the RP2040 sends.
    byte unsigned phrase [] = '{8'hC0, 8'd0, 8'hB0, 8'd7, 8'd110,
                                8'h90, 8'd60, 8'd100, 8'h90, 8'd64, 8'd100, 8'h90, 8'd67, 8'd100,
                                8'hC1, 8'd33, 8'h91, 8'd36, 8'd120,
                                8'h99, 8'd36, 8'd110, 8'h99, 8'd38, 8'd110,
                                8'h92, 8'd72, 8'd110, 8'hE2, 8'h00, 8'h50};
    // OPL3: OPL3 mode on (0x105), then three 2-op notes: channels 0, 1 (bank 0)
    // and 9 (bank 1, channel 0), each a sine pair with some feedback, both
    // outputs, keyed on with F-numbers for 48 kHz.
    typedef struct { bit bank; byte unsigned a, d; } oplw_t;
    oplw_t opl_phrase [$];
    task automatic opl_w(input bit bank, input byte unsigned a, input byte unsigned d);
        oplw_t w; w.bank = bank; w.a = a; w.d = d; opl_phrase.push_back(w);
    endtask
    task automatic opl_note(input bit bank, input int ch, input int fnum, input int blk);
        int m; m = (ch % 3) + 8 * (ch / 3);                  // modulator slot; carrier m + 3
        opl_w(bank, 8'h20 + m, 8'h21); opl_w(bank, 8'h23 + m, 8'h21);
        opl_w(bank, 8'h40 + m, 8'h1C); opl_w(bank, 8'h43 + m, 8'h00);
        opl_w(bank, 8'h60 + m, 8'hF2); opl_w(bank, 8'h63 + m, 8'hF2);
        opl_w(bank, 8'h80 + m, 8'h24); opl_w(bank, 8'h83 + m, 8'h24);
        opl_w(bank, 8'hC0 + ch, 8'h3A);                     // both outputs, feedback 5, FM
        opl_w(bank, 8'hA0 + ch, fnum[7:0]);
        opl_w(bank, 8'hB0 + ch, 8'h20 | (blk << 2) | fnum[9:8]);
    endtask
    int i, tries, mode = 1; logic [7:0] fr [$]; bit fok; string raw_name; longint unsigned expect_h = 0; bit have_expect;
    initial begin
        void'($value$plusargs("nfr=%d", nfr));
        void'($value$plusargs("mode=%d", mode));
        have_expect = $value$plusargs("expect=%h", expect_h);
        if ($value$plusargs("raw=%s", raw_name)) raw_fd = $fopen(raw_name, "wb");
        #12_000_000;                                        // MMCM lock + reset stretch
        frame_start(8'hA5, 24'h000100);                      // the PSRAM write path (a cold fill's)
        for (i = 0; i < 16; i++) begin send_byte(i[7:0]); send_byte(8'hA0); #600.0; end
        frame_end();
        if (mode == 4) begin                                // the FB-01's ROM, in 1 KB frames as persona.c sends it
            $readmemh("testrom.mem", fb_rom);
            for (i = 0; i < 16384; i += 512) begin
                frame_start(8'hA5, 24'h700000 + i);
                for (int k = 0; k < 512; k++) begin send_byte(fb_rom[i + k][7:0]); send_byte(fb_rom[i + k][15:8]); end
                frame_end(); #2000.0;
            end
            for (i = 0; i < 16384; i++) if (dut.u_fb01.rom[i] !== fb_rom[i]) fb_bad++;
            $display("FB-01 ROM over the bulk link: %0d of 16384 halfwords wrong", fb_bad);
            if (fb_bad != 0) errors++;
            // the battery: a pattern into 1 KB of the RAM below the test program's stack
            frame_start(8'hA5, 24'h705800);
            for (int k = 0; k < 512; k++) begin send_byte(8'(k * 7 + 1)); send_byte(8'(k * 13 + 5)); end
            frame_end(); #2000.0;
            fb_bad = 0;
            for (int k = 0; k < 512; k++) if (dut.u_fb01.ram[16'h3000 + 2 * k] !== 8'(k * 7 + 1) || dut.u_fb01.ram[16'h3000 + 2 * k + 1] !== 8'(k * 13 + 5)) fb_bad++;
            $display("FB-01 battery RAM over the bulk link: %0d of 512 halfwords wrong", fb_bad);
            if (fb_bad != 0) errors++;
        end
        push_hw(24'hFFFF06, mode[15:0]);                    // select register: the mode jumper
        frame_start(8'h5A, 24'h0); frame_end();
        wait (dut.boot_done);
        $display("[%0t] boot_done, mode %0d (%s)", $time, mode, mode == 4 ? "FB01" : mode == 2 ? "OPL3" : mode ? "BB_Beep" : "BB_BTS");
        wait (dut.ready);
        $display("[%0t] ready", $time);
        if (mode == 2) begin
            opl_w(1, 8'h05, 8'h01); opl_w(1, 8'h04, 8'h00);
            opl_note(0, 0, 357, 4);                          // C4: 357 x 48 kHz x 2^4 / 2^20 = 261.5 Hz
            opl_note(0, 1, 450, 4);                          // E4 (329.6 Hz)
            opl_note(1, 0, 535, 4);                          // G4 (391.9 Hz), bank 1
            foreach (opl_phrase[k]) push_hw(24'h800000 | {15'd0, opl_phrase[k].bank, opl_phrase[k].a}, {8'h00, opl_phrase[k].d});
        end
        if (mode == 4) begin                                // two notes; the count starts with them
            #1_000_000; phrase = '{8'h90, 8'd60, 8'd100, 8'h90, 8'd67, 8'd100, 8'hF8, 8'hB0, 8'd7, 8'd90};
            nout = 0; nz = 0; h = 64'hcbf29ce484222325;
        end
        foreach (phrase[k]) begin uart_send(phrase[k]); #(325_000.0 - 10 * UBIT_NS); end
        wait (nout >= nfr);
        if (raw_fd != 0) $fclose(raw_fd);
        for (tries = 0; tries < 8; tries++) begin recv_frame(fr, fok); if (fok) break; end
        if (!fok) begin $display("FAIL: no telemetry frame"); errors++; end
        else begin
            $display("telemetry: fmt=%02x mode=%0d ready=%0d drops=%0d frames=%0d midi=%0d t=%0d bulk_err=%0d [37]=%02x",
                     fr[2], fr[3], fr[4], fr[5], {fr[10], fr[9], fr[8], fr[7]}, {fr[20], fr[19]},
                     {fr[24], fr[23], fr[22], fr[21]}, fr[2+33], fr[2+37]);
            if (fr[2] !== 8'h70) begin $display("FAIL: fmt %02x", fr[2]); errors++; end
            if (fr[3] !== mode[7:0]) begin $display("FAIL: mode %0d", fr[3]); errors++; end
            if (fr[2+33] !== 8'd0) begin $display("FAIL: bulk err_cnt %0d", fr[2+33]); errors++; end
            if (fr[2+37] !== 8'h03) begin $display("FAIL: [37] %02x", fr[2+37]); errors++; end
            if (mode != 2 && {fr[20], fr[19]} != 16'(phrase.size())) begin $display("FAIL: %0d MIDI bytes taken of %0d", {fr[20], fr[19]}, phrase.size()); errors++; end
            if (mode == 2 && {fr[20], fr[19]} != 16'(opl_phrase.size())) begin $display("FAIL: %0d OPL3 writes taken of %0d", {fr[20], fr[19]}, opl_phrase.size()); errors++; end
            if (mode == 2 && dut.bb_midi != 16'd0) begin $display("FAIL: bb_core took %0d MIDI bytes in OPL3 mode", dut.bb_midi); errors++; end
            if (mode == 4 && dut.bb_midi != 16'd0) begin $display("FAIL: bb_core took MIDI in FB01 mode"); errors++; end
            if (mode == 4 && disp_pk == 0) begin $display("FAIL: no display packet"); errors++; end
            if (fr[5] !== 8'd0) begin $display("FAIL: %0d MIDI bytes dropped", fr[5]); errors++; end
        end
        #2_000_000;
        check_i2s();
        $display("frames %0d: %0d non-zero in the second half, peak %0d; FIFO pop errors %0d; I2S frames checked %0d, errors %0d",
                 nout, nz, peak, pop_errs, i2s_checked, i2s_errs);
        $display("BB_HASH %016x over %0d frames", h, nout);
        if (nz < nfr / 4) begin $display("FAIL: the output is mostly silent"); errors++; end
        if (pop_errs != 0) begin $display("FAIL: FIFO pops differ from the written frames"); errors++; end
        if (i2s_errs != 0 || i2s_checked < nfr / 2) begin $display("FAIL: I2S (%0d errors, %0d checked)", i2s_errs, i2s_checked); errors++; end
        if (mode == 2) begin
            $display("OPL3: a frame takes %0d audio clocks of 512; DAC underruns after the first pop: %0d", opl_cyc_max, underruns);
            if (underruns != 0) begin $display("FAIL: the DAC found the FIFO empty %0d times", underruns); errors++; end
            if (opl_cyc_max == 0 || opl_cyc_max > 400) begin $display("FAIL: OPL3 frame time %0d", opl_cyc_max); errors++; end
        end
        if (mode == 4) begin
            $display("FB01: %0d display packets, DAC underruns after the first pop: %0d", disp_pk, underruns);
            if (underruns != 0) begin $display("FAIL: the DAC found the FIFO empty"); errors++; end
            // the battery: the RAM out, as fb01_bat.c asks for it
            $display("[%0t] before the dump: Z80 RAM writes so far %0d", $time, zw);
            push_hw(24'h706000, 16'h0000);
            wait (dut.u_dump.busy); wait (!dut.u_dump.busy); #20_000.0;
            fb_bad = 0;
            for (int k = 0; k < 16384; k++) if (dmp_mem[k] !== dut.u_fb01.ram[k]) fb_bad++;
            $display("FB01 RAM dump: %0d packets good, %0d bad, %0d of 16384 bytes differ from the RAM now", dmp_ok, dmp_bad, fb_bad);
            if (dmp_ok != 256 || dmp_bad != 0) begin $display("FAIL: RAM dump packets"); errors++; end
            for (int k = 0; k < 1024; k++) if (dmp_mem[16'h3000 + k] !== (k[0] ? 8'((k / 2) * 13 + 5) : 8'((k / 2) * 7 + 1))) begin errors++; $display("FAIL: dump byte %0d", 16'h3000 + k); break; end
            if (fb_bad > 64) begin $display("FAIL: the dump is not the RAM"); errors++; end
            begin   // after the dump: the card goes on (audio, telemetry, MIDI, the Z80)
                int n0, c0, ok2, z0; logic [7:0] w0;
                n0 = nout; nfr = nout + 2000; z0 = zw; c0 = underruns; w0 = dut.u_fb01.ram[3];
                uart_send(8'h90); #(325_000.0 - 10 * UBIT_NS); uart_send(8'd64); #(325_000.0 - 10 * UBIT_NS); uart_send(8'd90);
                #20_000_000;
                $display("after the dump: %0d frames in 20 ms, underruns %0d -> %0d, RAM[3] %02x -> %02x, Z80 RAM writes %0d", nout - n0, c0, underruns, w0, dut.u_fb01.ram[3], zw - z0);
                if (nout - n0 < 200) begin $display("FAIL: audio stopped after the dump"); errors++; end
                if (underruns != c0) begin $display("FAIL: DAC underruns during/after the dump"); errors++; end
                if (zw == z0) begin $display("FAIL: the Z80 writes no RAM"); errors++; end
                ok2 = 0; for (tries = 0; tries < 8; tries++) begin recv_frame(fr, fok); if (fok) begin ok2 = 1; break; end end
                if (!ok2) begin $display("FAIL: no telemetry after the dump"); errors++; end
                else begin
                    $display("telemetry after: midi=%0d drops=%0d", {fr[20], fr[19]}, fr[5]);
                    if ({fr[20], fr[19]} != 16'(phrase.size() + 3)) begin $display("FAIL: MIDI after the dump not taken"); errors++; end
                end
            end
        end
        if (have_expect && h != expect_h) begin $display("FAIL: hash %016x, recorded %016x", h, expect_h); errors++; end
        if (errors == 0) $display("*** BB-CARDTOP-PASS ***");
        else $display("*** BB-CARDTOP-FAIL: %0d error(s) ***", errors);
        $finish;
    end
    initial begin #900_000_000; $display("*** BB-CARDTOP-TIMEOUT *** nout=%0d boot_done=%0d", nout, dut.boot_done); $finish; end
endmodule
