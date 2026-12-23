// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mu50_card.sv: the Yamaha MU50 card core, everything between the PSRAM
// bridge's client ports and the audio: mu50_core plus its memories and the
// card's ways in and out.
//
// PSRAM halfword map (this module is the authority; 32-bit words are the
// halfword pair 2k, 2k+1 with 2k in the low half):
//   0x000000  waves, xq057c0 + xq058c0 (4 MB, as the files are)
//   0x200000  program ROM xr174c0 (512 KB, as the file is: halfword = the
//             CPU's word)
//   0x240000  MEG delay memory: reverb 128 K words, 0x280000 chorus 32 K
//             words, 0x290000 variation 128 K words (zeroed here at start)
//   extent    0x2D0000 halfwords
// Boot-push windows that are not PSRAM: 0x710000-0x717FFF the battery RAM
// (64 KB, halfword = the CPU's word, MAME's nvram file as it is), a write to
// 0x718000+q sends quarter q (16 KB) of the running RAM out as 0xAA packets
// (fb_ram_dump), 0x719000 the panel keys (data[14:0], 1 = held: O0 bits
// 2-6 in [4:0], O1 in [9:5], O2 in [14:10]).
//
// Memory traffic: the program ROM through a 16 KB direct-mapped cache with
// 16-byte lines and the SWP00's wave cache share the burst port (one 4-word
// burst at a time); the MEG's delay memory reads on the wave port (one 32-bit
// word) and writes on the CPU port as a halfword pair, which the bridge
// combines into one word. The bridge keeps reads behind earlier writes.
//
// MIDI in: bytes from the link go out on SCI1's receive line at 31,250 baud
// in the CPU's time (320 states a bit), as the MU50's MIDI IN would.
// Pacing: the CPU holds while the audio FIFO is full enough (aud_hold) or
// the SWP00 has 16 samples in hand.
// =============================================================================
module mu50_card #(parameter UCODE = "meg_ucode.hex") (
    input  wire        clk,
    input  wire        rst,
    input  wire        boot_done,
    // boot-push writes
    input  wire        bl_hi_req,
    input  wire [23:0] bl_hi_addr,
    input  wire [15:0] bl_hi_wdata,
    output reg         bl_hi_ack,
    // the bridge's CPU port (flag protocol)
    output reg  [24:0] br_addr,
    output reg  [15:0] br_wdata,
    input  wire [15:0] br_rdata,
    output reg         br_wreq,
    output reg         br_rreq,
    output wire        br_enref,
    input  wire        br_wflag,
    input  wire        br_rflag,
    // the wave port: single 32-bit reads
    output reg         wvb_req,
    output reg  [23:0] wvb_addr,
    input  wire        wvb_gnt,
    input  wire        wvb_rvalid,
    input  wire [31:0] wvb_rword,
    // the burst port
    output reg         gsb_req,
    output reg  [22:0] gsb_addr,
    output wire [3:0]  gsb_blen,
    input  wire        gsb_gnt,
    input  wire        gsb_rvalid,
    input  wire [31:0] gsb_word,
    // MIDI in from the link
    input  wire        ext_midi_wr,
    input  wire [7:0]  ext_midi_byte,
    // audio
    input  wire        aud_hold,
    output wire        aud_v,
    output wire signed [17:0] aud_l, aud_r,
    // battery read-out (0xAA packets)
    output wire [7:0]  dmp_byte,
    output wire        dmp_valid,
    input  wire        dmp_ready,
    output wire        dmp_boundary,
    // LCD writes for rl_disp_stream
    output wire        disp_v,
    output wire        disp_rs,
    output wire [7:0]  disp_data,
    // status
    output wire        fw_ready,                        // SCI1's receiver is on: the MU50 listens
    output wire        running,
    output wire [4:0]  leds,
    output reg  [31:0] rom_miss_ctr,
    output wire [31:0] wc_hits, wc_misses,
    output wire [15:0] meg_frame_clks,
    output reg  [15:0] midi_drop_ctr
);
    assign br_enref = 1'b0;
    assign gsb_blen = 4'd3;

    // ---------------------------------------------------------------- start sequence
    // reset: the firmware pushes; boot_done: zero the delay memory, clear the ROM cache; then run
    localparam [23:0] DLY_BASE = 24'h240000, DLY_END = 24'h2D0000;
    (* max_fanout = 50 *) reg core_rst;            // (replicated: it fans out to the whole core)
    reg [1:0]  zf; reg [23:0] zf_a;                     // zero fill: 0 waiting, 1 running, 2 done
    assign running = !core_rst;

    // ---------------------------------------------------------------- the core
    wire        rom_req; wire [18:1] rom_addr; reg rom_ack; reg [15:0] rom_data;
    reg         host_we; reg [15:1] host_addr; reg [15:0] host_wdata; wire [15:0] host_rdata;
    wire        b_req; wire [23:0] b_addr; reg b_gnt, b_valid; reg [31:0] b_word;
    wire        m_valid, m_we; reg m_ready; wire [1:0] m_buf; wire [16:0] m_addr; wire [31:0] m_wdata;
    reg         r_valid; wire r_ready; reg [31:0] r_data;
    wire [15:0] tick_cnt, meg_cnt;
    reg         bnd_v; reg [63:0] bnd_t; reg bnd_s; wire bnd_take;
    wire [63:0] vcyc;
    wire [1:0]  sci_re;
    reg  [14:0] keys;
    reg         dmp_go; reg [1:0] dmp_q; wire [13:0] dmp_a;
    wire        hold = aud_hold || ((tick_cnt - meg_cnt) >= 16'd16);
    mu50_core #(.UCODE(UCODE)) u_core (
        .clk, .rst(core_rst), .hold,
        .rom_req, .rom_addr, .rom_ack, .rom_data,
        .host_we, .host_addr(host_we ? host_addr : {dmp_q, dmp_a[13:1]}), .host_wdata, .host_rdata,
        .b_req, .b_addr, .b_gnt, .b_valid, .b_word,
        .m_valid, .m_ready, .m_we, .m_buf, .m_addr, .m_wdata, .r_valid, .r_ready, .r_data,
        .o_v(aud_v), .o_l(aud_l), .o_r(aud_r), .tick_cnt, .meg_cnt,
        .bnd_v, .bnd_t, .bnd_u(1'b1), .bnd_s, .bnd_take, .sci_tx(), .sci_re,
        .lcd_wv(disp_v), .lcd_rs(disp_rs), .lcd_d(disp_data),
        .key_o0(~{1'b0, keys[4:0], 2'b00}), .key_o1(~{1'b0, keys[9:5], 2'b00}), .key_o2(~{1'b0, keys[14:10], 2'b00}),
        .disp_addr(8'd0), .disp_data(), .disp_shift(), .disp_on(), .leds, .contrast(),
        .vcyc, .illegal(), .tr_v(), .tr_pc(), .tr_cyc(), .tr_regs(), .io_rd_v(), .io_rd_addr(), .io_rd_data(),
        .meg_frame_clks, .wc_hits, .wc_misses);
    assign fw_ready = sci_re[1];

    // ---------------------------------------------------------------- MIDI in: bytes -> SCI1's line
    reg [7:0] mq [0:255]; reg [8:0] mq_w, mq_r;
    reg [3:0] mbit;                                     // 0 idle, 1 start, 2..9 data, 10 stop
    reg [7:0] msh; reg [63:0] mt; reg msync, mlisten;
    always @(posedge clk) begin
        if (rst) begin mq_w <= 0; mq_r <= 0; mbit <= 0; bnd_v <= 1'b0; midi_drop_ctr <= 0; mt <= 0; msync <= 1'b0; mlisten <= 1'b0; end
        else begin
            // MIDI only once the firmware listens, from a status byte on: music that
            // goes on through a persona switch would otherwise reach a booting MU50
            // mid-message ("Illegal Data!", as on the original)
            // (latched: the first RE+RIE counts; the firmware may switch them
            // off for a moment later on, and dropping bytes then lost notes)
            if (fw_ready) mlisten <= 1'b1;
            if (!mlisten) msync <= 1'b0;
            else if (ext_midi_wr && ext_midi_byte >= 8'h80 && ext_midi_byte < 8'hF8) msync <= 1'b1;
            if (ext_midi_wr && mlisten && (msync || ext_midi_byte >= 8'h80)) begin
                if (9'(mq_w - mq_r) < 9'd256) begin mq[mq_w[7:0]] <= ext_midi_byte; mq_w <= mq_w + 9'd1; end
                else midi_drop_ctr <= midi_drop_ctr + 16'd1;
            end
            if (bnd_take) begin
                bnd_v <= 1'b0;
                // every bit lasts its 320 cycles, the stop bit too: a byte queued
                // right behind starts after it (it used to start on it, a framing
                // error: "Illegal Data!" and lost MIDI whenever bytes came close)
                mbit <= (mbit == 4'd10) ? 4'd0 : mbit + 4'd1; mt <= mt + 64'd320;
            end else if (!bnd_v && !core_rst) begin
                if (mbit == 4'd0) begin
                    // only once the firmware has its receiver on (SCR.RE): bits sent
                    // before that end up as a broken byte, "Illegal Data!" on the LCD
                    if (mq_w != mq_r && mlisten) begin
                        // a new byte: its start bit now, or right after the previous stop bit
                        msh <= mq[mq_r[7:0]]; mq_r <= mq_r + 9'd1; mbit <= 4'd1;
                        if (mt < vcyc + 64'd1) mt <= vcyc + 64'd1;
                    end
                end else begin
                    bnd_v <= 1'b1; bnd_t <= mt;
                    bnd_s <= (mbit == 4'd1) ? 1'b0 : (mbit == 4'd10) ? 1'b1 : msh[mbit - 4'd2];
                end
            end
        end
    end

    // ---------------------------------------------------------------- program ROM cache (16 KB, 16-byte lines)
    // its size as a parameter: 64 KB took the misses of dense passages from
    // ~120,000 to ~20,000 a second but hardly changed the stalls (simulated)
    localparam integer RCB = 14;                        // log2 of the cache's bytes (16 KB: 64 KB brought little)
    reg [19-RCB:0] rc_tag [0:(1<<(RCB-4))-1];          // {valid, a[18:RCB]}
    reg [31:0] rc_dat [0:(1<<(RCB-2))-1];
    reg [RCB-3:0] rc_clr;                               // clearing the tags after reset (top bit: done)
    localparam [2:0] R_IDLE = 0, R_LOOK = 1, R_MISS = 2, R_FILL = 3, R_DONE = 4;
    reg [2:0]  rst_;
    reg [19-RCB:0] rt_q; reg [31:0] rd_q;
    reg [1:0]  rfill_n;
    reg        rom_fill_req, rom_fill_go;               // to the burst arbiter
    always @(posedge clk) begin
        rom_ack <= 1'b0;
        if (rst) begin rst_ <= R_IDLE; rc_clr <= '0; rom_miss_ctr <= 0; rom_fill_req <= 1'b0; end
        else if (!rc_clr[RCB-3]) begin rc_tag[rc_clr[RCB-4:0]] <= '0; rc_clr <= rc_clr + 1'b1; end
        else case (rst_)
        R_IDLE: if (rom_req && !rom_ack) begin rt_q <= rc_tag[rom_addr[RCB-1:4]]; rd_q <= rc_dat[rom_addr[RCB-1:2]]; rst_ <= R_LOOK; end
        R_LOOK: if (rt_q == {1'b1, rom_addr[18:RCB]}) begin
                    rom_data <= rom_addr[1] ? rd_q[31:16] : rd_q[15:0]; rom_ack <= 1'b1; rst_ <= R_DONE;
                end else begin rom_fill_req <= 1'b1; rfill_n <= 2'd0; rom_miss_ctr <= rom_miss_ctr + 32'd1; rst_ <= R_MISS; end
        R_MISS: if (rom_fill_go) begin rom_fill_req <= 1'b0; rst_ <= R_FILL; end
        R_FILL: if (gsb_rvalid && gs_owner_rom) begin
                    rc_dat[{rom_addr[RCB-1:4], rfill_n}] <= gsb_word;
                    rfill_n <= rfill_n + 2'd1;
                    if (rfill_n == 2'd3) begin rc_tag[rom_addr[RCB-1:4]] <= {1'b1, rom_addr[18:RCB]}; rst_ <= R_IDLE; end
                end
        R_DONE: rst_ <= R_IDLE;                         // rom_req drops after the ack
        default: rst_ <= R_IDLE;
        endcase
    end

    // ---------------------------------------------------------------- burst arbiter (ROM fills, wave-cache fills)
    reg        gs_busy, gs_owner_rom; reg [1:0] gs_n;
    always @(posedge clk) begin
        rom_fill_go <= 1'b0; b_gnt <= 1'b0; b_valid <= 1'b0;
        if (rst) begin gs_busy <= 1'b0; gsb_req <= 1'b0; end
        else begin
            if (!gs_busy && !gsb_req) begin
                if (rom_fill_req && !rom_fill_go) begin
                    gsb_req <= 1'b1; gsb_addr <= 23'h200000 | {5'd0, rom_addr[18:4], 3'b000}; gs_owner_rom <= 1'b1;
                end else if (b_req && !b_gnt) begin
                    gsb_req <= 1'b1; gsb_addr <= {1'b0, b_addr[22:4], 3'b000}; gs_owner_rom <= 1'b0;
                end
            end
            if (gsb_req && gsb_gnt) begin
                gsb_req <= 1'b0; gs_busy <= 1'b1; gs_n <= 2'd0;
                if (gs_owner_rom) rom_fill_go <= 1'b1; else b_gnt <= 1'b1;
            end
            if (gs_busy && gsb_rvalid) begin
                if (!gs_owner_rom) begin b_valid <= 1'b1; b_word <= gsb_word; end
                gs_n <= gs_n + 2'd1;
                if (gs_n == 2'd3) gs_busy <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------- CPU port: pushes, zero fill, MEG writes; wave port: MEG reads
    localparam [3:0] M_IDLE = 0, M_W = 1, M_FL = 2, M_HI = 3, M_RD = 4, M_RV = 5, M_NV = 6;
    reg [3:0]  mst; reg [1:0] mwho;                     // 0 push, 1 zero fill, 2 MEG low half, 3 MEG high half
    reg        m_wcap; reg [23:0] m_ha; reg [31:0] m_wd;
    wire [23:0] m_hw = (m_buf == 2'd0) ? (24'h240000 | {6'd0, m_addr[16:0], 1'b0}) :
                       (m_buf == 2'd1) ? (24'h280000 | {8'd0, m_addr[14:0], 1'b0}) :
                                         (24'h290000 | {6'd0, m_addr[16:0], 1'b0});
    always @(posedge clk) begin
        bl_hi_ack <= 1'b0; m_ready <= 1'b0; host_we <= 1'b0; dmp_go <= 1'b0;
        if (rst) begin
            mst <= M_IDLE; br_wreq <= 1'b0; br_rreq <= 1'b0; wvb_req <= 1'b0; r_valid <= 1'b0;
            core_rst <= 1'b1; zf <= 2'd0; zf_a <= DLY_BASE; keys <= 15'd0;
        end else begin
            if (r_valid && r_ready) r_valid <= 1'b0;
            case (mst)
            M_IDLE: begin
                if (m_valid && m_ready) begin
                    m_ha <= m_hw; m_wd <= m_wdata;
                    if (m_we) begin br_addr <= {1'b0, m_hw}; br_wdata <= m_wdata[15:0]; br_wreq <= 1'b1; mwho <= 2'd2; mst <= M_W; end
                    else begin wvb_addr <= m_hw; wvb_req <= 1'b1; mst <= M_RD; end
                end else if (bl_hi_req && !bl_hi_ack) begin
                    if (bl_hi_addr[23:15] == 9'h0E2) begin      // 0x710000-0x717FFF battery RAM
                        host_we <= 1'b1; host_addr <= bl_hi_addr[14:0]; host_wdata <= bl_hi_wdata; bl_hi_ack <= 1'b1;
                    end else if (bl_hi_addr[23:2] == 22'h1C6000) begin  // 0x718000-3 read-out
                        dmp_go <= 1'b1; dmp_q <= bl_hi_addr[1:0]; bl_hi_ack <= 1'b1;
                    end else if (bl_hi_addr == 24'h719000) begin
                        keys <= bl_hi_wdata[14:0]; bl_hi_ack <= 1'b1;
                    end else begin
                        br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata; br_wreq <= 1'b1; mwho <= 2'd0; mst <= M_W;
                    end
                end else if (zf == 2'd0) begin
                    if (boot_done) zf <= 2'd1;
                end else if (zf == 2'd1) begin
                    if (zf_a == DLY_END) zf <= 2'd2;
                    else begin br_addr <= {1'b0, zf_a}; br_wdata <= 16'h0000; br_wreq <= 1'b1; mwho <= 2'd1; zf_a <= zf_a + 24'd1; mst <= M_W; end
                end else begin
                    if (rc_clr[RCB-3]) core_rst <= 1'b0;
                    if (m_valid && !m_ready && !r_valid && !core_rst) m_ready <= 1'b1;   // taken at the next edge
                end
            end
            M_W: if (br_wflag) begin
                br_wreq <= 1'b0;
                if (mwho == 2'd0) bl_hi_ack <= 1'b1;
                mst <= (mwho == 2'd2) ? M_HI : M_FL;
            end
            M_HI: if (!br_wflag) begin
                br_addr <= {1'b0, m_ha | 24'd1}; br_wdata <= m_wd[31:16]; br_wreq <= 1'b1; mwho <= 2'd3; mst <= M_W;
            end
            M_FL: if (!br_wflag && !br_rflag) mst <= M_IDLE;
            M_RD: if (wvb_gnt) begin wvb_req <= 1'b0; mst <= M_RV; end
            M_RV: if (wvb_rvalid) begin r_valid <= 1'b1; r_data <= wvb_rword; mst <= M_IDLE; end
            default: mst <= M_IDLE;
            endcase
        end
    end

    // ---------------------------------------------------------------- battery read-out
    // in the nvram file's order: each 16-bit word low (odd CPU) byte first; rd_q two clocks after rd_a
    reg [7:0] dmp_dq; reg dmp_odd;
    always @(posedge clk) begin
        dmp_odd <= dmp_a[0];
        dmp_dq <= dmp_odd ? host_rdata[15:8] : host_rdata[7:0];
    end
    fb_ram_dump u_dump (
        .clk, .rst, .req(dmp_go && !core_rst),
        .rd_a(dmp_a), .rd_q(dmp_dq),
        .s_byte(dmp_byte), .s_valid(dmp_valid), .s_ready(dmp_ready), .s_boundary(dmp_boundary), .busy()
    );
endmodule
`default_nettype wire
