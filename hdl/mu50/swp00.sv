// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// swp00.sv: the SWP00 as the H8 sees it: swp00_awm (channels) + swp00_wcache
// + swp00_meg (effects), with MAME's timing semantics:
//
//   - `tick` marks a sample boundary in the machine's (virtual) time; tick_cnt
//     counts them. Frame n (sample n) may be computed once tick_cnt > n.
//   - A CPU write made while tick_cnt = n belongs before sample n (MAME brings
//     the stream up to date, then applies it): it is queued with tag n and
//     applied when the engine it goes to has finished sample n-1 and is idle.
//   - A CPU read (the program only reads the state register, 0x001) waits
//     until every sample before tick_cnt is done and every write before it
//     applied, then reads.
//   - MEG registers (0x004, 0x180..0x37f) go to the effects engine's queue;
//     their reads come from a shadow copy (only the CPU writes them).
//
// Frames: the AWM computes sample n, its seven buses go to a hand-over
// register, the MEG computes sample n from them while the AWM does n+1.
// Each finished sample comes out on o_v with o_l/o_r (18 bits).
// =============================================================================
module swp00 #(parameter UCODE = "meg_ucode.hex") (
    input  wire        clk, rst,
    // CPU bus: cpu_req held until cpu_ack (one clock)
    input  wire        cpu_req,
    input  wire        cpu_we,
    input  wire [10:0] cpu_addr,
    input  wire [7:0]  cpu_wdata,
    output reg  [7:0]  cpu_rdata,
    output reg         cpu_ack,
    // timing
    input  wire        tick,
    output reg  [15:0] tick_cnt,
    output reg  [15:0] awm_cnt,                         // samples the AWM has finished
    output reg  [15:0] meg_cnt,                         // samples out
    // audio
    output reg         o_v,
    output reg  signed [17:0] o_l, o_r,
    // wave cache line fills
    output wire        b_req,
    output wire [23:0] b_addr,
    input  wire        b_gnt,
    input  wire        b_valid,
    input  wire [31:0] b_word,
    // effects delay memory
    output wire        m_valid,
    input  wire        m_ready,
    output wire        m_we,
    output wire [1:0]  m_buf,
    output wire [16:0] m_addr,
    output wire [31:0] m_wdata,
    input  wire        r_valid,
    output wire        r_ready,
    input  wire [31:0] r_data,
    // diagnostics
    output wire [15:0] meg_frame_clks,
    output wire [31:0] wc_hits, wc_misses
);
    function automatic is_meg(input [10:0] a);
        is_meg = (a == 11'h004) || (a >= 11'h180 && a <= 11'h37f);
    endfunction

    // ---------------------------------------------------------------- write queues
    // {tag, addr, data}
    reg [34:0] aq [0:63]; reg [6:0] aq_w, aq_r;
    reg [34:0] mq [0:63]; reg [6:0] mq_w, mq_r;
    wire aq_empty = aq_w == aq_r, mq_empty = mq_w == mq_r;
    wire aq_full = 7'(aq_w - aq_r) >= 7'd62, mq_full = 7'(mq_w - mq_r) >= 7'd62;
    wire [34:0] aq_h = aq[aq_r[5:0]], mq_h = mq[mq_r[5:0]];
    // MEG register shadow for reads
    reg [7:0]  shadow [0:1023];                         // index addr - 0x000 for 0x004 / 0x180..0x37f

    // ---------------------------------------------------------------- engines
    wire        awm_busy, awm_done, meg_busy, meg_done;
    reg         awm_go, meg_go, awm_wr, meg_wr;
    reg  [10:0] awm_wa, meg_wa; reg [7:0] awm_wd, meg_wd;
    wire signed [31:0] b_dl, b_dr, b_rv, b_cl, b_cr, b_vl, b_vr;
    wire [7:0]  awm_rd;
    reg  [10:0] awm_ra;
    wire        rd_req, rd_ack; wire [23:0] rd_addr; wire [31:0] rd_word;
    wire signed [17:0] meg_l, meg_r;
    reg  signed [31:0] h_dl, h_dr, h_rv, h_cl, h_cr, h_vl, h_vr;
    reg         h_v;                                    // hand-over register holds sample meg_cnt

    swp00_awm u_awm (.clk, .rst, .wr_v(awm_wr), .wr_addr(awm_wa), .wr_data(awm_wd), .rd_addr(awm_ra), .rd_data(awm_rd),
        .go(awm_go), .sample_counter({16'd0, awm_cnt}), .busy(awm_busy), .done(awm_done),
        .o_dry_l(b_dl), .o_dry_r(b_dr), .o_rev(b_rv), .o_cho_l(b_cl), .o_cho_r(b_cr), .o_var_l(b_vl), .o_var_r(b_vr),
        .rd_req, .rd_byte_addr(rd_addr), .rd_ack, .rd_word);
    swp00_wcache u_wc (.clk, .rst, .rd_req, .rd_addr, .rd_ack, .rd_word, .b_req, .b_addr, .b_gnt, .b_valid, .b_word,
        .hits(wc_hits), .misses(wc_misses));
    swp00_meg #(.UCODE(UCODE)) u_meg (.clk, .rst, .wr_v(meg_wr), .wr_addr(meg_wa), .wr_data(meg_wd), .go(meg_go),
        .i_dry_l(h_dl), .i_dry_r(h_dr), .i_rev(h_rv), .i_cho_l(h_cl), .i_cho_r(h_cr), .i_var_l(h_vl), .i_var_r(h_vr),
        .busy(meg_busy), .done(meg_done), .out_l(meg_l), .out_r(meg_r),
        .m_valid, .m_ready, .m_we, .m_buf, .m_addr, .m_wdata, .r_valid, .r_ready, .r_data, .frame_clks(meg_frame_clks));

    // the AWM: idle -> apply its queued writes up to the next sample -> run the
    // sample if ticked and the hand-over register is free
    reg  awm_run;                                       // a frame in flight (go given, done not yet)
    reg  awm_res;                                       // its buses wait for the hand-over register
    reg  [3:0] h_hold;                                  // the MEG is loading the buses
    wire awm_idle = !awm_run && !awm_go && !awm_busy && !awm_wr;   // (a write takes the AWM a few clocks)
    reg  rd_pend; reg [1:0] rd_ph;
    always @(posedge clk) begin
        awm_wr <= 1'b0; awm_go <= 1'b0; meg_wr <= 1'b0; meg_go <= 1'b0; o_v <= 1'b0; cpu_ack <= 1'b0;
        if (rst) begin
            tick_cnt <= 0; awm_cnt <= 0; meg_cnt <= 0; aq_w <= 0; aq_r <= 0; mq_w <= 0; mq_r <= 0;
            awm_run <= 1'b0; awm_res <= 1'b0; h_v <= 1'b0; h_hold <= 4'd0; rd_ph <= 2'd0;
        end else begin
            if (tick) tick_cnt <= tick_cnt + 16'd1;
            // ---- CPU
            if (cpu_req && !cpu_ack) begin
                if (cpu_we) begin
                    if (is_meg(cpu_addr)) begin
                        if (!mq_full) begin
                            mq[mq_w[5:0]] <= {tick_cnt, cpu_addr, cpu_wdata}; mq_w <= mq_w + 7'd1;
                            shadow[cpu_addr[9:0]] <= cpu_wdata; cpu_ack <= 1'b1;
                        end
                    end else if (!aq_full) begin
                        aq[aq_w[5:0]] <= {tick_cnt, cpu_addr, cpu_wdata}; aq_w <= aq_w + 7'd1; cpu_ack <= 1'b1;
                    end
                end else if (is_meg(cpu_addr)) begin
                    cpu_rdata <= shadow[cpu_addr[9:0]]; cpu_ack <= 1'b1;
                end else begin
                    // wait for the AWM to be up to date, then read (data a clock later)
                    case (rd_ph)
                    2'd0: if (awm_idle && awm_cnt == tick_cnt && aq_empty) begin awm_ra <= cpu_addr; rd_ph <= 2'd1; end
                    2'd1: rd_ph <= 2'd2;
                    2'd2: begin cpu_rdata <= awm_rd; cpu_ack <= 1'b1; rd_ph <= 2'd0; end
                    default: rd_ph <= 2'd0;
                    endcase
                end
            end
            // ---- AWM
            if (awm_done) begin
                awm_run <= 1'b0; awm_cnt <= awm_cnt + 16'd1; awm_res <= 1'b1;
            end else if (awm_res) begin
                if (!h_v) begin
                    h_dl <= b_dl; h_dr <= b_dr; h_rv <= b_rv; h_cl <= b_cl; h_cr <= b_cr; h_vl <= b_vl; h_vr <= b_vr;
                    h_v <= 1'b1; awm_res <= 1'b0;
                end
            end else if (awm_idle && rd_ph == 2'd0) begin
                if (!aq_empty && aq_h[34:19] == awm_cnt) begin
                    awm_wr <= 1'b1; awm_wa <= aq_h[18:8]; awm_wd <= aq_h[7:0]; aq_r <= aq_r + 7'd1;
                end else if (tick_cnt != awm_cnt && !awm_wr) begin
                    awm_go <= 1'b1; awm_run <= 1'b1;
                end
            end
            // ---- MEG
            if (meg_done) begin
                o_v <= 1'b1; o_l <= meg_l; o_r <= meg_r; meg_cnt <= meg_cnt + 16'd1;
            end else if (!meg_busy && !meg_go) begin
                if (!mq_empty && mq_h[34:19] == meg_cnt) begin
                    meg_wr <= 1'b1; meg_wa <= mq_h[18:8]; meg_wd <= mq_h[7:0]; mq_r <= mq_r + 7'd1;
                end else if (h_v && h_hold == 4'd0 && !meg_wr) begin
                    meg_go <= 1'b1; h_hold <= 4'd10;
                end
            end
            // the MEG's load phase reads the buses for 7 clocks after go
            if (h_hold != 4'd0) begin h_hold <= h_hold - 4'd1; if (h_hold == 4'd1) h_v <= 1'b0; end
        end
    end
endmodule
`default_nettype wire
