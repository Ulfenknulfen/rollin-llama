// SPDX-License-Identifier: GPL-2.0-or-later
// jv880_core.sv: the Roland JV-880 card core, everything between the PSRAM
// bridge's client port and the audio. sc55mk1_core (same pacing: a 20 MHz
// virtual CPU clock, 625 cycles a 32 kHz tick; same audio, same rom2 size)
// around synth_top_jv880 and jv880_cpu_mem, with the JV-880's deltas:
//   - waves: wv_a = {bank[2:0], addr[20:0]}; banks 0/1 (2 MB each) from
//     PSRAM halfword {bank[0], addr[20:1]}, banks >= 2 (no card, no
//     expansion) read 0 without PSRAM traffic
//   - rom2 256 KB at PSRAM halfword 0x200000
//   - boot-push windows next to rom1's 0x70xxxx: 0x710000-0x713FFF the NVRAM
//     image (16 K halfwords, low byte first), 0x714000/0x714001 a write sends
//     the NVRAM's low/high 16 KB out as 0xAA packets (fb_ram_dump, the
//     battery), 0x715000 the panel keys (data[13:0], 1 = held), 0x715001 one
//     detent of the dial (data bit 0 = direction)
//   - no acceptance pieces: the replayer carries nothing (live play only)
//
// PSRAM halfword map: 0x000000 waverom1 (2 MB, descrambled), 0x100000
// waverom2 (2 MB), 0x200000 rom2 (256 KB).

// keep_hierarchy: full-context synthesis miscompiles this module's logic
// (cross-module DSP sharing starves multi(rcsum,coeff) and kills the reverb;
// independent of the synthesis recipe, clean when synthesised standalone).
// Do not remove the fence without re-running the netlist-vs-RTL acceptance
// hash gate.
(* keep_hierarchy = "yes" *)
module jv880_core #(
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

    // wave fetches use the bridge's wave client (native, no CDC in 1:1 mode)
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
    input  logic [2:0]  res_sel,           // result read port
    output logic [63:0] res_hash,
    output logic [31:0] res_frames,

    // rate instrumentation: free-running fabric clock + audible-tick counter
    output logic [31:0] clk_ctr,
    output logic [31:0] tick_ctr,
    // wave-path profiler: PSRAM fetches (cache misses), cache hits, and total
    // cycles spent waiting on the PSRAM wave port
    output logic [23:0] wv_miss_ctr,
    output logic [23:0] wv_hit_ctr,
    output logic [31:0] wv_wait_ctr,
    // per-miss wait-latency shape: sticky max run-length + threshold buckets,
    // to separate "uniformly slow" from "rare huge stalls". Measured on the
    // card, acceptance unpaced: 11.2 clk/miss, wait_max 15, zero misses over
    // 256 cycles, wave wait 1.8% of busy, 458 clk/tick against the 1152
    // budget. Under max polyphony (8 channels of a sustained multi-partial
    // patch, 32 notes into a 24-voice allocator) clk/miss and wait_max do not
    // change; misses/tick rises 0.74 -> 4.94 and clk/tick reaches 510 of 1152.
    output logic [15:0] wv_wait_max,
    output logic [15:0] wv_gt256_ctr,
    output logic [15:0] wv_gt2k_ctr,
    output logic [23:0] r2_miss_ctr,          // rom2 cache line refills
    output logic [23:0] r2_cyc,               // KILOcycles in refill service
    output logic [31:0] busy_ctr,            // cycles with the engine busy
    output logic [23:0] sv_cyc,              // KILOcycles in voice-section states
    output logic [23:0] sr_cyc,              // KILOcycles in reverb-section states
    output logic [23:0] dr_cyc,              // KILOcycles with write queue nonempty

    // diagnostic taps (fmt 0x53 instrumented telemetry): H8 PC and
    // the live stall picture — enough to see WHERE the engine is when it walls
    output logic [15:0] dbg_pc,
    output logic [7:0]  dbg_cp,
    // firmware MIDI-ready: the H8's SCI receive enable (level; the top
    // latches it sticky for telemetry). ~4108 ms after release on the mk1.
    output logic        fw_ready,
    // live-mode boot turbo is active: the top must DROP produced frames
    // (occupancy math would corrupt) — see the pacer block.
    output logic        turbo,
    output logic        dbg_pace_stall,
    output logic        dbg_pcm_busy,

    // audio elastic-buffer high-water from the board top (demo mode only):
    // asserted when the output FIFO holds >= its lead target, stalling the
    // engine so production crystal-locks to the DAC's exact 32 kHz drain.
    input  wire         aud_hold,

    // live MIDI injection (card UART RX): merged into the synth SCI alongside
    // the replayer. The replayer's own path stays combinationally UNTOUCHED
    // (golden replay hashes must not shift); ext bytes fire on replayer-idle
    // cycles via a 1-deep skid (UART bytes are >=100 clk apart at 4.096 Mbaud
    // on the 40.96 MHz sys clock; 10 clocks/bit, 10 bits/byte).
    // Live mode = piece-select bit 4: replayer silenced (ev_count 0),
    // real-time pacing on, autorun never completes (runs until reset).
    input  wire         ext_midi_wr,
    input  wire [7:0]   ext_midi_byte,

    // raw audio frames (pass-through from the synth; up to 2 per pulse)
    output logic        aud_tick,
    output logic [1:0]  aud_n,
    output logic signed [31:0] aud_l0, aud_r0, aud_l1, aud_r1,

    // the NVRAM read-out (0xAA packets) for rl_uart's aux port
    output logic [7:0]  dmp_byte,
    output logic        dmp_valid,
    input  logic        dmp_ready,
    output logic        dmp_boundary,

    // display writes (H8 LCD registers, one pulse each) for rl_disp_stream
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    // =========================================================================
    // Piece table (chord, multi, bend, filt, poly, suite)
    // =========================================================================
    localparam int N_PIECES = 1;
    localparam logic [31:0] EV_CNT [0:N_PIECES-1] = '{32'd0};
    localparam logic [31:0] EXP_FRAMES [0:N_PIECES-1] = '{32'hFFFFFFFF};
    // PSRAM halfword base of the MIDI pieces as the boot push lays them out:
    // pieces 0-4 in 16K-halfword slots, suite at 0x14000.
    localparam logic [23:0] MIDI_BASE = 24'h200000;

    // =========================================================================
    // memory client mux: boot writes > wave reads > midi reads (flag protocol)
    // =========================================================================
    logic        wv_req;
    logic [23:0] wv_a;      // 24-bit linear; bit 23 is constant 0 in the
                            // mk1 packing, so all [22:x] slices below are
                            // bit-identical to the shipped behavior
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
    typedef enum logic [2:0] { MI, MBW, MMD, MFL, MR1, MN1 } mux_e;
    mux_e mstate;

    // rom1 boot fill: bulk pushes at hw 0x70xxxx go to the rom1 BRAM, not
    // PSRAM, the same convention as the mt32 top's ctl window. Byte-serial
    // (two writes per pushed halfword) so rom1 keeps a single write port.
    logic        rom1_we;
    logic [14:0] rom1_waddr;
    logic [7:0]  rom1_wdata;
    logic [7:0]  rom1_hi;
    // NVRAM fill / read-out request / panel
    logic        nv_we;
    logic [14:0] nv_waddr;
    logic [7:0]  nv_wdata, nv_hi;
    logic        dmp_req, dmp_half;
    logic [13:0] key_btn;
    logic        key_enc, key_dir;

    // wave fetch: per-voice 4-WAY cache (measured on mk2 dense material:
    // 52% misses with 2 ways, 28% with 4). mk1 is SINGLE-BEAT (no adjacent-word
    // prefetch), so this is associativity alone; round-robin victim per slot.
    // Entries are FULL 32-bit PSRAM words, so one entry holds both halfwords
    // of a word. Filling the second halfword into another way instead
    // triples misses under load. Tags are word addrs wv_a[22:2].
    logic [20:0] wc_addr [0:127];            // {slot[4:0], way[1:0]}
    logic [31:0] wc_data [0:127];
    logic [127:0] wc_valid;
    logic [1:0]  wc_vic [0:31];              // per-slot round-robin victim way
    logic [15:0] wv_run;      // current miss's wait run-length (saturating)
    typedef enum logic [2:0] { WI, WG, WD, RG, RD, WX } wfsm_e;
    wfsm_e wfsm;
    logic [31:0] wx_rword;               // WV_MISS_DELAY: word held while the
    logic [15:0] wx_rdata;               // injected wait runs (state WX)
    logic [7:0]  wx_cnt;
    // rom2 cache refill (from u_mem) — shares the wvb wave port with the
    // wave path; wave has priority. One 16-word line per service.
    logic        r2f_req;
    logic [12:0] r2f_line;
    logic        r2f_wen, r2f_done;
    logic [15:0] r2f_wdata;
    logic        r2f_busy;                   // don't re-serve until req drops
    logic [4:0]  r2_beat;
    logic [33:0] r2_wait_raw;
    localparam logic [23:0] ROM2_BASE_W = 24'h200000;   // PSRAM halfword address: right after the 4 MB of waves
    // COMB hit path: cached fetches ack in the SAME cycle the engine's
    // wave-wait state samples wv_ack — a hit costs zero extra cycles
    // (~200 clk/tick at ~100 fetches; the registered path remains for misses)
    logic [3:0]  way_hit;
    logic [31:0] hit_word;
    always_comb begin
        hit_word = '0;
        for (int w = 0; w < 4; w++) begin
            way_hit[w] = wc_valid[{wv_slot, 2'(w)}]
                         && (wc_addr[{wv_slot, 2'(w)}] == wv_a[22:2]);
            if (way_hit[w]) hit_word = wc_data[{wv_slot, 2'(w)}];
        end
    end
    wire wv_zero = (wv_a[23:22] != 2'b00);      // banks >= 2: no card, no expansion
    wire whit = (wfsm == WI) && wv_req && !wv_zero && (|way_hit);
    logic       wv_ack_r;
    logic [7:0] wv_data_r;
    assign wv_ack  = whit | wv_ack_r;
    assign wv_data = whit ? hit_word[8*wv_a[1:0] +: 8]
                          : wv_data_r;
    always_ff @(posedge clk) begin
        if (rst) begin
            wfsm <= WI; wvb_req <= 1'b0; wv_ack_r <= 1'b0;
            for (int v = 0; v < 32; v++) wc_vic[v] <= 2'd0;
            wc_valid <= '0;
            wv_miss_ctr <= '0; wv_hit_ctr <= '0; wv_wait_ctr <= '0;
            wv_wait_max <= '0; wv_gt256_ctr <= '0; wv_gt2k_ctr <= '0;
            wv_run <= '0;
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
                    wv_data_r <= 8'h00;
                    wv_ack_r  <= 1'b1;
                end else if (wv_req && !wv_ack_r) begin
                    wvb_addr <= {2'b0, wv_a[22:1]};
                    wvb_req  <= 1'b1; wfsm <= WG;
                    wv_miss_ctr <= wv_miss_ctr + 24'd1;
                    wv_run <= '0;
                end else if (r2f_req && !r2f_busy) begin
                    wvb_addr <= ROM2_BASE_W | {7'b0, r2f_line, 4'b0};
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
                    // the only fetch shape the bridge implements. mk1's tick
                    // budget has ample margin.
                    wv_wait_ctr <= wv_wait_ctr + 32'd1;
                    if (wv_run != 16'hffff) wv_run <= wv_run + 16'd1;
                    if (wvb_rvalid && WV_MISS_DELAY != 0) begin
                        // latency injection: park the word, complete in WX
                        wx_rword <= wvb_rword; wx_rdata <= wvb_rdata;
                        wx_cnt   <= 8'(WV_MISS_DELAY - 1);
                        wfsm     <= WX;
                    end else if (wvb_rvalid) begin
                        if (wv_run > wv_wait_max) wv_wait_max <= wv_run;
                        if (wv_run > 16'd256)  wv_gt256_ctr <= wv_gt256_ctr + 16'd1;
                        if (wv_run > 16'd2048) wv_gt2k_ctr  <= wv_gt2k_ctr  + 16'd1;
                        // full-word fill: ONE way takes the whole 32-bit word
                        wc_addr[{wv_slot, wc_vic[wv_slot]}]  <= wvb_addr[21:1];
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
                        if (wv_run > 16'd256)  wv_gt256_ctr <= wv_gt256_ctr + 16'd1;
                        if (wv_run > 16'd2048) wv_gt2k_ctr  <= wv_gt2k_ctr  + 16'd1;
                        // full-word fill: ONE way takes the whole 32-bit word
                        wc_addr[{wv_slot, wc_vic[wv_slot]}]  <= wvb_addr[21:1];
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
                    // line refill as 16 SINGLE reads (see WD note): one word
                    // per K_RD round trip, re-issuing the request with the
                    // incremented address until the line is complete. Refills
                    // are rare and
                    // the H8 stalls transparently, so bit-exactness holds.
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
    // EVERY fetch is a single word (the bridge's proven K_RD path)
    assign r2_cyc  = r2_wait_raw[33:10];

    always_ff @(posedge clk) begin
        if (rst) begin
            mstate <= MI; br_wreq <= 1'b0; br_rreq <= 1'b0; br_enref <= 1'b0;
            bl_hi_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
            rom1_we <= 1'b0; nv_we <= 1'b0; dmp_req <= 1'b0; key_enc <= 1'b0; key_btn <= '0;
        end else begin
            bl_hi_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
            br_enref  <= 1'b0;
            rom1_we   <= 1'b0;
            nv_we     <= 1'b0;
            dmp_req   <= 1'b0;
            key_enc   <= 1'b0;
            case (mstate)
                MI: begin
                    if (bl_hi_req && !bl_hi_ack) begin
                        if (bl_hi_addr[23:16] == 8'h70) begin   // rom1 window
                            rom1_we    <= 1'b1;
                            rom1_waddr <= {bl_hi_addr[13:0], 1'b0};
                            rom1_wdata <= bl_hi_wdata[7:0];
                            rom1_hi    <= bl_hi_wdata[15:8];
                            mstate     <= MR1;
                        end else if (bl_hi_addr[23:14] == 10'h1C4) begin // NVRAM 0x710000-0x713FFF
                            nv_we    <= 1'b1;
                            nv_waddr <= {bl_hi_addr[13:0], 1'b0};
                            nv_wdata <= bl_hi_wdata[7:0];
                            nv_hi    <= bl_hi_wdata[15:8];
                            mstate   <= MN1;
                        end else if (bl_hi_addr[23:1] == 23'h38A000) begin // 0x714000/1: read-out
                            dmp_req  <= 1'b1;
                            dmp_half <= bl_hi_addr[0];
                            bl_hi_ack <= 1'b1;
                        end else if (bl_hi_addr == 24'h715000) begin     // panel keys
                            key_btn  <= bl_hi_wdata[13:0];
                            bl_hi_ack <= 1'b1;
                        end else if (bl_hi_addr == 24'h715001) begin     // one detent
                            key_enc  <= 1'b1;
                            key_dir  <= bl_hi_wdata[0];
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
                MN1: begin                        // NVRAM fill: high byte
                    nv_we     <= 1'b1;
                    nv_waddr  <= {nv_waddr[14:1], 1'b1};
                    nv_wdata  <= nv_hi;
                    bl_hi_ack <= 1'b1;
                    mstate    <= MI;
                end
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
    // real-time pacer on the VIRTUAL CHIP CLOCK: the mk1 MCU runs 20.000 MHz
    // (in-song: 625-cycle ticks x 32,000/s = 64,000 frames/s exactly, the
    // machine's output frame rate); granting dbg_cycles credit at
    // that rate paces boot and song uniformly. clk_sys = VCO/18 = 40.96 MHz:
    // 20M / 40.96M = 125/256 exactly.
    logic [14:0] pace_acc;
    logic [63:0] pace_credit;
    logic [12:0] pace_bias;
    logic        pace_stall;
    logic [63:0] syn_cycles;
    logic        turbo_q;
    always_ff @(posedge clk) begin
        if (!syn_rst_n) begin
            pace_acc <= '0; pace_credit <= '0; pace_bias <= '0;
        end else if (turbo_q && !turbo) begin
            // turbo exit: forgive the free-run debt in one step
            pace_credit <= syn_cycles;
        end else if (demo || live) begin
            if (pace_acc + 15'd125 >= 15'd256) begin
                pace_acc <= pace_acc + 15'd125 - 15'd256;
                // +1 extra credit per 8192 grants = +122 ppm deliberate fast
                // bias: guarantees the credit line outruns the audio crystal
                // (each osc is only ±tens of ppm), so the FIFO high-water —
                // the crystal — is ALWAYS the binding in-song rate limiter.
                pace_bias <= pace_bias + 13'd1;
                pace_credit <= pace_credit + ((pace_bias == 13'h1FFF) ? 64'd2 : 64'd1);
            end else pace_acc <= pace_acc + 15'd125;
        end
    end
    // The engine may run AHEAD of real time by up to LEAD_CYC (1024 ticks =
    // 32 ms), banking frames in the top's elastic FIFO; dense passages then
    // draw the lead down instead of audibly sagging (time-warp wobble). The
    // FIFO's aud_hold high-water is the run-ahead bound that actually binds
    // in-song; the credit lead mostly matters during boot (no frames flowing),
    // where 32 ms of slack keeps boot effectively real-time paced as before.
    localparam logic [63:0] LEAD_CYC = 64'd640000;  // 1024 ticks x 625 cyc

    // TURBO BOOT (live only). The firmware's power-on routine spends 4.0 of
    // its 4.1 s in a pure counted delay loop at 00:0172 (r0 24 x r1 65536,
    // +h8trace) — nothing is polled, nothing settles, it just
    // burns the virtual 20 MHz clock. Until the firmware arms its receiver
    // (fw_ready = SCR.RE, the same ready signal the LED gates on) the pacer
    // stall is suppressed and the core free-runs; the top drops the frames
    // produced (card is muted and the boot discard is on — see turbo port).
    // At the exit edge the credit line is resynced to the cycles actually
    // consumed, so the core owes no debt and in-song pacing resumes
    // unchanged. Acceptance (!live) never turbos: every golden stands.
    assign turbo = live && !fw_ready && syn_rst_n;
    always_ff @(posedge clk) turbo_q <= turbo;

    assign pace_stall = (demo || live) && !turbo &&
                        ((syn_cycles >= pace_credit + LEAD_CYC) || aud_hold);

    logic [63:0] hash_res   [0:N_PIECES-1];
    logic [31:0] frames_res [0:N_PIECES-1];
    logic [39:0] wdog;

    logic        c_force_valid;
    logic [31:0] c_resetvec;
    logic        c_mem_req, c_mem_we, c_mem_ack;
    logic [23:0] c_mem_addr;
    logic [7:0]  c_mem_wdata, c_mem_rdata;
    logic        c_uart_wr;
    logic [7:0]  c_uart_wdata;
    logic        c_retire, c_pcm_busy;
    wire         c_wq_drain = 1'b0;
    logic [1:0]  c_section;
    logic        c_samp_tick;
    logic [1:0]  c_samp_n;
    logic signed [31:0] c_l0, c_r0, c_l1, c_r1;

    logic [33:0] sv_raw, sr_raw, dr_raw;
    assign sv_cyc = sv_raw[33:10];
    assign sr_cyc = sr_raw[33:10];
    assign dr_cyc = dr_raw[33:10];

    // the battery read-out: fb_ram_dump over half the NVRAM (16 KB), two
    // cycles from address to data (registered address, BRAM, one more stage)
    logic [13:0] dmp_a;
    logic [7:0]  nv_dq, nv_dq_r;
    logic        dmp_busy;
    always_ff @(posedge clk) nv_dq_r <= nv_dq;
    fb_ram_dump u_dump (
        .clk(clk), .rst(rst), .req(dmp_req && boot_done),
        .rd_a(dmp_a), .rd_q(nv_dq_r),
        .s_byte(dmp_byte), .s_valid(dmp_valid), .s_ready(dmp_ready), .s_boundary(dmp_boundary),
        .busy(dmp_busy)
    );

    jv880_cpu_mem u_mem (
        .clk(clk),
        .rom1_we(rom1_we), .rom1_waddr(rom1_waddr), .rom1_wdata(rom1_wdata),
        .r2f_req(r2f_req), .r2f_line(r2f_line),
        .r2f_wen(r2f_wen), .r2f_wdata(r2f_wdata), .r2f_done(r2f_done),
        .nv_we(nv_we), .nv_waddr(nv_waddr), .nv_wdata(nv_wdata),
        .nv_da({dmp_half, dmp_a}), .nv_dq(nv_dq),
        .clear(mem_clear), .clear_busy(mem_clear_busy),
        .mem_req(c_mem_req), .mem_we(c_mem_we), .mem_addr(c_mem_addr),
        .mem_wdata(c_mem_wdata), .mem_rdata(c_mem_rdata), .mem_ack(c_mem_ack),
        .reset_vector(c_resetvec)
    );

    synth_top_jv880 u_synth (
        .clk(clk), .rst_n(syn_rst_n),
        .force_valid(c_force_valid),
        .force_pc(c_resetvec[15:0]), .force_cp(c_resetvec[23:16]),
        .uart_wr(c_uart_wr), .uart_wdata(c_uart_wdata),
        .btn(key_btn), .enc_pulse(key_enc), .enc_dir(key_dir),
        .pace_stall(pace_stall), .overlap(demo | live),
        .mem_req(c_mem_req), .mem_we(c_mem_we), .mem_addr(c_mem_addr),
        .mem_wdata(c_mem_wdata), .mem_rdata(c_mem_rdata), .mem_ack(c_mem_ack),
        .wv_req(wv_req), .wv_a(wv_a), .wv_slot(wv_slot), .wv_data(wv_data), .wv_ack(wv_ack),
        .samp_tick(c_samp_tick), .samp_n(c_samp_n),
        .samp_l0(c_l0), .samp_r0(c_r0), .samp_l1(c_l1), .samp_r1(c_r1),
        .pcm_busy(c_pcm_busy), .pcm_section(c_section),
        .dbg_retire(c_retire), .sci_re(fw_ready),
        .dbg_pc(dbg_pc), .dbg_cp(dbg_cp), .dbg_cycles(syn_cycles),
        .jv_pcm_cycles(), .midi_drop(),
        .disp_v(disp_v), .disp_rs(disp_rs), .disp_data(disp_data)
    );

    assign dbg_pace_stall = pace_stall;
    assign dbg_pcm_busy   = c_pcm_busy;

    logic        mr_uart_wr;
    logic [7:0]  mr_uart_wdata;

    midi_replayer u_replay (
        .clk(clk), .rst_n(syn_rst_n),
        .base_addr(MIDI_BASE),
        .ev_count(live ? 32'd0 : EV_CNT[piece]),
        .retire(c_retire),
        .uart_wr(mr_uart_wr), .uart_wdata(mr_uart_wdata),
        .rd_req(mr_req), .rd_addr(mr_addr), .rd_data(mr_data), .rd_ack(mr_ack),
        .dbg_injected(injected)
    );

    // ext-byte skid merge (see port comment): replayer has absolute priority
    // and identical timing; an ext byte waits for a replayer-idle cycle.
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
                4'd6: begin                       // read the piece-select register (sel)
                    sl_req <= 1'b1;                   // [2:0]=piece, [3]=demo (loop + real-time pace)
                    if (sl_ack) begin
                        sl_req <= 1'b0;
                        piece  <= sl_data[2:0] < 3'(N_PIECES) ? sl_data[2:0] : 3'd0;
                        demo   <= sl_data[3];
                        live   <= sl_data[4];
                        arstate <= 4'd1;
                    end
                end
                4'd1: begin                       // hold synth reset; sweep SRAM clean
                    syn_rst_n <= 1'b0;
                    wdog <= wdog + 40'd1;
                    if (!mem_cleared && !mem_clear && !mem_clear_busy && !mem_seen)
                        mem_clear <= 1'b1;            // one-shot sweep request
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
                    if (!live && (cur_frames >= EXP_FRAMES[piece]
                        || wdog[39:1] >= 39'd16_000_000_000)) begin
                        hash_res[piece]   <= cur_hash;
                        frames_res[piece] <= cur_frames;
                        done_mask[piece]  <= 1'b1;
                        pass_mask[piece]  <= (cur_frames == EXP_FRAMES[piece]);
                        arstate <= 4'd4;
                    end
                end
                4'd4: begin wdog <= '0;                        // one piece per config;
                    arstate <= demo ? 4'd1 : 4'd5;             // demo loops (fresh reset)
                end
                4'd5: ;                            // all done
                default: arstate <= 4'd0;
            endcase
        end
    end

    assign res_hash   = hash_res[res_sel];
    assign res_frames = frames_res[res_sel];

endmodule

`default_nettype wire
