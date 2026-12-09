// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_song_fs_la.sv — a MIDI file through the SHIPPING mt32 / cm32l netlist.
// One bench for both LA personas: -DLA_TOP=rl_top_mt32|rl_top_cm32l picks the
// dut, -GINIT_FILE/-GCTL_FILE/-GTAG the data and the result-line tag.
// =============================================================================
// As close to the silicon as a zero-delay gate simulation gets:
//   - dut = <persona>_card_funcsim.v, the placed-and-routed shipping build's own
//     netlist (no generic overrides: RD_LAT 3, 100 ms telemetry, real tPU wait)
//   - two behavioural APS6404L behind the routed design's PAD DELAYS
//     (rl_sim_psram_pads; +dout/+din pick the corner), full datasheet output
//     window (tACLK 5.5 / tKOH 1.5), protocol/timing checkers live
//   - boot as the RP2040 does it: the control ROM over the bulk link, LIVE mode;
//     +rompush also sends the whole wave/rom2 image over the link at the
//     firmware's 350 ns/halfword pacing and verifies it in the chips
//     (default: the image is preloaded — the push is ~0.6 s of sim time)
//   - after boot: wait for the firmware-ready bit in telemetry (payload [4]
//     bit 1 = sign-on, as core/persona.c wait_fw_ready does), +50 ms, then
//     the song as MIDI bytes on
//     the uart_rx pin at 4.096 Mbaud, at the SMF's wall-clock times (the pack's
//     steps are 5000/3 per ms; build it with --no-gs-reset)
//   - audio is decoded off the I2S pins into a WAV (32,000 Hz), flushed per frame
//   NOTE: the MT-32 ignores MIDI channel 1 (parts on 2-9, rhythm 10).
// The same testbench compiles against the RTL (make song-mt32-rtl / song-cm32l-rtl): identical
// stimulus, so the netlist's WAV can be compared sample for sample.
// =============================================================================
`ifndef LA_TOP
`define LA_TOP rl_top_mt32
`endif
module tb_song_fs_la;
    parameter string       WAV_NAME   = "song_fs_la.wav";   // -G: one file per build
    parameter string       INIT_FILE  = "sdram_mt32_init.mem";
    parameter string       CTL_FILE   = "ctl_mt32.mem";
    parameter string       TAG        = "MT32";
    parameter logic [7:0]  FMT        = 8'h33;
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

    `LA_TOP dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    bit rompush = 0;
    real a_dout = 2.69, a_din = 1.04;          // slow corner unless told otherwise
    rl_sim_psram_pads #(.HALF(0), .INIT_FILE(INIT_FILE), .T_ACLK(5.5)) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.HALF(1), .INIT_FILE(INIT_FILE), .T_ACLK(5.5)) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    logic [31:0] img [0:2097151];              // the same image, for the push + verify
    int img_top = 0;
    initial begin
        rompush = $test$plusargs("rompush");
        void'($value$plusargs("dout=%f", a_dout));
        void'($value$plusargs("din=%f",  a_din));
        u_ps0.d_out = a_dout; u_ps1.d_out = a_dout; u_ps0.d_in = a_din; u_ps1.d_in = a_din;
        for (int i = 0; i < 2097152; i++) img[i] = 32'h0;
        $readmemh(INIT_FILE, img);
        for (int i = 0; i < 2097152; i++) if (img[i] != 32'h0) img_top = i + 1;
        if (rompush) begin                       // start from blank chips
            #1;
            for (int i = 0; i < 2 * img_top; i++) begin u_ps0.chip.mem[i] = 8'h00; u_ps1.chip.mem[i] = 8'h00; end
        end
    end
    function automatic [31:0] ps_word(input int w);
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction

    reg  rec_stop = 0;
    wire rec_done;
    rl_wav_rec #(.RATE(32_000), .FRAMES(4_000_000), .FNAME(WAV_NAME)) u_rec (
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
    // halfword push at the firmware's pacing: 200 ns of nibbles + 150 ns gap
    task automatic push_hw(input [15:0] h);
        send_byte(h[7:0]); send_byte(h[15:8]); #150.0;
    endtask

    logic [7:0] midi [0:262143];
    initial begin
        void'($value$plusargs("midi=%s", midi_file));
        void'($value$plusargs("midi_bytes=%d", MIDI_BYTES));
        void'($value$plusargs("tail_ms=%d", TAIL_MS));
        $readmemh(midi_file, midi);
    end
    logic [7:0] ctl_img [0:65535];
    initial $readmemh(CTL_FILE, ctl_img);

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
        $display("[%0t] boot: corner dout=%0.2f din=%0.2f rompush=%0d image words=%0d", $time, a_dout, a_din, rompush, img_top);
        if (rompush) begin
            frame_start(8'hA5, 24'h000000);
            for (k = 0; k < img_top; k++) begin push_hw(img[k][15:0]); push_hw(img[k][31:16]); end
            frame_end();
            #100_000;
            bad = 0;
            for (k = 0; k < img_top; k++) if (ps_word(k) !== img[k]) begin
                if (bad < 5) $display("PUSHMISMATCH word %06x got=%08x want=%08x", k, ps_word(k), img[k]);
                bad++;
            end
            $display("[%0t] rom push: %0d words over the link, %0d mismatches in the chips", $time, img_top, bad);
            errors += (bad != 0);
        end
        frame_start(8'hA5, 24'h700000);          // control ROM -> BRAM fill
        for (k = 0; k < 65536; k += 2) begin send_byte(ctl_img[k]); send_byte(ctl_img[k+1]); #150.0; end
        frame_end();
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte(8'h10); send_byte(8'h00);     // piece 0 + LIVE (bit 4)
        frame_end();
        frame_start(8'h5A, 24'h0);              // DONE
        frame_end();

        // What the firmware does after a LIVE LA boot (core/persona.c): wait
        // for the sign-on / firmware-ready bit (telemetry payload [4] bit 1;
        // the control ROM signs on ~1.4 s after release), then 50 ms. No DT1.
        begin
            int tries; bit ready;
            ready = 0;
            for (tries = 0; tries < 60 && !ready; tries++) begin    // <= ~6 s of 100 ms frames
                recv_frame(fr, fok);
                if (fok && fr[2] == FMT && fr[2+4][1]) ready = 1;
            end
            $display("[%0t] firmware ready=%0d after %0d telemetry frame(s)", $time, ready, tries); $fflush();
            if (!ready) errors++;
        end
        #50_000_000;
        t0 = $realtime;                         // song time 0 (the pack adds its own 300 ms offset)
        $display("[%0t] booted, firmware ready; %0d MIDI events follow on the UART pin", $time, n_ev);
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
        if (errors == 0) $display("*** %s-SONG-FUNCSIM-DONE: %0d frames recorded ***", TAG, u_rec.rec);
        else             $display("*** %s-SONG-FUNCSIM-FAIL: %0d error(s) ***", TAG, errors);
        $finish;
    end


`ifdef PROBE_LA
    // Differential probe (make song-cm32l-probe / song-cm32l-rtl-probe): the
    // pre-VCA mix and its parts, per output sample, from the first non-zero
    // frame. Names exist in both the RTL and the funcsim netlist.
    int   pf = -1, pn = 64, pmax = 0;
    initial begin
        void'($value$plusargs("probe_frames=%d", pn));
        void'($value$plusargs("max_frames=%d", pmax));
    end
    always @(posedge dut.clk_root) if (dut.out_valid) begin
        if (pf < 0 && (dut.mix_l != 0 || dut.mix_r != 0)) pf = 0;
        if (pf >= 0 && pf < pn) begin
`ifdef PROBE_GATE
            // netlist: h_ret_l lives inside the wg_l0 DSP as its A2 register (retimed)
            $display("PROBE f=%0d mix=%0d,%0d hsend=%0d wet=%0d hret=%0d wgP=%0d vca_l=%0d gain=%0d",
                     pf, $signed(dut.mix_l), $signed(dut.mix_r), $signed(dut.u_la32.h_send_l), $signed(dut.u_la32.wet_l),
                     $signed(dut.u_la32.wg_l0.a2_reg[15:0]), $signed(dut.u_la32.wg_l0.P), $signed(dut.vca_l), dut.vca_gain);
`else
            $display("PROBE f=%0d mix=%0d,%0d hsend=%0d wet=%0d hret=%0d wgP=%0d vca_l=%0d gain=%0d",
                     pf, $signed(dut.mix_l), $signed(dut.mix_r), $signed(dut.u_la32.h_send_l), $signed(dut.u_la32.wet_l),
                     $signed(dut.u_la32.h_ret_l), $signed(dut.u_la32.h_ret_l) * 32'sd174, $signed(dut.vca_l), dut.vca_gain);
`endif
            $fflush();
        end
        if (pf >= 0) pf++;
        if (pmax != 0 && pf >= pmax) begin $display("PROBE done after %0d frames", pf); $finish; end
    end

`ifdef PROBE_CYC
    // cycle-level trace of LA32-chip registers that keep their names in the
    // netlist, over probe frames [PROBE_CYC_FROM, +8): the first differing
    // register between the RTL and the gate print names the failing operation
    int cyc = 0, cfrom = 160;
    initial void'($value$plusargs("cyc_from=%d", cfrom));
    always @(posedge dut.clk_root) begin
        if (dut.out_valid) cyc = 0; else cyc++;
        if (pf >= cfrom && pf < cfrom + 8) begin
            $display("CYC f=%0d c=%0d accdr=%0d psv=%0d va=%0d la=%0d lb=%0d cos=%0d rlf=%0d phw=%0d vreb=%0d vrea=%0d aw10=%0d w2=%0d",
                     pf, cyc, $signed(dut.u_la32.u_chip.acc_dr), $signed(dut.u_la32.u_chip.t_psv), $signed(dut.u_la32.u_chip.t_va),
                     dut.u_la32.u_chip.t_la[14:0], dut.u_la32.u_chip.t_lb[14:0], dut.u_la32.u_chip.t_cos[12:0], dut.u_la32.u_chip.t_rlf[19:0],
                     dut.u_la32.u_chip.t_phw[26:0], dut.u_la32.u_chip.t_vreb[26:0], dut.u_la32.u_chip.t_vrea[17:0],
                     dut.u_la32.u_chip.aw10_r[16:0], dut.u_la32.u_chip.word2[15:0]);
`ifdef PROBE_GATE
            $display("SY  f=%0d c=%0d A=%0d B=%0d P=%0d sydec=%0d | tp=%0h geseg=%0h seg=%0h segp=%0h isq=%0h", pf, cyc,
                     dut.u_la32.u_chip.t_vreb4.A, dut.u_la32.u_chip.t_vreb4.B, dut.u_la32.u_chip.t_vreb4.P,
                     dut.u_la32.u_chip.sy_decay, dut.u_la32.u_chip.t_p_reg.P[27:0], dut.u_la32.u_chip.ge_seg,
                     dut.u_la32.u_chip.seg, dut.u_la32.u_chip.segp, dut.u_la32.u_chip.sy_isq);
`ifdef PROBE_ROM
            $display("ROM f=%0d c=%0d A: en=%0d addr=%0d do=%0d | B: en=%0d addr=%0d do=%0d | rep A: en=%0d addr=%0d do=%0d B: en=%0d addr=%0d do=%0d", pf, cyc,
                     dut.u_la32.u_chip.sel.ENARDEN, dut.u_la32.u_chip.sel.ADDRARDADDR[12:4], dut.u_la32.u_chip.sel.DOADO[11:0],
                     dut.u_la32.u_chip.sel.ENBWREN, dut.u_la32.u_chip.sel.ADDRBWRADDR[12:4], dut.u_la32.u_chip.sel.DOBDO[11:0],
                     dut.u_la32.u_chip.sel_rep.ENARDEN, dut.u_la32.u_chip.sel_rep.ADDRARDADDR[12:4], dut.u_la32.u_chip.sel_rep.DOADO[11:0],
                     dut.u_la32.u_chip.sel_rep.ENBWREN, dut.u_la32.u_chip.sel_rep.ADDRBWRADDR[12:4], dut.u_la32.u_chip.sel_rep.DOBDO[11:0]);
`endif
            $display("HP  f=%0d c=%0d hpl=%0h cxw=%0h b1hi=%0h b2hi=%0h cur=%0d", pf, cyc,
                     {dut.u_la32.u_chip.\t_hpl_reg[27] .Q, dut.u_la32.u_chip.\t_hpl_reg[26] .Q, dut.u_la32.u_chip.\t_hpl_reg[25] .Q, dut.u_la32.u_chip.\t_hpl_reg[24] .Q, dut.u_la32.u_chip.\t_hpl_reg[23] .Q, dut.u_la32.u_chip.\t_hpl_reg[22] .Q, dut.u_la32.u_chip.\t_hpl_reg[21] .Q, dut.u_la32.u_chip.\t_hpl_reg[20] .Q, dut.u_la32.u_chip.\t_hpl_reg[19] .Q, dut.u_la32.u_chip.\t_hpl_reg[18] .Q, dut.u_la32.u_chip.\t_hpl_reg[17] .Q, dut.u_la32.u_chip.\t_hpl_reg[16] .Q, dut.u_la32.u_chip.\t_hpl_reg[15] .Q, dut.u_la32.u_chip.\t_hpl_reg[14] .Q, dut.u_la32.u_chip.\t_hpl_reg[13] .Q, dut.u_la32.u_chip.\t_hpl_reg[12] .Q, dut.u_la32.u_chip.\t_hpl_reg[11] .Q, dut.u_la32.u_chip.\t_hpl_reg[10] .Q, dut.u_la32.u_chip.\t_hpl_reg[9] .Q, dut.u_la32.u_chip.\t_hpl_reg[8] .Q, dut.u_la32.u_chip.\t_hpl_reg[7] .Q}, {dut.u_la32.u_chip.\t_cxw_reg[14] .Q, dut.u_la32.u_chip.\t_cxw_reg[13] .Q, dut.u_la32.u_chip.\t_cxw_reg[12] .Q, dut.u_la32.u_chip.\t_cxw_reg[11] .Q, dut.u_la32.u_chip.\t_cxw_reg[10] .Q, dut.u_la32.u_chip.\t_cxw_reg[9] .Q, dut.u_la32.u_chip.\t_cxw_reg[8] .Q, dut.u_la32.u_chip.\t_cxw_reg[7] .Q, dut.u_la32.u_chip.\t_cxw_reg[6] .Q, dut.u_la32.u_chip.\t_cxw_reg[5] .Q, dut.u_la32.u_chip.\t_cxw_reg[4] .Q, dut.u_la32.u_chip.\t_cxw_reg[3] .Q, dut.u_la32.u_chip.\t_cxw_reg[2] .Q, dut.u_la32.u_chip.\t_cxw_reg[1] .Q, dut.u_la32.u_chip.\t_cxw_reg[0] .Q}, {dut.u_la32.u_chip.\t_b1_reg[27] .Q, dut.u_la32.u_chip.\t_b1_reg[26] .Q, dut.u_la32.u_chip.\t_b1_reg[25] .Q, dut.u_la32.u_chip.\t_b1_reg[24] .Q, dut.u_la32.u_chip.\t_b1_reg[23] .Q, dut.u_la32.u_chip.\t_b1_reg[22] .Q, dut.u_la32.u_chip.\t_b1_reg[21] .Q, dut.u_la32.u_chip.\t_b1_reg[20] .Q, dut.u_la32.u_chip.\t_b1_reg[19] .Q, dut.u_la32.u_chip.\t_b1_reg[18] .Q}, {dut.u_la32.u_chip.\t_b2_reg[27] .Q, dut.u_la32.u_chip.\t_b2_reg[26] .Q, dut.u_la32.u_chip.\t_b2_reg[25] .Q, dut.u_la32.u_chip.\t_b2_reg[24] .Q, dut.u_la32.u_chip.\t_b2_reg[23] .Q, dut.u_la32.u_chip.\t_b2_reg[22] .Q, dut.u_la32.u_chip.\t_b2_reg[21] .Q, dut.u_la32.u_chip.\t_b2_reg[20] .Q, dut.u_la32.u_chip.\t_b2_reg[19] .Q, dut.u_la32.u_chip.\t_b2_reg[18] .Q, dut.u_la32.u_chip.\t_b2_reg[17] .Q}, dut.u_la32.u_chip.cur);
`else
            $display("SY  f=%0d c=%0d A=%0d B=%0d P=%0d sydec=%0d sywin=%0d cur=%0d resp=%0d d9=%0d cutt=%0d", pf, cyc,
                     32'(dut.u_la32.u_chip.resp[dut.u_la32.u_chip.cur] >> 4), 32'(dut.u_la32.u_chip.sy_d9),
                     64'(dut.u_la32.u_chip.resp[dut.u_la32.u_chip.cur] >> 4) * 64'(dut.u_la32.u_chip.sy_d9),
                     dut.u_la32.u_chip.sy_decay, dut.u_la32.u_chip.sy_win, dut.u_la32.u_chip.cur,
                     dut.u_la32.u_chip.resp[dut.u_la32.u_chip.cur], dut.u_la32.u_chip.sy_d9, dut.u_la32.u_chip.cutterm_r);
            $display("SYR f=%0d c=%0d tp=%0h geseg=%0h seg=%0h segp=%0h isq=%0h sywin=%0d sya=%0d", pf, cyc,
                     dut.u_la32.u_chip.t_p, dut.u_la32.u_chip.ge_seg, dut.u_la32.u_chip.seg[dut.u_la32.u_chip.cur],
                     dut.u_la32.u_chip.segp[dut.u_la32.u_chip.cur], dut.u_la32.u_chip.sy_isq, dut.u_la32.u_chip.sy_win, dut.u_la32.u_chip.sy_a);
            $display("HP  f=%0d c=%0d hpl=%0h cxw=%0h b1hi=%0h b2hi=%0h cur=%0d state=%0d gesegp=%0h", pf, cyc,
                     dut.u_la32.u_chip.t_hpl[27:7], dut.u_la32.u_chip.t_cxw, dut.u_la32.u_chip.t_b1[27:18], dut.u_la32.u_chip.t_b2[27:17],
                     dut.u_la32.u_chip.cur, dut.u_la32.u_chip.state, dut.u_la32.u_chip.ge_segp);
`endif
`ifdef PROBE_SEGP
`ifdef PROBE_GATE
            $display("FUS f=%0d c=%0d cea2=%0d ceb2=%0d cem=%0d rstm=%0d A=%0h B=%0h Mreg=%0h C=%0h cin=%0d P=%0h Pseg=%0h", pf, cyc,
                     dut.u_la32.u_chip.p_0_out__0.CEA2, dut.u_la32.u_chip.p_0_out__0.CEB2, dut.u_la32.u_chip.p_0_out__0.CEM, dut.u_la32.u_chip.p_0_out__0.RSTM,
                     dut.u_la32.u_chip.p_0_out__0.A[24:0], dut.u_la32.u_chip.p_0_out__0.B, dut.u_la32.u_chip.p_0_out__0.m_reg[27:0],
                     dut.u_la32.u_chip.p_0_out__0.C[27:0], dut.u_la32.u_chip.p_0_out__0.CARRYIN, dut.u_la32.u_chip.p_0_out__0.P[27:0],
                     dut.u_la32.u_chip.p_0_out__0.P[17:9]);
            $display("SG3 f=%0d c=%0d ce=%0d D=%0h Q=%0h", pf, cyc, dut.u_la32.u_chip.\segp_reg[3][17] .CE,
                     {dut.u_la32.u_chip.\segp_reg[3][17] .D, dut.u_la32.u_chip.\segp_reg[3][16] .D, dut.u_la32.u_chip.\segp_reg[3][15] .D, dut.u_la32.u_chip.\segp_reg[3][14] .D, dut.u_la32.u_chip.\segp_reg[3][13] .D, dut.u_la32.u_chip.\segp_reg[3][12] .D, dut.u_la32.u_chip.\segp_reg[3][11] .D, dut.u_la32.u_chip.\segp_reg[3][10] .D, dut.u_la32.u_chip.\segp_reg[3][9] .D}, {dut.u_la32.u_chip.\segp_reg[3][17] .Q, dut.u_la32.u_chip.\segp_reg[3][16] .Q, dut.u_la32.u_chip.\segp_reg[3][15] .Q, dut.u_la32.u_chip.\segp_reg[3][14] .Q, dut.u_la32.u_chip.\segp_reg[3][13] .Q, dut.u_la32.u_chip.\segp_reg[3][12] .Q, dut.u_la32.u_chip.\segp_reg[3][11] .Q, dut.u_la32.u_chip.\segp_reg[3][10] .Q, dut.u_la32.u_chip.\segp_reg[3][9] .Q});
`else
            $display("SG3 f=%0d c=%0d we=%0d D=%0h Q=%0h", pf, cyc, (dut.u_la32.u_chip.state == 9 && dut.u_la32.u_chip.cur == 3),
                     dut.u_la32.u_chip.ge_segp[17:9], dut.u_la32.u_chip.segp[3][17:9]);
            $display("FUS f=%0d c=%0d phan=%0h rlf=%0h tp=%0h base=%0h gesegp=%0h", pf, cyc,
                     dut.u_la32.u_chip.t_phan[19:8], dut.u_la32.u_chip.t_rlf[19:4], dut.u_la32.u_chip.t_p, dut.u_la32.u_chip.ge_base, dut.u_la32.u_chip.ge_segp);
`endif
`endif
        end
    end
`endif
`endif

    initial forever begin                       // progress (flushed: the log is usually a file)
        #50_000_000;
        $display("[%0t] ev=%0d/%0d rec=%0d psram reads=%0d errs=%0d", $time, ev, n_ev, u_rec.rec,
                 u_ps0.chip.reads, u_ps0.chip.errors + u_ps1.chip.errors);
        $fflush();
    end
endmodule
