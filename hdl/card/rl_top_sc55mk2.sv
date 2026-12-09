// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_top_sc55mk2.sv — Rollin' Llama card top, SC-55mk2 persona.
// =============================================================================
// The card shell around sc55mk2_core: rl_clkgen (40.96
// MHz system + the mk2 audio tap VCO/87 = 8.4744828 MHz = 256 x 33,103.448 Hz,
// -1.56 ppm from the mk2 DAC rate), rl_bulk_rx push-boot, the
// rl_psram_bridge, the elastic-FIFO audio path of rl_top_sc55mk1 popped at
// 33.1 kHz, and rl_uart telemetry (fmt 0x52). Same structure as
// rl_top_sc55mk1 except the audio-domain clock and the core.
//
// PSRAM map (halfword addresses; the sc55mk2_core header is the authority):
//   0x000000  waverom1 (2 MB, descrambled)   0x100000  waverom2 (1 MB)
//   0x180000  H8 rom2 (512 KB, cached)       0x200000+ midi packs
//   0xFFFF06  piece-select register in rl_bulk_rx, not PSRAM (bit3 = demo,
//             bit4 = LIVE; reset LIVE)
// The RP2040 pushes all of it over the bulk link, then sends DONE.
//
// DAC feed: frame 0 of each engine tick pair — the pair's SECOND frame is
// the oversampling extra; the mk2 reference renders (oversampling disabled)
// keep exactly frame 0, as the mk1 top does.
//
// Telemetry payload (40 bytes, low byte first on the wire; fmt 0x52):
//   [0] 0x52   [1] piece   [2] arstate   [3] done_mask   [4] pass_mask
//   [5:8] cur_frames LE32          [9:16] cur_hash LE64
//   [17] res_piece (rotates 0-3)   [18:25] res_hash LE64
//   [26:29] res_frames LE32        [30:32] dac pops LE24
//   The core keeps one result: [18:29] carry it when res_piece is 0, else 0.
//   [33] bulk err_cnt  [34:35] bulk wr_cnt LE16  [36] uart ferr
//   [37] bit 0 boot_done, bit 1 fw MIDI-ready, bits 7:2 nonzero-audio count
//   [38:39] bulk drop_cnt LE16
// =============================================================================
`default_nettype none

module rl_top_sc55mk2 #(
    parameter integer TELEM_PERIOD_CLKS = 3_900_952,  // ~95 ms @ 40.96 (VCO/18)
                                                      // (cadence uncritical)
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency in clk_ps cycles: 3 on the card (STA: the
                                                      // pad round trip lands the nibble 1.5 cycles after its launch edge;
                                                      // pairs with the XDC multicycle), 2 in zero-delay sims
    parameter integer PS_INIT_WAIT = 20000,           // PSRAM tPU in clk_ps cycles (>= 150 us); sims shorten it
    // 0 = production telemetry (fmt 0x52, what the firmware expects);
    // 1 = the performance-profiler layout (fmt 0x54, mk1's 0x53 shape). A
    // build with this set is a MEASUREMENT build and must not be shipped.
    parameter bit TELEM_INSTR = 1'b0,
    // PSRAM latency study: extra clocks on every wave-miss completion (0 = off;
    // build with `-tclargs instr missdelay=N` into a <persona>-missdelay<N>-run dir, never a release)
    parameter integer MEM_MISS_DELAY = 0
) (
    input  wire        clk24m,

    // bulk link (RP2040-mastered)
    input  wire        bl_clk,
    input  wire        bl_cs,
    input  wire [3:0]  bl_d,

    // service UART (RP2040 UART1)
    input  wire        uart_rx_i,
    output wire        uart_tx_o,

    // PSRAM pair (2 x APS6404L-SQN, quad-SPI, own pins per chip; LVCMOS18 bank)
    output wire [1:0]  ps_clk,
    output wire [1:0]  ps_ce_n,
    inout  wire [3:0]  ps0_sio,
    inout  wire [3:0]  ps1_sio,

    // I2S (PCM5102A, SCK grounded — 33.1 kHz sits inside the 32k band's +-4%)
    output wire        i2s_bck,
    output wire        i2s_lrck,
    output wire        i2s_din
);

    // =========================================================================
    // Clocks + reset (mk2: audio domain = VCO/87 tap, not the 24.576 XO)
    // =========================================================================
    wire clk_sys, clk_ps, clk_ps_cap, clk_mclk, clk_aud;
    wire pll_locked, sys_rst, mclk_rst, aud_rst;

    // firmware MIDI-ready, sticky: the SM sets U1CTRL[2] ~44.8 ms after
    // release (sc55mk2 +signon_probe). Same telemetry contract as the mk1.
    wire  fw_ready_lvl;
    wire  core_turbo;          // live boot turbo: drop frames, see the core
    logic fw_ready_sticky;
    always_ff @(posedge clk_sys)
        if (sys_rst)           fw_ready_sticky <= 1'b0;
        else if (fw_ready_lvl) fw_ready_sticky <= 1'b1;


    // SYS_DIV 18 / PS_DIV 6: the SAME clk_sys (40.96 MHz) and clk_ps
    // (122.88 MHz = 3 x clk_sys) as the sc55mk1 persona, so the PSRAM
    // interface — frame timing, RD_LAT, capture phase — is identical on both.
    // AUD_DIV(87): the mk2's native frame rate is 33,103.45 Hz, and the
    // 24.576 MHz XO that gives mk1 exactly 32 kHz does not divide into it.
    // VCO/87 = 8.47448 MHz = 256 x 33,103.45 — a property of the chip being
    // emulated, not of clk_sys.
    rl_clkgen #(.SYS_DIV(18), .PS_DIV(6), .PS_CAP_PHASE_DEG(75.0), .AUD_DIV(87)) u_clkgen (
        .clk_24576_pin(clk24m),
        .clk_sys(clk_sys), .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .clk_mclk(clk_mclk), .clk_aud(clk_aud),
        .pll_locked(pll_locked), .rst_sys(sys_rst),
        .rst_mclk(mclk_rst), .rst_aud(aud_rst)
    );

    // =========================================================================
    // Push-boot: bulk link -> bl_hi_* (as mk1)
    // =========================================================================
    wire        bl_hi_req;
    wire [23:0] bl_hi_addr;
    wire [15:0] bl_hi_wdata;
    wire        bl_hi_ack;
    wire        boot_done;
    wire [7:0]  blk_err_cnt;
    wire [15:0] blk_wr_cnt;
    // Bulk-push content hash. The link has no CRC and no readback, so wr_cnt
    // proving the right COUNT of halfwords arrived says nothing about the
    // bytes. Reported in the hash field while boot_done is low — the firmware
    // reads it after the last image push and BEFORE it sends DONE, so the core
    // has not started and the audio hash is still zero. After DONE the field
    // reverts to its normal meaning.
    wire [63:0] blk_push_hash;
    wire [15:0] blk_drop_cnt;    // fifo-overrun drops, telemetry [39:38]

    wire [6:0]  vol_idx_sys;       // DAC volume register (rl_bulk_rx)
    wire        vol_tgl_sys;
    wire [6:0]  ps_base_sys;       // PSRAM base register (resident map): rl_bulk_rx -> bridge
    wire [1:0]  an_mode_sys;       // vintage output stage register (design/analog-stage.md)
    wire [7:0]  sel_sys;           // piece-select register (rl_bulk_rx 0xFFFF06, reset LIVE)
    wire        an_tgl_sys;
    rl_bulk_rx u_bulk (
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .clk(clk_sys), .rst(sys_rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done), .err_cnt(blk_err_cnt), .drop_cnt(blk_drop_cnt),
        .vol_idx(vol_idx_sys), .vol_tgl(vol_tgl_sys), .ps_base(ps_base_sys),
        .an_mode(an_mode_sys), .an_tgl(an_tgl_sys), .sel(sel_sys), .knob(),
        .wr_cnt(blk_wr_cnt), .push_hash(blk_push_hash)
    );

    // =========================================================================
    // PSRAM bridge (clk_sys clients; the quad-SPI engine runs on clk_ps = 3 x clk_sys)
    // =========================================================================
    wire [24:0] br_addr;
    wire [15:0] br_wdata, br_rdata;
    wire        br_wreq, br_rreq, br_enref;
    wire        br_wflag, br_rflag;

    wire        wvb_req, wvb_gnt, wvb_rvalid;
    wire [23:0] wvb_addr;
    wire [15:0] wvb_rdata;
    wire [31:0] wvb_rword;
    wire        br_refresh_mode;          // instrumented-build taps (pruned
    wire [7:0]  wvb_wdog_cnt;             // when TELEM_INSTR=0)

    rl_psram_bridge #(.RD_LAT(PS_RD_LAT), .INIT_WAIT_CLKS(PS_INIT_WAIT)) u_bridge (
        .clock(clk_sys), .reset(sys_rst),
        .address(br_addr), .base(ps_base_sys),
        .data_in(br_wdata), .data_out(br_rdata),
        .write_request(br_wreq), .read_request(br_rreq),
        .enable_refresh(br_enref),
        .write_flag(br_wflag), .read_flag(br_rflag),
        .refresh_mode(br_refresh_mode), .idle(),
        .wvb_rd_req(wvb_req), .wvb_rd_addr(wvb_addr),
        .wvb_rd_gnt(wvb_gnt), .wvb_rd_rvalid(wvb_rvalid), .wvb_rd_rdata(wvb_rdata),
        .wvb_rd_word(wvb_rword),
        .wvb_wdog_cnt(wvb_wdog_cnt),
        .gsb_rd_req(1'b0), .gsb_rd_addr(23'd0), .gsb_rd_blen(4'd0), .gsb_rd_gnt(), .gsb_rd_rvalid(), .gsb_rd_word(),   // burst port: gs2k only
        .mem_ready(),
        .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );


    // =========================================================================
    // The acceptance core
    // =========================================================================
    wire [7:0]  rx_byte;
    wire        rx_valid;

    wire [2:0]  m_piece;
    wire [3:0]  m_arstate;
    wire [5:0]  m_done, m_pass;
    wire [31:0] m_frames, m_injected;
    wire [63:0] m_hash;
    reg  [2:0]  res_piece = 3'd0;
    wire [63:0] m_res_hash;
    wire [31:0] m_res_frames;
    wire [31:0] m_clk_ctr, m_tick_ctr;
    // profiler taps (fmt 0x54 instrumented telemetry; pruned in production)
    wire [23:0] m_wv_miss, m_wv_hit, m_r2_miss, m_r2_cyc;
    wire [31:0] m_wv_wait, m_busy;
    wire [15:0] m_wmax, m_gt256;
    wire        m_dbg_pace, m_dbg_pcmb;
    wire [23:0] m_sv_cyc, m_sr_cyc, m_dr_cyc;  // KILOcycle section breakdown

    wire        aud_tick;
    wire [1:0]  aud_n;
    wire signed [31:0] aud_l0, aud_r0, aud_l1, aud_r1;

    // Nonzero-audio frame counter, telemetry [37] bits 7:2 (wrapping). The
    // mk2's idle output is dead zero, so any advance means "a voice is
    // sounding" — the RP2040's post-GS-Reset probe (persona.c) sends muted
    // test notes and calls the mode ready the moment this moves, because
    // GS digestion ends with no bus-visible event (+gsnote_probe/uctrace,
    // measured: intake never stalls, the SM PC never leaves its loop).
    logic [5:0] nz_frame_cnt;
    always_ff @(posedge clk_sys)
        if (sys_rst) nz_frame_cnt <= '0;
        else if (aud_tick && ((aud_l0 | aud_r0 | aud_l1 | aud_r1) != 32'sd0))
            nz_frame_cnt <= nz_frame_cnt + 6'd1;
    reg         aud_hold_r = 1'b0;

    wire        disp_v, disp_rs;
    wire [7:0]  disp_data;
    sc55mk2_core #(.WV_MISS_DELAY(MEM_MISS_DELAY)) u_core (
        .clk(clk_sys), .rst(sys_rst),
        .wvb_req(wvb_req), .wvb_addr(wvb_addr),
        .wvb_gnt(wvb_gnt), .wvb_rvalid(wvb_rvalid), .wvb_rdata(wvb_rdata),
        .wvb_rword(wvb_rword),
        .boot_done(boot_done),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .sel(sel_sys),
        .br_addr(br_addr), .br_wdata(br_wdata), .br_rdata(br_rdata),
        .br_wreq(br_wreq), .br_rreq(br_rreq), .br_enref(br_enref),
        .br_wflag(br_wflag), .br_rflag(br_rflag),
        .piece(m_piece), .arstate(m_arstate),
        .done_mask(m_done), .pass_mask(m_pass),
        .cur_frames(m_frames), .cur_hash(m_hash), .injected(m_injected),
        .res_sel(res_piece), .res_hash(m_res_hash), .res_frames(m_res_frames),
        .clk_ctr(m_clk_ctr), .tick_ctr(m_tick_ctr),
        .wv_miss_ctr(m_wv_miss), .wv_hit_ctr(m_wv_hit), .wv_wait_ctr(m_wv_wait),
        .r2_miss_ctr(m_r2_miss), .r2_cyc(m_r2_cyc),
        .busy_ctr(m_busy),
        .sv_cyc(m_sv_cyc), .sr_cyc(m_sr_cyc), .dr_cyc(m_dr_cyc),
        .wv_wait_max(m_wmax), .wv_gt256_ctr(m_gt256),
        .dbg_pace_stall(m_dbg_pace), .dbg_pcm_busy(m_dbg_pcmb),
        .ext_midi_wr(rx_valid), .ext_midi_byte(rx_byte),
        .aud_hold(aud_hold_r),
        .aud_tick(aud_tick), .aud_n(aud_n),
        .fw_ready(fw_ready_lvl), .turbo(core_turbo),
        .aud_l0(aud_l0), .aud_r0(aud_r0), .aud_l1(aud_l1), .aud_r1(aud_r1),
        .disp_v(disp_v), .disp_rs(disp_rs), .disp_data(disp_data)
    );

    // =========================================================================
    // Audio out, 33.1 kHz native: frame 0 per tick -> sat s16 -> elastic FIFO
    // (async) -> ONE pop per I2S frame (LRCK = clk_aud/256 = 33,103.448 Hz)
    // -> rl_i2s_tx (BCLK = clk_aud/4 = 2.1186 MHz; 64fs — PCM5102A in-band).
    // Same machinery as rl_top_sc55mk1; only the pop-domain clock differs.
    // =========================================================================
    function automatic [15:0] sat16(input signed [31:0] v);
        reg signed [31:0] s;
        begin
            s = v >>> 15;
            sat16 = (s > 32'sd32767) ? 16'h7FFF :
                    (s < -32'sd32768) ? 16'h8000 : s[15:0];
        end
    endfunction

    (* ram_style = "block" *) reg [31:0] fifo_mem [0:2047];
    reg  [11:0] wptr = '0, rptr_sys = '0;
    wire [11:0] wptr_next = wptr + 12'd1;
    wire        fifo_full = (wptr_next[10:0] == rptr_sys[10:0]) && (wptr_next[11] != rptr_sys[11]);
    wire [11:0] in_flight = wptr - rptr_sys;
    // Always-on audio capture stream: exactly the frames written to the DAC
    // FIFO (post-sat16), packetised for rl_uart. Pure observer; its running
    // hash describes the DAC-facing frames, not the core's acceptance hash.
    wire [7:0] cap_byte;
    wire       cap_valid, cap_boundary, cap_ready;
    // Vintage output stage (rl_analog_stage, in the I2S clock domain, below):
    // its outputs, and the capture tap select (register bit 1).
    wire signed [15:0] st_l, st_r;
    wire st_valid, st_post_tgl, st_en, st_tap;
    // post-stage tap into clk_sys: toggle sync of the stage's per-frame
    // flip; the sample it points at is stable for the whole frame
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg pt_s1 = 1'b0, pt_s2 = 1'b0;
    reg pt_s3 = 1'b0;
    always @(posedge clk_sys) begin pt_s1 <= st_post_tgl; pt_s2 <= pt_s1; pt_s3 <= pt_s2; end
    wire post_tick_sys = pt_s2 ^ pt_s3;
    wire tap_post_sys  = an_mode_sys[1];          // rl_bulk_rx is in clk_sys here
    rl_audio_stream u_cap (
        .aclk(clk_sys), .arst(sys_rst),
        .atick(tap_post_sys ? post_tick_sys : (aud_tick && aud_n != 2'd0 && !core_turbo && !fifo_full)),
        .al(tap_post_sys ? st_l : sat16(aud_l0)), .ar(tap_post_sys ? st_r : sat16(aud_r0)),
        .sclk(clk_sys), .srst(sys_rst),
        .s_byte(cap_byte), .s_valid(cap_valid), .s_ready(cap_ready),
        .s_boundary(cap_boundary), .overrun_cnt()
    );

    // Front-panel display stream: the H8's HD44780 register writes,
    // packetised (0xA9) by rl_disp_stream and merged with the capture packets
    // at packet granularity (rl_aux_mux) for rl_uart. Pure observer.
    wire [7:0] dsp_byte, aux_byte;
    wire       dsp_valid, dsp_boundary, dsp_ready;
    wire       aux_valid, aux_boundary, aux_ready;
    rl_disp_stream #(.CLK_HZ(40_960_000)) u_disp (
        .clk(clk_sys), .rst(sys_rst),
        .dv(disp_v), .drs(disp_rs), .ddata(disp_data),
        .s_byte(dsp_byte), .s_valid(dsp_valid), .s_ready(dsp_ready),
        .s_boundary(dsp_boundary), .overrun_cnt()
    );
    rl_aux_mux u_aux (
        .clk(clk_sys), .rst(sys_rst),
        .a_byte(cap_byte), .a_valid(cap_valid), .a_boundary(cap_boundary), .a_ready(cap_ready),
        .b_byte(dsp_byte), .b_valid(dsp_valid), .b_boundary(dsp_boundary), .b_ready(dsp_ready),
        .m_byte(aux_byte), .m_valid(aux_valid), .m_boundary(aux_boundary), .m_ready(aux_ready)
    );

    always @(posedge clk_sys) begin
        aud_hold_r <= (in_flight >= 12'd1536);   // high-water = 46 ms lead target
        if (aud_tick && aud_n != 2'd0 && !core_turbo) begin
            if (!fifo_full) begin
                fifo_mem[wptr[10:0]] <= {sat16(aud_l0), sat16(aud_r0)};
                wptr <= wptr_next;
            end
        end
    end
    reg  [11:0] wptr_gray_r = '0;
    always @(posedge clk_sys) wptr_gray_r <= wptr ^ {1'b0, wptr[11:1]};
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] wg_m1, wg_m2;                 // into aud domain
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] rg_s1, rg_s2;                 // into clk_sys domain
    reg  [11:0] rptr_aud = '0;
    reg  [11:0] rptr_gray_r = '0;
    always @(posedge clk_aud) rptr_gray_r <= rptr_aud ^ {1'b0, rptr_aud[11:1]};
    always @(posedge clk_aud) begin wg_m1 <= wptr_gray_r; wg_m2 <= wg_m1; end
    always @(posedge clk_sys) begin rg_s1 <= rptr_gray_r; rg_s2 <= rg_s1; end
    function automatic [11:0] g2b(input [11:0] g);
        integer i;
        begin
            g2b[11] = g[11];
            for (i = 10; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ g[i];
        end
    endfunction
    always @(posedge clk_sys) rptr_sys <= g2b(rg_s2);

    wire [11:0] wptr_aud = g2b(wg_m2);
    wire        fifo_empty = (wptr_aud == rptr_aud);
    reg  [31:0] fifo_q;
    always @(posedge clk_aud) fifo_q <= fifo_mem[rptr_aud[10:0]];

    wire        frame_tick;
    reg  [15:0] y_l = '0, y_r = '0;
    reg  [23:0] pop_ctr = '0;
    reg  [23:0] pop_gray_r = '0;
    always @(posedge clk_aud) begin
        if (frame_tick && !fifo_empty) begin
            y_l <= fifo_q[31:16]; y_r <= fifo_q[15:0];
            rptr_aud <= rptr_aud + 12'd1;
            pop_ctr <= pop_ctr + 24'd1;
        end
        pop_gray_r <= pop_ctr ^ {1'b0, pop_ctr[23:1]};
    end
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg [23:0] pg_s1, pg_s2;
    always @(posedge clk_sys) begin pg_s1 <= pop_gray_r; pg_s2 <= pg_s1; end
    function automatic [23:0] g2b24(input [23:0] g);
        integer i;
        begin
            g2b24[23] = g[23];
            for (i = 22; i >= 0; i = i - 1) g2b24[i] = g2b24[i+1] ^ g[i];
        end
    endfunction
    wire [23:0] pops_sys = g2b24(pg_s2);

    // Vintage output stage (design/analog-stage.md): a model of the original
    // unit's analog output path, OFF by default (bit-exact bypass, re-timed
    // only). Register from the bulk link; the capture stream can tap after it.
    rl_analog_stage #(.PERSONA("sc55mk2")) u_stage (
        .clk(clk_aud), .reset(aud_rst), .frame_tick(frame_tick),
        .in_l(y_l), .in_r(y_r),
        .mode_sys(an_mode_sys), .mode_tgl_sys(an_tgl_sys),
        .out_l(st_l), .out_r(st_r), .out_valid(st_valid), .post_tgl(st_post_tgl),
        .enabled(st_en), .tap_post(st_tap)
    );

    // DAC volume stage: s16 x Q1.15 -> full-slot 32-bit words (unity = the
    // pre-volume {s16, 16'b0} pattern, bit-exact). Volume from the bulk-link
    // register, ramped per frame. The capture stream / hashes tap upstream.
    wire signed [31:0] dac_l, dac_r;
    rl_dac_gain u_gain (
        .clk(clk_aud), .reset(aud_rst), .frame_tick(frame_tick),
        .sample_l(st_l), .sample_r(st_r),
        .vol_sys(vol_idx_sys), .vol_tgl_sys(vol_tgl_sys),
        .word_l(dac_l), .word_r(dac_r),
        .coef_applied(), .vol_applied()
    );

    rl_i2s_tx #(.BCLK_DIV(4), .FRAME_BCLKS(64)) u_i2s (
        .mclk(clk_aud), .reset(aud_rst),
        .sample_l(dac_l), .sample_r(dac_r),
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din),
        .frame_tick(frame_tick)
    );

    // =========================================================================
    // Telemetry (fmt 0x52; res_piece rotates 0-3, the core answers only 0)
    // =========================================================================
    wire        tx_busy;
    wire [7:0]  rx_ferr_cnt;

    reg tx_busy_d = 1'b0;
    always @(posedge clk_sys) begin
        tx_busy_d <= tx_busy;
        if (tx_busy_d && !tx_busy)
            res_piece <= (res_piece == 3'd3) ? 3'd0 : res_piece + 3'd1;
    end

    // ---- memory-side perf slot (TELEM_INSTR builds only; constant 0) -------
    wire [15:0] ref_gap_max;
    generate if (TELEM_INSTR) begin : g_perf
        assign ref_gap_max = 16'd0;            // nothing to refresh on the PSRAM
    end else begin : g_noperf
        assign ref_gap_max = 16'd0;
    end endgenerate

    // muxed AFTER its inputs are declared: forward-referencing a
    // 64-bit wire would infer a 1-bit implicit net and silently
    // truncate the hash to its low bit.
    wire [63:0] rep_hash = boot_done ? m_hash : blk_push_hash;

    // fmt 0x54 = the INSTRUMENTED performance layout: byte-for-byte mk1's
    // 0x53 (see rl_top_sc55mk1.sv) with [37] carrying the mk2's nz-audio
    // counter in bits 7:2 exactly as 0x52 does, so persona.c's GS probe works.
    wire [8*40-1:0] telem_instr = {
        m_r2_miss[15:8], m_r2_miss[7:0],       // [39:38] LE16 rom2 cache line refills
        {nz_frame_cnt, fw_ready_sticky, boot_done}, // [37] as 0x52
        ref_gap_max[15:8] != 8'h00 ? 8'hFF : ref_gap_max[7:0], // [36] refresh max gap: 0, the PSRAM has no refresh
        m_r2_cyc[15:8], m_r2_cyc[7:0],         // [35:34] LE16 rom2 refill wait, kcycles
        8'h00,                                 // [33] stable (status.c baseline)
        m_sv_cyc[15:8], m_sv_cyc[7:0],         // [32:31] LE16 voice-section kcycles
        m_wmax[15:8] != 8'h00 ? 8'hFF : m_wmax[7:0],           // [30] longest miss wait (sat 255)
        m_wv_hit[23:16], m_wv_hit[15:8], m_wv_hit[7:0],       // [29:27] LE24
        m_wv_miss[23:16], m_wv_miss[15:8], m_wv_miss[7:0],    // [26:24] LE24
        m_wv_wait[23:16], m_wv_wait[15:8], m_wv_wait[7:0],    // [23:21] LE24 (mod 2^24)
        m_busy[31:24], m_busy[23:16], m_busy[15:8], m_busy[7:0], // [20:17] LE32
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],  // [16:9] LE64
        {wvb_wdog_cnt[3:0], aud_hold_r, m_dbg_pcmb, m_dbg_pace, 1'b1}, // [8] flags + wdog mod 16; b0 = layout v3
        m_tick_ctr[23:16], m_tick_ctr[15:8], m_tick_ctr[7:0], // [7:5] LE24
        m_clk_ctr[31:24], m_clk_ctr[23:16],
        m_clk_ctr[15:8],  m_clk_ctr[7:0],                     // [4:1] LE32
        8'h54                                  // [0] fmt id
    };

    wire [8*40-1:0] telem_prod = {
        blk_drop_cnt[15:8], blk_drop_cnt[7:0], // [39:38] drops LE16
        {nz_frame_cnt, fw_ready_sticky, boot_done}, // [37]: 7:2 nz-audio cnt,
                                                    // 1 fw MIDI-ready, 0 boot
        rx_ferr_cnt,                           // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],     // [35:34] LE16
        blk_err_cnt,                           // [33]
        pops_sys[23:16], pops_sys[15:8], pops_sys[7:0],   // [32:30] LE24
        m_res_frames[31:24], m_res_frames[23:16],
        m_res_frames[15:8],  m_res_frames[7:0],           // [29:26] LE32
        m_res_hash[63:56], m_res_hash[55:48],
        m_res_hash[47:40], m_res_hash[39:32],
        m_res_hash[31:24], m_res_hash[23:16],
        m_res_hash[15:8],  m_res_hash[7:0],    // [25:18] result hash, 64-bit
        {5'b0, res_piece},                     // [17]
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],  // [16:9] LE64
        m_frames[31:24], m_frames[23:16], m_frames[15:8], m_frames[7:0], // [8:5] LE32
        {2'b0, m_pass},                        // [4]
        {2'b0, m_done},                        // [3]
        {4'b0, m_arstate},                     // [2]
        {5'b0, m_piece},                       // [1]
        8'h52                                  // [0] fmt id
    };

    wire [8*40-1:0] telem_payload = TELEM_INSTR ? telem_instr : telem_prod;

    // Fast telemetry during boot: an extra
    // frame every 10 ms from reset until 1 s after the firmware-ready latch,
    // so the RP2040's boot waits (push hash, boot_done, ready) end within
    // 10 ms of the event instead of up to one TELEM_PERIOD; the periodic
    // frame continues underneath and is all that remains afterwards. 4 KB/s
    // on the 4.096 M link while fast.
    localparam integer TELEM_FAST_CLKS = 40960000 / 100;
    localparam integer TELEM_TAIL_CLKS = 40960000;
    reg [$clog2(TELEM_FAST_CLKS)-1:0]   telem_fast_cnt = '0;
    reg [$clog2(TELEM_TAIL_CLKS+1)-1:0] telem_tail_cnt = '0;
    reg                                 telem_fast_tick = 1'b0;
    wire telem_fast = !(fw_ready_sticky && telem_tail_cnt == TELEM_TAIL_CLKS);
    always @(posedge clk_sys) begin
        telem_fast_tick <= 1'b0;
        if (sys_rst) begin
            telem_fast_cnt <= '0; telem_tail_cnt <= '0;
        end else begin
            if (fw_ready_sticky && telem_tail_cnt != TELEM_TAIL_CLKS) telem_tail_cnt <= telem_tail_cnt + 1'b1;
            if (telem_fast) begin
                if (telem_fast_cnt == TELEM_FAST_CLKS - 1) begin
                    telem_fast_cnt <= '0; telem_fast_tick <= 1'b1;
                end else
                    telem_fast_cnt <= telem_fast_cnt + 1'b1;
            end else
                telem_fast_cnt <= '0;
        end
    end

    rl_uart #(
        .CLK_HZ(40_960_000), .BAUD(4_096_000),
        .TX_PAYLOAD_BYTES(40), .TX_PERIOD_CLKS(TELEM_PERIOD_CLKS)
    ) u_uart (
        .clk(clk_sys), .rst(sys_rst),
        .uart_rx(uart_rx_i), .uart_tx(uart_tx_o),
        .rx_byte(rx_byte), .rx_valid(rx_valid), .rx_ferr_cnt(rx_ferr_cnt),
        .tx_payload(telem_payload), .tx_trig(telem_fast_tick), .tx_busy(tx_busy),
        .aux_byte(aux_byte), .aux_valid(aux_valid), .aux_boundary(aux_boundary),
        .aux_ready(aux_ready)
    );

    // clk_mclk / mclk_rst are unused here (the mk2 audio domain is clk_aud)
    wire _unused = (|m_injected) & (|m_clk_ctr) & (|m_tick_ctr) & pll_locked
                   & (|aud_l1) & (|aud_r1)
                   & (|m_wv_miss) & (|m_wv_hit) & (|m_wv_wait) & (|m_busy)
                   & (|m_wmax) & (|m_gt256) & m_dbg_pace & m_dbg_pcmb
                   & (|m_sv_cyc) & (|m_sr_cyc) & (|m_dr_cyc)
                   & br_refresh_mode & (|wvb_wdog_cnt);

endmodule

`default_nettype wire
