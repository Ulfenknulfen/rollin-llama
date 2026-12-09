// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_boot_sc55mk1.sv — SHIPPING-CONFIG boot smoke, SC-55 persona.
//
// dut = the EXACT shipping netlist (build/sc55mk1/build_sc55mk1.tcl output,
// sc55mk1_card_funcsim.v): PS_RD_LAT=3, 100 ms telemetry, DSPs in, no
// sim-world generic overrides. The PSRAM pair sits behind pad delays
// (rl_sim_psram_pads).
//
// Deliberately NOT a render: PASS = boot_done set, zero bulk/uart errors,
// and the live frame counter strictly advancing across two successive
// 100 ms telemetry frames. Frames only advance if PCM reads return intact
// through the read-capture path.
// =============================================================================

module tb_boot_sc55mk1;
    parameter int unsigned MIDI_BYTES = 0;     // set by the Makefile (-G)
    localparam int PAYB = 40;

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;
    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire i2s_bck, i2s_lrck, i2s_din;

    rl_top_sc55mk1 dut (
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
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("sdram_init.mem")) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("sdram_init.mem")) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    function automatic [31:0] ps_word(input int w);   // backdoor: 32-bit word w of the preloaded image
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction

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

    logic [7:0] midi [0:262143];
    initial $readmemh("midi_chord.mem", midi);
    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);

    logic [7:0] fr [$];
    bit fok;
    int k, tries, good;
    logic [31:0] frames_now, frames_prev;
    initial begin
        if (MIDI_BYTES == 0) begin
            $display("FATAL: MIDI_BYTES not set"); $finish;
        end
        #12_000_000;                            // MMCM lock + reset stretcher

        $display("[%0t] boot smoke: pushing %0d midi bytes (shipping netlist)",
                 $time, MIDI_BYTES);
        frame_start(8'hA5, 24'h700000);          // rom1 -> BRAM fill (v6)
        for (k = 0; k < 32768; k += 2) begin
            send_byte(rom1_img[k]); send_byte(rom1_img[k+1]);
            #600.0;
        end
        frame_end();
        frame_start(8'hA5, 24'h200000);
        for (k = 0; k < MIDI_BYTES; k += 2) begin
            send_byte(midi[k]);
            send_byte((k + 1 < MIDI_BYTES) ? midi[k+1] : 8'h00);
            #600.0;
        end
        frame_end();
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte(8'h00); send_byte(8'h00);     // piece 0, acceptance mode
        frame_end();
        frame_start(8'h5A, 24'h0);              // DONE
        frame_end();

        // 100 ms telemetry: collect frames until two successive good ones
        // show the engine advancing
        good = 0; frames_prev = 0;
        for (tries = 0; tries < 6 && good < 2; tries++) begin
            recv_frame(fr, fok);
            if (!fok) begin
                $display("[%0t] frame %0d: framing/checksum bad", $time, tries);
                continue;
            end
            if (fr[2] !== 8'h51) begin
                $display("FAIL: telemetry fmt byte %02x != 51", fr[2]);
                errors++; break;
            end
            for (k = 0; k < 4; k++) frames_now[8*k +: 8] = fr[2+5+k];
            $display("[%0t] frame %0d: boot_done=%0d arstate=%0d frames=%0d blk_err=%0d ferr=%0d",
                     $time, tries, fr[2+37][0], fr[2+2], frames_now,
                     fr[2+33], fr[2+36]);
            if (fr[2+33] !== 8'd0) begin
                $display("FAIL: bulk err_cnt %0d", fr[2+33]); errors++; break;
            end
            if (fr[2+36] !== 8'd0) begin
                $display("FAIL: uart ferr_cnt %0d", fr[2+36]); errors++; break;
            end
            if (fr[2+37][0] && frames_now > frames_prev && frames_now > 0)
                good++;
            else
                good = 0;
            frames_prev = frames_now;
        end
        if (good < 2 && errors == 0) begin
            $display("FAIL: no two successive advancing frames (good=%0d)", good);
            errors++;
        end

        if (errors == 0)
            $display("*** SC55MK1-BOOTSMOKE-PASS: shipping config boots and streams ***");
        else
            $display("*** SC55MK1-BOOTSMOKE-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    initial begin
        #600_000_000;                           // 600 ms sim
        $display("*** SC55MK1-BOOTSMOKE WATCHDOG TIMEOUT ***");
        $finish;
    end
endmodule
