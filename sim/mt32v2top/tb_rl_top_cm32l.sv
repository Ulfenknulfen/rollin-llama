// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_top_cm32l.sv — CARD-TOP acceptance gate, REAL-ROM CM-32L persona.
//
// Patterned on sim/mt32top/tb_rl_top_mt32.sv, and product-authentic in the
// same way: nothing reaches into the DUT to make it work. The bulk BFM pushes
// CM32L_CONTROL.ROM to the 0x700000 window over the real link pins (from there
// it lands in the gate array's single flat byte-wide ROM BRAM, which
// synthesises EMPTY — no Roland data in the bitstream), then the piece-select
// halfword, then DONE. Both 512 KiB PCM banks and the event slots are
// preloaded into the PSRAM pair, and every LA32 prefetch goes out through
// rl_psram_bridge, rl_psram_ctrl and the chip models. The verdict comes back through the real
// UART telemetry frames (fmt 0x34).
//
// WHAT IS BEING RENDERED. Roland's own v1.02 control ROM, on our MCS-96 in its
// P8098 8-bit-bus configuration, on our model of Roland's SECOND-GENERATION
// board, driving the LA32 with the CM-32L reverb tables and the gen-2
// DAC transform, inside the card shell and split across the card's two
// clock domains, with the analogue VCA modelled as a digital gain. It boots
// for ~1405 ms of CM-32L time (the LCD sign-on is the anchor — 500 ms longer
// than the gen-1 firmware) before a single .evt event is retired.
//
// THE GOLDEN IS NOT COMPARABLE TO THE mt32 PERSONA'S. Same piece, same
// engine, DIFFERENT MACHINE: a different CPU bus width, different firmware, a
// different PCM ROM (1 MiB against 512 KiB), a different reverb table set, a
// different DAC transform and a VCA that mt32 does not have. Each persona's
// number is its own.
//
// GATES (see the Makefile):
//   a  boots to the LCD sign-on through the card shell, at the CM-32L's own
//      1405 ms, having executed the gen-2 reset sequence (CCB BD from 2018H)
//   b  renders piece 4 (piano_chord) to 19,200 frames, hash recorded
//   c  +bootphase sweep, 5 points, MUST collapse to one hash
//   d  two runs from clean give the same hash
//   e  live-mode smoke: a note injected on the card's MIDI path makes audio
//   +  `make vcactl`: the same render with the VCA bypassed, which must NOT
//      produce the same hash (a bypassed gain stage is invisible otherwise)
// =============================================================================

module tb_rl_top_cm32l;
    parameter int unsigned CTL_BYTES = 0;     // set by the Makefile (-G)
    parameter int MEM_MISS_DELAY = 0;          // PSRAM latency study: dut pass-through (-G)
    parameter [63:0]       CTL_ID    = 64'h0; // sha1[0:15] of the staged ROM
    // 0 = bypass (`make vcactl`, the positive control), 1 = the fitted law
    // (shipping), 2 = the superseded gain = duty/255.  See rl_top_cm32l.sv.
    parameter int          VCA_MODE  = 1;
    // -------------------------------------------------------------------------
    // RENDER SUPPORT.
    // -------------------------------------------------------------------------
    // Everything below is ADDITIVE and OFF BY DEFAULT: with no `-GWAV_FRAMES`
    // and no plusargs this tb is byte-for-byte the one that recorded
    // GOLD_V102, and `make gate` proves it.
    //
    // These options select any of the six event slots, wait for it to finish
    // and write what the card's I2S pins carried to a WAV file.
    //
    //   -GWAV_FRAMES=N  compile a WAV recorder on the card's own I2S PINS --
    //                   i.e. what the DAC sees, post-VCA, after the
    //                   serialiser.  0 (default) = no recorder at all.
    //   -GWAV_FILE="x"  where it goes.
    //   +piece=N        piece select (default 4, the golden's).
    //   +frames=N       expected frame count (default 19200, the golden's).
    //                   Must match the slot header's target_frames, which
    //                   `tools/mt32_mkmem.py` writes.
    parameter int          WAV_FRAMES = 0;
    parameter string       WAV_FILE   = "cm32l_render.wav";

    // -------------------------------------------------------------------------
    // WHICH CONTROL ROM, AND ITS GOLDEN.
    //
    // The firmware IS the control ROM here, so the acceptance hash is a
    // property of (HDL x ROM), not of the HDL alone.  One image is known to
    // this gate; the Makefile stages it and compiles its sha1 in as CTL_ID,
    // and the RESULT line names it, so a wrong-ROM run cannot look like a
    // clean run.
    //
    //   v1.02      roms/cm32l/CM32L_CONTROL.ROM
    //              sha1 a439fbb390da38cada95a7cbb1d6ca199cd66ef8
    //              the CM-32L / LAPC-I image everything here was written
    //              against.
    //              sign-on: " ****  Roland  **** " at 45.9 ms, then the idle
    //              screen "1 2 3 4 5 R .vol: 50" at 1405 ms.
    // -------------------------------------------------------------------------
    localparam [63:0] ID_V102  = 64'ha439fbb390da38ca;
    // FNV-1a-64 over the 65,536 bytes, computed here from the ctl.mem the tb
    // is ABOUT TO PUSH.  CTL_ID is what the staging tool claimed; this is what
    // is actually on the wire.  They are produced by different programs from
    // different files, so agreement means the stamp is telling the truth.
    localparam [63:0] FNV_V102 = 64'hec9ed2fd75af99e4;

    // -------------------------------------------------------------------------
    // THE cm32l GOLDEN — piece 4 (piano_chord), 19,200 frames, 31 bytes in.
    //
    //   HDL     : hdl/card/rl_top_cm32l.sv @ this commit, with
    //             hdl/mcs96/{mcs96_core,mcs96_sfr,mcs96_top,cm32l_board,
    //             mcs96_pacer}.sv, hdl/mt32/{mt32_la32,mt32_fetch,
    //             mt32_xing}.sv and mt32-hdl's la32_chip +
    //             breverb_chip
    //   PCM ROM : roms/cm32l/CM32L_PCM.ROM (1 MiB, BOTH banks)
    //   scene   : the piano-chord scene via tools/mt32_mkmem.py
    //   engine  : DAC_MODE 2 (GEN2), CM32L reverb personality
    //   VCA     : VCA_MODE 1 — the FITTED law, gain = (250 - duty)/250 as
    //             (250-duty)*262 >> 16, at the machine's own parked duty
    //             45H = 69: gain 0.7236 = -2.81 dB, against the -3.01 dB
    //             Roland's clamped table asks for (the
    //             0.2 dB gap is the tables' own quantisation floor).
    //             THE GOLDEN IS A FUNCTION OF THAT LAW: change VCA_D0/VCA_K
    //             or VCA_MODE and re-record.
    //   platform: Verilator RTL sim of the card top at the pins
    //
    // THE RECORDED GOLDEN.
    //   sign-on : 107 LCD writes, last byte C0, 1405.415 ms after the CPU
    //             release.  An entirely separate timebase implementation
    //             (harness-paid state times, not a pacer)
    //             puts that same flush at 1405.418 ms.  THREE
    //             MICROSECONDS APART, on a 1.4-second boot.  That is the
    //             corroboration that this is the right MACHINE and not merely
    //             a stable number, and it is the CM-32L's own figure: the
    //             gen-1 firmware signs on at 899 ms.
    //   VCA duty: 69 = 45H, measured off the PWM pin by counting high state
    //             times, matching the 45H read out of the register writes.
    //             Two implementations, one number.
    //   CCB     : BD from 2018H, the gen-2 reset sequence, out of the ROM that
    //             was pushed over the link.
    //
    //   MEASURED (earlier LA32 render): 19,200 frames, 31 bytes in,
    //             pwhold / midi_drop / job_ovf / health all zero, no link
    //             errors.  Audio, both sides of the VCA: pre peak 2800 rms
    //             387.2, post peak 2026 rms 280.2, ratio 0.7236 = the gain.
    //             keyons>=F000 = 3 (see the note at the check below).
    //             ~71 s wall for 2.03 s of sim time, single-threaded.
    //   MIDI    : byte 0 leaves the pacing FIFO 1405.558942 ms after the CPU
    //             release, i.e. MIDI_ARM_TICKS (4) engine ticks after the
    //             sign-on at 1405.415 ms.  IDENTICAL TO THE PICOSECOND across
    //             the bootphase sweep — which is the point of the arm, see
    //             below.
    //
    // TWO OTHER HASHES EXIST, and both are recorded because the reasons
    // are the interesting part.
    //
    // de57e30971428034 (the VCA_MODE=2 control) has the VCA law with the
    // SENSE OF THE CONTROL INVERTED: it applies gain = duty/255, so the parked
    // duty 69 attenuates by 11.35 dB where the machine wants 3.01 —
    // "correct, but quiet".  The firmware's own volume sweep shows duty
    // running 255 at volume 0 to 0 at volume 70 — the PWM drives an
    // ATTENUATION — and Roland's clamped amplitude table says what the VCA
    // must supply.  See the gain stage in rl_top_cm32l.sv.  `-GVCA_MODE=2`
    // reproduces that number bit for bit.
    //
    // 07056a3e1189a4ff is what a build WITHOUT the MIDI arm records: its
    // 5-point sweep split 2/3 (07056a3e1189a4ff for
    // bootphases 0 and 37, 905b23d8b82cafb2 for 100/300/767), and the
    // difference was traced with the +dump / +pwdump instruments below: the
    // first MIDI byte moved by 244 ns = ONE STATE TIME between the two groups,
    // because the replayer's first event came out of memory behind a refresh
    // counter that free-ran from fabric reset.  One state time moved one amp-ramp
    // write across an engine tick, and the whole envelope with it.  The fix is
    // in rl_top_cm32l.sv (THE MIDI ARM); the number above is from the fixed
    // design.  A gate that had merely been re-recorded on the failing build
    // would have been green, stable, and a lie about silicon.
    //
    // Expect it to move on ANY change to the CPU's instruction timing, the
    // front end's write ordering, MIDI_GAP_STATES, the release gate or the VCA
    // curve — all of those change WHICH TICK a parameter write lands in, or
    // what the sample is multiplied by. That is the point: it is a regression
    // signal, not a physical constant.
    // -------------------------------------------------------------------------
    // The activation rule is NARROW: a parked
    // slot given a pitch >= F000 stays parked (v1.02's one-shot-end arm re-keys
    // the slot it just tore down; on a full song that costs 3022 pseudo-KEYONs,
    // 15.8 % of slot capacity, and once or twice a play an audible 1-2 s buzz
    // ).  The narrowing removes only inaudible activity: piece 4 has 3 such
    // writes, all silent, and the golden is unmoved by it.
    //
    // Ramp semantics the golden depends on: a ramp PARKED at its target
    // re-fires its completion every INTERRUPT_TIME = 7 samples (it does not
    // raise exactly one).
    //
    // Why it matters HERE more than anywhere: v1.02 advances a partial's TVA
    // phase by exactly one step per completion (ISR 2F59, 3116..3121: read
    // EEC0[2p], +1, store; ==7 takes the 30CB teardown). A sustaining partial
    // whose ramp parked therefore stopped receiving the completions that walk
    // it to 7 -- its phase oscillated 4<->5 ~2500x, `state` stayed 0x20
    // (allocated, never freed), and the note-off had no effect because release
    // is driven off the same phase machine, so the partial drones on.
    //
    // GOLD_V102 is an RTL render of this tree's HDL with mt32-hdl's
    // la32_chip, the v1.02 image (sha1 a439fbb3...) and the sim/scenes
    // piano_chord scene. The duty, CCB and MIDI-instant notes above hold for
    // it. The VOLUME knob is rl_bulk_rx register 0xFFFF08, reset to full
    // scale (vol:100). GOLD_V102 is that default; GOLD_V102_MID is the
    // mid-scale level (+knob=200), reproduced bit for bit by the register path.
    localparam [63:0] GOLD_V102 = 64'h62d8ac007a8562a3;
    localparam [63:0] GOLD_V102_MID = 64'h6e73eb09df1bcd95;

    localparam bit    ROM_KNOWN = (CTL_ID == ID_V102);
    localparam [63:0] EXP_HASH  = GOLD_V102;
    int unsigned knob_arg = 32'h3FF;                   // +knob=<hex>: the VOLUME knob's A/D level
    bit knob_given = 1'b0;
    initial knob_given = $value$plusargs("knob=%h", knob_arg);
    wire [63:0] exp_hash = (knob_arg[9:0] == 10'h200) ? GOLD_V102_MID :
                           (knob_arg[9:0] == 10'h3FF) ? GOLD_V102 : 64'h0;   // other levels: no golden
    localparam [63:0] EXP_FNV   = FNV_V102;
    localparam string ROM_NAME  = (CTL_ID == ID_V102) ? "v1.02" : "UNKNOWN";

    // The +vcasweep points: the whole 0..100 range, dense where the two tables
    // part company (the clamp ends at 70) and including the ends.
    localparam int NVOL = 12;
    int vollist [0:NVOL-1] = '{0, 10, 20, 30, 40, 50, 60, 70, 80, 85, 90, 100};

    // Defaults ARE the golden's; the plusargs below only ever move them when
    // a long render asks for it.
    logic [31:0] EXP_FRAMES = 32'd19200;
    logic [7:0]  SEL_PIECE  = 8'h04;          // piano_chord, no demo loop
    localparam [7:0]  SEL_LIVE     = 8'h10;   // bit 4 = live mode
    localparam int    PAYB         = 40;

    // The machine's own numbers, from a trace of its boot.  Checked
    // rather than merely printed: a boot that signs on somewhere else is a
    // failure with a diagnosis, not a different hash.
    localparam real   SIGNON_MS    = 1405.4;  // the flush that latches signon
    localparam real   SIGNON_TOL   = 25.0;
    localparam [7:0]  EXP_CCB      = 8'hBD;   // from 2018H
    // 45H, NOT 45 decimal: the capture record quotes
    // PWM_CONTROL's value in hex ("last = 45 (duty 27.1%)"), and 69/255 is
    // 27.06 % while 45/255 would be 17.6 %.  The percentage is the check on
    // the radix.
    localparam [7:0]  EXP_VCA_DUTY = 8'h45;   // 69 = 27.1 % duty

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;

    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire        i2s_bck, i2s_lrck, i2s_din;


    // +lcdlog: every LCD byte; +banklog: every bank latch change
    bit lcdlog = 0, banklog = 0;
    initial begin lcdlog = $test$plusargs("lcdlog"); banklog = $test$plusargs("banklog"); end
    always @(posedge dut.clk_ctrl) if (lcdlog && dut.lcd_v)
        $display("[%0t] LCD %s %02x %c", $time, dut.lcd_ctrl ? "C" : "D", dut.lcd_byte,
                 (dut.lcd_byte >= 8'h20 && dut.lcd_byte < 8'h7f) ? dut.lcd_byte : 8'h2e);
    logic [5:0] bank_q = 6'h3f;
    always @(posedge dut.clk_ctrl) begin
        bank_q <= dut.u_board.bank_latch;
        if (banklog && dut.u_board.bank_latch != bank_q) $display("[%0t] BANK %02x", $time, dut.u_board.bank_latch);
    end

    int adn = 0, adw = 0; logic adb_q = 0;
    always @(posedge dut.clk_ctrl) begin
        adb_q <= dut.u_board.u_cpu.u_sfr.ad_busy;
        if (dut.u_board.u_cpu.u_sfr.ad_busy && !adb_q && adn < 40) begin
            adn++; $display("[%0t] ADGO ch%0d", $time, dut.u_board.u_cpu.u_sfr.ad_chan);
        end
        if (dut.u_board.u_cpu.u_sfr.sfr_wr && dut.u_board.u_cpu.u_sfr.sfr_addr == 8'h02 && adw < 40) begin
            adw++; $display("[%0t] ADCMD write %02x", $time, dut.u_board.u_cpu.u_sfr.sfr_wdata[7:0]);
        end
    end
    logic [9:0] ke_q = 10'h155;
    always @(posedge dut.clk_ctrl) begin ke_q <= dut.knob_eff; if (dut.knob_eff != ke_q && (dut.knob_eff[5:0]==0)) $display("[%0t] knob_eff %03x", $time, dut.knob_eff); end
    // +rampwin=<first-frame>: dump slot 2 port-0 ramp state per tick
        integer rpw = -1;
        initial void'($value$plusargs("rampwin=%d", rpw));
        always @(posedge dut.clk_root)
            if (rpw >= 0 && dut.out_valid && wt_frame >= rpw && wt_frame < rpw+70)
                $display("RMP f%0d rc0=%07x rt0=%07x ri0=%05x rcd=%0d pcut=%b pamp=%b live=%b pcm=%b",
                    wt_frame,
                    dut.u_la32.u_chip.rc0[2], dut.u_la32.u_chip.rt0[2],
                    dut.u_la32.u_chip.ri0[2], dut.u_la32.u_chip.rcd0[2],
                    dut.u_la32.u_chip.p_cut[2], dut.u_la32.u_chip.p_amp[2],
                    dut.u_la32.u_chip.live[2], dut.u_la32.u_chip.pcm[2]);

    // +slotdump=<frame>: dump all 32 slots' chip state at that frame
        integer sdf = -1;
        initial void'($value$plusargs("slotdump=%d", sdf));
        logic sd_done = 0;
        always @(posedge dut.clk_root)
            if (sdf >= 0 && wt_frame >= sdf && wt_frame < sdf+1100 && dut.out_valid) begin
                $display("STRM f%0d send=%0d,%0d ret=%0d,%0d mix=%0d,%0d vca=%0d,%0d y=%0d,%0d gain=%0d",
                    wt_frame,
                    $signed(dut.u_la32.send_l), $signed(dut.u_la32.send_r),
                    $signed(dut.u_la32.ret_l),  $signed(dut.u_la32.ret_r),
                    $signed(dut.u_la32.mix_l),  $signed(dut.u_la32.mix_r),
                    $signed(dut.vca_l), $signed(dut.vca_r),
                    $signed(dut.y_l), $signed(dut.y_r),
                    dut.vca_gain);
            end

    // Port contract guard: an access must arrive BETWEEN sample-
    // ticks, never inside one — the chip's write-wins collision rules assume
    // it (mid-tick r_req → engine-wins collisions → spurious/stale
    // completions → beeps/strays); the wrapper arbitrates tick vs port. This
    // monitor
    // keeps that property load-bearing: any overlap is a loud failure.
        integer cg_ovl = 0;
        always @(posedge dut.clk_root) begin
            if (dut.u_la32.r_req && dut.u_la32.r_we && dut.u_la32.chip_busy) begin
                cg_ovl = cg_ovl + 1;
                if (cg_ovl <= 20)
                    $display("CONTRACT-VIOLATION f%0d: r_req while chip busy (we=%b addr=%03x)",
                        wt_frame, dut.u_la32.r_we, dut.u_la32.r_addr);
            end
        end
        final if (cg_ovl != 0)
            $display("CONTRACT-VIOLATION TOTAL: %0d mid-tick access cycles", cg_ovl);
        final $display("CR_TICK_DROP %0d  CR_FRAME_REP %0d  CR_REP_MAX %0d  CR_TICK_DEFER %0d",
                       dut.u_la32.dbg_tick_drop,
                       dut.u_la32.dbg_frame_rep,
                       dut.u_la32.dbg_rep_max,
                       dut.u_la32.dbg_tick_defer);

    // stuck-catcher progress: print whenever the wrapper's max
    // unserviced-live duration advances — the frame tag locates the episode
    // in a +wtrace transcript.
        logic [7:0] sw_prev = 0;
        always @(posedge dut.clk_ctrl)
            if (dut.u_la32.dbg_stuck_dur != sw_prev) begin
                sw_prev <= dut.u_la32.dbg_stuck_dur;
                $display("STUCKWATCH f%0d: dur=%0d/8s slot=%0d pith=%02x ep=%0d",
                         wt_frame, dut.u_la32.dbg_stuck_dur,
                         dut.u_la32.dbg_stuck_slot,
                         dut.u_la32.dbg_stuck_pith,
                         dut.u_la32.dbg_stuck_ep);
            end

    // +wtrace=<file>: every LA32-window transaction, tagged with the audio
    // frame counter (sequence-comparable across variants)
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
    rl_top_cm32l #(
        .MEM_MISS_DELAY(MEM_MISS_DELAY),
        .TELEM_PERIOD_CLKS(98_304),           // 2 ms
        .PS_INIT_WAIT(200),                   // sim: shorten the PSRAM tPU wait
        .VCA_MODE(VCA_MODE)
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

    // -------------------------------------------------------------------------
    // THE DAC-FACING TAP.  rl_wav_rec decodes the card's own I2S stream, so
    // this is not a probe on an internal bus -- it is what leaves the chip,
    // post-VCA, post-serialiser.  Compiled in only when WAV_FRAMES > 0.
    // -------------------------------------------------------------------------
    logic wav_stop = 1'b0;
    generate
        if (WAV_FRAMES > 0) begin : g_wav
            wire wav_done;
            rl_wav_rec #(.RATE(32_000), .FRAMES(WAV_FRAMES), .FNAME(WAV_FILE))
                u_rec (.bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din),
                       .stop(wav_stop), .done(wav_done));
        end
    endgenerate

    // -------------------------------------------------------------------------
    // CARD-ONLY STRESS COUNTERS.  Here the crossing FIFO can back-pressure
    // (`pw_hold`) and the PCM
    // comes out of PSRAM while scanout and the CPU are using it, so these are
    // the numbers that say whether the real stack ever ran out of room.
    // The DUT's own pw_hold_cnt saturates at 255; over 175 s that is not
    // enough, so the tb keeps a 32-bit copy.
    // -------------------------------------------------------------------------
    int unsigned pwhold_cyc = 0;
    int unsigned evq_lvl_max = 0;
    always @(posedge dut.clk_ctrl) begin
        if (dut.fe_pwv && dut.pw_full) pwhold_cyc++;
        if (int'(dut.f_evq_lvl) > evq_lvl_max) evq_lvl_max = int'(dut.f_evq_lvl);
    end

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
    // service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)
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
    logic [7:0] ctl [0:131071];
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
    bit got_res, live_mode, nogolden, vca_sweep, mqburst_mode;
    // MCS-96 boot activity trace: with +cputrace, sample the CPU pc every
    // 2 ms so the boot phases separate (mk1-style delay-loop hunt).
    bit cputrace;
    always begin
        #2_000_000;
        if (cputrace)
            $display("CPC %0t %04x", $time, dut.u_board.u_cpu.dbg_pc);
    end

    bit  probe_mode, probe_sent;
    real probe_ms, t_probe_tx;
    logic [7:0] sel;
    real t_rel, t_sig;

    // -------------------------------------------------------------------------
    // AUDIO PROBES — both sides of the VCA.
    // nz_post is the liveness probe for gate (e), taken at the same place the
    // acceptance hash is: the card's own statement that audio is flowing.
    // nz_pre is the DIAGNOSIS: engine silent (both zero) and VCA shut (pre
    // nonzero, post zero) are different failures and must not look alike —
    // this persona's gain stage can mute the card all by itself.
    // -------------------------------------------------------------------------
    int  nz_pre = 0, nz_post = 0;
    int  pk_pre = 0, pk_post = 0;
    real sq_pre = 0.0, sq_post = 0.0;
    int  n_samp = 0;
    real t_first_nz = -1.0;     // when the first post-VCA nonzero frame lands
    always @(posedge dut.clk_root) if (dut.out_valid) begin
        n_samp++;
        if ((dut.mix_l | dut.mix_r) != 16'd0) nz_pre++;
        if ((dut.aud_l | dut.aud_r) != 16'd0) begin
            if (nz_post == 0) t_first_nz = $realtime;
            nz_post++;
        end
        if (dut.mix_l >  16'sd0 && int'(dut.mix_l) > pk_pre)  pk_pre  =  int'(dut.mix_l);
        if (dut.mix_l <  16'sd0 && -int'(dut.mix_l) > pk_pre) pk_pre  = -int'(dut.mix_l);
        if (dut.aud_l >  16'sd0 && int'(dut.aud_l) > pk_post)  pk_post =  int'(dut.aud_l);
        if (dut.aud_l <  16'sd0 && -int'(dut.aud_l) > pk_post) pk_post = -int'(dut.aud_l);
        sq_pre  += real'(int'(dut.mix_l)) * real'(int'(dut.mix_l));
        sq_post += real'(int'(dut.aud_l)) * real'(int'(dut.aud_l));
    end

    // -------------------------------------------------------------------------
    // +dump=<file> — every engine frame, pre- and post-VCA, with its index.
    // The instrument for "the hash moved but the level did not": diff two runs
    // and the FIRST differing line is the sample where the two renders parted,
    // which is the only thing that localises a phase-sensitivity to a
    // mechanism.  Off unless the plusarg is given.
    // -------------------------------------------------------------------------
    int dumpf = 0;
    int dump_ix = 0;
    string dumpname;
    // dump_ix is the AUDIO FRAME COUNTER and it advances whether or not the
    // frame dump is being written: +pwdump stamps every parameter write with
    // it, and a stamp that only counted when +dump was also given would make
    // the parameter log timeless.
    always @(posedge dut.clk_root) if (dut.out_valid) begin
        if (dumpf != 0)
            $fwrite(dumpf, "%0d %0d %0d %0d %0d\n", dump_ix,
                    dut.mix_l, dut.mix_r, dut.aud_l, dut.aud_r);
        dump_ix++;
    end

    // +pwdump=<file> — every ENGINE parameter write, stamped with the audio
    // frame index above. Pairs with +dump: the frame dump says WHEN two runs
    // parted, this says WHICH write moved.
    int pwf = 0;
    string pwname;
    always @(posedge dut.clk_root) if (pwf != 0 && dut.e_pwv)
        $fwrite(pwf, "%0d slot=%0d reg=%0d data=%04x\n", dump_ix,
                dut.e_pws, dut.e_pwr, dut.e_pwd);

    // -------------------------------------------------------------------------
    // +sched=<file>: DETERMINISTIC REPLAY OF A TIMED MIDI LOG.
    // -------------------------------------------------------------------------
    // The piece replayer paces events off `soc_tick` from the LCD sign-on, so
    // a piece render is deterministic by construction and every bootphase
    // produces the same audio.  On the card, MIDI arrives from the host over
    // USB, the RP2040 and the service UART at whatever times the host
    // managed, so two plays of the same messages differ in their send times.
    // The piece replayer cannot express that jitter, so this mode injects
    // the logged send times instead.
    //
    // Format, one message per line, as extracted from the sender:
    //     <host_send_ms> <source_ms> <hex byte> [<hex byte> ...]
    // Field 1 is when the host actually put the message on the wire; that is
    // the number honoured here.  NOTHING IS RE-QUANTISED: the only shaping
    // applied is the card's own, i.e. the 4.096 Mbaud service UART's byte time
    // and whatever the pacing FIFO does downstream, as on the card.
    // Bytes that cannot go out on time because the previous one is still
    // shifting are counted (`sched_defer`), not silently dropped.
    localparam int SCHED_MAX = 12000;
    int          sched_n = 0;
    real         sched_ms   [0:SCHED_MAX-1];
    int          sched_len  [0:SCHED_MAX-1];
    logic [7:0]  sched_b    [0:SCHED_MAX-1][0:7];
    string       schedname;
    int          sched_defer = 0;
    real         sched_worst_defer = 0.0;

    task automatic load_sched(input string fn);
        int fh, code, nb;
        string line;
        real t1, t2;
        int v;
        fh = $fopen(fn, "r");
        if (fh == 0) begin
            $display("FATAL: cannot open schedule %s", fn); $finish;
        end
        sched_n = 0;
        while (!$feof(fh) && sched_n < SCHED_MAX) begin
            code = $fgets(line, fh);
            if (code <= 0) break;
            if (line.len() < 3) continue;
            if (line[0] == "#") continue;
            // "<ms> <ms> HH HH HH"
            code = $sscanf(line, "%f %f", t1, t2);
            if (code != 2) continue;
            nb = 0;
            begin
                int pos, hi;
                string tok;
                pos = 0;
                // skip the two numeric fields
                for (int f = 0; f < 2; f++) begin
                    while (pos < line.len() && line[pos] == " ") pos++;
                    while (pos < line.len() && line[pos] != " ") pos++;
                end
                while (pos < line.len() && nb < 8) begin
                    while (pos < line.len() &&
                           (line[pos] == " " || line[pos] == "\t")) pos++;
                    hi = pos;
                    while (pos < line.len() && line[pos] != " " &&
                           line[pos] != "\t" && line[pos] != "\n" &&
                           line[pos] != "\r") pos++;
                    if (pos > hi) begin
                        tok = line.substr(hi, pos - 1);
                        if ($sscanf(tok, "%h", v) == 1) begin
                            sched_b[sched_n][nb] = 8'(v);
                            nb++;
                        end
                    end else pos++;   // MUST advance: a trailing \n is neither
                                      // a space to skip nor a token character
                                      // to consume, and without this the loop
                                      // spins at simulation time zero -- which
                                      // looks exactly like a hung simulator.
                end
            end
            if (nb > 0) begin
                sched_ms[sched_n]  = t1;
                sched_len[sched_n] = nb;
                sched_n++;
            end
        end
        $fclose(fh);
        $display("schedule %s: %0d messages, %0.3f .. %0.3f ms (host send times)",
                 fn, sched_n, sched_ms[0], sched_ms[sched_n-1]);
    endtask

    // -------------------------------------------------------------------------
    // +phase=<file> +pslot=<n> [+pslot2=<n>] — v1.02 PARTIAL-STATE TRACE.
    // -------------------------------------------------------------------------
    // The gen-2 equivalents of the gen-1 E400/E500/E502/E582 arrays, located by
    // disassembling this ROM's EXTINT ISR at 2F59 (listing
    // in the report). The ISR indexes them by idx = partial*2:
    //
    //   EDC0[2p]  partial state      (0x80 = free)      <- gen-1 E400
    //   EEC0[2p]  TVA phase counter  (2F59 ISR, 3116..3121: read, +1, store;
    //                                 ==7 -> 30CB tear the partial down)
    //   EF00[2p]  TVF phase counter  (same shape at 2FFF..300A)
    //   EF80[2p]  shadowed MODE byte (bit 7 = PCM)      <- gen-1 E582
    //   EE00/EE01/EE80[2p], F200/F201[2p]  per-partial envelope + timbre data
    //
    // SRAM is `sram[0:32767]` in cm32l_gatearray with the C000-FFFF window
    // aliasing it, so index = addr - 0xC000. Sampled once per engine tick and
    // logged ONLY on change, so a 56 s wedge costs a handful of lines rather
    // than five million.
    int    phf = 0;
    string phname;
    int    pslot = -1, pslot2 = -1;
    logic [7:0] ph_prev [0:1][0:5];
    bit         ph_init = 0;
    function automatic logic [7:0] sram_at(input int unsigned addr);
        sram_at = dut.u_board.u_ga.sram[addr - 32'h0000C000];
    endfunction
    task automatic phase_sample(input int slot, input int which);
        logic [7:0] v [0:5];
        int idx;
        if (slot < 0) return;
        idx = slot * 2;
        v[0] = sram_at(32'h0000EDC0 + idx);      // state
        v[1] = sram_at(32'h0000EEC0 + idx);      // TVA phase
        v[2] = sram_at(32'h0000EF00 + idx);      // TVF phase
        v[3] = sram_at(32'h0000EF80 + idx);      // MODE shadow
        v[4] = sram_at(32'h0000EE00 + idx);      // per-partial
        v[5] = sram_at(32'h0000EE01 + idx);      // per-partial
        if (!ph_init ||
            v[0] !== ph_prev[which][0] || v[1] !== ph_prev[which][1] ||
            v[2] !== ph_prev[which][2] || v[3] !== ph_prev[which][3] ||
            v[4] !== ph_prev[which][4] || v[5] !== ph_prev[which][5]) begin
            $fwrite(phf, "%0d slot=%0d state=%02x tva_phase=%02x tvf_phase=%02x mode=%02x ee00=%02x ee01=%02x\n",
                    dump_ix, slot, v[0], v[1], v[2], v[3], v[4], v[5]);
            for (int k = 0; k < 6; k++) ph_prev[which][k] = v[k];
        end
    endtask
    // F480[part] is indexed by PART, not partial, and its bit 0 is the
    // condition that pins the phase at 6 (ISR 322F..323A). Sixteen bytes
    // covers every part; logged as a blob, on change only.
    logic [7:0] f480_prev [0:15];
    bit         f480_init = 0;
    always @(posedge dut.clk_root) if (phf != 0 && dut.out_valid) begin
        bit chg;
        phase_sample(pslot, 0);
        phase_sample(pslot2, 1);
        ph_init = 1;
        chg = !f480_init;
        for (int k = 0; k < 16; k++)
            if (sram_at(32'h0000F480 + k) !== f480_prev[k]) chg = 1;
        if (chg) begin
            $fwrite(phf, "%0d F480:", dump_ix);
            for (int k = 0; k < 16; k++) begin
                f480_prev[k] = sram_at(32'h0000F480 + k);
                $fwrite(phf, " %02x", f480_prev[k]);
            end
            $fwrite(phf, "\n");
            f480_init = 1;
        end
    end

    // First MIDI byte out of the pacing FIFO, relative to the CPU release. The
    // whole piece is timed from it, so it must be a function of the state-time
    // grid alone — see the arm in rl_top_cm32l.sv. Printed every run.
    real t_mi0 = 0.0;
    always @(posedge dut.clk_ctrl)
        if (dut.mi_stb && t_mi0 == 0.0) t_mi0 = $realtime;

    // -------------------------------------------------------------------------
    // +vcasweep — DERIVE THE VCA LAW FROM THE FIRMWARE.
    // -------------------------------------------------------------------------
    // Walks MASTER VOLUME over the whole range by SysEx (System Area 10 00 16)
    // and, at each setting, records three things: what the firmware DISPLAYS
    // (the LCD's own "vol: NN", i.e. the value it believes it has), the PWM
    // duty it programs (the analogue half of its volume control, recovered
    // from the pin), and the amp-ramp targets it writes for a note (the
    // digital half). Those three together are the whole volume path of the
    // gen-2 machine, measured rather than assumed.
    //
    // The point of the exercise: the LAPC-I control ROM's table is the
    // MT-32's `106.31 - 16*log2(V)` clamped at 8. Roland reused the MT-32
    // table and clamped it, so the attenuation the clamp REMOVED is exactly
    // what the VCA has to supply, and this sweep is what pairs that
    // requirement with a duty.
    //
    // The last three LCD DATA bytes: the volume field of the idle screen.
    logic [7:0] lcd_s0 = 8'h20, lcd_s1 = 8'h20, lcd_s2 = 8'h20;
    always @(posedge dut.clk_ctrl) if (dut.lcd_v && !dut.lcd_ctrl) begin
        lcd_s0 <= lcd_s1; lcd_s1 <= lcd_s2; lcd_s2 <= dut.lcd_byte;
    end

    // ER_AMP_RAMP (window reg 4'h9) writes into the engine, captured in
    // order after a note-on. The 16-bit word is {inc, target}.
    logic       amp_cap = 1'b0;
    int         amp_n = 0;
    logic [15:0] amp_v [0:3];
    always @(posedge dut.clk_root)
        if (amp_cap && dut.e_pwv && dut.e_pwr == 4'h9 && amp_n < 4) begin
            amp_v[amp_n] = dut.e_pwd;
            amp_n++;
        end

    // System Area 10 00 16 = MASTER VOLUME; cks = -(sum of addr+data) & 7F.
    task automatic send_master_vol(input int vol);
        logic [7:0] v, cks;
        v   = 8'(vol) & 8'h7F;
        cks = (8'h00 - (8'h10 + 8'h00 + 8'h16 + v)) & 8'h7F;
        uart_tx_byte(8'hF0); uart_tx_byte(8'h41); uart_tx_byte(8'h10);
        uart_tx_byte(8'h16); uart_tx_byte(8'h12);
        uart_tx_byte(8'h10); uart_tx_byte(8'h00); uart_tx_byte(8'h16);
        uart_tx_byte(v);     uart_tx_byte(cks);   uart_tx_byte(8'hF7);
    endtask

    task automatic report_vca();
        real rms_pre, rms_post;
        rms_pre  = (n_samp > 0) ? $sqrt(sq_pre  / real'(n_samp)) : 0.0;
        rms_post = (n_samp > 0) ? $sqrt(sq_post / real'(n_samp)) : 0.0;
        // gain is read from the DUT's own multiplier, not recomputed here: a
        // tb that models the law it is checking cannot catch the law being
        // wrong (which is exactly how the first VCA shipped inverted).
        $display("CM32L_VCA vca_mode=%0d duty=%0d gain=%0.4f (%0.2f dB) | pre  peak=%0d rms=%0.1f | post peak=%0d rms=%0.1f | ratio=%0.4f",
                 VCA_MODE, dut.vca_sel, real'(dut.vca_mul) / 65536.0,
                 20.0 * $log10((real'(dut.vca_mul) + 0.5) / 65536.0),
                 pk_pre, rms_pre, pk_post, rms_post,
                 (rms_pre > 0.0) ? rms_post / rms_pre : 0.0);
    endtask

    initial begin
        if (CTL_BYTES == 0) begin
            $display("FATAL: CTL_BYTES not set"); $finish;
        end
        begin : long_render_opts
            int pv, fv;
            if ($value$plusargs("piece=%d", pv)) begin
                SEL_PIECE = 8'(pv);
                $display("piece select overridden to %0d", pv);
            end
            if ($value$plusargs("frames=%d", fv)) begin
                EXP_FRAMES = 32'(fv);
                $display("expected frames overridden to %0d", fv);
            end
            if (WAV_FRAMES > 0)
                $display("WAV recorder on the I2S pins (post-VCA, what the DAC sees): %s, up to %0d frames", WAV_FILE, WAV_FRAMES);
        end
        schedname = "";
        if ($value$plusargs("sched=%s", schedname)) begin
            load_sched(schedname);
            live_mode = 1;                     // no piece; the host drives
        end
        live_mode = live_mode | $test$plusargs("live");
        mqburst_mode = $test$plusargs("mqburst");
        nogolden  = $test$plusargs("nogolden");
        vca_sweep = $test$plusargs("vcasweep");
        if (vca_sweep) live_mode = 1;      // no piece; we drive the MIDI path
        // signon boundary probe: inject ONE note-on at t_rel + <ms> (which may
        // land BEFORE the sign-on) and measure whether/when it sounds. Pure
        // measurement — the sweep target interprets the CM32L_PROBE lines.
        probe_mode = 0;
        cputrace = $test$plusargs("cputrace");
        if ($value$plusargs("signon_probe=%f", probe_ms)) begin
            probe_mode = 1;
            live_mode  = 1;                // no piece; we drive the MIDI path
            $display("signon probe: note-on at release + %0.1f ms", probe_ms);
        end
        if ($value$plusargs("pwdump=%s", pwname)) begin
            pwf = $fopen(pwname, "w");
            $display("dumping every engine parameter write to %s", pwname);
        end
        if ($value$plusargs("phase=%s", phname)) begin
            phf = $fopen(phname, "w");
            void'($value$plusargs("pslot=%d", pslot));
            void'($value$plusargs("pslot2=%d", pslot2));
            $display("v1.02 partial-state trace to %s (slots %0d, %0d)",
                     phname, pslot, pslot2);
        end
        if ($value$plusargs("dump=%s", dumpname)) begin
            dumpf = $fopen(dumpname, "w");
            $display("dumping every engine frame to %s", dumpname);
        end

        // ---- ROM identity, before anything else -----------------------------
        // Printed unconditionally so every log says which firmware produced
        // it, and cross-checked two ways: the Makefile's stamp (CTL_ID, from
        // shasum of the .ROM) against the tb's own hash of ctl.mem.
        ctl_hash = ctl_fnv64(CTL_BYTES);
        $display("CTLROM %s  sha1=%016x  fnv=%016x  %0d bytes  (VCA_MODE=%0d)",
                 ROM_NAME, CTL_ID, ctl_hash, CTL_BYTES, VCA_MODE);
        if (!ROM_KNOWN) begin
            $display("%s: control ROM sha1 %016x is not one this gate knows",
                     nogolden ? "NOTE" : "FAIL", CTL_ID);
            $display("  known: %016x v1.02 (roms/cm32l/CM32L_CONTROL.ROM)",
                     ID_V102);
            if (!nogolden) begin
                $display("  re-record with `make record` and add the golden.");
                $display("*** CM32L-CARDTOP-FAIL: unknown control ROM ***");
                $finish;
            end
        end else if (ctl_hash !== EXP_FNV) begin
            // The stamp and the bytes disagree: ctl.mem was replaced after the
            // tb was built, or staged from something else entirely. Nothing
            // downstream of this is meaningful.
            $display("*** CM32L-CARDTOP-FAIL: ctl.mem is not the stamped ROM ***");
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
                $display("*** CM32L-MQBURST-PASS ***");
            else
                $display("*** CM32L-MQBURST-FAIL: %0d error(s) ***", errors);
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
        // control ROM -> the 0x700000 fill window. One bulk halfword per PAIR
        // of ROM bytes: low byte = ROM[2i], high byte = ROM[2i+1]. This board
        // has ONE flat byte-wide ROM (no even/odd split), and the gate array
        // writes rom[2i]/rom[2i+1] from the two halves — so the wire format is
        // the same one the mt32 pusher uses. The window acks without touching
        // PSRAM, so full link rate cannot overrun the drain.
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
        $display("[%0t] boot_done — piece %02x, waiting for the CM-32L to boot",
                 $time, sel);

        // The CPU release: the state-time grid, the VCA measurement window and
        // the firmware's own clock all start here, so the sign-on time is
        // measured from this edge and not from t=0.
        wait (dut.brd_rst_n);
        t_rel = $realtime;

        // signon probe: fire the note at its offset from THIS edge, in
        // parallel with the sign-on wait below (the offset may precede it).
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
        begin : sw
            realtime t0; t0 = $realtime;
            while (!dut.signon && ($realtime - t0) < 4.0e9) #1_000_000;
            if (!dut.signon) begin
                $display("FAIL: no LCD sign-on; arstate=%0d dbg_boot=%04x ccb=%02x/%0d",
                         dut.arstate, dut.dbg_boot, dut.ccb_byte, dut.ccb_seen);
                errors++;
            end
        end
        if (dut.signon) begin
            t_sig = $realtime;
            $display("[%0t] SIGN-ON: %0d LCD writes, last byte %02x, %0.3f ms after release  [gate a]",
                     $time, dut.lcd_cnt, dut.lcd_last, (t_sig - t_rel) / 1.0e6);
            // The 1405.4 ms corroboration holds for the REAL-TIME boot only:
            // live mode turbo-boots (rl_top_cm32l pace_turbo, one state time
            // per clk_ctrl until the sign-on), so the sign-on lands early by
            // design there and the wall-clock check is meaningless.
            if (!live_mode &&
                (((t_sig - t_rel) / 1.0e6) < (SIGNON_MS - SIGNON_TOL) ||
                 ((t_sig - t_rel) / 1.0e6) > (SIGNON_MS + SIGNON_TOL))) begin
                $display("FAIL: sign-on at %0.3f ms, expected %0.1f +-%0.1f (boot trace)",
                         (t_sig - t_rel) / 1.0e6, SIGNON_MS, SIGNON_TOL);
                errors++;
            end
        end

        // ---- gate (a), the gen-2 half: the CCB really was read --------------
        // This is the earliest thing the machine does that a
        // gen-1 board does not, and it comes out of the ROM that was pushed —
        // so it is evidence about the DATA as well as about the model.
        if (!dut.ccb_seen) begin
            $display("FAIL: no CCB read — the BH reset sequence did not run");
            errors++;
        end else if (dut.ccb_byte !== EXP_CCB) begin
            $display("FAIL: CCB %02x from 2018H, expected %02x",
                     dut.ccb_byte, EXP_CCB);
            errors++;
        end else
            $display("[%0t] CCB %02x read from 2018H (gen-2 reset sequence)",
                     $time, dut.ccb_byte);

        if (vca_sweep) begin
            // ---- the volume-law sweep (not a gate; a measurement) ----------
            #300_000_000;                      // let the idle loop settle (and the MT-32 2.x knob ramp)
            $display("VCASWEEP_BEGIN  columns: vol duty lcd amp0 amp1 amp2 amp3");
            for (int vi = 0; vi < NVOL; vi++) begin
                send_master_vol(vollist[vi]);
                #150_000_000;                  // 150 ms: 11 bytes at 322 us
                                               // through the pacing FIFO, then
                                               // the firmware's own service
                                               // tick (2.44 ms) many times over
                amp_n = 0; amp_cap = 1'b1;
                uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h64);
                #120_000_000;                  // note-on burst + its ramps
                amp_cap = 1'b0;
                $display("VCASWEEP vol=%0d duty=%0d lcd=\"%c%c%c\" amp=%04x,%04x,%04x,%04x n=%0d",
                         vollist[vi], dut.vca_sel, lcd_s0, lcd_s1, lcd_s2,
                         amp_v[0], amp_v[1], amp_v[2], amp_v[3], amp_n);
                uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h00);
                #80_000_000;                   // note-off + release
            end
            $display("VCASWEEP_END");
            $finish;
        end

        if (live_mode) begin
            if (schedname.len() > 0) begin : sched_replay
                // ---- DETERMINISTIC REPLAY OF A LOGGED PLAY ------------------
                // Anchor: the LCD sign-on.  That is the same anchor the piece
                // replayer uses (`midi_replayer`'s rst_n is `brd_rst_n &
                // signon`), so a schedule render and a piece render share a
                // time origin and their WAVs are directly comparable.
                real t_anchor, due, now, tail_ms;
                int  i, j;
                t_anchor = $realtime;
                $display("[%0t] SCHEDULE REPLAY: anchor = sign-on, %0d messages",
                         $time, sched_n);
                for (i = 0; i < sched_n; i++) begin
                    due = t_anchor + sched_ms[i] * 1.0e6;      // ms -> ns
                    now = $realtime;
                    if (due > now) #(due - now);
                    else begin
                        // The previous message was still shifting out. This is
                        // the card's own 4.096 Mbaud limit, so it is REPORTED
                        // rather than corrected.
                        sched_defer++;
                        if ((now - due) / 1.0e6 > sched_worst_defer)
                            sched_worst_defer = (now - due) / 1.0e6;
                    end
                    for (j = 0; j < sched_len[i]; j++)
                        uart_tx_byte(sched_b[i][j]);
                    if ((i % 1000) == 0)
                        $display("[%0t] sched %0d/%0d at %0.1f ms (deferred %0d)",
                                 $time, i, sched_n, sched_ms[i], sched_defer);
                end
                tail_ms = 6000.0;
                $display("[%0t] schedule complete: %0d messages, %0d deferred, worst %0.3f ms; %0.0f ms tail",
                         $time, sched_n, sched_defer, sched_worst_defer, tail_ms);
                #(tail_ms * 1.0e6);
                wav_stop = 1'b1;
                #1_000_000;
                report_vca();
                $display("CM32L_SCHED file=%s msgs=%0d deferred=%0d worst_defer_ms=%0.3f nz_pre=%0d nz_post=%0d",
                         schedname, sched_n, sched_defer, sched_worst_defer,
                         nz_pre, nz_post);
                $display("CM32L_STRESS pwhold_cycles=%0d evq_lvl_max=%0d job_ovf=%0d evq_ovf=%0d pwhold_cnt8=%0d",
                         pwhold_cyc, evq_lvl_max, dut.fe_job_ovf,
                         dut.fe_evq_ovf, dut.pw_hold_cnt);
                if (pwhold_cyc != 0)
                    $display("FINDING: pw_hold fired for %0d cycles", pwhold_cyc);
                if (dut.fe_job_ovf !== 16'd0)
                    $display("FINDING: job FIFO overflowed %0d times", dut.fe_job_ovf);
                if (dut.fe_evq_ovf !== 16'd0)
                    $display("FINDING: completion queue overflowed %0d times", dut.fe_evq_ovf);
                $display("*** CM32L-SCHED-DONE ***");
                $finish;
            end

            // ---- signon boundary probe -------------------------------------
            // One note at a chosen offset from CPU release; report whether
            // and WHEN it sounded. No pass/fail here — the sweep interprets.
            if (probe_mode) begin
                wait (probe_sent);
                #800_000_000;              // 800 ms of observation after tx
                report_vca();
                $display("CM32L_PROBE off_ms=%0.1f signon_ms=%0.3f tx_ms=%0.3f nz_pre=%0d nz_post=%0d first_nz_ms=%0.3f",
                         probe_ms, (t_sig - t_rel) / 1.0e6,
                         (t_probe_tx - t_rel) / 1.0e6, nz_pre, nz_post,
                         (t_first_nz < 0.0) ? -1.0 : (t_first_nz - t_rel) / 1.0e6);
                $display("*** CM32L-PROBE-DONE ***");
                $finish;
            end

            // ---- gate (e): live-mode smoke ---------------------------------
            // A single-note scene, on the card's own MIDI path: bytes go
            // in on the service UART, through the same pacing FIFO the
            // replayer feeds, out of the byte-level serial injector into the
            // firmware. No golden — the question is only whether a note played
            // through the whole shell makes audio come out of the VCA.
            #20_000_000;                       // let the idle loop settle
            if ($test$plusargs("knobmove")) begin
                $display("[%0t] knob -> 200", $time);
                frame_start(8'hA5, 24'hFFFF08); send_byte(8'h00); send_byte(8'h02); frame_end();
                #100_000_000;
                $display("[%0t] knob -> 3FF", $time);
                frame_start(8'hA5, 24'hFFFF08); send_byte(8'hFF); send_byte(8'h03); frame_end();
                #100_000_000;
            end
            if ($test$plusargs("sysexvol")) begin
                $display("[%0t] sysex master volume 100", $time);
                uart_tx_byte(8'hF0); uart_tx_byte(8'h41); uart_tx_byte(8'h10); uart_tx_byte(8'h16);
                uart_tx_byte(8'h12); uart_tx_byte(8'h10); uart_tx_byte(8'h00); uart_tx_byte(8'h16);
                uart_tx_byte(8'h64); uart_tx_byte(8'h76); uart_tx_byte(8'hF7);
                #100_000_000;
            end
            $display("[%0t] live: injecting 91 3C 64 (ch2 note-on C4 vel 100)",
                     $time);
            uart_tx_byte(8'h91); uart_tx_byte(8'h3C); uart_tx_byte(8'h64);
            #300_000_000;                      // 300 ms of note
            if (dut.mq_drop !== 8'd0) begin
                $display("FAIL: mq_drop=%0d on a 3-byte live note", dut.mq_drop);
                errors++;
            end
            report_vca();
            if (nz_pre > 1000 && nz_post == 0) begin
                $display("*** CM32L-LIVE-FAIL: the engine plays but the VCA is SHUT (duty %0d) ***",
                         dut.vca_sel);
                errors++;
            end
            if (nz_post > 1000 && errors == 0)
                $display("*** CM32L-LIVE-PASS: %0d nonzero output frames (%0d pre-VCA) ***",
                         nz_post, nz_pre);
            else
                $display("*** CM32L-LIVE-FAIL: %0d nonzero frames (%0d pre-VCA), %0d error(s) ***",
                         nz_post, nz_pre, errors);
            $finish;
        end

        // ---- run the scene through the whole card stack --------------------
        begin : pw
            realtime tp; tp = $realtime;
            while (dut.arstate != 4'd5) begin
                #1_000_000;
                if ($realtime - tp >= 2.0e8) begin
                    tp = $realtime;
                    $display("[%0t] arstate=%0d frames=%0d inj=%0d dbg_boot=%04x duty=%0d nz=%0d",
                             $time, dut.arstate, dut.frames_ctrl, dut.injected,
                             dut.dbg_boot, dut.vca_sel, nz_post);
                end
            end
        end
        wav_stop = 1'b1;                    // finalize the RIFF sizes, if any
        $display("[%0t] autorun complete", $time);
        $display("MIDI byte 0 injected %0.6f ms after the CPU release",
                 (t_mi0 - t_rel) / 1.0e6);
        report_vca();

        // ---- verdict via the REAL telemetry path ---------------------------
        got_res = 0;
        for (tries = 0; tries < 8 && !got_res; tries++) begin
            recv_frame(fr, fok);
            if (!fok) continue;
            if (fr[2] !== 8'h34) begin
                $display("FAIL: telemetry fmt byte %02x != 34", fr[2]);
                errors++; break;
            end
            if (fr[2+3][0]) begin              // hash_valid (sticky)
                got_res = 1;
                for (k = 0; k < 8; k++) rhash[8*k +: 8]   = fr[2+9+k];
                for (k = 0; k < 4; k++) rframes[8*k +: 8] = fr[2+5+k];
                // injected: payload [17:20], the live counter; it resets with
                // the replayer when the board drops back into reset
                for (k = 0; k < 4; k++) rinj[8*k +: 8] = fr[2+17+k];
                $display("CM32L_RESULT bootphase=%0d ctlrom=%s(%016x) vcamode=%0d duty=%0d hash=%016x frames=%0d injected=%0d",
                         bp, ROM_NAME, CTL_ID, VCA_MODE, fr[2+32],
                         rhash, rframes, rinj);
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
                $display("CM32L_STRESS pwhold_cycles=%0d evq_lvl_max=%0d job_ovf=%0d evq_ovf=%0d pwhold_cnt8=%0d",
                         pwhold_cyc, evq_lvl_max, dut.fe_job_ovf,
                         dut.fe_evq_ovf, dut.pw_hold_cnt);
                if (pwhold_cyc != 0) begin
                    $display("FAIL: the crossing FIFO back-pressured the front end for %0d cycles",
                             pwhold_cyc); errors++;
                end
                if (dut.fe_evq_ovf !== 16'd0) begin
                    $display("FAIL: completion queue overflowed %0d times",
                             dut.fe_evq_ovf); errors++;
                end
                $display("telemetry: piece%0d signon=%02x lcd=%04x pwhold=%0d midi_drop=%0d job_ovf=%0d health=%02x duty=%0d keyons=%0d",
                         fr[2+1], fr[2+4], {fr[2+22], fr[2+21]},
                         fr[2+27], fr[2+28], {fr[2+30], fr[2+29]}, fr[2+31],
                         fr[2+32], {fr[2+39], fr[2+38]});
                // Diagnostics that are failures, not curiosities: a dropped
                // parameter write or a dropped MIDI byte means the render is
                // not the render the firmware asked for, and a watchdog /
                // unimplemented-opcode / halt on a real-ROM boot is a bug
                //.
                // [27] carries the wrapper's live wedge-probe snapshot
                // (diagnostic, not a gate).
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
                // THE VCA, in the frame. The duty is the machine's, not ours:
                // v1.02 parks PWM_CONTROL at 45 (27.1 %) and holds it there
                //. 0 would mean the card is muting itself.
                // Knob-dependent: at the old mid-scale park the sticky value is
                // the parked 45H; at full scale the machine runs the VCA wide
                // open (duty 0, see CM32L_VCA) and the sticky LAST NONZERO value
                // is its boot-time FFH.
                if (fr[2+32] !== ((knob_arg[9:0] == 10'h200) ? EXP_VCA_DUTY : 8'hFF)) begin
                    $display("FAIL: VCA duty %0d != %0d — the firmware is not driving the volume CV where it always has",
                             fr[2+32], (knob_arg[9:0] == 10'h200) ? EXP_VCA_DUTY : 8'hFF);
                    errors++;
                end
                // THE >= F000 PITCH-WRITE COUNTER, carried so silicon can be
                // watched. NOT a pass/fail. It counts what the
                // FIRMWARE writes on the window bus, not what the front end
                // does with it, so the narrowing of the activation
                // rule does NOT change it: still 3 here, still 0 on the gen-1
                // board. Zero would be the surprise, so it is reported and
                // only its ABSENCE is called out.
                if ({fr[2+39], fr[2+38]} === 16'd0)
                    $display("NOTE: keyons>=F000 is 0. Expected nonzero on v1.02 (its one-shot-end arm stores FFxx over the pitch pair it just parked); if this stays 0 across pieces, the FIRMWARE behaviour has changed.");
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
            $display("*** CM32L-CARDTOP-PASS: Roland's %s ROM renders through the card shell ***",
                     ROM_NAME);
        else
            $display("*** CM32L-CARDTOP-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    // Sim-time cap.  60 s is ample for every gate here (piece 4 is 2.03 s of
    // machine time), and it is DELIBERATELY not generous: a gate that hangs
    // should say so in a minute, not tie up a machine.  A render of a long MIDI
    // file needs longer, so `+simcap=<seconds>` raises it, and only that.
    initial begin
        int cap_s;
        cap_s = 60;
        if ($value$plusargs("simcap=%d", cap_s))
            $display("sim-time cap raised to %0d s", cap_s);
        #(real'(cap_s) * 1.0e9);
        $display("*** CM32L-CARDTOP-TIMEOUT ***  arstate=%0d frames=%0d dbg_boot=%04x nz=%0d after %0d s",
                 dut.arstate, dut.frames_ctrl, dut.dbg_boot, nz_post, cap_s);
        $finish;
    end
endmodule
