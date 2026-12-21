// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_top_bb.sv: Rollin' Llama card top for the BB_BTS and BB_Beep personas,
// the BeepBlaster 2.0 (hdl/bb/bb_core.sv), and the OPL3 persona, a Yamaha
// YMF262 (hdl/opl3/rl_opl3.sv), and the FB01 persona, a Yamaha FB-01 with its
// own firmware (hdl/fb01/rl_fb01.sv). All are this bitstream: the select
// register picks sel[2] = 1 FB01, else sel[1] = 1 OPL3, else the BeepBlaster
// with sel[0] its mode jumper, 1 BeepBlaster mode (BB_Beep), 0 Beeptable mode
// (BB_BTS).
// =============================================================================
// The shell is rl_top_gs2k's: rl_clkgen (40.96 system / 24.576 audio),
// rl_bulk_rx, the rl_psram_bridge (write side only: the BeepBlaster keeps
// nothing in PSRAM, but a cold fill after power-up pushes every persona's
// PSRAM data through whichever bitstream boots first, this one included), the
// elastic-FIFO audio path at 48 kHz native, rl_uart. Ports/pins =
// board/rl_sc55_common.xdc. No vintage output stage: bb_core models the
// board's own output network.
//
// Memory map (bulk-link halfword addresses): below 0x800000 PSRAM (the cold
// fill), but 0x700000..0x703FFF the FB-01's program ROM (32 KB, block RAM),
// 0x704000..0x705FFF its battery RAM (16 KB, pushed before the start when the
// RP2040 has one stored), 0x706000 a write: send the RAM out (fb_ram_dump.sv,
// 0xAA packets on the aux port);
// 0x800000..0x8001FF the OPL3's registers ([8] bank, [7:0] register,
// data [7:0], written by the RP2040's GM driver, fw/rp2040/core/opl3_ctl.c);
// everything else acknowledged and dropped. The BeepBlaster's firmware is in
// the bitstream (hdl/bb/bb_fw.mem); only FB01 pushes something of its own.
// No persona has PSRAM data at raw addresses from 0x700000 up (psram-design.md).
//
// Live MIDI: rl_uart's RX byte stream (the card's merged MIDI, paced by the
// RP2040 at 325 us per byte) into bb_core, which timestamps each byte as a
// 31250-baud DIN byte for the two MCUs, 20 ms after it arrived (the DAC
// side's frame pops are its clock). In OPL3 mode the RP2040 keeps the MIDI
// and sends register writes instead; bb_core still runs (its ready bit is the
// persona's), but takes no MIDI and its frames are not used. The OPL3 runs
// a frame ahead of the DAC (rl_opl3.sv): its register writes take effect at
// the next frame, so the MIDI-to-sound latency is about 40 us plus the
// RP2040's 325 us per MIDI byte.
//
// In FB01 mode the MIDI bytes go to the FB-01's USART as they come and its LCD
// writes go out as display packets (rl_disp_stream), as on the SC-55s.
//
// Telemetry payload (40 bytes, low byte first on the wire; fmt 0x70):
//   [0] 0x70   [1] mode (sel[2:0]: 0 BB_BTS, 1 BB_Beep, 2 OPL3, 4 FB01)
//   [2] bit0 ready   [3] MIDI drops (sat; OPL3: register writes dropped)
//   [4] spare   [5:8] frames LE32
//   [9:16] hash LE64 (push hash before DONE, the audio hash after; both of
//   the active core)   [17:18] MIDI bytes LE16 (OPL3: register writes LE16)
//   [19:22] board time (16 MHz cycles) LE32   [23:29] spare   [30:32] dac pops LE24
//   [33] bulk err_cnt   [34:35] bulk wr_cnt LE16   [36] uart ferr
//   [37] bit0 boot_done, bit1 ready (both MCUs up, 100 ms after U2's start;
//   FB01: its firmware has switched the MIDI receiver on)
//   [38:39] bulk drops LE16
// =============================================================================
`default_nettype none

module rl_top_bb #(
    parameter integer TELEM_PERIOD_CLKS = 4_096_000,  // 100 ms @ 40.96 (VCO/18)
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency (as the other tops)
    parameter integer PS_INIT_WAIT = 20000,           // PSRAM tPU in clk_ps cycles; sims shorten it
    parameter integer READY_CYC = 1600000,            // bb_core: ready 100 ms after U2's start; sims shorten it
    parameter         FW_MEM = "bb_fw.mem",
    parameter         FIR_MEM = "bb_fir.mem",
    parameter         FB_FIR_MEM = "fb_fir.mem"
) (
    input  wire        clk24m,

    input  wire        bl_clk,
    input  wire        bl_cs,
    input  wire [3:0]  bl_d,

    input  wire        uart_rx_i,
    output wire        uart_tx_o,

    output wire [1:0]  ps_clk,
    output wire [1:0]  ps_ce_n,
    inout  wire [3:0]  ps0_sio,
    inout  wire [3:0]  ps1_sio,

    output wire        i2s_bck,
    output wire        i2s_lrck,
    output wire        i2s_din
);

    // =========================================================================
    // Clocks + reset
    // =========================================================================
    wire clk_sys, clk_ps, clk_ps_cap, clk_mclk;
    wire pll_locked, sys_rst, mclk_rst;
    rl_clkgen #(.SYS_DIV(18), .PS_DIV(6), .PS_CAP_PHASE_DEG(75.0)) u_clkgen (
        .clk_24576_pin(clk24m),
        .clk_sys(clk_sys), .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .clk_mclk(clk_mclk),
        .pll_locked(pll_locked), .rst_sys(sys_rst), .rst_mclk(mclk_rst)
    );

    // =========================================================================
    // Bulk link
    // =========================================================================
    wire        bl_hi_req;
    wire [23:0] bl_hi_addr;
    wire [15:0] bl_hi_wdata;
    reg         bl_hi_ack;
    wire        boot_done;
    wire [7:0]  blk_err_cnt;
    wire [15:0] blk_wr_cnt;
    wire [63:0] blk_push_hash;
    wire [15:0] blk_drop_cnt;
    wire [6:0]  vol_idx_sys;
    wire        vol_tgl_sys;
    wire [6:0]  ps_base_sys;
    wire [1:0]  an_mode_sys;
    wire        an_tgl_sys;
    wire [7:0]  sel_sys;
    rl_bulk_rx u_bulk (
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .clk(clk_sys), .rst(sys_rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done), .err_cnt(blk_err_cnt), .drop_cnt(blk_drop_cnt),
        .vol_idx(vol_idx_sys), .vol_tgl(vol_tgl_sys), .ps_base(ps_base_sys),
        .an_mode(an_mode_sys), .an_tgl(an_tgl_sys),
        .wr_cnt(blk_wr_cnt), .push_hash(blk_push_hash),
        .sel(sel_sys), .knob()
    );

    // =========================================================================
    // PSRAM bridge, write side (the cold fill)
    // =========================================================================
    reg  [24:0] br_addr;
    reg  [15:0] br_wdata;
    reg         br_wreq;
    wire [15:0] br_rdata;
    wire        br_wflag, br_rflag;
    wire        br_refresh_mode;
    wire [7:0]  wvb_wdog_cnt;
    rl_psram_bridge #(.RD_LAT(PS_RD_LAT), .INIT_WAIT_CLKS(PS_INIT_WAIT)) u_bridge (
        .clock(clk_sys), .reset(sys_rst),
        .address(br_addr), .base(ps_base_sys),
        .data_in(br_wdata), .data_out(br_rdata),
        .write_request(br_wreq), .read_request(1'b0),
        .enable_refresh(1'b0),
        .write_flag(br_wflag), .read_flag(br_rflag),
        .refresh_mode(br_refresh_mode), .idle(),
        .wvb_rd_req(1'b0), .wvb_rd_addr(24'd0),
        .wvb_rd_gnt(), .wvb_rd_rvalid(), .wvb_rd_rdata(),
        .wvb_rd_word(),
        .wvb_wdog_cnt(wvb_wdog_cnt),
        .gsb_rd_req(1'b0), .gsb_rd_addr(23'd0), .gsb_rd_blen(4'd0), .gsb_rd_gnt(), .gsb_rd_rvalid(), .gsb_rd_word(),
        .mem_ready(),
        .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );

    // bl_hi -> PSRAM writes (gs2k_core's handshake); the OPL3 register window
    // is taken at once; anything else is acked and dropped
    wire opl_wr = bl_hi_req && !bl_hi_ack && mstate == MI && bl_hi_addr[23:9] == 15'h4000;
    wire fb_rom_wr = bl_hi_req && !bl_hi_ack && mstate == MI && bl_hi_addr[23:14] == 10'h1C0;
    wire fb_ram_wr = bl_hi_req && !bl_hi_ack && mstate == MI && bl_hi_addr[23:13] == 11'h382;
    wire fb_dump_req = bl_hi_req && !bl_hi_ack && mstate == MI && bl_hi_addr == 24'h706000;
    localparam [1:0] MI = 2'd0, MBW = 2'd1, MFL = 2'd2;
    reg [1:0] mstate;
    always @(posedge clk_sys) begin
        bl_hi_ack <= 1'b0;
        if (sys_rst) begin mstate <= MI; br_wreq <= 1'b0; end
        else case (mstate)
            MI:  if (bl_hi_req && !bl_hi_ack) begin
                     if (!bl_hi_addr[23] && bl_hi_addr[23:20] != 4'h7) begin
                         br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata; br_wreq <= 1'b1; mstate <= MBW;
                     end else bl_hi_ack <= 1'b1;   // OPL3 registers (opl_wr), the FB-01's ROM (fb_rom_wr) and everything else
                 end
            MBW: if (br_wflag) begin br_wreq <= 1'b0; bl_hi_ack <= 1'b1; mstate <= MFL; end
            MFL: if (!br_wflag) mstate <= MI;
            default: mstate <= MI;
        endcase
    end

    // =========================================================================
    // The BeepBlaster
    // =========================================================================
    wire [7:0]  rx_byte;
    wire        rx_valid;
    wire        aud_tick;
    wire signed [15:0] aud_l, aud_r;
    wire        bb_ready;
    wire [31:0] bb_frames, bb_t;
    wire [63:0] bb_hash;
    wire [15:0] bb_midi;
    wire [7:0]  bb_drop;
    wire        fifo_room;
    wire        play_tick;              // a frame popped on the DAC side (pops_sys moved)
    wire        fb_mode  = sel_sys[2];
    wire        opl_mode = sel_sys[1] && !fb_mode;
    wire        bb_tick;
    wire signed [15:0] bb_l, bb_r;
    bb_core #(.FW_MEM(FW_MEM), .FIR_MEM(FIR_MEM), .READY_CYC(READY_CYC)) u_core (
        .clk(clk_sys), .rst(sys_rst), .run(boot_done), .mode(sel_sys[0]),
        .midi_valid(rx_valid && !opl_mode && !fb_mode), .midi_byte(rx_byte),
        .fifo_room(fifo_room), .play_tick(play_tick), .aud_tick(bb_tick), .aud_l(bb_l), .aud_r(bb_r),
        .fw_ready(bb_ready), .frames(bb_frames), .hash(bb_hash),
        .midi_cnt(bb_midi), .midi_drop(bb_drop), .t_now(bb_t)
    );

    // =========================================================================
    // Audio out, 48 kHz NATIVE (rl_top_gs2k's path): s16 frames -> 2048-deep
    // elastic FIFO -> one pop per I2S frame -> rl_dac_gain -> rl_i2s_tx
    // =========================================================================
    (* ram_style = "block" *) reg [31:0] fifo_mem [0:2047];
    reg  [11:0] wptr = '0, rptr_sys = '0;
    wire [11:0] wptr_next = wptr + 12'd1;
    wire        fifo_full = (wptr_next[10:0] == rptr_sys[10:0]) && (wptr_next[11] != rptr_sys[11]);
    wire [11:0] in_flight = wptr - rptr_sys;
    wire [7:0] cap_byte;
    wire       cap_valid, cap_boundary, cap_ready;
    rl_audio_stream u_cap (
        .aclk(clk_sys), .arst(sys_rst),
        .atick(aud_tick && !fifo_full),
        .al(aud_l), .ar(aud_r),
        .sclk(clk_sys), .srst(sys_rst),
        .s_byte(cap_byte), .s_valid(cap_valid), .s_ready(cap_ready),
        .s_boundary(cap_boundary), .overrun_cnt()
    );
    reg fifo_room_r = 1'b0;
    always @(posedge clk_sys) begin
        fifo_room_r <= (in_flight < 12'd768);     // 16 ms lead: the MIDI-to-sound latency
        if (aud_tick && !fifo_full) begin
            fifo_mem[wptr[10:0]] <= {aud_l, aud_r};
            wptr <= wptr_next;
        end
    end
    assign fifo_room = fifo_room_r;
    reg  [11:0] wptr_gray_r = '0;
    always @(posedge clk_sys) wptr_gray_r <= wptr ^ {1'b0, wptr[11:1]};
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] wg_m1, wg_m2;
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] rg_s1, rg_s2;
    reg  [11:0] rptr_aud = '0;
    reg  [11:0] rptr_gray_r = '0;
    always @(posedge clk_mclk) rptr_gray_r <= rptr_aud ^ {1'b0, rptr_aud[11:1]};
    always @(posedge clk_mclk) begin wg_m1 <= wptr_gray_r; wg_m2 <= wg_m1; end
    always @(posedge clk_sys)  begin rg_s1 <= rptr_gray_r; rg_s2 <= rg_s1; end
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
    always @(posedge clk_mclk) fifo_q <= fifo_mem[rptr_aud[10:0]];

    wire        frame_tick;
    reg  [15:0] y_l = '0, y_r = '0;
    reg  [23:0] pop_ctr = '0;
    reg  [23:0] pop_gray_r = '0;
    always @(posedge clk_mclk) begin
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
    reg  [23:0] pops_q = '0;
    always @(posedge clk_sys) pops_q <= pops_sys;
    assign play_tick = pops_sys != pops_q;

    wire signed [31:0] dac_l, dac_r;
    rl_dac_gain u_gain (
        .clk(clk_mclk), .reset(mclk_rst), .frame_tick(frame_tick),
        .sample_l(y_l), .sample_r(y_r),
        .vol_sys(vol_idx_sys), .vol_tgl_sys(vol_tgl_sys),
        .word_l(dac_l), .word_r(dac_r),
        .coef_applied(), .vol_applied()
    );

    rl_i2s_tx #(.BCLK_DIV(8), .FRAME_BCLKS(64)) u_i2s (   // 48 kHz: BCLK 3.072 MHz, LRCK = MCLK/512
        .mclk(clk_mclk), .reset(mclk_rst),
        .sample_l(dac_l), .sample_r(dac_r),
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din),
        .frame_tick(frame_tick)
    );

    // =========================================================================
    // The OPL3: its chip on the audio clock, one frame per DAC frame
    // (hdl/opl3/rl_opl3.sv), so its frames reach the FIFO at the DAC's rate
    // with a fixed one-frame lead and need no pacing.
    // =========================================================================
    wire        opl_tick;
    wire signed [15:0] opl_l, opl_r;
    wire [31:0] opl_frames;
    wire [63:0] opl_hash;
    wire [15:0] opl_wr_cnt;
    wire [7:0]  opl_wr_drops;
    rl_opl3 u_opl3 (
        .clk(clk_sys), .rst(sys_rst), .run(boot_done && opl_mode),
        .wr_valid(opl_wr), .wr_bank(bl_hi_addr[8]), .wr_addr(bl_hi_addr[7:0]), .wr_data(bl_hi_wdata[7:0]),
        .clk_opl(clk_mclk), .rst_opl(mclk_rst), .frame_tick(frame_tick),
        .aud_tick(opl_tick), .aud_l(opl_l), .aud_r(opl_r),
        .frames(opl_frames), .hash(opl_hash), .wr_cnt(opl_wr_cnt), .wr_drops(opl_wr_drops)
    );

    // =========================================================================
    // The FB-01: on the system clock, whose 48 kHz is the DAC's (both from one
    // MMCM), a few frames ahead (rl_fb01_src.sv).
    // =========================================================================
    wire        fb_tick;
    wire signed [15:0] fb_l, fb_r;
    wire        fb_ready;
    wire [31:0] fb_frames;
    wire [63:0] fb_hash;
    wire [15:0] fb_midi;
    wire [7:0]  fb_drop;
    wire        disp_v, disp_rs;
    wire [7:0]  disp_data;
    rl_fb01 #(.FIR_MEM(FB_FIR_MEM)) u_fb01 (
        .clk(clk_sys), .rst(sys_rst), .run(boot_done && fb_mode),
        .rom_we(fb_rom_wr), .rom_wa(bl_hi_addr[13:0]), .rom_wd(bl_hi_wdata),
        .ram_we(fb_ram_wr), .ram_wa(bl_hi_addr[12:0]), .ram_wd(bl_hi_wdata),
        .dump_a(dump_a), .dump_q(dump_q),
        .midi_valid(rx_valid && fb_mode), .midi_byte(rx_byte),
        .aud_tick(fb_tick), .aud_l(fb_l), .aud_r(fb_r),
        .disp_v(disp_v), .disp_rs(disp_rs), .disp_data(disp_data),
        .ready(fb_ready), .frames(fb_frames), .hash(fb_hash), .midi_cnt(fb_midi), .midi_drop(fb_drop)
    );
    assign aud_tick = fb_mode ? fb_tick : opl_mode ? opl_tick : bb_tick;
    assign aud_l    = fb_mode ? fb_l : opl_mode ? opl_l : bb_l;
    assign aud_r    = fb_mode ? fb_r : opl_mode ? opl_r : bb_r;

    // the RAM out for the RP2040's battery: 0xAA packets
    wire [13:0] dump_a;
    wire [7:0]  dump_q, dmp_byte;
    wire        dmp_valid, dmp_boundary, dmp_ready;
    fb_ram_dump u_dump (
        .clk(clk_sys), .rst(sys_rst), .req(fb_dump_req && fb_mode && boot_done),
        .rd_a(dump_a), .rd_q(dump_q),
        .s_byte(dmp_byte), .s_valid(dmp_valid), .s_ready(dmp_ready), .s_boundary(dmp_boundary), .busy()
    );

    // the display and RAM packets share rl_uart's auxiliary port with the capture packets
    wire [7:0] dsp_byte, aux_byte, ax1_byte;
    wire       dsp_valid, dsp_boundary, dsp_ready, aux_valid, aux_boundary, aux_ready;
    wire       ax1_valid, ax1_boundary, ax1_ready;
    rl_disp_stream #(.CLK_HZ(40_960_000)) u_disp (
        .clk(clk_sys), .rst(sys_rst),
        .dv(disp_v), .drs(disp_rs), .ddata(disp_data),
        .s_byte(dsp_byte), .s_valid(dsp_valid), .s_ready(dsp_ready), .s_boundary(dsp_boundary),
        .overrun_cnt()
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
    // the BeepBlaster comes up in every mode; the FB-01 has to on its own
    wire        ready = fb_mode ? fb_ready : bb_ready;

    // =========================================================================
    // Telemetry, fmt 0x70 (layout in the header)
    // =========================================================================
    wire        tx_busy;
    wire [7:0]  rx_ferr_cnt;
    wire [63:0] rep_hash = !boot_done ? blk_push_hash : fb_mode ? fb_hash : opl_mode ? opl_hash : bb_hash;
    wire [31:0] rep_frames = fb_mode ? fb_frames : opl_mode ? opl_frames : bb_frames;
    wire [15:0] rep_midi = fb_mode ? fb_midi : opl_mode ? opl_wr_cnt : bb_midi;
    wire [8*40-1:0] telem_payload = {
        blk_drop_cnt[15:8], blk_drop_cnt[7:0],                          // [39:38]
        {6'b0, ready, boot_done},                                    // [37]
        rx_ferr_cnt,                                                    // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],                              // [35:34]
        blk_err_cnt,                                                    // [33]
        pops_sys[23:16], pops_sys[15:8], pops_sys[7:0],                 // [32:30]
        56'd0,                                                          // [29:23] spare
        bb_t[31:24], bb_t[23:16], bb_t[15:8], bb_t[7:0],                // [22:19]
        rep_midi[15:8], rep_midi[7:0],                                  // [18:17]
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],   // [16:9]
        rep_frames[31:24], rep_frames[23:16], rep_frames[15:8], rep_frames[7:0], // [8:5]
        8'd0,                                                           // [4]
        fb_mode ? fb_drop : opl_mode ? opl_wr_drops : bb_drop,          // [3]
        {7'd0, ready},                                               // [2]
        {5'd0, sel_sys[2:0]},                                           // [1]
        8'h70                                                           // [0]
    };

    // Fast telemetry during boot (as rl_top_gs2k): every 10 ms until 1 s after ready
    localparam integer TELEM_FAST_CLKS = 40960000 / 100;
    localparam integer TELEM_TAIL_CLKS = 40960000;
    reg [$clog2(TELEM_FAST_CLKS)-1:0]   telem_fast_cnt = '0;
    reg [$clog2(TELEM_TAIL_CLKS+1)-1:0] telem_tail_cnt = '0;
    reg                                 telem_fast_tick = 1'b0;
    wire telem_fast = !(ready && telem_tail_cnt == TELEM_TAIL_CLKS);
    always @(posedge clk_sys) begin
        telem_fast_tick <= 1'b0;
        if (sys_rst) begin
            telem_fast_cnt <= '0; telem_tail_cnt <= '0;
        end else begin
            if (ready && telem_tail_cnt != TELEM_TAIL_CLKS) telem_tail_cnt <= telem_tail_cnt + 1'b1;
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

    wire _unused = pll_locked & br_refresh_mode & (|wvb_wdog_cnt) & (|br_rdata) & br_rflag
                 & (|an_mode_sys) & an_tgl_sys & tx_busy & (|sel_sys[7:3]);

endmodule

`default_nettype wire
