// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// awe32_card.sv: the AWE32 card core (EMU8000 sound path), everything between
// the PSRAM bridge's client ports and the audio. The MIDI side runs on the
// RP2040 (fw/rp2040/core/awe_drv.c): it sends the chip's register writes.
//
// PSRAM halfword map (this module is the authority):
//   0x000000  the sound ROM, 512 K words (awe32.raw without its AWE-DUMP
//             header word: the firmware shifts it)
//   0x080000  the sample RAM, 256 K words (EMU address 0x200000 + n), the
//             SoundFont bank's samples as the firmware pushes them
//   extent    0x0C0000 halfwords
// Boot-push windows that are not PSRAM (they work after DONE too):
//   0x700000-0x70FFFF register writes, halfword pairs: at an even address
//             {5'b0, port[1:0], hi, cmd[7:0]} (port 0..3 = DATA0..3, hi =
//             the upper halfword of a 32-bit register, cmd = reg << 5 | chan),
//             at the next odd address the data; the pair goes into a 2048-deep
//             queue the voices take between frames. Full queue: dropped,
//             counted (telemetry).
//   0x710000-0x71000F effect set-up (emu8k_fxu cfg): what*2 the low half,
//             what*2+1 the high half (applied on the high half).
//
// Frames: the voices run frame n+1 while the effects finish frame n; a frame
// starts while the audio FIFO is below its mark (aud_hold low), the effects
// have taken the last one and the write queue is empty (the link brings a
// write at most every ~13 clocks, the voices take one in 2-4).
// =============================================================================
module awe32_card #(parameter string TDIR = "") (
    input  wire        clk,
    input  wire        rst,
    input  wire        boot_done,
    // boot-push writes
    input  wire        bl_hi_req,
    input  wire [23:0] bl_hi_addr,
    input  wire [15:0] bl_hi_wdata,
    output reg         bl_hi_ack,
    // the bridge's CPU port (flag protocol): the pushes
    output reg  [24:0] br_addr,
    output reg  [15:0] br_wdata,
    output reg         br_wreq,
    output wire        br_rreq,
    output wire        br_enref,
    input  wire        br_wflag,
    input  wire        br_rflag,
    // the burst port: wave-cache line fills
    output reg         gsb_req,
    output reg  [22:0] gsb_addr,
    output wire [3:0]  gsb_blen,
    input  wire        gsb_gnt,
    input  wire        gsb_rvalid,
    input  wire [31:0] gsb_word,
    // audio
    input  wire        aud_hold,
    output reg         aud_v,
    output reg  signed [15:0] aud_l, aud_r,
    // status
    output wire        running,
    output wire [31:0] wc_hits, wc_misses,
    output reg  [15:0] frame_clks,                       // voices + effects of the last frame
    output reg  [15:0] wq_max,                           // most register writes waiting at once
    output reg  [15:0] wq_drops,
    output reg  [31:0] reg_writes,
    output wire        frame_start
);
    reg  v_go;
    assign frame_start = v_go;
    assign br_rreq = 1'b0;
    assign br_enref = 1'b0;
    assign gsb_blen = 4'd3;

    reg core_rst;
    assign running = !core_rst;

    // ---------------------------------------------------------------- register-write queue
    (* ram_style = "block" *) reg [26:0] wq [0:2047];
    reg [11:0] wq_w, wq_r;
    wire [11:0] wq_n = wq_w - wq_r;
    reg [10:0] wq_hdr;                                   // the even half of a pair
    reg [26:0] wq_q; reg wq_qv;
    wire wr_rdy;
    reg  wq_pop;
    always @(posedge clk) begin
        wq_q <= wq[wq_r[10:0]];
    end

    // ---------------------------------------------------------------- effect set-up
    reg        cfg_v; reg [2:0] cfg_what; reg [31:0] cfg_val; reg [15:0] cfg_lo;

    // ---------------------------------------------------------------- the sound path
    wire rd_req, rd_ack; wire [23:0] rd_addr; wire [31:0] rd_word; wire [15:0] frames;
    wire signed [31:0] mix_l, mix_r, mix_rv, mix_ch;
    wire v_busy, v_done, fx_busy, fx_done;
    wire signed [15:0] fx_l, fx_r;
    reg  fx_go, pend;
    wire c_breq; wire [23:0] c_baddr; reg c_bgnt, c_bvalid; reg [31:0] c_bword;
    emu8k_voice #(.TDIR(TDIR)) u_v (.clk, .rst(core_rst), .wr_v(wq_qv), .wr_port(wq_q[26:25]), .wr_hi(wq_q[24]), .wr_cmd(wq_q[23:16]),
        .wr_data(wq_q[15:0]), .wr_rdy, .go(v_go), .busy(v_busy), .done(v_done),
        .mix_l, .mix_r, .rev(mix_rv), .cho(mix_ch), .frames, .rd_req, .rd_addr, .rd_ack, .rd_word);
    swp00_wcache u_c (.clk, .rst(core_rst), .rd_req, .rd_addr, .rd_ack, .rd_word,
        .b_req(c_breq), .b_addr(c_baddr), .b_gnt(c_bgnt), .b_valid(c_bvalid), .b_word(c_bword), .hits(wc_hits), .misses(wc_misses));
    emu8k_fxu #(.TDIR(TDIR)) u_fx (.clk, .rst(core_rst), .cfg_v, .cfg_what, .cfg_val, .go(fx_go),
        .in_l(mix_l), .in_r(mix_r), .in_rev(mix_rv), .in_cho(mix_ch), .done(fx_done), .busy(fx_busy), .out_l(fx_l), .out_r(fx_r));

    // the queue feeds the voices: one entry presented at a time, popped when taken
    always @(posedge clk) begin
        if (core_rst) begin wq_r <= 0; wq_qv <= 1'b0; wq_pop <= 1'b0; end
        else begin
            wq_pop <= 1'b0;
            if (wq_qv && wr_rdy) begin wq_qv <= 1'b0; wq_r <= wq_r + 12'd1; wq_pop <= 1'b1; end
            else if (!wq_qv && !wq_pop && wq_n != 0) wq_qv <= 1'b1;   // wq_q (read of wq_r) is ready by now
        end
    end

    // ---------------------------------------------------------------- frames
    reg [15:0] fclk;
    always @(posedge clk) begin
        v_go <= 1'b0; fx_go <= 1'b0; aud_v <= 1'b0;
        if (core_rst) begin pend <= 1'b0; fclk <= 0; frame_clks <= 0; end
        else begin
            fclk <= fclk + 16'd1;
            if (v_done) pend <= 1'b1;
            if (pend && !fx_busy && !fx_go) begin fx_go <= 1'b1; pend <= 1'b0; end
            if (!aud_hold && !v_busy && !v_go && !pend && !v_done && !fx_go && wq_n == 0 && !wq_qv) begin v_go <= 1'b1; fclk <= 0; end   // the writes first
            if (fx_done) begin aud_v <= 1'b1; aud_l <= fx_l; aud_r <= fx_r; frame_clks <= fclk; end
        end
    end

    // ---------------------------------------------------------------- burst port: wave-cache fills
    reg gs_busy; reg [1:0] gs_n;
    always @(posedge clk) begin
        c_bgnt <= 1'b0; c_bvalid <= 1'b0;
        if (rst) begin gs_busy <= 1'b0; gsb_req <= 1'b0; end
        else begin
            if (!gs_busy && !gsb_req && c_breq && !c_bgnt) begin gsb_req <= 1'b1; gsb_addr <= {1'b0, c_baddr[22:4], 3'b000}; end
            if (gsb_req && gsb_gnt) begin gsb_req <= 1'b0; gs_busy <= 1'b1; gs_n <= 2'd0; c_bgnt <= 1'b1; end
            if (gs_busy && gsb_rvalid) begin
                c_bvalid <= 1'b1; c_bword <= gsb_word;
                gs_n <= gs_n + 2'd1;
                if (gs_n == 2'd3) gs_busy <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------- pushes, windows
    localparam [1:0] M_IDLE = 0, M_W = 1, M_FL = 2;
    reg [1:0] mst;
    always @(posedge clk) begin
        bl_hi_ack <= 1'b0; cfg_v <= 1'b0;
        if (rst) begin
            mst <= M_IDLE; br_wreq <= 1'b0; core_rst <= 1'b1; wq_w <= 0;
            wq_max <= 0; wq_drops <= 0; reg_writes <= 0;
        end else begin
            if (boot_done) core_rst <= 1'b0;
            if (wq_n > wq_max) wq_max <= {4'd0, wq_n};
            case (mst)
            M_IDLE: if (bl_hi_req && !bl_hi_ack) begin
                if (bl_hi_addr[23:16] == 8'h70) begin              // register writes
                    if (!bl_hi_addr[0]) wq_hdr <= bl_hi_wdata[10:0];
                    else if (wq_n >= 12'd2047 || core_rst) wq_drops <= wq_drops + 16'd1;
                    else begin wq[wq_w[10:0]] <= {wq_hdr[10:8], wq_hdr[7:0], bl_hi_wdata}; wq_w <= wq_w + 12'd1; reg_writes <= reg_writes + 32'd1; end
                    bl_hi_ack <= 1'b1;
                end else if (bl_hi_addr[23:4] == 20'h71000) begin   // effect set-up
                    if (!bl_hi_addr[0]) cfg_lo <= bl_hi_wdata;
                    else begin cfg_v <= 1'b1; cfg_what <= bl_hi_addr[3:1]; cfg_val <= {bl_hi_wdata, cfg_lo}; end
                    bl_hi_ack <= 1'b1;
                end else begin
                    br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata; br_wreq <= 1'b1; mst <= M_W;
                end
            end
            M_W: if (br_wflag) begin br_wreq <= 1'b0; bl_hi_ack <= 1'b1; mst <= M_FL; end
            M_FL: if (!br_wflag && !br_rflag) mst <= M_IDLE;
            default: mst <= M_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
