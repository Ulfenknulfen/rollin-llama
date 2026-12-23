// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// mt32_la32.sv — LA32 subsystem for the mt32/cm32l card tops.
//
// Wraps la32_chip.sv from the mt32-hdl submodule (ext/mt32-hdl,
// github.com/eivindbohler/mt32-hdl, rtl/la32_chip.sv), read in place at
// build time. The submodule commit pins the version. The .md files cited
// here are in ext/mt32-hdl/la32/. Fixes to the chip go
// to mt32-hdl, never here. Chip behavior notes
// that matter to this wrapper: every F-family pitch value is terminal
// (parks a live slot; inert beyond the register on a parked one —
// cancellation attaches to the live->idle transition, so a natural death's
// END survives a later disposal write), and r_ack is REGISTERED (the write
// drain below waits for it). The 0x00-discard guard and the settle delay
// below are kept as belt-and-braces; with this chip they should never fire
// (dbg_race_retry counts any that do).
//
// One module owns the whole LA32 path (window decode, engine, PCM fetch,
// reverb and the DAC mix):
//   - WINDOW WRITES (ctrl): gate-array window traffic goes to the chip's
//     byte register port verbatim — the pan negation, ramp-port swap and
//     pitch-write activation live inside the part, where regport.md
//     says they are. r_addr = (cpu-0xC00)>>1 on gen 1, (cpu-0xC00) on
//     gen 2 (the two boards' only host-side step difference). Writes cross
//     ctrl->root through a 512-deep FIFO sized for the chip's ~40-clk
//     per-access service cost (see the FIFO block); the drain waits r_ack.
//   - STATUS DELIVERY (ctrl): the chip retires one event per R[0] read, so
//     the read must reach the chip — but the CPU's window read wants its
//     byte on the launch cycle. The adapter IS the machine's async delivery
//     stage (the same asynchrony math-ramp.md's completion delay models):
//     when the chip's level irq is up it fetches R[0] across the CDC,
//     latches the byte, and only then raises EXTINT; the ISR's 0x0C00 read
//     answers from the latch combinationally and re-arms the fetch. An
//     unprompted read answers 0x00 = the chip's own nothing-pending byte.
//   - DEMAND FETCH (root): wm_* maps pin-for-pin onto mt32_fetch's PCM
//     request/response channel; there is no separate prefetcher in this path.
//   - REVERB PORTS (ctrl): the Boss chip's 0400/0800 ports + SO latch are
//     outside the LA32 window on both boards (regport.md §7.3); decode per
//     the recovered packing (REV_TIME_SHIFT = 1 gen 1 / 0 gen 2)
//     and hand mode/time/level to the breverb instance directly.
//   - INSTRUMENT MIX (root): the chip conditions its streams internally per
//     generation (engine.md §6, placement included), so the mix here is
//     only what belongs to the surrounding machine: dry + send + the
//     174/256-gained conditioned return, clipped (the Analog stage's sum).
// =============================================================================
`default_nettype none

module mt32_la32 #(
    parameter bit          GEN2     = 1'b0,
    parameter bit          CM32L    = 1'b0,   // breverb table set
    parameter logic [23:0] PCM_BASE = 24'h0
) (
    // ---- ctrl domain (49.152) ---------------------------------------------
    input  wire        clk_ctrl,
    input  wire        ctrl_rst,
    // gate-array window slave (byte lane, 0C00-0FFE decoded upstream)
    input  wire        cw_v,
    input  wire        cw_we,
    input  wire [15:0] cw_addr,
    input  wire [7:0]  cw_wdata,
    output wire [7:0]  cw_rdata,      // combinational, launch cycle
    // Boss reverb ports (non-window) + SO latch reverb bank bits
    input  wire        aux_v,
    input  wire        aux_we,
    input  wire [15:0] aux_addr,
    input  wire [7:0]  aux_wdata,
    input  wire [1:0]  so_rev_bank,   // SO[2:1]; bit index 1 = MODE[1]
    input  wire        rev_mt32,      // clk_root: MT-32 reverb tables on a CM32L build (MT-32 2.0x)
    // interrupt to the CPU (EXTINT polarity as the window always presented it)
    output logic       la32_int,

    // ---- root domain (24.576) ---------------------------------------------
    input  wire        clk_root,
    input  wire        root_rst,
    input  wire        tick,           // 32 kHz sample strobe
    // demand fetch -> mt32_fetch's PCM channel
    output logic        pcm_req_valid,
    input  wire         pcm_req_ready,
    output logic [23:0] pcm_addr,
    input  wire         pcm_resp_valid,
    input  wire  [15:0] pcm_resp_data,
    output logic        pcm_resp_pop,
    // final instrument stream
    output wire         out_valid,
    output wire signed [15:0] mix_l,
    output wire signed [15:0] mix_r,

    // ---- telemetry ---------------------------------------------------------
    output logic [15:0] dbg_wfifo_ovf,  // window-write FIFO full on a write
    output logic [31:0] dbg_st_reads,   // ISR status reads answered
    output logic [15:0] dbg_st_dry,     // status reads answered with no latch
    output logic [15:0] dbg_tick_drop,  // ticks or samples lost: mt32_outbuf full
    output logic [15:0] dbg_race_retry, // 0x00 fetch discarded (sweep race)
    output logic [15:0] dbg_ev_cancel,  // stale events retracted on re-key
    output logic [7:0]  dbg_live,       // live wedge probe, ctrl-domain view
    // residual-saturation instruments: how often the published
    // frame was a REPEAT (mt32_outbuf ran empty: the chip was late by more
    // than its depth),
    // the worst consecutive run of repeats, and how often a tick strobe
    // found the chip still busy (a deferral). These size what's left after
    // the cache/read-ahead/drain-budget fixes.
    output logic [15:0] dbg_frame_rep,
    output logic [7:0]  dbg_rep_max,
    output logic [7:0]  dbg_tick_defer,
    // stuck-catcher: longest stretch any un-parked slot went
    // without a ramp-port write, in 1/8 s units (saturating), plus which
    // slot and its last pitch high byte. EVIDENCE, not a verdict: long
    // legit sustains/releases also go unserviced — a genuine stuck reads
    // tens of units where a pad reads a handful. Window-side only (the
    // chip's state read-back is zeroed under SYNTHESIS, contract §10.2).
    output logic [7:0]  dbg_stuck_dur,
    output logic [4:0]  dbg_stuck_slot,
    output logic [7:0]  dbg_stuck_pith,
    output logic [7:0]  dbg_stuck_ep,   // episodes crossing 2 s, saturating
    // engine-busy level (clk_root): the chip is mid-tick. The instrumented
    // tops integrate it against the tick divider for engine utilization.
    output logic        dbg_busy
);

    // =========================================================================
    // ctrl side: window decode
    // =========================================================================
    wire [11:0] w_off  = cw_addr[11:0] - 12'hC00;
    wire [8:0]  w_reg  = GEN2 ? w_off[8:0] : w_off[9:1];
    wire        wr     = cw_v &&  cw_we;
    wire        rd     = cw_v && !cw_we;
    wire        st_rd  = rd && (cw_addr == 16'h0C00);
    // a pitch-bank write is the chip's park/re-key trigger (regport bank 3):
    // it obsoletes any completion event of that slot still in this adapter's
    // delivery stage: an event fetched from the chip but not yet read by the
    // ISR must not survive a re-key (the hung-note rule).
    wire        wr_pitch = wr && (w_reg[8:6] == 3'd3) && w_reg[0]; // high-lane commit
    wire        wr_rp0   = wr && (w_reg[8:6] == 3'd0) && w_reg[0]; // ramp port 0 commit
    wire        wr_rp1   = wr && (w_reg[8:6] == 3'd2) && w_reg[0]; // ramp port 1 commit
    wire        wr_conf  = wr && (w_reg[8:6] == 3'd4) && w_reg[0]; // CONF lane
    wire [4:0]  wr_slot  = w_reg[5:1];

    // shadow of the chip's per-slot PCM/synth mode, derived the way the chip
    // derives it: MODE byte (bank 4 LANE 0, held and committed on the lane-1
    // write, like the chip's hold4 -> r_mode) bit 7, latched at pitch
    // ACTIVATION. Two traps live here: (1) the shadow must read the MODE
    // byte, NOT CONF bit 7 (lane 1: resonance/length byte) — that
    // misclassifies every synth slot with res >= 16 and every non-looped PCM
    // slot, so the class-matched retraction below cancels the wrong class in
    // both directions; (2) wr_act must not fire on EVERY non-F pitch
    // commit, not just activation. The ramp-port swap means a port write's
    // CLASS depends on this latch — port 0 completes the amplitude ramp of a
    // PCM slot and the cutoff ramp otherwise, port 1 the amplitude ramp of a
    // synth slot (a PCM slot's port 1 is discarded).
    wire         wr_mode = wr && (w_reg[8:6] == 3'd4) && !w_reg[0];
    logic [31:0] sh_m7h;      // MODE bit7, hold lane
    logic [31:0] sh_m7;       // MODE bit7, committed (chip's r_mode timing)
    logic [31:0] sh_pcm;
    // the chip's §10.3 liveness pin, synced root -> ctrl per bit (bits are
    // independent consumers; word tearing is harmless)
    wire  [31:0] chip_live;
    logic [31:0] live_m, live_c;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin live_m <= '0; live_c <= '0; end
        else          begin {live_c, live_m} <= {live_m, chip_live}; end
    end
    // park = the committed pitch pair is FFFF (KILL); activation = a non-F
    // pitch on a parked slot (KEYON). A parked slot given an F-family value
    // stays parked (the chip's refined rule); a live slot's pitch update is
    // NEITHER and must not touch event state.
    //
    // Liveness comes from the chip's §10.3 live_o pin (root domain, per-bit
    // 2FF-synced to ctrl as live_c) — never from a window-side inferred
    // mirror: an inferred mirror desyncs when a one-shot dies and its slot
    // is re-keyed before the END event crosses the async boundary
    // (stutter/missing-note class). live_c is ~3 ctrl cycles behind the
    // chip — and every
    // consumer tolerates that: a re-key follows its park/death by at least
    // one write spacing (~1475 cycles), so live_c is always settled by the
    // time the activating pitch commits.
    // Q59 alignment: ANY F-family commit to a live slot is a park (the chip
    // now parks there too), and the retraction attaches to the live->idle
    // TRANSITION — a disposal write to an already-parked slot must NOT
    // retract that slot's events (a natural death's END survives it and
    // delivers, exactly as the chip now preserves it).
    wire wr_park = wr_pitch && (cw_wdata[7:4] == 4'hF) && live_c[wr_slot];
    wire wr_act  = wr_pitch && (cw_wdata[7:4] != 4'hF) && !live_c[wr_slot];
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            sh_m7h <= '0; sh_m7 <= '0; sh_pcm <= '0;
        end else begin
            if (wr_mode) sh_m7h[wr_slot]  <= cw_wdata[7];
            if (wr_conf) sh_m7[wr_slot]   <= sh_m7h[wr_slot];
            if (wr_act)  sh_pcm[wr_slot]   <= sh_m7[wr_slot];
        end
    end

    // ---- stuck-catcher -----------------------------------------------------
    // per-slot frames-since-last-ramp-service while un-parked; a serial
    // sweep (one slot per frame strobe would be too slow — one per cycle)
    // tracks the session maximum. sh_pith shadows the last committed pitch
    // high byte for the report.
    logic [7:0]  sh_pith [0:31];
    logic [19:0] unsvc   [0:31];
    logic [10:0] fr_div;
    wire         fr_ce = (fr_div == 11'd1535);   // 32 kHz in clk_ctrl
    logic [4:0]  sc_i;
    logic [19:0] sc_max;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            fr_div <= '0; sc_i <= '0; sc_max <= '0;
            dbg_stuck_dur <= '0; dbg_stuck_slot <= '0; dbg_stuck_pith <= '0;
            dbg_stuck_ep <= '0;
            for (int i = 0; i < 32; i++) begin
                unsvc[i] <= '0; sh_pith[i] <= 8'hFF;
            end
        end else begin
            fr_div <= fr_ce ? 11'd0 : fr_div + 11'd1;
            if (wr_pitch) sh_pith[wr_slot] <= cw_wdata;
            if ((wr_rp0 || wr_rp1) || wr_park || wr_act)
                unsvc[wr_slot] <= '0;
            else if (fr_ce) begin
                for (int i = 0; i < 32; i++)
                    if (live_c[i] && unsvc[i] != 20'hFFFFF) begin
                        unsvc[i] <= unsvc[i] + 20'd1;
                        if (unsvc[i] == 20'd63999 && dbg_stuck_ep != 8'hFF)
                            dbg_stuck_ep <= dbg_stuck_ep + 8'd1;
                    end
            end
            // rolling max scan, one slot per cycle
            sc_i <= sc_i + 5'd1;
            if (live_c[sc_i] && unsvc[sc_i] > sc_max) begin
                sc_max         <= unsvc[sc_i];
                dbg_stuck_slot <= sc_i;
                dbg_stuck_pith <= sh_pith[sc_i];
                dbg_stuck_dur  <= (unsvc[sc_i][19:12] == 8'h00 && unsvc[sc_i] != 0)
                                  ? 8'd1 : unsvc[sc_i][19:12];
            end
        end
    end
    // the class a ramp-port write reprograms (0 amp, 1 cut, valid flag)
    wire wr_rp0_amp = sh_pcm[wr_slot];    // port0: amp if PCM else cut
    wire wr_rp1_amp = !sh_pcm[wr_slot];   // port1: amp if synth else (discarded)

    // ---- write FIFO ctrl -> root. SIZED FROM THE CHIP, not from optimism:
    // the chip's register port costs up to ~40 clk_root per access (the
    // delivery sweep reruns after every access), so the drain rate is ~80
    // clk_ctrl per write while the CPU can burst one write per ~12 clk_ctrl —
    // the FIFO GROWS during any sustained write storm and must absorb the
    // longest one whole. 512 deep.
    logic [16:0] wf_mem [0:511];
    logic [9:0]  wf_wp, wf_rp;
    logic [9:0]  wf_wp_g, wf_rp_g;
    function automatic [9:0] bin2gray(input [9:0] b); return b ^ (b >> 1); endfunction

    // standard gray full test: next write gray == read gray with the top two
    // bits inverted (pointers one full wrap apart)
    logic [9:0] wf_rp_g_m, wf_rp_g_c;
    wire [9:0] wf_wp_g_next = bin2gray(10'(wf_wp + 10'd1));
    wire wf_full = (wf_wp_g_next == {~wf_rp_g_c[9:8], wf_rp_g_c[7:0]});
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            wf_wp <= '0; wf_wp_g <= '0;
            {wf_rp_g_c, wf_rp_g_m} <= '0;
            dbg_wfifo_ovf <= '0;
        end else begin
            {wf_rp_g_c, wf_rp_g_m} <= {wf_rp_g_m, wf_rp_g};
            if (wr) begin
                if (!wf_full) begin
                    wf_mem[wf_wp[8:0]] <= {w_reg, cw_wdata};
                    wf_wp   <= wf_wp + 10'd1;
                    wf_wp_g <= bin2gray(wf_wp + 10'd1);
                end else if (dbg_wfifo_ovf != 16'hFFFF)
                    dbg_wfifo_ovf <= dbg_wfifo_ovf + 16'd1;
            end
        end
    end

    // ---- status latch + EXTINT ---------------------------------------------
    // fetch request/response: toggle handshake across the CDC
    logic       sf_req_t;              // ctrl -> root: fetch one status byte
    logic       sf_ack_t;              // root -> ctrl: byte is in sf_byte
    logic [7:0] sf_byte;               // root-written, stable at ack toggle
    logic       sf_ack_m, sf_ack_c, sf_ack_q;
    logic       ev_valid;
    logic [7:0] ev_byte;
    logic [3:0] rearm;
    logic       irq_m, irq_c, irq_q;   // chip level irq, synchronized
    logic [7:0] settle;                // sweep-settle delay after an irq edge
    logic       sf_busy;
    // cx-at-launch masks: cancel classes captured at fetch launch.
    logic [31:0] cxa_mask, cxc_mask, cxe_mask;
    // NOTE beyond those, deliberately NO in-flight cancel masks: the drain services every
    // queued write before any status fetch, so a fetch result is always
    // post-write by construction — the chip's own (corpus-proven)
    // cancellation covers everything except an event already in the latch,
    // which the class-matched latch retraction below handles. An earlier
    // cx-mask layer with persistence over-cancels legitimate completions;
    // enough lost completions strand voices and wedge the firmware's
    // allocator (a full freeze).
    // NOTE: NO delivered-once masking. The chip periodically re-raises a
    // completed, un-reprogrammed ramp, the real system DELIVERS those
    // repeats (~60/s across a dense piece, golden-trace-proven) and the
    // instrument's firmware depends on them; suppressing
    // them starved its phase machines, stranded voices, and wedged the
    // allocator. Every chip raise is delivered.

    // the slot a delivery byte names: amp/cut carry it in [4:0], the end
    // class is slot+1 in 0x01..0x20
    function automatic [4:0] byte_slot(input [7:0] b);
        return (b >= 8'h80) ? b[4:0] : 5'(b - 8'h01);
    endfunction

    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            sf_req_t <= 1'b0; {sf_ack_q, sf_ack_c, sf_ack_m} <= '0;
            ev_valid <= 1'b0; ev_byte <= 8'h00; rearm <= '0;
            {irq_c, irq_m} <= '0; sf_busy <= 1'b0;
            irq_q <= 1'b0; settle <= 8'd0;
            la32_int <= 1'b0;
            dbg_st_reads <= '0; dbg_st_dry <= '0; dbg_race_retry <= '0;
            dbg_ev_cancel <= '0;
            cxa_mask <= '0; cxc_mask <= '0; cxe_mask <= '0;
        end else begin
            {irq_c, irq_m}               <= {irq_m, chip_irq};
            {sf_ack_q, sf_ack_c, sf_ack_m} <= {sf_ack_c, sf_ack_m, sf_ack_t};
            if (rearm != 4'd0) rearm <= rearm - 4'd1;

            // launch a fetch when the chip says pending, nothing latched,
            // nothing in flight, and the re-arm gap has expired — but only
            // after a SETTLE delay past the irq edge: the chip's delivery
            // head is swept up to ~33 root clocks after a raise, and a read
            // landing inside that window can return a stale byte (the 0x00
            // flavor is caught below; the stale-nonempty flavor cannot be
            // detected here, only avoided). 128 clk_ctrl = 64 root = 2x the
            // sweep, invisible next to the ~30 us ISR service latency.
            if (irq_c && !irq_q) settle <= 8'd128;
            else if (settle != 8'd0) settle <= settle - 8'd1;
            irq_q <= irq_c;
            if (irq_c && !ev_valid && !sf_busy && rearm == 4'd0
                && settle == 8'd0) begin
                sf_req_t <= ~sf_req_t;
                sf_busy  <= 1'b1;
                cxa_mask <= 32'd0; cxc_mask <= 32'd0; cxe_mask <= 32'd0;
            end

            // a ramp-port commit re-arms its class's delivery; a PARK or an
            // ACTIVATION re-arms all three — and only those: a live slot's
            // plain pitch update, TVP's ~4 kHz stream included, must not
            // touch event state, or a voice under vibrato has its own
            // completions raced by its pitch stream (sustained-beep /
            // frozen-envelope defect). Stale latched events are retracted
            // below, class-matched.
            if ((wr_rp0 && wr_rp0_amp) || (wr_rp1 && wr_rp1_amp))
                cxa_mask[wr_slot] <= 1'b1;
            if (wr_rp0 && !wr_rp0_amp)
                cxc_mask[wr_slot] <= 1'b1;
            if (wr_park || wr_act) begin
                cxa_mask[wr_slot] <= 1'b1;
                cxc_mask[wr_slot] <= 1'b1;
                cxe_mask[wr_slot] <= 1'b1;
            end
            // completion: latch the byte, raise EXTINT. A 0x00 response with
            // the chip's irq still high is the settled-head race (the fetch
            // landed inside the chip's delivery sweep): a 0x00 read retires
            // nothing, so discard it and re-fetch after a short pause —
            // never hand the ISR a phantom nothing-pending byte.
            if (sf_busy && (sf_ack_c ^ sf_ack_q)) begin
                sf_busy <= 1'b0;
                if (sf_byte != 8'h00 &&
                    ((sf_byte >= 8'hA0) ? cxa_mask[sf_byte[4:0]] :
                     (sf_byte >= 8'h80) ? cxc_mask[sf_byte[4:0]] :
                                          cxe_mask[byte_slot(sf_byte)])) begin
                    if (dbg_ev_cancel != 16'hFFFF)
                        dbg_ev_cancel <= dbg_ev_cancel + 16'd1;
                end else if (sf_byte != 8'h00) begin
                    ev_byte  <= sf_byte;
                    ev_valid <= 1'b1;
                end else begin
                    // a 0x00 response: re-arm long enough to clear a sweep
                    settle <= 8'd128;
                    if (dbg_race_retry != 16'hFFFF)
                        dbg_race_retry <= dbg_race_retry + 16'd1;
                end
            end
            la32_int <= ev_valid;

            // retraction of the LATCHED event, class-matched: a reprogram
            // or re-key of the event's slot+class means the ISR must never
            // see it
            if (ev_valid && wr_slot == byte_slot(ev_byte) &&
                ( wr_park || wr_act
                 || ((ev_byte >= 8'hA0) &&
                     ((wr_rp0 && wr_rp0_amp) || (wr_rp1 && wr_rp1_amp)))
                 || ((ev_byte >= 8'h80 && ev_byte < 8'hA0) &&
                     (wr_rp0 && !wr_rp0_amp)) )) begin
                ev_valid <= 1'b0;
                la32_int <= 1'b0;
                rearm    <= 4'd8;
                if (dbg_ev_cancel != 16'hFFFF)
                    dbg_ev_cancel <= dbg_ev_cancel + 16'd1;
            end

            // the ISR's read consumes the latch and starts the re-arm gap
            if (st_rd) begin
                dbg_st_reads <= dbg_st_reads + 32'd1;
                if (ev_valid) begin
                    ev_valid <= 1'b0;
                    la32_int <= 1'b0;
                    rearm    <= 4'd8;
                end else if (dbg_st_dry != 16'hFFFF)
                    dbg_st_dry <= dbg_st_dry + 16'd1;
            end
        end
    end

    assign cw_rdata = (st_rd && ev_valid) ? ev_byte : 8'h00;

    // live wedge probe: root-domain bits through 2FF syncs, tearing harmless
    logic busy_m, busy_c, drain_m, drain_c;
    always_ff @(posedge clk_ctrl) begin
        {busy_c,  busy_m}  <= {busy_m,  chip_busy};
        {drain_c, drain_m} <= {drain_m, (rsvc != R_IDLE)};
        dbg_live <= { (settle != 8'd0), drain_c, (wf_wp_g == wf_rp_g_c),
                      busy_c, sf_busy, la32_int, ev_valid, irq_c };
    end

    // ---- reverb port decode --------------------------------------------------
    // 0400: gen1 TIME[2:0] at bits 3:1, LEVEL[0] at bit 4;
    //       gen2 one bit down (TIME at 2:0, LEVEL[0] at bit 3).
    // 0800: both boards: LEVEL[2:1] at bits 2:1, MODE[0] at bit 3.
    // SO latch bit 2 (so_rev_bank[1]) = MODE[1].
    localparam int SH = GEN2 ? 0 : 1;
    logic [2:0] rv_time_c, rv_level_c;
    logic [1:0] rv_mode_c;
    logic       rv_prm_c;
    logic [1:0] so_q;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            rv_time_c <= '0; rv_level_c <= '0; rv_mode_c <= '0;
            rv_prm_c <= 1'b0; so_q <= '0;
        end else begin
            rv_prm_c <= 1'b0;
            so_q     <= so_rev_bank;
            if (so_rev_bank[1] != so_q[1]) begin
                rv_mode_c[1] <= so_rev_bank[1];
                rv_prm_c     <= 1'b1;
            end
            if (aux_v && aux_we && aux_addr == 16'h0400) begin
                rv_time_c     <= aux_wdata[SH+2 -: 3];
                rv_level_c[0] <= aux_wdata[SH+3];
                rv_prm_c      <= 1'b1;
            end
            if (aux_v && aux_we && aux_addr == 16'h0800) begin
                rv_level_c[2:1] <= aux_wdata[2:1];
                rv_mode_c[0]    <= aux_wdata[3];
                rv_prm_c        <= 1'b1;
            end
        end
    end

    // =========================================================================
    // root side: register-port service (write drain + status fetch), chip,
    // demand-fetch bridge, breverb, instrument mix
    // =========================================================================
    logic       r_req, r_we;
    logic [8:0] r_addr;
    logic [7:0] r_wdata;
    wire  [7:0] r_rdata;
    wire        r_ack;
    wire        chip_irq;

    // FIFO read side
    logic [9:0] wf_wp_g_m, wf_wp_g_c;
    wire        wf_empty = (wf_wp_g_c == bin2gray(wf_rp));
    // status-fetch request sync
    logic sf_req_m, sf_req_c, sf_req_q;

    typedef enum logic [1:0] { R_IDLE, R_WR, R_RD } rsvc_e;
    rsvc_e rsvc;

    // ---- port/tick arbiter (port-contract.md §4) ---------------------------
    // "An access arrives BETWEEN sample-ticks, never inside one. The module is
    // entitled to assume that." The chip's write-wins collision semantics
    // (regport.md §3.6/§6.6) exist only under that assumption: its register
    // port and slot engine share one clocked process in which the ENGINE's
    // per-tick writeback executes last, so a mid-tick access to the slot being
    // serviced loses — a ramp reprogram inherits the dying ramp's completion
    // countdown (spurious early completion → the host steps a TVA/TVF phase it
    // never earned), a same-edge cancel loses to a raise (the §6.6 stale-event
    // defect), an activation's state zeroing is overwritten by the old note's
    // writeback. The drain FSM must therefore never launch r_req mid-tick
    // (that is the stray-note class at the pins).
    // The strobe is held in tick_pend and presented to the chip only
    // while the port is idle; port launches hold while a tick is pending or
    // the chip is mid-tick. Strobes arriving while one is already pending are
    // queued (mt32_outbuf); one is only lost, and counted in dbg_tick_drop,
    // when that queue is full.
    // Anti-starvation: a pending tick must
    // not lock the port out indefinitely. When the chip saturates (busy ≈
    // the whole 768-clock frame at dense beats), strict tick-priority
    // re-enters busy the moment it falls and the drain NEVER runs, so the
    // write FIFO fills and drops writes. The drain gets a small per-frame budget (dgrant) it may
    // spend even while a tick pends: >= 4 accesses/frame outruns the
    // firmware's write rate (~1 per frame), so the FIFO cannot grow, at the
    // cost of <= ~160 clocks of bounded tick delay.
    wire  tick_pend;                       // from mt32_outbuf, which counts the strobes
    logic [2:0] dgrant;
    wire  drain_want = !wf_empty || (sf_req_c ^ sf_req_q) || sf_pend;
    wire  tick_go = tick_pend && (rsvc == R_IDLE) && !chip_busy
                    && !(drain_want && dgrant != 3'd0);

    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            wf_rp <= '0; wf_rp_g <= '0;
            {wf_wp_g_c, wf_wp_g_m} <= '0;
            {sf_req_q, sf_req_c, sf_req_m} <= '0;
            sf_ack_t <= 1'b0; sf_byte <= 8'h00;
            r_req <= 1'b0; r_we <= 1'b0; r_addr <= '0; r_wdata <= '0;
            rsvc <= R_IDLE; dgrant <= 3'd4;
        end else begin
            {wf_wp_g_c, wf_wp_g_m}         <= {wf_wp_g_m, wf_wp_g};
            {sf_req_q, sf_req_c, sf_req_m} <= {sf_req_c, sf_req_m, sf_req_t};

            if (tick_go) dgrant <= 3'd4;           // recharge every frame

            case (rsvc)
                R_IDLE: begin
                    if (!wf_empty) begin
                        // WRITES keep the §4 between-ticks discipline (and
                        // drain first — the mask-correctness proof rests on
                        // writes-before-reads, preserved because a read only
                        // ever launches with the write FIFO empty)
                        if (!chip_busy && (!tick_pend || dgrant != 3'd0)) begin
                            r_req   <= 1'b1;
                            r_we    <= 1'b1;
                            {r_addr, r_wdata} <= wf_mem[wf_rp[8:0]];
                            rsvc    <= R_WR;
                            if (tick_pend) dgrant <= dgrant - 3'd1;
                        end
                    end else if ((sf_req_c ^ sf_req_q) || sf_pend) begin
                        // §4.3: a STATUS READ is legal at
                        // any instant, mid-tick included — the chip's settled
                        // -head machinery makes it exact, gated by its
                        // tb_midtick bench. Launching immediately cuts the
                        // completion loop's delivery leg from up-to-a-tick
                        // back to microseconds, restoring the firmware's
                        // eight-tick sustain-lock bound (the real
                        // instrument's synchronous-bus timing).
                        r_req   <= 1'b1;
                        r_we    <= 1'b0;
                        r_addr  <= 9'd0;
                        rsvc    <= R_RD;
                    end
                end
                R_WR: if (r_ack) begin
                    r_req  <= 1'b0;
                    wf_rp  <= wf_rp + 10'd1;
                    wf_rp_g<= bin2gray(wf_rp + 10'd1);
                    rsvc   <= R_IDLE;
                end
                R_RD: if (r_ack) begin
                    r_req    <= 1'b0;
                    sf_byte  <= r_rdata;
                    sf_ack_t <= ~sf_ack_t;
                    rsvc     <= R_IDLE;
                end
                default: rsvc <= R_IDLE;
            endcase
        end
    end

    // a status-fetch edge arriving while a write is in flight is level-held
    logic sf_pend;
    always_ff @(posedge clk_root) begin
        if (root_rst) sf_pend <= 1'b0;
        else begin
            if (sf_req_c ^ sf_req_q) sf_pend <= 1'b1;
            if (rsvc == R_RD && r_ack) sf_pend <= 1'b0;
        end
    end

    // ---- activation cold-prefetch ------------------------------------------
    // The residual frame repeats were beat-attack cold misses: several PCM
    // voices keying on together, each first-ever fetch a compulsory miss.
    // But the firmware programs a note-on burst ~250 us (~8 ticks) BEFORE
    // the activating pitch, so a KEYON-triggered prefetch has time to land:
    // snoop the drained
    // write stream (this side already carries every register write), and
    // when a PCM slot's page byte commits (bank 1 lane 1 with MODE bit 7
    // set), queue that sample's first 4 words for a background cache
    // warm-up. Best-effort: the queue drops when full, and a wrong-class
    // false positive just warms a useless line.
    logic [31:0] rp_m7h, rp_m7;     // root-side MODE bit-7 shadow (hold/commit)
    logic [7:0]  pfq [0:7];         // page bytes awaiting warm-up
    logic [2:0]  pfq_wp, pfq_rp;
    wire         pfq_empty = (pfq_wp == pfq_rp);
    wire [2:0]   sn_bank = r_addr[8:6];
    wire [4:0]   sn_slot = r_addr[5:1];
    wire         sn_lane = r_addr[0];
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            rp_m7h <= '0; rp_m7 <= '0; pfq_wp <= '0;
        end else if (rsvc == R_WR && r_ack) begin
            if (sn_bank == 3'd4 && !sn_lane) rp_m7h[sn_slot] <= r_wdata[7];
            if (sn_bank == 3'd4 &&  sn_lane) rp_m7[sn_slot]  <= rp_m7h[sn_slot];
            if (sn_bank == 3'd1 && sn_lane && rp_m7[sn_slot]
                && (pfq_wp + 3'd1) != pfq_rp) begin
                pfq[pfq_wp] <= r_wdata;
                pfq_wp      <= pfq_wp + 3'd1;
            end
        end
    end

    // ---- the LA32 chip ------------------------------------------------------
    wire signed [15:0] dry_l, dry_r, send_l, send_r;
    wire signed [15:0] rvin_l, rvin_r, ret_l, ret_r;
    wire signed [15:0] wet_l, wet_r;
    wire               s_valid;

    wire chip_busy;
    assign dbg_busy = chip_busy;

    la32_chip u_chip (
        .clk     (clk_root),
        .rst_n   (~root_rst),
        .gen2    (GEN2),
        .r_req   (r_req),
        .r_we    (r_we),
        .r_addr  (r_addr),
        .r_wdata (r_wdata),
        .r_rdata (r_rdata),
        .r_ack   (r_ack),
        .irq     (chip_irq),
        .live_o  (chip_live),
        .tick    (tick_go),
        .busy    (chip_busy),
        .wm_req  (wm_req),
        .wm_addr (wm_addr),
        .wm_data (wm_data),
        .wm_ack  (wm_ack),
        .s_valid (s_valid),
        .dry_l   (dry_l),   .dry_r  (dry_r),
        .send_l  (send_l),  .send_r (send_r),
        .rvin_l  (rvin_l),  .rvin_r (rvin_r),
        .rvout_l (wet_l),   .rvout_r(wet_r),
        .ret_l   (ret_l),   .ret_r  (ret_r),
        .dbg_sel (4'd0), .dbg_idx (8'd0), .dbg_rdata ()
    );

    // ---- demand-fetch bridge to mt32_fetch's PCM channel --------------------
    // With a direct-mapped word cache in front (contract §7.3.2's sanctioned
    // server-side freedom): the wave store is static after the boot push, so
    // entries never invalidate. Adjacent-word and tick-over-tick locality
    // (playback advances < 1 word/tick at normal pitches) put the hit rate
    // high enough to keep worst-case tick fetch time inside the 768-clock
    // frame; without it, memory latency plus arbitration drops ticks in live
    // play.
    wire        wm_req;
    wire [18:0] wm_addr;
    logic [15:0] wm_data;
    logic        wm_ack;

    // 512-entry direct-mapped word cache + one-word stream read-ahead.
    // (Sized by measurement: 128 entries conflict-miss with 32 live slots'
    // ~64 active words, so misses come every tick during polyphony and
    // beat-attack cold pairs push the chip's tick past the 768-clock frame.
    // That gives frame repeats, heard as roughness on beats, and the port
    // lockout overflows the write FIFO.
    // Read-ahead: a demand miss on word A chains a background fetch of A+1;
    // the chip's own tap-1 request PROMOTES the in-flight word to a demand
    // (ack on arrival), and a promoted fetch chains A+2 — sequential
    // playback runs one word ahead of the engine. Cache hits are served
    // from ANY state, so a read-ahead in flight never delays another
    // slot's hit.)
    logic [511:0]      fc_valid;
    logic [9:0]        fc_tag  [0:511];
    logic [15:0]       fc_data [0:511];
    wire  [8:0]        fc_idx = wm_addr[8:0];
    wire  [9:0]        fc_t   = wm_addr[18:9];
`ifdef CR_NO_FCACHE
    wire               fc_hit = 1'b0;   // diagnostic: cache bypassed
`else
    wire               fc_hit = fc_valid[fc_idx] && (fc_tag[fc_idx] == fc_t);
`endif

    typedef enum logic [1:0] { F_IDLE, F_REQ, F_WAIT } f_e;
    f_e fst;
    logic [18:0] rq_a;     // word in flight on the pcm channel
    logic        rq_dem;   // 1 = the chip is waiting on it (ack on arrival)
    logic [7:0]  pf_page;  // cold-prefetch line in progress
    logic [1:0]  pf_i;
    logic        pf_act;

    // sim-only latency injection (+crlat=<n>): the card sim's memory path is
    // idealized (~4 cycles/word vs ~15 on hardware), so load-dependent
    // behavior does not show in closed-loop sims without it. This shim
    // holds each response invisible for n extra cycles. Zero-cost and absent
    // under SYNTHESIS.
`ifdef SYNTHESIS
    wire resp_v_eff = pcm_resp_valid;
`else
    integer crlat = 0;
    initial void'($value$plusargs("crlat=%d", crlat));
    logic [7:0] rv_dly;
    always_ff @(posedge clk_root) begin
        if (root_rst)                rv_dly <= '0;
        else if (!pcm_resp_valid)    rv_dly <= '0;
        else if (rv_dly != 8'hFF)    rv_dly <= rv_dly + 8'd1;
    end
    wire resp_v_eff = pcm_resp_valid && (32'(rv_dly) >= crlat);
`endif
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            fst <= F_IDLE; pcm_req_valid <= 1'b0; pcm_addr <= '0;
            pcm_resp_pop <= 1'b0; wm_ack <= 1'b0; wm_data <= '0;
            fc_valid <= '0; rq_a <= '0; rq_dem <= 1'b0;
            pf_page <= '0; pf_i <= '0; pf_act <= 1'b0; pfq_rp <= '0;
        end else begin
            pcm_resp_pop <= 1'b0;
            wm_ack       <= 1'b0;
            // hits are served regardless of channel state
            if (wm_req && !wm_ack && fc_hit) begin
                wm_data <= fc_data[fc_idx];
                wm_ack  <= 1'b1;
            end
            // the chip asking for the word already in flight: promote it.
            // (If its response lands this same cycle, the fill below makes
            // the next cycle a plain cache hit instead — no promotion.)
            if (!rq_dem && wm_req && !wm_ack && !fc_hit && (wm_addr == rq_a)
                && (fst == F_REQ || (fst == F_WAIT && !resp_v_eff)))
                rq_dem <= 1'b1;
            case (fst)
                F_IDLE: if (wm_req && !wm_ack && !fc_hit) begin
                    pcm_req_valid <= 1'b1;
                    pcm_addr      <= PCM_BASE + 24'(wm_addr);
                    rq_a          <= wm_addr;
                    rq_dem        <= 1'b1;
                    fst           <= F_REQ;
                // Warm-up traffic runs ONLY between ticks: the chip demands
                // words only inside a tick (its PF states), so an inter-tick
                // prefetch can never make a demand wait behind it. (The
                // first CR16 cut gated on !wm_req alone — a demand arriving
                // one cycle later then stalled up to a full channel op, which
                // MOVED the stalls from masked beat-attacks to exposed
                // mid-tick moments: audibly worse despite fewer repeats.)
                end else if (!pf_act && !pfq_empty && !wm_req && !chip_busy) begin
                    pf_page <= pfq[pfq_rp];       // start a warm-up line
                    pfq_rp  <= pfq_rp + 3'd1;
                    pf_i    <= 2'd0;
                    pf_act  <= 1'b1;
                end else if (pf_act && !wm_req && !chip_busy) begin
                    pcm_req_valid <= 1'b1;        // background word pf_i
                    pcm_addr      <= PCM_BASE + 24'({pf_page, 11'b0}) + 24'(pf_i);
                    rq_a          <= {pf_page, 11'b0} + 19'(pf_i);
                    rq_dem        <= 1'b0;
                    if (pf_i == 2'd3) pf_act <= 1'b0;
                    else              pf_i   <= pf_i + 2'd1;
                    fst           <= F_REQ;
                end
                F_REQ: if (pcm_req_ready) begin
                    pcm_req_valid <= 1'b0;
                    fst           <= F_WAIT;
                end
                F_WAIT: if (resp_v_eff) begin
                    pcm_resp_pop        <= 1'b1;
                    fc_data[rq_a[8:0]]  <= pcm_resp_data;
                    fc_tag[rq_a[8:0]]   <= rq_a[18:9];
                    fc_valid[rq_a[8:0]] <= 1'b1;
                    if (rq_dem) begin
                        wm_data <= pcm_resp_data;
                        wm_ack  <= 1'b1;
                        // chain the read-ahead of the next word
                        pcm_req_valid <= 1'b1;
                        pcm_addr      <= PCM_BASE + 24'(rq_a) + 24'd1;
                        rq_a          <= rq_a + 19'd1;
                        rq_dem        <= 1'b0;
                        fst           <= F_REQ;
                    end else begin
                        fst <= F_IDLE;
                    end
                end
                default: fst <= F_IDLE;
            endcase
        end
    end

    // ---- reverb params ctrl -> root (quasi-static; 2FF sync + change pulse)
    logic [7:0] rvp_c_bus;
    assign rvp_c_bus = {rv_mode_c, rv_time_c, rv_level_c};
    logic [7:0] rvp_m, rvp_r, rvp_q;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin {rvp_q, rvp_r, rvp_m} <= '0; end
        else begin {rvp_q, rvp_r, rvp_m} <= {rvp_r, rvp_m, rvp_c_bus}; end
    end
    wire rv_prm_r = (rvp_q != rvp_r);

    // reverb chip (mt32-hdl rtl/breverb_chip.sv: 883/883 corpus, worst 43
    // of the 200-clock budget; never edited here).
    // Its port-contract §4 lets it ASSUME prm_wr arrives between sample-
    // ticks; the ctrl->root change pulse lands at arbitrary times, so a
    // pending change is deferred to the cycle after wet_valid (wet lands
    // <=200 clocks into the 768-clock frame — comfortably between ticks).
    // At reset the pending flag starts SET so the initial parameters are
    // applied before the first tick (the contract's recreation discipline);
    // the sync'd defaults are mode 0 / time 0 / level 0 = the kill state.
    logic rvp_pend, rev_wv_d, rev_boot;
    wire  rev_wetv, rev_busy;
    wire  rv_prm_go = rvp_pend && (rev_wv_d || rev_boot);
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            rvp_pend <= 1'b1; rev_wv_d <= 1'b0; rev_boot <= 1'b1;
        end else begin
            rev_wv_d <= rev_wetv;
            if (rv_prm_r)       rvp_pend <= 1'b1;
            else if (rv_prm_go) rvp_pend <= 1'b0;
            if (s_valid)        rev_boot <= 1'b0;
        end
    end

    breverb u_rev (
        .clk   (clk_root), .rst_n (~root_rst),
        .cm32l (CM32L & ~rev_mt32),
        .tick  (s_valid),
        .mode  (rvp_r[7:6]), .time_p (rvp_r[5:3]), .level (rvp_r[2:0]),
        .prm_wr(rv_prm_go),
        .in_l  (rvin_l), .in_r (rvin_r),
        .wet_l (wet_l),  .wet_r (wet_r),
        .wet_valid (rev_wetv), .busy (rev_busy)
    );

    // The chip reads the reverb's output at the end of its NEXT tick. When
    // mt32_outbuf has ticks queued, the chip runs them back to back, so the
    // reverb (~45 clocks per tick) must finish before the chip's shortest tick
    // (16 three-clock reduce steps plus a visit to each of the 32 slots in
    // two passes) ends. Sim-only check that it does.
`ifndef SYNTHESIS
    integer rev_overlap = 0;
    always_ff @(posedge clk_root)
        if (!root_rst && s_valid && rev_busy) begin
            rev_overlap <= rev_overlap + 1;
            if (rev_overlap < 5)
                $error("mt32_la32: chip sample ready while the reverb is still busy");
        end
    final if (rev_overlap != 0)
        $display("REVERB-OVERLAP TOTAL: %0d", rev_overlap);
`endif

    // ---- output re-timing: the chip finishes its serial tick work at a
    // workload-dependent instant, sometimes after the next strobe, but the
    // card's I2S free-runs its own frame timing. mt32_outbuf (which also queues
    // the ticks, above) plays the samples in order at a fixed cadence.
    wire signed [15:0] h_dry_l, h_dry_r, h_send_l, h_send_r, h_ret_l, h_ret_r;
    wire               ov_r, ob_repeat, ob_fresh, ob_drop;
    mt32_outbuf u_outbuf (
        .clk (clk_root), .rst (root_rst), .tick (tick),
        .pend (tick_pend), .go (tick_go),
        .s_valid (s_valid), .s_data ({dry_l, dry_r, send_l, send_r, ret_l, ret_r}),
        .out_data ({h_dry_l, h_dry_r, h_send_l, h_send_r, h_ret_l, h_ret_r}),
        .out_valid (ov_r),
        .repeat_p (ob_repeat), .fresh_p (ob_fresh), .drop_p (ob_drop)
    );

    logic [7:0] rep_run;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            rep_run <= '0; dbg_tick_drop <= '0;
            dbg_frame_rep <= '0; dbg_rep_max <= '0; dbg_tick_defer <= '0;
        end else begin
            if (ob_drop && dbg_tick_drop != 16'hFFFF) dbg_tick_drop <= dbg_tick_drop + 16'd1;
            if (ob_repeat) begin
                if (dbg_frame_rep != 16'hFFFF) dbg_frame_rep <= dbg_frame_rep + 16'd1;
                if (rep_run != 8'hFF) begin
                    rep_run <= rep_run + 8'd1;
                    if (rep_run + 8'd1 > dbg_rep_max) dbg_rep_max <= rep_run + 8'd1;
                end
            end else if (ob_fresh) rep_run <= '0;
            if (tick && chip_busy && dbg_tick_defer != 8'hFF) dbg_tick_defer <= dbg_tick_defer + 8'd1;
        end
    end

    // ---- instrument mix: the machine's sum, not the chip's ------------------
    function automatic signed [15:0] clip16(input signed [31:0] v);
        clip16 = (v > 32'sd32767) ? 16'sd32767 :
                 (v < -32'sd32768) ? -16'sd32768 : v[15:0];
    endfunction
    wire signed [31:0] wg_l = (32'($signed(h_ret_l)) * 32'sd174) >>> 8;
    wire signed [31:0] wg_r = (32'($signed(h_ret_r)) * 32'sd174) >>> 8;
    assign mix_l = clip16(32'($signed(h_dry_l)) + 32'($signed(h_send_l)) + wg_l);
    assign mix_r = clip16(32'($signed(h_dry_r)) + 32'($signed(h_send_r)) + wg_r);
    assign out_valid = ov_r;

endmodule

`default_nettype wire
