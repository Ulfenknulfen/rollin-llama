// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// gs2k_core.sv — the gs2k persona's core: the GS engine (gs_engine_p, 128
// slots, 48 kHz) + the effects DSP (gs_meg: the MU2000's reverb and chorus, loaded by the CPU) + the bulk-link dispatch.
// =============================================================================
// Bulk-link fill port (bl_hi_*, rl_bulk_rx): halfword addresses
//   0x000000..0x7FFFFF  PSRAM (the GS sample pack), through the bridge's CPU port
//   0x800000..0x801FFF  voice registers: slot = addr[12:6], halfword = addr[5:0]
//                       (synth_ctl.c writes them; key at 0x1F fires the slot)
//   0x808000..0x808FFF  effects DSP window (gs_meg.sv: coefficients, offsets, LFO, program)
// Registers are taken at once (one ack per halfword); PSRAM writes ack on the
// bridge's write flag, so the link's drain pacing is the same as the other
// personas'. Writes to the registers work before and after DONE.
//
// Frames: after boot_done the engine runs one pass per frame whenever the
// output FIFO has room (fifo_room), the previous pass and the effects unit
// have finished and the fetch unit has drained the window requests, and at
// least PERIOD_CLKS have passed since the last frame — 853 at 40.96 MHz =
// 48 kHz; while the FIFO is still filling after boot (fifo_low) the period
// drops to PERIOD_FILL so the lead builds up in silence. The DAC's 48 kHz
// pop rate then sets the long-term rate through fifo_room (the elastic FIFO).
// =============================================================================
`default_nettype none

module gs2k_core #(
    parameter integer PERIOD_CLKS = 853,
    parameter integer PERIOD_FILL = 600
) (
    input  wire        clk, rst,
    // bulk-link fill port
    input  wire        bl_hi_req,
    input  wire [23:0] bl_hi_addr,
    input  wire [15:0] bl_hi_wdata,
    output reg         bl_hi_ack,
    input  wire        boot_done,
    // bridge CPU port (fill writes)
    output reg  [24:0] br_addr,
    output reg  [15:0] br_wdata,
    output reg         br_wreq,
    input  wire        br_wflag,
    // bridge burst port (sample cache)
    output wire        gsb_rd_req,
    output wire [22:0] gsb_rd_addr,
    output wire [3:0]  gsb_rd_blen,
    input  wire        gsb_rd_gnt, gsb_rd_rvalid,
    input  wire [31:0] gsb_rd_word,
    // audio out: one frame per aud_tick
    input  wire        fifo_room, fifo_low,
    output wire        aud_tick,
    output wire signed [15:0] aud_l, aud_r,
    // diagnostics
    output wire [7:0]  active_cnt,
    output wire [15:0] starve_cnt, fetch_starve_cnt, burst_cnt, pass_clks,
    output reg  [31:0] frame_cnt,
    output wire [63:0] hash,
    output wire [31:0] hash_frames,
    output wire [1:0]  fx_mode
);
    // ---- bulk-link dispatch --------------------------------------------------------------
    wire is_voice = (bl_hi_addr[23:13] == 11'b1000_0000_000);          // 0x800000..0x801FFF
    wire is_fx    = (bl_hi_addr[23:12] == 12'h808);                     // 0x808000..0x808FFF
    reg  eng_wr, fx_wr; reg [6:0] eng_slot; reg [5:0] eng_off; reg [11:0] fx_off; reg [15:0] wr_d;
    typedef enum logic [1:0] {MI, MBW, MFL} mst_t; mst_t mstate;
    always_ff @(posedge clk) begin
        bl_hi_ack <= 1'b0; eng_wr <= 1'b0; fx_wr <= 1'b0;
        if (rst) begin mstate <= MI; br_wreq <= 1'b0; end
        else case (mstate)
            MI: if (bl_hi_req && !bl_hi_ack) begin
                wr_d <= bl_hi_wdata;
                if (is_voice) begin eng_wr <= 1'b1; eng_slot <= bl_hi_addr[12:6]; eng_off <= bl_hi_addr[5:0]; bl_hi_ack <= 1'b1; end
                else if (is_fx) begin fx_wr <= 1'b1; fx_off <= bl_hi_addr[11:0]; bl_hi_ack <= 1'b1; end
                else if (!bl_hi_addr[23]) begin br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata; br_wreq <= 1'b1; mstate <= MBW; end
                else bl_hi_ack <= 1'b1;                                   // unmapped: swallowed
            end
            MBW: if (br_wflag) begin br_wreq <= 1'b0; bl_hi_ack <= 1'b1; mstate <= MFL; end
            MFL: if (!br_wflag) mstate <= MI;
            default: mstate <= MI;
        endcase
    end

    // ---- frame pacing ---------------------------------------------------------------------
    wire eng_busy, fx_busy, fetch_idle, eng_frame_v;
    reg  frame; reg [15:0] period_cnt;
    wire period_ok = (period_cnt >= (fifo_low ? PERIOD_FILL[15:0] : PERIOD_CLKS[15:0]));
    always_ff @(posedge clk) begin
        frame <= 1'b0;
        if (rst) begin period_cnt <= '0; frame_cnt <= '0; end
        else begin
            if (period_cnt != 16'hffff) period_cnt <= period_cnt + 16'd1;
            if (boot_done && !eng_busy && !fx_busy && fetch_idle && fifo_room && period_ok && !frame) begin
                frame <= 1'b1; period_cnt <= 16'd1; frame_cnt <= frame_cnt + 32'd1;
            end
        end
    end

    // ---- engine + effects -----------------------------------------------------------------
    wire signed [23:0] bus_l, bus_r, bus_rl, bus_rr, bus_cl, bus_cr;
    gs_engine_p #(.NS(128), .SW(7)) u_engine (
        .clk(clk), .rst(rst),
        .wr_v(eng_wr), .wr_slot(eng_slot), .wr_off(eng_off), .wr_data(wr_d),
        .frame(frame), .frame_v(eng_frame_v), .bus_l(bus_l), .bus_r(bus_r), .bus_rl(bus_rl), .bus_rr(bus_rr), .bus_cl(bus_cl), .bus_cr(bus_cr), .busy(eng_busy),
        .slot_v(), .slot_id(), .slot_out(), .slot_step(), .slot_starved(),
        .gsb_rd_req(gsb_rd_req), .gsb_rd_addr(gsb_rd_addr), .gsb_rd_blen(gsb_rd_blen), .gsb_rd_gnt(gsb_rd_gnt), .gsb_rd_rvalid(gsb_rd_rvalid), .gsb_rd_word(gsb_rd_word),
        .starve_cnt(starve_cnt), .fetch_starve_cnt(fetch_starve_cnt), .burst_cnt(burst_cnt), .pass_clks(pass_clks),
        .fetch_idle(fetch_idle), .active_cnt(active_cnt)
    );
    wire fx_out_v; wire signed [15:0] fx_l, fx_r;
    gs_meg u_fx (
        .clk(clk), .rst(rst),
        .wr_v(fx_wr), .wr_off(fx_off), .wr_data(wr_d),
        .in_v(eng_frame_v), .bus_l(bus_l), .bus_r(bus_r), .bus_rl(bus_rl), .bus_rr(bus_rr), .bus_cl(bus_cl), .bus_cr(bus_cr),
        .out_v(fx_out_v), .out_l(fx_l), .out_r(fx_r), .busy(fx_busy)
    );
    assign fx_mode = {u_fx.clr_c, u_fx.clr_r};                          // telemetry: a ring clear in progress
    assign aud_tick = fx_out_v; assign aud_l = fx_l; assign aud_r = fx_r;

    // ---- the running hash over the DAC-bound frames (audio_hash convention) -----------------
    audio_hash u_hash (
        .clk(clk), .rst_n(!rst), .clear(1'b0),
        .samp_tick(fx_out_v), .samp_n(2'd1),
        .samp_l0({fx_l, 16'b0}), .samp_r0({fx_r, 16'b0}), .samp_l1(32'd0), .samp_r1(32'd0),
        .hash(hash), .frame_count(hash_frames)
    );
endmodule

`default_nettype wire
