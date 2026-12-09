// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_top_sc55mk1.sv — CARD-TOP acceptance gate, SC-55 mk1 persona.
//
// The whole production shell under test at the pins: rl_top_sc55mk1 (clkgen-sim
// primitives, rl_bulk_rx, rl_psram_bridge + rl_psram_ctrl, sc55mk1_core,
// audio path, rl_uart) against a pair of rl_sim_psram chips. Boot is product-authentic: the tb's bulk BFM
// pushes the selected piece's midi-pack + the piece-select halfword over the
// real link pins and sends DONE; waves + rom2 are preloaded into the model
// via $readmemh (their data path is exercised continuously by the piece run
// itself — every wave fetch goes through the full bridge/controller/model
// stack). The verdict is read back through the REAL UART telemetry frames.
//
// PS_RD_LAT=3, the shipping read-capture latency, with the PSRAM pair behind
// pad delays (rl_sim_psram_pads; see sim/psram for the unit tests).
//
// PASS = telemetry frame with res_piece==0 carrying the golden chord result:
//   hash 0x302df827ccc57da7, frames 1066522, done+pass bits set
// (hashes of the golden traces, the same table as tb_sc55mk1.cpp).
// =============================================================================

module tb_rl_top_sc55mk1;
    parameter int unsigned MIDI_BYTES = 0;    // set by the Makefile (-G)
    parameter int MEM_MISS_DELAY = 0;          // PSRAM latency study: dut pass-through (-G)

    localparam [63:0] EXP_HASH   = 64'h302df827ccc57da7;
    localparam [31:0] EXP_FRAMES = 32'd1066522;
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

    rl_top_sc55mk1 #(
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
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("sdram_init.mem")) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("sdram_init.mem")) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));

    int errors = 0;

    // ---- signon boundary probe (mirrors sim/cm32ltop) ----------------------
    // +signon_probe=<ms>: boot in LIVE mode, inject one note-on at synth
    // release + <ms> on the real service-UART path, and record (a) when the
    // firmware set SCR.RE (0xFF5A bit 4 — the H8 SCI receive enable that
    // gates rx_take), (b) when the first injected byte was actually consumed,
    // (c) whether/when audio appeared. Measurement only.
    bit  probe_mode, probe_sent;
    real probe_ms, t_rel, t_probe_tx;
    real t_re = -1.0, t_take = -1.0, t_first_nz = -1.0;
    int  nz_frames = 0;
    always @(posedge clk24m) begin
        if (t_re < 0.0 && dut.u_core.u_synth.u_cpu.sci_re)
            t_re = $realtime;
        if (t_take < 0.0 && dut.u_core.u_synth.u_cpu.rx_take)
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

    // Divergence probes: timestamped
    // bulk-error watch, PCM IRQ rate, and the card's own hash/frame result —
    // facts the end-of-run telemetry poll can miss.
    logic [7:0] p_err_q = '0;
    always @(dut.u_bulk.err_cnt) begin
        $display("[%0t] PROBE bulk err_cnt %0d -> %0d", $time, p_err_q, dut.u_bulk.err_cnt);
        p_err_q = dut.u_bulk.err_cnt;
    end
    int unsigned p_irq_rises = 0;
    always @(posedge dut.u_core.u_synth.u_pcm.irq_line) p_irq_rises++;
    final $display("PROBE final: irq_rises=%0d card_hash=%016x card_frames=%0d done=%0d pass=%0d res_hash=%016x res_frames=%0d",
                   p_irq_rises, dut.u_core.cur_hash, dut.u_core.cur_frames,
                   dut.u_core.done_mask[0], dut.u_core.pass_mask[0],
                   dut.u_core.hash_res[0], dut.u_core.frames_res[0]);

    // H8 boot activity trace: with +h8trace, sample the H8's code page +
    // pc every 2 ms so the boot routine's phases (RAM sweep, ROM check,
    // delay loops) separate into PC populations.
    bit h8trace;
    always begin
        #2_000_000;
        if (h8trace)
            $display("H8PC %0t %02x:%04x",
                     $time,
                     dut.u_core.u_synth.u_cpu.dbg_cp,
                     dut.u_core.u_synth.u_cpu.dbg_pc);
    end


    // clk-per-quantum meter: busy clocks / retires
    longint unsigned m_busy = 0, m_ret = 0;
    always @(posedge dut.clk_sys) begin
        if (dut.u_core.u_synth.u_cpu.dbg_retire) m_ret++;
        if (dut.u_core.u_synth.u_cpu.u_cpu.busy) m_busy++;
    end
    final if (m_ret) $display("CPQ busy=%0d ret=%0d avg=%0d.%02d", m_busy, m_ret,
        m_busy/m_ret, (m_busy*100/m_ret)%100);

    // Wave-address ceiling: rom2 sits right after the 3 MB of waves
    // (ROM2_BASE_W 0x180000), so an engine wave read at or above 3 MB would
    // fetch rom2 bytes.
    // Record the highest wave address the PCM engine asks for; the verdict
    // below prints it and the run fails if it ever crosses.
    logic [23:0] wv_a_max = '0;
    always @(posedge dut.clk_sys)
        if (dut.u_core.wv_req && dut.u_core.wv_a > wv_a_max) wv_a_max <= dut.u_core.wv_a;
    final begin
        $display("wave address max 0x%06x (ceiling 0x300000)", wv_a_max);
        if (wv_a_max >= 24'h300000) $display("*** SC55MK1-WAVE-CEILING-FAIL ***");
    end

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
        // Telemetry streams back-to-back, so a poll that starts mid-frame
        // stays rotated FOREVER if we just read fixed 43-byte windows (found
        // TRAP: a version of this check passed or failed on the phase the
        // stream happened to be in when polling began). Hunt for the A5 sync
        // byte first; a payload byte that happens to be A5 fails the
        // checksum and the caller's retry re-hunts one frame further on.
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
            if (k == 0 && (!bok || b !== 8'hA5)) begin
                k = -1;                      // not sync: keep hunting
                continue;
            end
            if (!bok) ok = 0;
            fr.push_back(b); sum += b;
        end
        if (fr[0] !== 8'hA5) ok = 0;
        if (sum !== 8'd0)    ok = 0;
    endtask

    // midi-pack image (hex bytes, from tools/sc55mk1_mkmem.py)
    logic [7:0] midi [0:262143];
    initial $readmemh("midi_chord.mem", midi);
    logic [7:0] rom1_img [0:32767];
    initial $readmemh("rom1.hex", rom1_img);

    logic [7:0] fr [$];
    bit fok;
    int k, tries;
    logic [63:0] rhash;
    logic [31:0] rframes;
    bit got_res;
    initial begin
        probe_mode = 0;
        h8trace = $test$plusargs("h8trace");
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
        // rom1 first: the H8 CPU ROM goes to the 0x700000 BRAM-fill window
        // (v6 — rom1 is no longer baked into the bitstream)
        $display("[%0t] pushing rom1 (32768 bytes)", $time);
        frame_start(8'hA5, 24'h700000);
        for (k = 0; k < 32768; k += 2) begin
            send_byte(rom1_img[k]); send_byte(rom1_img[k+1]);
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
        send_byte(probe_mode ? 8'h10 : 8'h00); send_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);             // DONE
        frame_end();

        wait (dut.boot_done);
        $display("[%0t] boot_done — autorun starts", $time);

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
            // observe until release+5s: past the mk1's ~4.1s RE no matter
            // how early the injection was, so a late-voiced note is seen
            while ($realtime < t_rel + 5_000_000_000.0) #100_000_000;
            $display("SC55MK1_PROBE off_ms=%0.1f re_ms=%0.3f take_ms=%0.3f tx_ms=%0.3f nz=%0d first_nz_ms=%0.3f",
                     probe_ms,
                     (t_re    < 0.0) ? -1.0 : (t_re    - t_rel) / 1.0e6,
                     (t_take  < 0.0) ? -1.0 : (t_take  - t_rel) / 1.0e6,
                     (t_probe_tx - t_rel) / 1.0e6, nz_frames,
                     (t_first_nz < 0.0) ? -1.0 : (t_first_nz - t_rel) / 1.0e6);
            $display("*** SC55MK1-PROBE-DONE ***");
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
            $display("[%0t] verdict try %0d: ok=%0d fmt=%02x res_piece=%0d err33=%0d",
                     $time, tries, fok, fr.size() > 2 ? fr[2] : 8'hxx,
                     fr.size() > 19 ? fr[2+17] : 8'hxx, fr.size() > 35 ? fr[2+33] : 8'hxx);
            if (!fok) continue;
            if (fr[2] !== 8'h51) begin
                $display("FAIL: telemetry fmt byte %02x != 51", fr[2]);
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

        if (errors == 0)
            $display("*** SC55MK1-CARDTOP-PASS: card shell is bit-exact through the pins ***");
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
    rl_disp_mon #(.NAME("sc55mk1")) u_dmon (
        .clk(dut.u_core.u_synth.u_cpu.clk), .v(dut.u_core.u_synth.u_cpu.disp_sel),
        .rs(dut.u_core.u_synth.u_cpu.xb_addr[0]), .data(dut.u_core.u_synth.u_cpu.xb_wdata),
        .frames(dut.u_core.cur_frames));

endmodule
