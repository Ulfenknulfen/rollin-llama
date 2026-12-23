// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// rl_top_mu50.sv: Rollin' Llama card top, Yamaha MU50 persona.
// =============================================================================
// rl_top_sc55mk2's shell (rl_bulk_rx push-boot, rl_psram_bridge, the elastic
// audio FIFO popped in the audio clock's domain, rl_uart telemetry, display
// stream) around mu50_card, with the clocks of a 44.1 kHz machine:
//   VCO = 24.576 x 36.75 = 903.168 MHz; clk_sys /14 = 64.512 MHz (the CPU
//   and the SWP00: 1462.86 clocks a sample), clk_ps /7 = 129.024 MHz
//   (2 x clk_sys), clk_aud /80 = 11.2896 MHz = 256 x 44,100 Hz exactly.
// The bridge's burst port carries the ROM-cache and wave-cache line fills;
// the battery read-out (0xAA packets) shares the aux stream with the capture
// and display packets, as on the JV-880 / FB-01 tops.
//
// PSRAM map and boot windows: mu50_card.sv is the authority.
//
// Telemetry payload (40 bytes, low byte first on the wire; fmt 0x57):
//   [0] 0x57   [1:4] ROM-cache misses LE32   [5:8] audio frames LE32
//   [9:16] push hash LE64 while boot_done is low, then 0
//   [17:20] wave-cache misses LE32   [21:22] MEG clocks of the last frame LE16
//   [23:24] MIDI-in drops LE16       [25] LEDs (5 bits)   [26] bit 0 running
//   [27:29] 0   [30:32] dac pops LE24
//   [33] bulk err_cnt  [34:35] bulk wr_cnt LE16  [36] uart ferr
//   [37] bit 0 boot_done, bit 1 fw MIDI-ready, bits 7:2 nonzero-audio count
//   [38:39] bulk drop_cnt LE16
// =============================================================================
`default_nettype none

module rl_top_mu50 #(
    parameter integer TELEM_PERIOD_CLKS = 6_144_000,  // ~95 ms @ 64.512 (VCO/14)
                                                      // (cadence uncritical)
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency in clk_ps cycles: 3 on the card (STA: the
                                                      // pad round trip lands the nibble 1.5 cycles after its launch edge;
                                                      // pairs with the XDC multicycle), 2 in zero-delay sims
    parameter integer PS_INIT_WAIT = 20000,           // PSRAM tPU in clk_ps cycles (>= 150 us); sims shorten it
    parameter UCODE = "meg_ucode.hex"                 // the MEG microcode (hdl/mu50, read at elaboration)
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

    // I2S (PCM5102A, SCK grounded: 44.1 kHz)
    output wire        i2s_bck,
    output wire        i2s_lrck,
    output wire        i2s_din
);

    // =========================================================================
    // Clocks + reset: VCO 903.168 MHz, sys 64.512, ps 129.024, aud 11.2896
    // =========================================================================
    wire clk_sys, clk_ps, clk_ps_cap, clk_mclk, clk_aud;
    wire pll_locked, sys_rst, mclk_rst, aud_rst;

    wire  fw_ready_lvl;
    logic fw_ready_sticky;
    always_ff @(posedge clk_sys)
        if (sys_rst)           fw_ready_sticky <= 1'b0;
        else if (fw_ready_lvl) fw_ready_sticky <= 1'b1;

    rl_clkgen #(.VCO_MULT(36.75), .SYS_DIV(14), .PS_DIV(7), .PS_CAP_PHASE_DEG(77.143), .AUD_DIV(80)) u_clkgen (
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
    wire        br_refresh_mode;
    wire [7:0]  wvb_wdog_cnt;
    wire        gsb_req, gsb_gnt, gsb_rvalid;
    wire [22:0] gsb_addr;
    wire [3:0]  gsb_blen;
    wire [31:0] gsb_word;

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
        .gsb_rd_req(gsb_req), .gsb_rd_addr(gsb_addr), .gsb_rd_blen(gsb_blen), .gsb_rd_gnt(gsb_gnt), .gsb_rd_rvalid(gsb_rvalid), .gsb_rd_word(gsb_word),
        .mem_ready(),
        .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );


    // =========================================================================
    // The MU50
    // =========================================================================
    wire [7:0]  rx_byte;
    wire        rx_valid;
    wire        aud_v;
    wire signed [17:0] aud_l, aud_r;
    wire [31:0] m_rom_miss, m_wc_hits, m_wc_misses;
    wire [15:0] m_meg_clks, m_midi_drop;
    wire [4:0]  m_leds;
    wire        m_running;
    reg  [31:0] aud_frames;
    // nonzero-audio frame counter, telemetry [37] bits 7:2 (wrapping)
    logic [5:0] nz_frame_cnt;
    always_ff @(posedge clk_sys)
        if (sys_rst) begin nz_frame_cnt <= '0; aud_frames <= '0; end
        else if (aud_v) begin
            aud_frames <= aud_frames + 32'd1;
            if ((aud_l | aud_r) != 18'sd0) nz_frame_cnt <= nz_frame_cnt + 6'd1;
        end
    reg         aud_hold_r = 1'b0;

    wire        disp_v, disp_rs;
    wire [7:0]  disp_data;
    wire [7:0]  dmp_byte;
    wire        dmp_valid, dmp_ready, dmp_boundary;
    mu50_card #(.UCODE(UCODE)) u_core (
        .clk(clk_sys), .rst(sys_rst), .boot_done(boot_done),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr), .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .br_addr(br_addr), .br_wdata(br_wdata), .br_rdata(br_rdata),
        .br_wreq(br_wreq), .br_rreq(br_rreq), .br_enref(br_enref),
        .br_wflag(br_wflag), .br_rflag(br_rflag),
        .wvb_req(wvb_req), .wvb_addr(wvb_addr), .wvb_gnt(wvb_gnt), .wvb_rvalid(wvb_rvalid), .wvb_rword(wvb_rword),
        .gsb_req(gsb_req), .gsb_addr(gsb_addr), .gsb_blen(gsb_blen), .gsb_gnt(gsb_gnt), .gsb_rvalid(gsb_rvalid), .gsb_word(gsb_word),
        .ext_midi_wr(rx_valid), .ext_midi_byte(rx_byte),
        .aud_hold(aud_hold_r), .aud_v(aud_v), .aud_l(aud_l), .aud_r(aud_r),
        .dmp_byte(dmp_byte), .dmp_valid(dmp_valid), .dmp_ready(dmp_ready), .dmp_boundary(dmp_boundary),
        .disp_v(disp_v), .disp_rs(disp_rs), .disp_data(disp_data),
        .fw_ready(fw_ready_lvl), .running(m_running), .leds(m_leds),
        .rom_miss_ctr(m_rom_miss), .wc_hits(m_wc_hits), .wc_misses(m_wc_misses),
        .meg_frame_clks(m_meg_clks), .midi_drop_ctr(m_midi_drop)
    );

    // =========================================================================
    // Audio out, 44.1 kHz: each SWP00 sample (18 bits, MAME's full scale
    // 0x20000) -> s16 -> elastic FIFO (async) -> ONE pop per I2S frame (LRCK
    // = clk_aud/256 = 44,100 Hz) -> rl_i2s_tx (BCLK = clk_aud/4 = 2.8224 MHz).
    // =========================================================================
    function automatic [15:0] sat16(input signed [17:0] v);
        sat16 = v[17:2];                        // 18 bits, already clamped by the SWP00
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
        .atick(tap_post_sys ? post_tick_sys : (aud_v && !fifo_full)),
        .al(tap_post_sys ? st_l : sat16(aud_l)), .ar(tap_post_sys ? st_r : sat16(aud_r)),
        .sclk(clk_sys), .srst(sys_rst),
        .s_byte(cap_byte), .s_valid(cap_valid), .s_ready(cap_ready),
        .s_boundary(cap_boundary), .overrun_cnt()
    );

    // Front-panel display stream: the MU50's HD44780 register writes,
    // packetised (0xA9) by rl_disp_stream; capture, display and the battery
    // read-out merged at packet granularity (two rl_aux_mux) for rl_uart.
    wire [7:0] dsp_byte, aux_byte, ax1_byte;
    wire       dsp_valid, dsp_boundary, dsp_ready;
    wire       aux_valid, aux_boundary, aux_ready;
    wire       ax1_valid, ax1_boundary, ax1_ready;
    rl_disp_stream #(.CLK_HZ(64_512_000)) u_disp (
        .clk(clk_sys), .rst(sys_rst),
        .dv(disp_v), .drs(disp_rs), .ddata(disp_data),
        .s_byte(dsp_byte), .s_valid(dsp_valid), .s_ready(dsp_ready),
        .s_boundary(dsp_boundary), .overrun_cnt()
    );
    rl_aux_mux u_aux (
        .clk(clk_sys), .rst(sys_rst),
        .a_byte(cap_byte), .a_valid(cap_valid), .a_boundary(cap_boundary), .a_ready(cap_ready),
        .b_byte(dsp_byte), .b_valid(dsp_valid), .b_boundary(dsp_boundary), .b_ready(dsp_ready),
        .m_byte(ax1_byte), .m_valid(ax1_valid), .m_boundary(ax1_boundary), .m_ready(ax1_ready)
    );
    rl_aux_mux u_aux2 (
        .clk(clk_sys), .rst(sys_rst),
        .a_byte(ax1_byte), .a_valid(ax1_valid), .a_boundary(ax1_boundary), .a_ready(ax1_ready),
        .b_byte(dmp_byte), .b_valid(dmp_valid), .b_boundary(dmp_boundary), .b_ready(dmp_ready),
        .m_byte(aux_byte), .m_valid(aux_valid), .m_boundary(aux_boundary), .m_ready(aux_ready)
    );

    always @(posedge clk_sys) begin
        aud_hold_r <= (in_flight >= 12'd1536);   // high-water = 35 ms lead target
        if (aud_v) begin
            if (!fifo_full) begin
                fifo_mem[wptr[10:0]] <= {sat16(aud_l), sat16(aud_r)};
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
    rl_analog_stage #(.PERSONA("sc55mk2")) u_stage (   // no MU50 coefficients yet: the mk2's (off by default)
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
    // Telemetry (fmt 0x57)
    // =========================================================================
    wire        tx_busy;
    wire [7:0]  rx_ferr_cnt;
    wire [63:0] rep_hash = boot_done ? 64'd0 : blk_push_hash;
    wire [8*40-1:0] telem_payload = {
        blk_drop_cnt[15:8], blk_drop_cnt[7:0], // [39:38] drops LE16
        {nz_frame_cnt, fw_ready_sticky, boot_done}, // [37]
        rx_ferr_cnt,                           // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],     // [35:34] LE16
        blk_err_cnt,                           // [33]
        pops_sys[23:16], pops_sys[15:8], pops_sys[7:0],   // [32:30] LE24
        24'd0,                                 // [29:27]
        {7'd0, m_running},                     // [26]
        {3'd0, m_leds},                        // [25]
        m_midi_drop[15:8], m_midi_drop[7:0],   // [24:23]
        m_meg_clks[15:8], m_meg_clks[7:0],     // [22:21]
        m_wc_misses[31:24], m_wc_misses[23:16], m_wc_misses[15:8], m_wc_misses[7:0], // [20:17]
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],  // [16:9] LE64
        aud_frames[31:24], aud_frames[23:16], aud_frames[15:8], aud_frames[7:0], // [8:5]
        m_rom_miss[31:24], m_rom_miss[23:16], m_rom_miss[15:8], m_rom_miss[7:0], // [4:1]
        8'h57                                  // [0] fmt id
    };

    // Fast telemetry during boot: an extra
    // frame every 10 ms from reset until 1 s after the firmware-ready latch,
    // so the RP2040's boot waits (push hash, boot_done, ready) end within
    // 10 ms of the event instead of up to one TELEM_PERIOD; the periodic
    // frame continues underneath and is all that remains afterwards. 4 KB/s
    // on the 4.096 M link while fast.
    localparam integer TELEM_FAST_CLKS = 64512000 / 100;
    localparam integer TELEM_TAIL_CLKS = 64512000;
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
        .CLK_HZ(64_512_000), .BAUD(4_096_000),
        .TX_PAYLOAD_BYTES(40), .TX_PERIOD_CLKS(TELEM_PERIOD_CLKS)
    ) u_uart (
        .clk(clk_sys), .rst(sys_rst),
        .uart_rx(uart_rx_i), .uart_tx(uart_tx_o),
        .rx_byte(rx_byte), .rx_valid(rx_valid), .rx_ferr_cnt(rx_ferr_cnt),
        .tx_payload(telem_payload), .tx_trig(telem_fast_tick), .tx_busy(tx_busy),
        .aux_byte(aux_byte), .aux_valid(aux_valid), .aux_boundary(aux_boundary),
        .aux_ready(aux_ready)
    );

    wire _unused = pll_locked & br_refresh_mode & (|wvb_wdog_cnt) & (|wvb_rdata) & (|m_wc_hits) & mclk_rst & st_valid & st_en & st_tap;

endmodule

`default_nettype wire
