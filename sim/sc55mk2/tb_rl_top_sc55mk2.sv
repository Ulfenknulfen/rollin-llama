// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// tb_rl_top_sc55mk2.sv — the sc55mk2 CARD SHELL under test at the pins.
// =============================================================================
// The core-level mk2 test (tb_sc55mk2.cpp) drives sc55mk2_core directly
// against a C++ memory model that grants at fixed latency; this runs the REAL
// rl_top_sc55mk2 (clkgen, rl_bulk_rx, rl_psram_bridge + rl_psram_ctrl,
// rl_uart) over a pair of rl_sim_psram chips, booting the way the product
// does. It catches card-level faults a core test cannot, such as a CPU wedged
// on an unimplemented opcode while the wave data hashes correctly.
//
// Boot is product-authentic: the bulk BFM pushes the piece's midi pack and the
// select halfword over the real link pins and sends DONE. Waves and rom2 are
// preloaded into the PSRAM pair via sdram_mk2.mem (tools/rl_mk2_simmem.py),
// byte-identical to what rl_mkflash.py pushes to the card.
//
// PASS = telemetry frame with res_piece==0 carrying the golden multi result:
//   hash 0xce5da07745dbc3b2, frames 827604, done+pass set.
// =============================================================================
module tb_rl_top_sc55mk2;
    parameter int unsigned MIDI_BYTES = 0;    // set by the Makefile (-G)
    parameter int MEM_MISS_DELAY = 0;          // PSRAM latency study: dut pass-through (-G)
    parameter string INITF = "sdram_mk2.mem"; // ..._garbage.mem = power-up-like

    localparam [63:0] EXP_HASH   = 64'hce5da07745dbc3b2;
    localparam [31:0] EXP_FRAMES = 32'd827604;
    localparam int    PAYB = 40;

    // XO only — every other clock comes out of the top's (behavioral) MMCM
    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    // bulk link pins
    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;

    // UART pins
    logic uart_rx_i = 1;
    wire  uart_tx_o;

    // PSRAM pins
    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire        i2s_bck, i2s_lrck, i2s_din;

    rl_top_sc55mk2 #(
        .TELEM_PERIOD_CLKS(73_728),           // 2 ms: fast result rotation
        .PS_INIT_WAIT(200),                   // sim: shorten the PSRAM tPU wait
        .MEM_MISS_DELAY(MEM_MISS_DELAY)
    ) dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    // the PSRAM pair, preloaded from a 32-bit word image: chip 0 holds the
    // even halfword of every word, chip 1 the odd one
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE(INITF)) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE(INITF)) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));

    int errors = 0;

    // ---- signon boundary probe (mirrors sim/sc55mk1top) ------------------------
    // +signon_probe=<ms>: LIVE mode, one note-on at synth release + <ms> on
    // the real service-UART path. Records (a) when the SM firmware set
    // U1CTRL bit 2 (the RX enable that gates its uart intake), (b) when the
    // first injected byte was consumed, (c) whether/when audio appeared.
    bit  probe_mode, probe_sent, gs_probe;
    real probe_ms, gs_ms, t_rel, t_probe_tx, t_gs_end;
    real t_rxen = -1.0, t_take = -1.0, t_first_nz = -1.0;
    int  nz_frames = 0;
    always @(posedge clk24m) begin
        if (t_rxen < 0.0 && dut.u_core.u_synth.u1_rxen)
            t_rxen = $realtime;
        if (t_take < 0.0 && dut.u_core.u_synth.u_sm.uart_consume)
            t_take = $realtime;
    end
    real t_sticky = -1.0;      // telemetry [37] bit 1 source, at the top
    always @(posedge clk24m)
        if (t_sticky < 0.0 && dut.fw_ready_sticky) begin
            t_sticky = $realtime;
            $display("[%0t] fw_ready_sticky SET (telemetry [37] bit 1)", $time);
        end
    always @(dut.aud_l0) if (dut.aud_l0 != 0) begin
        if (nz_frames == 0) t_first_nz = $realtime;
        nz_frames++;
    end

    // SM PC histogram: with +smtrace, sample the SM's pc every 5 ms and log
    // it, so the GS-digestion loop region and the idle-loop region separate.
    bit smtrace;
    always begin
        #5_000_000;
        if (smtrace)
            $display("SMPC %0t %04x", $time, dut.u_core.u_synth.u_sm.dbg_pc);
    end

    // uart-consume trace: with +uctrace, log every SM byte-consume time, so
    // the intake's behavior across GS digestion (consume/flush/stall/drain)
    // is exact. Event-driven — pulses cannot be missed by sampling.
    bit uctrace;
    always @(posedge dut.u_core.u_synth.u_sm.uart_consume)
        if (uctrace) $display("UC %0t", $time);

    // service-UART byte, 8N1
    // service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    task automatic uart_tx_byte(input [7:0] b);
        int i;
        uart_rx_i = 1'b0; #(UBIT_NS);
        for (i = 0; i < 8; i++) begin uart_rx_i = b[i]; #(UBIT_NS); end
        uart_rx_i = 1'b1; #(2.0 * UBIT_NS);
    endtask

    // ------------------------------------------------------------------------
    // Bulk-link master BFM (RP2040 PIO model) — as unit-proven in sim/bulk.
    // 20 MHz nibbles, data on the falling phase; paced per halfword so the
    // bl_hi->PSRAM drain (~16 clk_sys) never overruns the 64-deep afifo.
    // ------------------------------------------------------------------------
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

    // ------------------------------------------------------------------------
    // UART telemetry decoder (4.096 Mbaud, frame = A5 + seq + 40 payload + csum)
    // ------------------------------------------------------------------------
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
            if (b != 8'hA6 && b != 8'hA7 && b != 8'hA9) continue;
            n = (b == 8'hA6) ? 137 : (b == 8'hA9) ? 72 : 31;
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
        // (0xA6 = 137 B, 0xA7 = 31 B, display 0xA9 = 72 B) rl_uart interleaves with it.
        urx_q.delete();
        uart_align();
        recv_byte(b, bok);
        while (b == 8'hA6 || b == 8'hA7 || b == 8'hA9) begin
            repeat ((b == 8'hA6) ? 136 : (b == 8'hA9) ? 71 : 30) recv_byte(b, bok);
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

    // midi-pack image (hex bytes, from tools/sc55mk1_mkmem.py)
    logic [7:0] midi [0:262143];
    initial $readmemh("midi_mk2.mem", midi);
    logic [7:0]  rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);
    logic [31:0] romsm_img [0:1023];
    initial $readmemh("rom_sm.mem", romsm_img);

    logic [7:0] fr [$];
    bit fok;
    int k, tries;
    logic [63:0] rhash;
    logic [31:0] rframes;
    bit got_res;
    initial begin
        probe_mode = 0;
        gs_probe = 0;
        smtrace = $test$plusargs("smtrace");
        uctrace = $test$plusargs("uctrace");
        if ($value$plusargs("gsnote_probe=%f", gs_ms)) begin
            gs_probe = 1;
            $display("gs probe: GS Reset at rxen+50ms, note at GS-end + %0.1f ms",
                     gs_ms);
        end
        if ($value$plusargs("signon_probe=%f", probe_ms)) begin
            probe_mode = 1;
            $display("signon probe: live mode, note-on at release + %0.1f ms",
                     probe_ms);
        end
        if (MIDI_BYTES == 0 && !probe_mode) begin
            $display("FATAL: MIDI_BYTES not set"); $finish;
        end
        // let the (behavioral) MMCM lock + the post-lock reset stretch out
        #12_000_000;   // 12 ms >> 5 us lock + 7.1 ms stretcher

        // ---- push boot data over the real link pins ------------------------
        // rom1 + rom_sm first: the CPU/SM ROMs go to the BRAM-fill windows
        // (v6 — no longer baked into the bitstream)
        $display("[%0t] pushing rom1 (32768 bytes)", $time);
        frame_start(8'hA5, 24'h700000);
        for (k = 0; k < 32768; k += 2) begin
            send_byte(rom1_img[k]); send_byte(rom1_img[k+1]);
            #600.0;
        end
        frame_end();
        $display("[%0t] pushing rom_sm (4096 bytes)", $time);
        frame_start(8'hA5, 24'h710000);
        for (k = 0; k < 1024; k++) begin
            send_byte(romsm_img[k][7:0]);   send_byte(romsm_img[k][15:8]);
            #600.0;
            send_byte(romsm_img[k][23:16]); send_byte(romsm_img[k][31:24]);
            #600.0;
        end
        frame_end();
        // chord = piece 0: midi-pack at halfword 0x200000
        $display("[%0t] pushing %0d midi bytes", $time, MIDI_BYTES);
        frame_start(8'hA5, 24'h200000);
        for (k = 0; k < MIDI_BYTES; k += 2) begin
            send_byte(midi[k]);
            send_byte((k + 1 < MIDI_BYTES) ? midi[k+1] : 8'h00);
            #600.0;                            // pace to the bl_hi drain rate
        end
        frame_end();
        // piece-select halfword: piece 0; live bit 4 set in probe mode
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte((probe_mode || gs_probe) ? 8'h10 : 8'h00); send_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);             // DONE
        frame_end();

        wait (dut.boot_done);
        $display("[%0t] boot_done — autorun starts", $time);

        if (gs_probe) begin
            wait (dut.u_core.syn_rst_n);
            t_rel = $realtime;
            $display("[%0t] gs-probe: synth released", $time);
            wait (t_rxen >= 0.0);              // SM rx-enable (monitor above)
            #50_000_000;                       // firmware's 50 ms margin
            $display("[%0t] gs-probe: sending GS Reset at release + %0.3f ms",
                     $time, ($realtime - t_rel) / 1.0e6);
            if (!$test$plusargs("gs_skip")) begin  // control runs: same
                uart_tx_byte(8'hF0); uart_tx_byte(8'h41); uart_tx_byte(8'h10);
                uart_tx_byte(8'h42); uart_tx_byte(8'h12); uart_tx_byte(8'h40);
                uart_tx_byte(8'h00); uart_tx_byte(8'h7F); uart_tx_byte(8'h00);
                uart_tx_byte(8'h41); uart_tx_byte(8'hF7);
            end                                    // timeline, no reset
            t_gs_end = $realtime;
            // +sram_dump: capture the battery-SRAM before/after the reset
            // digests — the diff is the parameter table a GS Reset rebuilds
            // (the seed-the-battery investigation).
            if ($test$plusargs("sram_dump")) begin
                $writememh("sram_cold0.hex", dut.u_core.u_mem.sram0);
                $writememh("sram_cold1.hex", dut.u_core.u_mem.sram1);
                $writememh("sram_cold2.hex", dut.u_core.u_mem.sram2);
                $writememh("sram_cold3.hex", dut.u_core.u_mem.sram3);
            end
            #(gs_ms * 1.0e6);
            t_probe_tx = $realtime;
            $display("[%0t] gs-probe: injecting 91 3C 64 at GS-end + %0.1f ms",
                     $time, gs_ms);
            uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h64);
            #800_000_000;
            $display("MK2_GSPROBE gs_ms=%0.1f rxen_ms=%0.3f gsend_ms=%0.3f tx_ms=%0.3f nz=%0d first_nz_ms=%0.3f",
                     gs_ms, (t_rxen - t_rel) / 1.0e6,
                     (t_gs_end - t_rel) / 1.0e6,
                     (t_probe_tx - t_rel) / 1.0e6, nz_frames,
                     (t_first_nz < 0.0) ? -1.0 : (t_first_nz - t_rel) / 1.0e6);
            if ($test$plusargs("sram_dump")) begin
                $writememh("sram_post0.hex", dut.u_core.u_mem.sram0);
                $writememh("sram_post1.hex", dut.u_core.u_mem.sram1);
                $writememh("sram_post2.hex", dut.u_core.u_mem.sram2);
                $writememh("sram_post3.hex", dut.u_core.u_mem.sram3);
            end
            $display("*** MK2-GSPROBE-DONE ***");
            $finish;
        end

        if (probe_mode) begin
            wait (dut.u_core.syn_rst_n);       // the synth CPU release
            t_rel = $realtime;
            $display("[%0t] probe: synth released", $time);
            fork
                begin
                    #(probe_ms * 1.0e6);
                    t_probe_tx = $realtime;
                    $display("[%0t] probe: injecting 91 3C 64 at release + %0.3f ms",
                             $time, (t_probe_tx - t_rel) / 1.0e6);
                    uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h64);
                    probe_sent = 1'b1;
                end
            join_none
            wait (probe_sent);
            #800_000_000;                      // 800 ms of observation
            $display("MK2_PROBE off_ms=%0.1f rxen_ms=%0.3f take_ms=%0.3f tx_ms=%0.3f nz=%0d first_nz_ms=%0.3f",
                     probe_ms,
                     (t_rxen  < 0.0) ? -1.0 : (t_rxen  - t_rel) / 1.0e6,
                     (t_take  < 0.0) ? -1.0 : (t_take  - t_rel) / 1.0e6,
                     (t_probe_tx - t_rel) / 1.0e6, nz_frames,
                     (t_first_nz < 0.0) ? -1.0 : (t_first_nz - t_rel) / 1.0e6);
            begin
                logic [7:0] pfr [$]; bit pok; int ptry;
                for (ptry = 0; ptry < 4; ptry++) begin
                    recv_frame(pfr, pok);
                    if (pok) begin
                        $display("TELEM37 %02x (nz_cnt=%0d ready=%0d boot=%0d) dut_cnt=%0d",
                                 pfr[2+37], pfr[2+37] >> 2, pfr[2+37][1],
                                 pfr[2+37][0], dut.nz_frame_cnt);
                        break;
                    end
                end
            end
            $display("*** MK2-PROBE-DONE ***");
            $finish;
        end

        // ---- run the piece through the whole card stack --------------------
        fork
            begin : progress
                forever begin
                    #1_000_000_000;            // every 1 s of sim time
                    $display("[%0t] piece=%0d arstate=%0d frames=%0d",
                             $time, dut.u_core.piece, dut.u_core.arstate,
                             dut.u_core.cur_frames);
                end
            end
            wait (dut.u_core.arstate == 4'd5);
        join_any
        disable progress;
        $display("[%0t] autorun complete", $time);

        // ---- verdict via the REAL telemetry path ---------------------------
        got_res = 0;
        for (tries = 0; tries < 16 && !got_res; tries++) begin
            recv_frame(fr, fok);
            if (!fok) continue;
            if (fr[2] !== 8'h52) begin
                $display("FAIL: telemetry fmt byte %02x != 52", fr[2]);
                errors++; break;
            end
            if (fr[2+17] == 8'd0) begin        // res_piece == 0 (chord)
                got_res = 1;
                for (k = 0; k < 8; k++) rhash[8*k +: 8]  = fr[2+18+k];
                for (k = 0; k < 4; k++) rframes[8*k +: 8] = fr[2+26+k];
                if (rhash !== EXP_HASH) begin
                    $display("FAIL: res_hash %016x != %016x", rhash, EXP_HASH);
                    errors++;
                end
                if (rframes !== EXP_FRAMES) begin
                    $display("FAIL: res_frames %0d != %0d", rframes, EXP_FRAMES);
                    errors++;
                end
                if (!fr[2+3][0]) begin $display("FAIL: done bit clear"); errors++; end
                if (!fr[2+4][0]) begin $display("FAIL: pass bit clear"); errors++; end
                $display("telemetry: piece0 hash=%016x frames=%0d done=%0d pass=%0d",
                         rhash, rframes, fr[2+3][0], fr[2+4][0]);
            end
        end
        if (!got_res) begin
            $display("FAIL: no piece-0 result frame in %0d frames", tries);
            errors++;
        end
        // bulk-link health: no drops/malformed frames during the push
        if (fr.size() >= PAYB + 3 && fr[2+33] !== 8'd0) begin
            $display("FAIL: bulk err_cnt %0d after clean push", fr[2+33]);
            errors++;
        end

        if (dut.u_core.u_synth.midi_drop !== 8'd0) begin
            $display("FAIL: ufifo midi_drop=%0d on the recorded piece",
                     dut.u_core.u_synth.midi_drop);
            errors++;
        end
        if (errors == 0)
            $display("*** SC55MK2-CARDTOP-PASS: card shell is bit-exact through the pins ***");
        else
            $display("*** SC55MK1-CARDTOP-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    initial begin
        #60_000_000_000;                       // 60 s sim-time cap
        $display("*** SC55MK1-CARDTOP-TIMEOUT ***  frames=%0d arstate=%0d",
                 dut.u_core.cur_frames, dut.u_core.arstate);
        $finish;
    end

    // Front-panel display write observer (sim/models/rl_disp_mon.sv): the
    // register writes h8532_core acks and drops. Silent without +displog=.
    rl_disp_mon #(.NAME("sc55mk2")) u_dmon (
        .clk(dut.u_core.u_synth.u_cpu.clk), .v(dut.u_core.u_synth.u_cpu.disp_sel),
        .rs(dut.u_core.u_synth.u_cpu.xb_addr[0]), .data(dut.u_core.u_synth.u_cpu.xb_wdata),
        .frames(dut.u_core.cur_frames));

endmodule
