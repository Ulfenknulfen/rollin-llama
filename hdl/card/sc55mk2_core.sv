// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// sc55mk2_core.sv — the sc55mk2 acceptance core: everything between
// the PSRAM bridge's client port and the audio hash, for the SC-55mk2
// persona (synth_top_mk2 = H8-MK2 + soft M37450 + mk2 PCM). Same structure
// as sc55mk1_core with the mk2 deltas:
//   - wave map: wv_a = {bank[2:0], addr[20:0]}; banks 0/1 fetch from PSRAM
//     at halfword wv_a[23:1] (waverom1 2MB @ 0, waverom2 1MB @ 0x100000);
//     banks >= 2 are ZERO-SERVED (PCM_ReadROM returns 0 there), no PSRAM
//     traffic
//   - rom2 512KB @ halfword 0x180000 (14-bit refill line index)
//   - MIDI injection via midi_replayer_smc: keyed on the SM cycle counter
//     (the mk2 feed contract), into the SM's uart fifo
//   - real-time pacer: 24.000 MHz virtual chip clock = 75/128 of 40.96
//   - one acceptance piece: multi (sim/sc55mk2/midi_mk2.mem)
//
// PSRAM halfword map (tools/rl_mkflash.py mk2_images builds the push;
// tools/rl_mk2_simmem.py builds the same image for simulation):
//   0x000000  waverom1 (2MB, descrambled, LE byte packing)
//   0x100000  waverom2 (1MB, descrambled)
//   0x180000  rom2 (512KB linear)
//   0x200000  midi pack (multi)
//   (piece select: rl_bulk_rx register 0xFFFF06, input `sel`)

// keep_hierarchy: full-context synthesis miscompiles sc55mk1_core
// (cross-module DSP sharing starves multi(rcsum,coeff) and kills the reverb;
// clean when synthesised standalone). This core instantiates the same
// engine, so it carries the same fence. Do not remove without re-running
// the netlist-vs-RTL acceptance hash gate. The fence blocks cross-module
// optimisation, so if this build stops fitting, measure this attribute
// first; do not delete it.
(* keep_hierarchy = "yes" *)
module sc55mk2_core #(
    // PSRAM latency study: hold every wave-MISS completion
    // back by this many clocks. 0 = production behaviour, cycle-identical.
    parameter int WV_MISS_DELAY = 0
)(
    input  logic        clk,
    input  logic        rst,               // active high (sys_rst)

    input  logic        boot_done,         // start gate (rl_bulk_rx / tb)

    // boot-push hi-port writes (idle after boot_done; muxed into the client)
    input  logic        bl_hi_req,
    input  logic [23:0] bl_hi_addr,
    input  logic [15:0] bl_hi_wdata,
    output logic        bl_hi_ack,
    // piece select ([2:0] piece, [3] demo, [4] LIVE), latched once after
    // boot_done: rl_bulk_rx's register (0xFFFF06, reset LIVE), same clock.
    // It is not read from PSRAM, where a fixed address would land in other
    // personas' resident data.
    input  logic [7:0]  sel,

    // flag-protocol memory client (the bridge's CPU port)
    output logic [24:0] br_addr,
    output logic [15:0] br_wdata,
    input  logic [15:0] br_rdata,
    output logic        br_wreq,
    output logic        br_rreq,
    output logic        br_enref,
    input  logic        br_wflag,
    input  logic        br_rflag,

    // wave fetches ride the bridge's burst client but ALWAYS at len=1, which
    // routes to the K_RD single-read path (see the WD/RD notes)
    output logic        wvb_req,
    output logic [23:0] wvb_addr,
    input  logic        wvb_gnt,
    input  logic        wvb_rvalid,
    input  logic [15:0] wvb_rdata,
    input  logic [31:0] wvb_rword,           // full 32-bit word of the same read
                                             // (full-word fetch)

    // status / report taps
    output logic [2:0]  piece,
    output logic [3:0]  arstate,
    output logic [5:0]  done_mask,
    output logic [5:0]  pass_mask,
    output logic [31:0] cur_frames,
    output logic [63:0] cur_hash,
    output logic [31:0] injected,
    input  logic [2:0]  res_sel,
    output logic [63:0] res_hash,
    output logic [31:0] res_frames,

    // rate instrumentation
    output logic [31:0] clk_ctr,
    output logic [31:0] tick_ctr,
    output logic [23:0] wv_miss_ctr,
    output logic [23:0] wv_hit_ctr,
    output logic [31:0] wv_wait_ctr,
    output logic [23:0] r2_miss_ctr,
    output logic [23:0] r2_cyc,
    output logic [31:0] busy_ctr,
    output logic [23:0] sv_cyc,
    output logic [23:0] sr_cyc,
    output logic [23:0] dr_cyc,
    // per-miss wait-latency shape + the live stall picture (mirrors mk1's
    // profiler taps; consumed only by the TELEM_INSTR top, pruned otherwise)
    output logic [15:0] wv_wait_max,
    output logic [15:0] wv_gt256_ctr,
    output logic        dbg_pace_stall,
    output logic        dbg_pcm_busy,

    input  wire         aud_hold,

    // live MIDI injection (card UART RX) — same skid merge as mk1
    input  wire         ext_midi_wr,
    input  wire [7:0]   ext_midi_byte,

    // firmware MIDI-ready: the SM's U1CTRL RX enable (level; the top latches
    // it sticky for telemetry). ~44.8 ms after release on the mk2.
    output logic        fw_ready,
    // live-mode boot turbo is active: the top must DROP produced frames.
    output logic        turbo,

    output logic        aud_tick,
    output logic [1:0]  aud_n,
    output logic signed [31:0] aud_l0, aud_r0, aud_l1, aud_r1,

    // display writes (H8 LCD registers, one pulse each) for rl_disp_stream
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    // =========================================================================
    // Acceptance piece: multi, the 44-event pack in sim/sc55mk2/midi_mk2.mem.
    // The boot push writes it at halfword 0x200000. Every select value runs it;
    // only result slot 0 is ever filled.
    // =========================================================================
    localparam int N_PIECES = 1;
    localparam logic [31:0] EV_CNT     = 32'd44;
    localparam logic [31:0] EXP_FRAMES = 32'd827604;
    localparam logic [23:0] MIDI_BASE  = 24'h200000;

    // =========================================================================
    // memory client mux: boot writes > midi reads > piece-select (flag protocol)
    // =========================================================================
    logic        wv_req;
    logic [23:0] wv_a;      // mk2 packing {bank[2:0], addr[20:0]}
    logic [4:0]  wv_slot;
    logic [7:0]  wv_data;
    logic        wv_ack;
    logic        mr_req;
    logic [23:0] mr_addr;
    logic [15:0] mr_data;
    logic        mr_ack;

    logic        sl_req;
    logic [7:0]  sl_data;
    logic        sl_ack;
    typedef enum logic [2:0] { MI, MBW, MMD, MFL, MR1 } mux_e;

    // Boot-time ROM fills (nothing Roland in the bitstream): bulk
    // pushes at hw 0x70xxxx fill the H8 rom1 byte-serially (two writes per
    // halfword, single BRAM write port); hw 0x71xxxx fills the soft-M37450
    // ROM as 32-bit words assembled from halfword pairs (even hw = low
    // half latched, odd hw = word written).
    logic        rom1_we;
    logic [14:0] rom1_waddr;
    logic [7:0]  rom1_wdata;
    logic [7:0]  rom1_hi;
    logic        romsm_we;
    logic [9:0]  romsm_waddr;
    logic [31:0] romsm_wdata;
    logic [15:0] romsm_lo;
    mux_e mstate;

    // wave fetch: per-voice 4-WAY cache (same geometry as mk1): the mk2 engine
    // fetches THREE wave streams per voice-tick (hi-nibble + samp0 + samp1)
    // so two ways thrash (measured 52% miss on a dense song,
    // 1170 clk/tick > the 1113.6 real-time budget).
    // Entries are FULL 32-bit PSRAM words (as mk1): the bridge returns
    // 32 bits per single read, so the adjacent halfword is free. Putting that
    // halfword in a second way instead triples misses under load (measured
    // on mk1). Tags are wv_a[23:2].
    logic [21:0] wc_addr [0:127];            // {slot[4:0], way[1:0]}, word tags
    logic [31:0] wc_data [0:127];
    logic [127:0] wc_valid;
    logic [1:0]  wc_vic [0:31];              // per-slot round-robin victim way
    typedef enum logic [2:0] { WI, WG, WD, RG, RD, WX } wfsm_e;
    wfsm_e wfsm;
    logic [31:0] wx_rword;               // WV_MISS_DELAY: word held while the
    logic [15:0] wx_rdata;               // injected wait runs (state WX)
    logic [7:0]  wx_cnt;
    // rom2 cache refill — shares the wvb burst port; wave has priority
    logic        r2f_req;
    logic [13:0] r2f_line;
    logic        r2f_wen, r2f_done;
    logic [15:0] r2f_wdata;
    logic        r2f_busy;
    logic [4:0]  r2_beat;
    logic [33:0] r2_wait_raw;
    logic [15:0] wv_run;      // current miss's wait run-length (saturating)
    localparam logic [23:0] ROM2_BASE_W = 24'h180000;   // PSRAM halfword address
    // zero-serve for banks >= 2 (PCM_ReadROM: only waverom1/2 exist)
    wire wv_zero = (wv_a[23:21] >= 3'd2);
    logic [3:0]  way_hit;
    logic [31:0] hit_word;
    always_comb begin
        hit_word = '0;
        for (int w = 0; w < 4; w++) begin
            way_hit[w] = wc_valid[{wv_slot, 2'(w)}]
                         && (wc_addr[{wv_slot, 2'(w)}] == wv_a[23:2]);
            if (way_hit[w]) hit_word = wc_data[{wv_slot, 2'(w)}];
        end
    end
    wire whit = (wfsm == WI) && wv_req && !wv_zero && (|way_hit);
    logic       wv_ack_r;
    logic [7:0] wv_data_r;
    assign wv_ack  = whit | wv_ack_r;
    assign wv_data = whit ? hit_word[8*wv_a[1:0] +: 8]
                          : wv_data_r;
    always_ff @(posedge clk) begin
        if (rst) begin
            wfsm <= WI; wvb_req <= 1'b0; wv_ack_r <= 1'b0;
            wc_valid <= '0;
            for (int s = 0; s < 32; s++) wc_vic[s] <= 2'd0;
            wv_miss_ctr <= '0; wv_hit_ctr <= '0; wv_wait_ctr <= '0;
            wv_wait_max <= '0; wv_gt256_ctr <= '0; wv_run <= '0;
            r2f_wen <= 1'b0; r2f_done <= 1'b0; r2f_busy <= 1'b0;
            r2_miss_ctr <= '0; r2_wait_raw <= '0;
        end else begin
            wv_ack_r <= 1'b0;
            r2f_wen <= 1'b0; r2f_done <= 1'b0;
            if (!r2f_req) r2f_busy <= 1'b0;
            case (wfsm)
                WI: if (whit && !wv_ack_r) begin
                    wv_hit_ctr <= wv_hit_ctr + 24'd1;
                end else if (wv_req && wv_zero && !wv_ack_r) begin
                    wv_data_r <= 8'h00;              // banks >= 2: constant 0
                    wv_ack_r  <= 1'b1;
                end else if (wv_req && !wv_ack_r) begin
                    wvb_addr <= {1'b0, wv_a[23:1]};
                    wvb_req  <= 1'b1; wfsm <= WG;
                    wv_miss_ctr <= wv_miss_ctr + 24'd1;
                    wv_run <= '0;
                end else if (r2f_req && !r2f_busy) begin
                    wvb_addr <= ROM2_BASE_W | {6'b0, r2f_line, 4'b0};
                    wvb_req  <= 1'b1; wfsm <= RG;
                    r2f_busy <= 1'b1; r2_beat <= 5'd0;
                    r2_miss_ctr <= r2_miss_ctr + 24'd1;
                end
                WG: begin
                    wv_wait_ctr <= wv_wait_ctr + 32'd1;
                    if (wv_run != 16'hffff) wv_run <= wv_run + 16'd1;
                    if (wvb_gnt) begin wvb_req <= 1'b0; wfsm <= WD; end
                end
                WD: begin
                    // SINGLE-BEAT fetch: one word per K_RD round trip —
                    // the only fetch shape the bridge implements. No
                    // adjacent-word prefetch is needed:
                    // the second half is not lost — the single read returns
                    // the whole
                    // 32-bit word, which now fills ONE way entire.
                    wv_wait_ctr <= wv_wait_ctr + 32'd1;
                    if (wv_run != 16'hffff) wv_run <= wv_run + 16'd1;
                    if (wvb_rvalid && WV_MISS_DELAY != 0) begin
                        // latency injection: park the word, complete in WX
                        wx_rword <= wvb_rword; wx_rdata <= wvb_rdata;
                        wx_cnt   <= 8'(WV_MISS_DELAY - 1);
                        wfsm     <= WX;
                    end else if (wvb_rvalid) begin
                        if (wv_run > wv_wait_max) wv_wait_max <= wv_run;
                        if (wv_run > 16'd256) wv_gt256_ctr <= wv_gt256_ctr + 16'd1;
                        wc_addr[{wv_slot, wc_vic[wv_slot]}]  <= wvb_addr[22:1];
                        wc_data[{wv_slot, wc_vic[wv_slot]}]  <= wvb_rword;
                        wc_valid[{wv_slot, wc_vic[wv_slot]}] <= 1'b1;
                        wc_vic[wv_slot] <= wc_vic[wv_slot] + 2'd1;
                        wv_data_r <= wv_a[0] ? wvb_rdata[15:8] : wvb_rdata[7:0];
                        wv_ack_r <= 1'b1;
                        wfsm <= WI;
                    end
                end
                WX: begin
                    // injected wait counts as fetch wait in every perf counter
                    wv_wait_ctr <= wv_wait_ctr + 32'd1;
                    if (wv_run != 16'hffff) wv_run <= wv_run + 16'd1;
                    if (wx_cnt != 8'd0) wx_cnt <= wx_cnt - 8'd1;
                    else begin
                        if (wv_run > wv_wait_max) wv_wait_max <= wv_run;
                        if (wv_run > 16'd256) wv_gt256_ctr <= wv_gt256_ctr + 16'd1;
                        wc_addr[{wv_slot, wc_vic[wv_slot]}]  <= wvb_addr[22:1];
                        wc_data[{wv_slot, wc_vic[wv_slot]}]  <= wx_rword;
                        wc_valid[{wv_slot, wc_vic[wv_slot]}] <= 1'b1;
                        wc_vic[wv_slot] <= wc_vic[wv_slot] + 2'd1;
                        wv_data_r <= wv_a[0] ? wx_rdata[15:8] : wx_rdata[7:0];
                        wv_ack_r <= 1'b1;
                        wfsm <= WI;
                    end
                end
                RG: begin
                    r2_wait_raw <= r2_wait_raw + 34'd1;
                    if (wvb_gnt) begin wvb_req <= 1'b0; wfsm <= RD; end
                end
                RD: begin
                    // line refill as 16 SINGLE reads (see the WD note): one
                    // word per K_RD round trip, re-issuing with the
                    // incremented address until the line is complete. Slower
                    // than a burst fetch, but refills are rare and the H8
                    // stalls transparently, so bit-exactness holds.
                    r2_wait_raw <= r2_wait_raw + 34'd1;
                    if (wvb_rvalid) begin
                        r2f_wdata <= wvb_rdata;
                        r2f_wen   <= 1'b1;
                        if (r2_beat == 5'd15) begin
                            r2f_done <= 1'b1;
                            wfsm <= WI;
                        end else begin
                            r2_beat  <= r2_beat + 5'd1;
                            wvb_addr <= wvb_addr + 24'd1;
                            wvb_req  <= 1'b1;
                            wfsm     <= RG;
                        end
                    end
                end
                default: wfsm <= WI;
            endcase
        end
    end
    // EVERY fetch is a single word (the bridge's K_RD path)
    assign r2_cyc  = r2_wait_raw[33:10];

    always_ff @(posedge clk) begin
        if (rst) begin
            mstate <= MI; br_wreq <= 1'b0; br_rreq <= 1'b0; br_enref <= 1'b0;
            bl_hi_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
            rom1_we <= 1'b0; romsm_we <= 1'b0;
        end else begin
            bl_hi_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
            br_enref  <= 1'b0;
            rom1_we   <= 1'b0;
            romsm_we  <= 1'b0;
            case (mstate)
                MI: begin
                    if (bl_hi_req && !bl_hi_ack) begin
                        if (bl_hi_addr[23:16] == 8'h70) begin   // rom1 window
                            rom1_we    <= 1'b1;
                            rom1_waddr <= {bl_hi_addr[13:0], 1'b0};
                            rom1_wdata <= bl_hi_wdata[7:0];
                            rom1_hi    <= bl_hi_wdata[15:8];
                            mstate     <= MR1;
                        end else if (bl_hi_addr[23:16] == 8'h71) begin // SM ROM
                            if (!bl_hi_addr[0]) begin
                                romsm_lo <= bl_hi_wdata;        // low half
                            end else begin
                                romsm_we    <= 1'b1;            // word commit
                                romsm_waddr <= bl_hi_addr[10:1];
                                romsm_wdata <= {bl_hi_wdata, romsm_lo};
                            end
                            bl_hi_ack <= 1'b1;
                        end else begin
                            br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata;
                            br_wreq <= 1'b1; mstate <= MBW;
                        end
                    end else if (mr_req && !mr_ack) begin
                        br_addr <= {1'b0, mr_addr};
                        br_rreq <= 1'b1; mstate <= MMD;
                    end else if (sl_req && !sl_ack) begin
                        sl_data <= sel; sl_ack <= 1'b1;   // the select register: no PSRAM access
                    end else br_enref <= 1'b1;
                end
                MBW: if (br_wflag) begin
                    br_wreq <= 1'b0; bl_hi_ack <= 1'b1; mstate <= MFL;
                end
                MMD: if (br_rflag) begin
                    br_rreq <= 1'b0;
                    mr_data <= br_rdata; mr_ack <= 1'b1; mstate <= MFL;
                end
                MFL: if (!br_wflag && !br_rflag) mstate <= MI;
                MR1: begin                        // rom1 fill: high byte
                    rom1_we    <= 1'b1;
                    rom1_waddr <= {rom1_waddr[14:1], 1'b1};
                    rom1_wdata <= rom1_hi;
                    bl_hi_ack  <= 1'b1;
                    mstate     <= MI;
                end
                default: mstate <= MI;
            endcase
        end
    end

    // =========================================================================
    // Synth system + per-piece autorun
    // =========================================================================
    logic        syn_rst_n;
    logic        demo;
    logic        live;
    logic        mem_clear, mem_clear_busy, mem_seen, mem_cleared;
    // real-time pacer on the VIRTUAL CHIP CLOCK: the mk2 MCU runs 24.000 MHz;
    // clk_sys is 40.96 MHz (VCO/18, shared with the sc55mk1 persona), and
    // 24M / 40.96M = 75/128 exactly (625/960 at VCO/20, 1425/2304 at /19). In-song: 725-cycle engine ticks x
    // 33,103.45/s (the mk2 frame-pair rate; 725 = 2 x 362.5 mcu cycles).
    // Was 175/256 while clk_sys ran at VCO/21; the ratio moves with the clock
    // and nothing else here does — acceptance runs unpaced, so the sim goldens
    // are unaffected by this.
    logic [14:0] pace_acc;
    logic [63:0] pace_credit;
    logic [12:0] pace_bias;
    logic        pace_stall;
    logic [63:0] syn_cycles;
    logic        turbo_q;
    logic        c_samp_tick;
    logic signed [31:0] c_l0, c_r0, c_l1, c_r1;
    always_ff @(posedge clk) begin
        if (!syn_rst_n) begin
            pace_acc <= '0; pace_credit <= '0; pace_bias <= '0;
        end else if (turbo_q && !turbo) begin
            // turbo exit: forgive the free-run debt in one step
            pace_credit <= syn_cycles;
        end else if (demo || live) begin
            if (pace_acc + 15'd75 >= 15'd128) begin
                pace_acc <= pace_acc + 15'd75 - 15'd128;
                // +122 ppm deliberate fast bias (see sc55mk1_core): the audio
                // crystal's FIFO high-water must be the binding rate limiter
                pace_bias <= pace_bias + 13'd1;
                pace_credit <= pace_credit + ((pace_bias == 13'h1FFF) ? 64'd2 : 64'd1);
            end else pace_acc <= pace_acc + 15'd75;
        end
    end
    // run-ahead bound: 1024 ticks x 725 cyc = ~31 ms of banked frames
    localparam logic [63:0] LEAD_CYC = 64'd742400;

    // TURBO BOOT (live only), as in mk1 but with the mk2's exit
    // condition. The slow phase here is not a delay loop but the SM's GS
    // Reset digestion (~4.65 s of real CPU work, probe-measured);
    // both compress identically under free-run. Turbo ends at the FIRST
    // NONZERO AUDIO FRAME — i.e. the moment the RP2040's muted probe note
    // voices, which is the same event the firmware's ready gate watches in
    // telemetry [37][7:2]. A spurious early nonzero frame merely ends turbo
    // early and falls back to authentic pacing: the LED contract is
    // unaffected, the switch is just slower. Credit resyncs at exit;
    // acceptance (!live) never turbos, every golden stands.
    logic voiced_sticky;
    always_ff @(posedge clk)
        if (!syn_rst_n) voiced_sticky <= 1'b0;
        else if (c_samp_tick && ((c_l0 | c_r0 | c_l1 | c_r1) != 32'sd0))
            voiced_sticky <= 1'b1;
    assign turbo = live && !voiced_sticky && syn_rst_n;
    always_ff @(posedge clk) turbo_q <= turbo;

    assign pace_stall = (demo || live) && !turbo &&
                        ((syn_cycles >= pace_credit + LEAD_CYC) || aud_hold);

    logic [63:0] hash_res;
    logic [31:0] frames_res;
    logic [39:0] wdog;

    logic        c_force_valid;
    logic [31:0] c_resetvec;
    logic        c_mem_req, c_mem_we, c_mem_ack;
    logic [23:0] c_mem_addr;
    logic [7:0]  c_mem_wdata, c_mem_rdata;
    logic        c_uart_wr;
    logic [7:0]  c_uart_wdata;
    logic        c_retire, c_pcm_busy, c_wq_drain;
    logic [1:0]  c_section;
    logic [1:0]  c_samp_n;
    logic [63:0] c_sm_cycles;

    logic [33:0] sv_raw, sr_raw, dr_raw;
    assign sv_cyc = sv_raw[33:10];
    assign sr_cyc = sr_raw[33:10];
    assign dr_cyc = dr_raw[33:10];

    sc55mk2_cpu_mem u_mem (
        .clk(clk),
        .rom1_we(rom1_we), .rom1_waddr(rom1_waddr), .rom1_wdata(rom1_wdata),
        .r2f_req(r2f_req), .r2f_line(r2f_line),
        .r2f_wen(r2f_wen), .r2f_wdata(r2f_wdata), .r2f_done(r2f_done),
        .clear(mem_clear), .clear_busy(mem_clear_busy),
        .mem_req(c_mem_req), .mem_we(c_mem_we), .mem_addr(c_mem_addr),
        .mem_wdata(c_mem_wdata), .mem_rdata(c_mem_rdata), .mem_ack(c_mem_ack),
        .reset_vector(c_resetvec)
    );

    synth_top_mk2 u_synth (
        .clk(clk), .rst_n(syn_rst_n),
        .rom_sm_we(romsm_we), .rom_sm_waddr(romsm_waddr),
        .rom_sm_wdata(romsm_wdata),
        .force_valid(c_force_valid),
        .force_pc(c_resetvec[15:0]), .force_cp(c_resetvec[23:16]),
        .uart_wr(c_uart_wr), .uart_wdata(c_uart_wdata),
        .pace_stall(pace_stall), .overlap(demo | live),
        .mem_req(c_mem_req), .mem_we(c_mem_we), .mem_addr(c_mem_addr),
        .mem_wdata(c_mem_wdata), .mem_rdata(c_mem_rdata), .mem_ack(c_mem_ack),
        .wv_req(wv_req), .wv_a(wv_a), .wv_slot(wv_slot), .wv_data(wv_data), .wv_ack(wv_ack),
        .samp_tick(c_samp_tick), .samp_n(c_samp_n),
        .samp_l0(c_l0), .samp_r0(c_r0), .samp_l1(c_l1), .samp_r1(c_r1),
        .pcm_busy(c_pcm_busy), .pcm_section(c_section), .wq_draining(c_wq_drain),
        .u1_rxen(fw_ready),
        .dbg_retire(c_retire),
        .dbg_pc(), .dbg_cp(), .dbg_cycles(syn_cycles),
        .dbg_sm_cycles(c_sm_cycles),
        .midi_drop(),
        .disp_v(disp_v), .disp_rs(disp_rs), .disp_data(disp_data)
    );
    assign dbg_pace_stall = pace_stall;
    assign dbg_pcm_busy   = c_pcm_busy;

    logic        mr_uart_wr;
    logic [7:0]  mr_uart_wdata;

    midi_replayer_smc u_replay (
        .clk(clk), .rst_n(syn_rst_n),
        .base_addr(MIDI_BASE),
        .ev_count(live ? 32'd0 : EV_CNT),
        .sm_cycles(c_sm_cycles),
        .uart_wr(mr_uart_wr), .uart_wdata(mr_uart_wdata),
        .rd_req(mr_req), .rd_addr(mr_addr), .rd_data(mr_data), .rd_ack(mr_ack),
        .dbg_injected(injected)
    );

    // ext-byte skid merge (identical to mk1)
    logic       ext_pend;
    logic [7:0] ext_pend_b;
    always_ff @(posedge clk) begin
        if (rst) ext_pend <= 1'b0;
        else if (ext_midi_wr) begin ext_pend <= 1'b1; ext_pend_b <= ext_midi_byte; end
        else if (ext_pend && !mr_uart_wr) ext_pend <= 1'b0;
    end
    wire ext_fire = ext_pend && !mr_uart_wr;
    assign c_uart_wr    = mr_uart_wr | ext_fire;
    assign c_uart_wdata = mr_uart_wr ? mr_uart_wdata : ext_pend_b;

    always_ff @(posedge clk) begin
        if (rst) begin clk_ctr <= '0; tick_ctr <= '0; busy_ctr <= '0; sv_raw <= '0; sr_raw <= '0; dr_raw <= '0; end
        else begin
            clk_ctr <= clk_ctr + 32'd1;
            if (c_samp_tick) tick_ctr <= tick_ctr + 32'd1;
            if (c_pcm_busy) busy_ctr <= busy_ctr + 32'd1;
            if (c_pcm_busy && c_section == 2'd2) sv_raw <= sv_raw + 34'd1;
            if (c_pcm_busy && c_section == 2'd1) sr_raw <= sr_raw + 34'd1;
            if (c_wq_drain) dr_raw <= dr_raw + 34'd1;
        end
    end

    assign aud_tick = c_samp_tick;
    assign aud_n    = c_samp_n;
    assign aud_l0 = c_l0; assign aud_r0 = c_r0;
    assign aud_l1 = c_l1; assign aud_r1 = c_r1;

    audio_hash u_hash (
        .clk(clk), .rst_n(syn_rst_n), .clear(1'b0),
        .samp_tick(c_samp_tick), .samp_n(c_samp_n),
        .samp_l0(c_l0), .samp_r0(c_r0), .samp_l1(c_l1), .samp_r1(c_r1),
        .hash(cur_hash), .frame_count(cur_frames)
    );

    // boot vector force: one pulse, 16 cycles after synth reset release
    logic [4:0] fv_cnt;
    assign c_force_valid = (fv_cnt == 5'd16);
    always_ff @(posedge clk) begin
        if (!syn_rst_n) fv_cnt <= '0;
        else if (fv_cnt != 5'd31) fv_cnt <= fv_cnt + 5'd1;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            arstate <= 4'd0; piece <= 3'd0; syn_rst_n <= 1'b0;
            done_mask <= '0; pass_mask <= '0; wdog <= '0;
            demo <= 1'b0; live <= 1'b0; mem_clear <= 1'b0; mem_seen <= 1'b0; mem_cleared <= 1'b0;
        end else begin
            case (arstate)
                4'd0: begin sl_req <= 1'b0;
                            if (boot_done) arstate <= 4'd6; end
                4'd6: begin                       // fetch the piece-select byte
                    sl_req <= 1'b1;
                    if (sl_ack) begin
                        sl_req <= 1'b0;
                        piece  <= sl_data[2:0] < 3'(N_PIECES) ? sl_data[2:0] : 3'd0;
                        demo   <= sl_data[3];
                        live   <= sl_data[4];
                        arstate <= 4'd1;
                    end
                end
                4'd1: begin                       // hold synth reset; sweep SRAM
                    syn_rst_n <= 1'b0;
                    wdog <= wdog + 40'd1;
                    if (!mem_cleared && !mem_clear && !mem_clear_busy && !mem_seen)
                        mem_clear <= 1'b1;
                    if (mem_clear && mem_clear_busy) mem_clear <= 1'b0;
                    if (mem_clear_busy) mem_seen <= 1'b1;
                    if (mem_seen && !mem_clear_busy) mem_cleared <= 1'b1;
                    if (wdog[6] && mem_cleared) begin
                        wdog <= '0; syn_rst_n <= 1'b1; arstate <= 4'd3;
                        mem_cleared <= 1'b0; mem_seen <= 1'b0;
                    end
                end
                4'd3: begin                       // running (live: forever)
                    wdog <= wdog + 40'd1;
                    if (!live && (cur_frames >= EXP_FRAMES
                        || wdog[39:1] >= 39'd16_000_000_000)) begin
                        hash_res   <= cur_hash;
                        frames_res <= cur_frames;
                        done_mask[0]  <= 1'b1;
                        pass_mask[0]  <= (cur_frames == EXP_FRAMES);
                        arstate <= 4'd4;
                    end
                end
                4'd4: begin wdog <= '0;
                    arstate <= demo ? 4'd1 : 4'd5;
                end
                4'd5: ;                            // all done
                default: arstate <= 4'd0;
            endcase
        end
    end

    assign res_hash   = (res_sel == 3'd0) ? hash_res   : 64'd0;
    assign res_frames = (res_sel == 3'd0) ? frames_res : 32'd0;

endmodule

`default_nettype wire
