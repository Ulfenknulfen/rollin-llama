// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_top_mt32.sv — CARD-TOP acceptance gate, REAL-ROM MT-32 persona.
//
// Product-authentic: nothing reaches into the DUT to make it work. The bulk BFM pushes
// MT32_CONTROL.ROM to the 0x700000 window over the real link pins (from there
// it lands in the gate array's ROM BRAM, which synthesises EMPTY — no Roland
// data in the bitstream), then the piece-select halfword, then DONE. The PCM
// ROM and the event slots are preloaded into the PSRAM pair, and every LA32
// prefetch goes out through rl_psram_bridge, rl_psram_ctrl and the chip
// models. The
// verdict comes back through the real UART telemetry frames.
//
// WHAT IS BEING RENDERED. Roland's own control ROM, on our MCS-96, on our
// model of Roland's board, driving the LA32 — inside the card shell and
// split across the card's two clock domains. It boots for ~900 ms of MT-32 time (the LCD
// sign-on is the anchor: 901.2 ms on v1.07) before a
// single .evt event is retired.
//
// THE GOLDEN IS PER-ROM. The firmware is the user's control ROM, so there is
// one acceptance number per image; the Makefile stages one, compiles its sha1
// in, and this tb prints it beside the hash. Default = the shipping v1.07.
//
// THE GOLDEN BELONGS TO THIS PLATFORM. MIDI arrives at 31250 baud through
// the MCS-96 serial port, the master volume follows the VOLUME knob register
// (full scale, vol:100, by default) and the reverb level is the firmware's
// 5. A model of the same machine with a different MIDI arrival model or
// volume renders a different number.
//
// GATES (see the Makefile):
//   a  boots to the LCD sign-on through the card shell
//   b  renders piece 4 (piano_chord) to 19,200 frames, hash recorded
//   c  +bootphase sweep, 5 points, MUST collapse to one hash
//   d  two runs from clean give the same hash
//   e  live-mode smoke: a note injected on the card's MIDI path makes audio
// =============================================================================

module tb_rl_top_mt32;
    parameter int unsigned CTL_BYTES = 0;     // set by the Makefile (-G)
    parameter int MEM_MISS_DELAY = 0;          // PSRAM latency study: dut pass-through (-G)
    parameter [63:0]       CTL_ID    = 64'h0; // sha1[0:15] of the staged ROM

    // -------------------------------------------------------------------------
    // WHICH CONTROL ROM, AND ITS GOLDEN.
    //
    // The firmware IS the control ROM here, so the acceptance hash is a
    // property of (HDL x ROM), not of the HDL alone.  The Makefile stages
    // the ROM and compiles its sha1 in as CTL_ID, and the RESULT line names
    // it, so a wrong-ROM run cannot look like a clean run.
    //
    //   v1.07      roms/mt32/MT32_CONTROL.ROM
    //              sha1 b083518fffb7f66b03c23b7eb4f868e62dc5a987
    //              sign-on " ver1.07 10 Oct, 87 "
    //              *** THE SHIPPING ROM, the one the card runs. ***
    //
    // A different dump compiles in as UNKNOWN: the gate still runs with
    // +nogolden and reports its hash, it just has no recorded golden.
    // -------------------------------------------------------------------------
    localparam [63:0] ID_V107  = 64'hb083518fffb7f66b;
    // FNV-1a-64 over the 65,536 bytes, computed here from the ctl.mem the tb
    // is ABOUT TO PUSH.  CTL_ID is what the staging tool claimed; this is what
    // is actually on the wire.  They are produced by different programs from
    // different files, so agreement means the stamp is telling the truth.
    localparam [63:0] FNV_V107 = 64'h7177005a31269c1e;

    // -------------------------------------------------------------------------
    // THE mt32 GOLDENS — piece 4 (piano_chord), 19,200 frames, 31 bytes in.
    //
    // Common to both values:
    //   HDL     : hdl/card/rl_top_mt32.sv @ this commit, with
    //             hdl/mcs96/{mcs96_core,mcs96_sfr,mcs96_top,mt32_board,
    //             mcs96_pacer}.sv, hdl/mt32/{mt32_la32,mt32_fetch,
    //             mt32_xing}.sv and mt32-hdl's la32_chip +
    //             breverb_chip
    //   PCM ROM : roms/mt32/MT32_PCM.ROM
    //   scene   : the piano-chord scene via tools/mt32_mkmem.py
    //   engine  : DAC_MODE 1 (GEN1)
    //   platform: Verilator RTL sim of the card top at the pins
    //
    // GOLD_V107 — THE SHIPPING GOLDEN, on the v1.07 image; what a bare
    //   `make gate` checks (v1.07 is the shipped control ROM).
    //   sign-on: 103 LCD writes, 901.195 ms after the CPU release.
    //
    // CORROBORATION that this is the right MACHINE, not just a stable number:
    // an independent timebase implementation running this firmware puts the
    // sign-on screen at the same millisecond of MT-32 time, so the firmware
    // really is retiring at 4.000 M state times/s.
    //
    // Expect the golden to move on ANY change to the CPU's instruction
    // timing, the front end's write ordering, MIDI_GAP_STATES, or the release
    // gate — all of those change WHICH TICK a parameter write lands in. That
    // is the point: it is a regression signal, not a physical constant.
    // -------------------------------------------------------------------------
    //
    // Ramp semantics the golden depends on: a ramp PARKED at its target
    // re-fires its completion every INTERRUPT_TIME = 7 samples (it does not
    // raise exactly one).
    //
    // A completion re-asserts promptly after each ISR ack rather than being
    // withheld. Suppressing the re-raises breaks the firmware's envelope
    // service: on the cm32l persona a sustaining partial's TVA phase
    // oscillates 4<->5, never reaches 7, and the note drones on.
    //
    // GOLD_V107 is an RTL render of this tree's HDL with mt32-hdl's
    // la32_chip, the v1.07 image (sha1 b083518f...) and the sim/scenes
    // piano_chord scene via tools/mt32_mkmem.py. The VOLUME knob is
    // rl_bulk_rx register 0xFFFF08, reset to full scale (vol:100). GOLD_V107
    // is that default; GOLD_V107_MID is the mid-scale level (+knob=200),
    // reproduced bit for bit by the register path.
    localparam [63:0] GOLD_V107 = 64'hffbb3e2582bec65d;
    localparam [63:0] GOLD_V107_MID = 64'h14f9d2fa9aa749d0;

    localparam bit    ROM_KNOWN = (CTL_ID == ID_V107);
    localparam [63:0] EXP_HASH  = GOLD_V107;
    int unsigned knob_arg = 32'h3FF;                   // +knob=<hex>: the VOLUME knob's A/D level
    bit knob_given = 1'b0;
    initial knob_given = $value$plusargs("knob=%h", knob_arg);
    wire [63:0] exp_hash = (knob_arg[9:0] == 10'h200) ? GOLD_V107_MID :
                           (knob_arg[9:0] == 10'h3FF) ? GOLD_V107 : 64'h0;   // other levels: no golden
    localparam [63:0] EXP_FNV   = FNV_V107;
    localparam string ROM_NAME  = ROM_KNOWN ? "v1.07" : "UNKNOWN";

    localparam [31:0] EXP_FRAMES   = 32'd19200;
    localparam [7:0]  SEL_PIECE    = 8'h04;   // piano_chord, no demo loop
    localparam [7:0]  SEL_LIVE     = 8'h10;   // bit 4 = live mode
    localparam int    PAYB         = 40;

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;

    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire        i2s_bck, i2s_lrck, i2s_din;

        final $display("CR_TICK_DROP %0d  CR_WFIFO_OVF %0d  CR_ST_DRY %0d",
                       dut.u_la32.dbg_tick_drop,
                       dut.u_la32.dbg_wfifo_ovf,
                       dut.u_la32.dbg_st_dry);
        final $display("CR_FRAME_REP %0d  CR_REP_MAX %0d  CR_TICK_DEFER %0d",
                       dut.u_la32.dbg_frame_rep,
                       dut.u_la32.dbg_rep_max,
                       dut.u_la32.dbg_tick_defer);
        // adapter handshake trace, +crwin=<first-frame> (200-frame window)
        integer crw = -1;
        initial void'($value$plusargs("crwin=%d", crw));
        logic [31:0] st_reads_q;
        logic [15:0] st_dry_q;
        logic [5:0] pv_q;
        wire [5:0] pv = {dut.u_la32.chip_irq, dut.u_la32.irq_c,
                         dut.u_la32.sf_busy, dut.u_la32.ev_valid,
                         dut.u_la32.la32_int, dut.fe_int};
        always @(posedge dut.clk_ctrl) begin
            pv_q <= pv;
            if (crw >= 0 && wt_frame >= crw && wt_frame < crw+200 && pv != pv_q)
                $display("CRW f%0d t%0t irq=%b irqc=%b busy=%b evv=%b int=%b fe=%b byte=%02x",
                         wt_frame, $time, pv[5], pv[4], pv[3], pv[2], pv[1], pv[0],
                         dut.u_la32.ev_byte);
            if (crw >= 0 && wt_frame >= crw && wt_frame < crw+200
                && (dut.u_la32.dbg_st_reads != st_reads_q
                    || dut.u_la32.dbg_st_dry != st_dry_q))
                $display("CRR f%0d t%0t reads=%0d dry=%0d evv=%b fe=%b",
                         wt_frame, $time,
                         dut.u_la32.dbg_st_reads,
                         dut.u_la32.dbg_st_dry,
                         dut.u_la32.ev_valid, dut.fe_int);
            st_reads_q <= dut.u_la32.dbg_st_reads;
            st_dry_q   <= dut.u_la32.dbg_st_dry;
        end

    // +audump=<file>: one "l r" hex pair per sample tick (both variants)
    integer adf = 0;
    string  adfn;
    initial if ($value$plusargs("audump=%s", adfn)) adf = $fopen(adfn, "w");
    always @(posedge dut.clk_root)
        if (adf != 0 && dut.out_valid)
            $fwrite(adf, "%04x %04x\n", dut.mix_l & 16'hFFFF, dut.mix_r & 16'hFFFF);

    // +wtrace=<file>: every LA32-window transaction, tagged with the audio
    // frame counter (sequence-comparable across variants; W addr data / R data)
    integer wtf = 0;
    string  wtfn;
    integer wt_frame = 0;
    initial if ($value$plusargs("wtrace=%s", wtfn)) wtf = $fopen(wtfn, "w");
    always @(posedge dut.clk_root) if (dut.out_valid) wt_frame <= wt_frame + 1;
    always @(posedge dut.clk_ctrl)
        if (wtf != 0 && dut.la32_v) begin
            if (dut.la32_we)
                $fwrite(wtf, "%0d W %04x %02x\n", wt_frame, dut.la32_addr, dut.la32_wdata);
            else
                $fwrite(wtf, "%0d R %04x %02x\n", wt_frame, dut.la32_addr, dut.la32_rdata);
        end
    rl_top_mt32 #(
        .TELEM_PERIOD_CLKS(98_304),           // 2 ms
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

    // ---- bulk-link master BFM (as unit-proven) -----------------------------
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

    // ---- service-UART transmitter (the card's live MIDI path) --------------
    // 8N1; service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    task automatic uart_tx_byte(input [7:0] b);
        int i;
        uart_rx_i = 1'b0; #(UBIT_NS);            // start
        for (i = 0; i < 8; i++) begin uart_rx_i = b[i]; #(UBIT_NS); end
        uart_rx_i = 1'b1; #(2.0 * UBIT_NS);            // stop + idle
    endtask

    // ---- UART telemetry decoder --------------------------------------------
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

    // control ROM image (hex bytes, from tools/mt32_mkmem.py)
    logic [7:0] ctl [0:65535];
    initial $readmemh("ctl.mem", ctl);

    // FNV-1a-64 over the bytes that will actually go out on the link pins.
    function automatic logic [63:0] ctl_fnv64(input int n);
        logic [63:0] h;
        int i;
        h = 64'hcbf29ce484222325;
        for (i = 0; i < n; i++) begin
            h = h ^ {56'd0, ctl[i]};
            h = h * 64'h00000100000001b3;
        end
        return h;
    endfunction
    logic [63:0] ctl_hash;

    logic [7:0] fr [$];
    bit fok;
    int k, tries, bp;
    logic [63:0] rhash;
    logic [31:0] rframes, rinj;
    bit got_res, live_mode, nogolden, mqburst_mode;
    // MCS-96 boot activity trace (mirrors cm32ltop's +cputrace)
    bit cputrace;
    always begin
        #2_000_000;
        if (cputrace)
            $display("CPC %0t %04x", $time, dut.u_board.u_cpu.dbg_pc);
    end

    bit  probe_mode, probe_sent;
    real probe_ms, t_probe_tx, t_rel, t_sig;
    logic [7:0] sel;

    // Liveness probe for gate (e): the FINAL mixed output, at the same place
    // the acceptance hash is taken. `heard` is the DUT's own first-nonzero
    // latch, so this is the card's own statement that audio is flowing.
    int nz_frames = 0;
    real t_first_nz = -1.0;     // when the first nonzero mixed frame lands
    always @(posedge dut.clk_root)
        if (dut.out_valid && ((dut.mix_l | dut.mix_r) != 16'd0)) begin
            if (nz_frames == 0) t_first_nz = $realtime;
            nz_frames++;
        end

    initial begin
        if (CTL_BYTES == 0) begin
            $display("FATAL: CTL_BYTES not set"); $finish;
        end
        live_mode = $test$plusargs("live");
        mqburst_mode = $test$plusargs("mqburst");
        // signon boundary probe (mirrors sim/cm32ltop): one note-on at
        // release + <ms>, report whether/when it sounded. Measurement only.
        probe_mode = 0;
        cputrace = $test$plusargs("cputrace");
        if ($value$plusargs("signon_probe=%f", probe_ms)) begin
            probe_mode = 1;
            live_mode  = 1;
            $display("signon probe: note-on at release + %0.1f ms", probe_ms);
        end
        nogolden  = $test$plusargs("nogolden");

        // ---- ROM identity, before anything else -----------------------------
        // Printed unconditionally so every log says which firmware produced
        // it, and cross-checked two ways: the Makefile's stamp (CTL_ID, from
        // shasum of the .ROM) against the tb's own hash of ctl.mem.
        ctl_hash = ctl_fnv64(CTL_BYTES);
        $display("CTLROM %s  sha1=%016x  fnv=%016x  %0d bytes",
                 ROM_NAME, CTL_ID, ctl_hash, CTL_BYTES);
        if (!ROM_KNOWN) begin
            $display("%s: control ROM sha1 %016x is not one this gate knows",
                     nogolden ? "NOTE" : "FAIL", CTL_ID);
            $display("  known: %016x v1.07", ID_V107);
            if (!nogolden) begin
                $display("  re-record with `make record` and add the golden.");
                $display("*** MT32-CARDTOP-FAIL: unknown control ROM ***");
                $finish;
            end
        end else if (ctl_hash !== EXP_FNV) begin
            // The stamp and the bytes disagree: ctl.mem was replaced after the
            // tb was built, or staged from something else entirely. Nothing
            // downstream of this is meaningful.
            $display("*** MT32-CARDTOP-FAIL: ctl.mem is not the stamped ROM ***");
            $display("  stamp %s claims fnv %016x, ctl.mem hashes %016x",
                     ROM_NAME, EXP_FNV, ctl_hash);
            $display("  fix: make restage build");
            $finish;
        end
        sel       = live_mode ? (SEL_PIECE | SEL_LIVE) : SEL_PIECE;

        // (behavioral) MMCM lock + post-lock reset stretch (2^18 @ 49.152)
        #9_000_000;

        // 65-beat rx_valid burst into the live-MIDI FIFO. Force the
        // board out of reset so mq_drop is not held at 0; drain is idle.
        if (mqburst_mode) begin
            force dut.brd_rst_n = 1'b1;
            repeat (2) @(posedge dut.clk_ctrl);
            for (int i = 0; i < 65; i++) begin
                @(posedge dut.clk_ctrl);
                force dut.rx_valid = 1'b1;
                force dut.rx_byte  = 8'(i);
            end
            @(posedge dut.clk_ctrl);
            force dut.rx_valid = 1'b0;
            @(posedge dut.clk_ctrl);
            if (dut.mq_drop == 8'd0) begin
                $display("FAIL: mq_drop stayed 0 after 65-beat rx_valid burst");
                errors++;
            end else
                $display("mq_drop=%0d after 65-beat rx_valid burst", dut.mq_drop);
            if (errors == 0)
                $display("*** MT32-MQBURST-PASS ***");
            else
                $display("*** MT32-MQBURST-FAIL: %0d error(s) ***", errors);
            $finish;
        end

        // +bootphase=N: extra clk24m cycles before the boot push. Shifts the
        // arrival of boot_done — and therefore the arstate-1 arm — against the
        // FREE-RUNNING 768-cycle tick divider. On silicon that shift is the
        // RP2040's push timing, which is not tick-quantized;
        // an unaligned release once produced five hashes in ten
        // boots on the mt32 persona. Here the release gate must absorb it, and
        // gate (c) is the proof.
        bp = 0;
        if ($value$plusargs("bootphase=%d", bp)) begin
            $display("[%0t] bootphase +%0d clk24m cycles", $time, bp);
            repeat (bp) @(posedge clk24m);
        end

        // ---- push boot data over the real link pins ------------------------
        // control ROM -> the 0x700000 fill window. One bulk halfword per
        // 16-bit ROM word: low byte = ROM[2i] (the even/"rom_e" half), high
        // byte = ROM[2i+1] (the odd/"rom_o" half). The window acks without
        // touching PSRAM, so full link rate cannot overrun the drain.
        $display("[%0t] pushing %0d ctlrom bytes to the window", $time, CTL_BYTES);
        frame_start(8'hA5, 24'h700000);
        for (k = 0; k < CTL_BYTES; k += 2) begin
            send_byte(ctl[k]);
            send_byte(ctl[k+1]);
        end
        frame_end();
        // piece select: rl_bulk_rx register 0xFFFF06 (was the PSRAM halfword @ EV_BASE + 0x3FFFF)
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte(sel); send_byte(8'h00);
        frame_end();
        // +knob=<hex>: the VOLUME knob's A/D level (rl_bulk_rx 0xFFFF08, reset
        // 3FF = vol:100). +knob=200 is the old mid-scale park (vol:50), which
        // reproduces the goldens recorded before the register existed.
        if (knob_given) begin
            frame_start(8'hA5, 24'hFFFF08);
            send_byte(knob_arg[7:0]); send_byte({6'd0, knob_arg[9:8]});
            frame_end();
            $display("[%0t] volume knob register = 0x%03x", $time, knob_arg[9:0]);
        end
        frame_start(8'h5A, 24'h0);             // DONE
        frame_end();

        wait (dut.boot_done);
        $display("[%0t] boot_done — piece %02x, waiting for the MT-32 to boot",
                 $time, sel);

        wait (dut.brd_rst_n);
        t_rel = $realtime;
        if (probe_mode) begin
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
        end

        // ---- gate (a): the machine reaches its own sign-on ------------------
        fork
            begin : signon_timeout
                #3_000_000_000;                // 3 s: sign-on is at ~899 ms
                $display("FAIL: no LCD sign-on; arstate=%0d dbg_boot=%04x",
                         dut.arstate, dut.dbg_boot);
                errors++;
            end
            wait (dut.signon);
        join_any
        disable signon_timeout;
        if (dut.signon) begin
            t_sig = $realtime;
            $display("[%0t] SIGN-ON: %0d LCD writes, last byte %02x  [gate a]",
                     $time, dut.lcd_cnt, dut.lcd_last);
        end

        if (live_mode) begin
            // ---- signon boundary probe -------------------------------------
            if (probe_mode) begin
                wait (probe_sent);
                #800_000_000;              // 800 ms of observation after tx
                $display("MT32_PROBE off_ms=%0.1f signon_ms=%0.3f tx_ms=%0.3f nz=%0d first_nz_ms=%0.3f",
                         probe_ms, (t_sig - t_rel) / 1.0e6,
                         (t_probe_tx - t_rel) / 1.0e6, nz_frames,
                         (t_first_nz < 0.0) ? -1.0 : (t_first_nz - t_rel) / 1.0e6);
                $display("*** MT32-PROBE-DONE ***");
                $finish;
            end

            // ---- gate (e): live-mode smoke ---------------------------------
            // A single-note scene, on the card's own MIDI path: bytes go
            // in on the service UART, through the same pacing FIFO the
            // replayer feeds, out of the byte-level serial injector into the
            // firmware. No golden — the question is only whether a note played
            // through the whole shell makes audio come out of the dacmix.
            #20_000_000;                       // let the idle loop settle
            $display("[%0t] live: injecting 91 3C 64 (ch2 note-on C4 vel 100)",
                     $time);
            uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h64);
            #300_000_000;                      // 300 ms of note
            if (dut.mq_drop !== 8'd0) begin
                $display("FAIL: mq_drop=%0d on a 3-byte live note", dut.mq_drop);
                errors++;
            end
            if (nz_frames > 1000 && errors == 0)
                $display("*** MT32-LIVE-PASS: %0d nonzero output frames ***",
                         nz_frames);
            else begin
                $display("*** MT32-LIVE-FAIL: %0d nonzero frames, %0d error(s) ***",
                         nz_frames, errors);
            end
            $finish;
        end

        // ---- run the scene through the whole card stack --------------------
        fork
            begin : progress
                forever begin
                    #200_000_000;              // every 0.2 s of sim time
                    $display("[%0t] arstate=%0d frames=%0d inj=%0d dbg_boot=%04x nz=%0d",
                             $time, dut.arstate, dut.frames_ctrl, dut.injected,
                             dut.dbg_boot, nz_frames);
                end
            end
            wait (dut.arstate == 4'd5);
        join_any
        disable progress;
        $display("[%0t] autorun complete", $time);

        // ---- verdict via the REAL telemetry path ---------------------------
        got_res = 0;
        for (tries = 0; tries < 8 && !got_res; tries++) begin
            recv_frame(fr, fok);
            if (!fok) continue;
            if (fr[2] !== 8'h33) begin
                $display("FAIL: telemetry fmt byte %02x != 33", fr[2]);
                errors++; break;
            end
            if (fr[2+3][0]) begin              // hash_valid (sticky)
                got_res = 1;
                for (k = 0; k < 8; k++) rhash[8*k +: 8]   = fr[2+9+k];
                for (k = 0; k < 4; k++) rframes[8*k +: 8] = fr[2+5+k];
                // injected: payload [17:20], the live counter; it resets with
                // the replayer when the board drops back into reset
                for (k = 0; k < 4; k++) rinj[8*k +: 8] = fr[2+17+k];
                $display("MT32_RESULT bootphase=%0d ctlrom=%s(%016x) hash=%016x frames=%0d injected=%0d",
                         bp, ROM_NAME, CTL_ID, rhash, rframes, rinj);
                if (!nogolden && rhash !== exp_hash) begin
                    $display("FAIL: hash %016x != %016x (golden for %s)",
                             rhash, exp_hash, ROM_NAME);
                    errors++;
                end
                if (rframes !== EXP_FRAMES) begin
                    $display("FAIL: frames %0d != %0d", rframes, EXP_FRAMES);
                    errors++;
                end
                if (fr[2+1] !== {5'b0, SEL_PIECE[2:0]}) begin
                    $display("FAIL: piece %0d != %0d", fr[2+1], SEL_PIECE[2:0]);
                    errors++;
                end
                $display("telemetry: piece%0d signon=%02x lcd=%04x pwhold=%0d midi_drop=%0d job_ovf=%0d health=%02x",
                         fr[2+1], fr[2+4], {fr[2+22], fr[2+21]},
                         fr[2+27], fr[2+28], {fr[2+30], fr[2+29]}, fr[2+31]);
                // Diagnostics that are failures, not curiosities: a dropped
                // parameter write or a dropped MIDI byte means the render is
                // not the render the firmware asked for, and a watchdog /
                // unimplemented-opcode / halt on a real-ROM boot is a bug
                //.
                if (fr[2+27] !== 8'd0) begin
                    $display("FAIL: %0d pw_hold cycles (crossing FIFO undersized)",
                             fr[2+27]); errors++;
                end
                if (fr[2+28] !== 8'd0) begin
                    $display("FAIL: %0d MIDI bytes dropped", fr[2+28]); errors++;
                end
                if ({fr[2+30], fr[2+29]} !== 16'd0) begin
                    $display("FAIL: front-end job FIFO overflowed %0d times",
                             {fr[2+30], fr[2+29]}); errors++;
                end
                if (fr[2+31] !== 8'd0) begin
                    $display("FAIL: machine health byte %02x (wdt/unimpl/halt)",
                             fr[2+31]); errors++;
                end
                // [4] bit 1 = the STICKY sign-on. Bit 0 is run-scoped and is
                // back at 0 here, because the board is in reset at arstate 5.
                if (fr[2+4][1] !== 1'b1) begin
                    $display("FAIL: telemetry says the machine never signed on");
                    errors++;
                end
            end
        end
        if (!got_res) begin
            $display("FAIL: no hash_valid frame in %0d frames", tries);
            errors++;
        end
        if (fr.size() >= PAYB + 3 && fr[2+33] !== 8'd0) begin
            $display("FAIL: bulk err_cnt %0d after clean push", fr[2+33]);
            errors++;
        end

        if (errors == 0)
            $display("*** MT32-CARDTOP-PASS: Roland's %s ROM renders through the card shell ***",
                     ROM_NAME);
        else
            $display("*** MT32-CARDTOP-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    initial begin
        #60_000_000_000;                       // 60 s sim-time cap
        $display("*** MT32-CARDTOP-TIMEOUT ***  arstate=%0d frames=%0d dbg_boot=%04x nz=%0d",
                 dut.arstate, dut.frames_ctrl, dut.dbg_boot, nz_frames);
        $finish;
    end

    // Front-panel display write observer (sim/models/rl_disp_mon.sv): the
    // gate array's LCD FIFO/control writes. Silent without +displog=.
    rl_disp_mon #(.NAME("mt32")) u_dmon (
        .clk(dut.u_board.clk), .v(dut.u_board.lcd_v),
        .rs(!dut.u_board.lcd_ctrl), .data(dut.u_board.lcd_byte),   // rs = 1 means data, as on the SC-55
        .frames(dut.frames_ctrl));

endmodule
