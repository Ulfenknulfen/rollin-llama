// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_audio_stream.sv — always-on audio capture stream (FPGA -> RP2040 UART).
// =============================================================================
// A pure observer on the persona's audio output: every engine frame is
// queued through a small async FIFO and packetised into a byte stream that
// rl_uart interleaves with its periodic telemetry frames. Nothing in the
// audio path depends on whether anyone is listening.
//
// Packets (all multi-byte fields little-endian, CRC-16/CCITT-FALSE over
// every preceding byte of the packet, low byte first):
//
//   AUDIO  (7 + 4*FRAMES_PER_PKT + 2 bytes)
//     0     0xA6 sync
//     1     seq        8-bit, shared with checkpoint packets (gap = loss)
//     2     flags      bit0: frames were dropped (FIFO overrun) since the
//                      previous packet of either type
//     3..6  sidx       stream index of this packet's first frame: frames
//                      emitted since reset, silence included
//     7..   frames     {l[7:0], l[15:8], r[7:0], r[15:8]} per frame
//     ..    crc16
//
//   CHECKPOINT (7 + 22 + 2 bytes), sent after the audio packet that
//   completes each WINDOW_FRAMES-frame window (windows align with packets):
//     0     0xA7 sync
//     1..6  as above (sidx = index of the NEXT frame = frames so far)
//     7..14 window hash: audio_hash fold over this window's frames only,
//                      n = index within the window
//     15..22 running hash: audio_hash's exact convention — folding starts at
//                      the first non-zero frame (n = frames since then), so
//                      it equals the card's own telemetry hash and the sim
//                      goldens for a piece played from silence
//     23..26 hash frame count (frames folded into the running hash)
//     27..28 overrun count (frames dropped since reset, mod 2^16)
//     ..    crc16
//
// Hashes are computed at FIFO pop, i.e. over exactly the frames that go
// out — a host that verifies the window hashes has proven its copy of the
// stream bit-exact, from any join point.
// =============================================================================
`default_nettype none

module rl_audio_stream #(
    parameter int unsigned LOG2DEPTH      = 9,     // FIFO frames = 2^N
    parameter int unsigned FRAMES_PER_PKT = 32,
    parameter int unsigned WINDOW_FRAMES  = 1024   // multiple of FRAMES_PER_PKT
) (
    // ---- audio tap (engine frame clock domain) ------------------------------
    input  wire        aclk,
    input  wire        arst,
    input  wire        atick,        // one frame
    input  wire [15:0] al,
    input  wire [15:0] ar,

    // ---- byte stream (UART clock domain) ------------------------------------
    input  wire        sclk,
    input  wire        srst,
    output reg  [7:0]  s_byte,
    output reg         s_valid,      // level: s_byte may be taken
    input  wire        s_ready,      // pulse: s_byte was taken
    output wire        s_boundary,   // no packet in flight (telemetry may go)
    output reg  [15:0] overrun_cnt   // frames dropped (sclk domain)
);

    localparam [7:0] SYNC_AUDIO = 8'hA6;
    localparam [7:0] SYNC_CKPT  = 8'hA7;
    localparam int unsigned HDR_LEN  = 7;
    localparam int unsigned AU_BODY  = 4 * FRAMES_PER_PKT;
    localparam int unsigned CK_BODY  = 22;
    localparam int unsigned AU_LEN   = HDR_LEN + AU_BODY + 2;   // 137 @32
    localparam int unsigned CK_LEN   = HDR_LEN + CK_BODY + 2;   // 31

    // ------------------------------------------------------------------------
    // Audio side: push every frame; a full FIFO drops the frame and toggles
    // a flag for the stream side to count.
    // ------------------------------------------------------------------------
    wire        wfull, rempty;
    wire [31:0] rdata;
    reg         rpop;
    reg         drop_tog;

    always_ff @(posedge aclk) begin
        if (arst) drop_tog <= 1'b0;
        else if (atick && wfull) drop_tog <= ~drop_tog;
    end

    rl_afifo #(.WIDTH(32), .LOG2DEPTH(LOG2DEPTH), .BRAM(1'b1)) u_fifo (
        .wclk(aclk), .wrst(arst), .wpush(atick && !wfull), .wdata({al, ar}),
        .wfull(wfull),
        .rclk(sclk), .rrst(srst), .rpop(rpop), .rdata(rdata), .rempty(rempty)
    );

    (* ASYNC_REG = "TRUE" *) reg drop_s1, drop_s2;
    reg drop_s3;
    reg overrun_sticky;
    always_ff @(posedge sclk) begin
        drop_s1 <= drop_tog; drop_s2 <= drop_s1; drop_s3 <= drop_s2;
    end
    wire drop_evt = drop_s2 ^ drop_s3;

    // ------------------------------------------------------------------------
    // Hashes (audio_hash's fold, computed here at pop so they describe the
    // emitted frames exactly).
    // ------------------------------------------------------------------------
    function automatic logic [63:0] fold(input logic [63:0] h,
                                         input logic [15:0] l,
                                         input logic [15:0] r,
                                         input logic [31:0] n);
        fold = {h[62:0], h[63]} ^ ({{16{l[15]}}, l, {16{r[15]}}, r} + {32'd0, n});
    endfunction

    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x;
        x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++)
            x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        crc16 = x;
    endfunction

    reg [63:0] run_hash, win_hash;
    reg [31:0] hash_frames, win_n, sidx;
    reg        heard;
    // checkpoint snapshot, pending until sent
    reg        ck_pending;
    reg [63:0] ck_win, ck_run;
    reg [31:0] ck_frames;

    // ------------------------------------------------------------------------
    // Packetiser
    // ------------------------------------------------------------------------
    typedef enum logic [2:0] { S_IDLE, S_POP, S_PRESENT, S_WAIT, S_NEXT } st_e;
    st_e            state;
    reg             is_ck;
    reg  [7:0]      seq, pk_seq, pk_flags;
    reg  [31:0]     pk_sidx;
    reg  [31:0]     cur;            // current frame {l, r}
    reg  [15:0]     crc;
    reg  [$clog2(AU_LEN + 1)-1:0] idx;

    wire [$clog2(AU_LEN + 1)-1:0] pk_len = is_ck ? CK_LEN[$clog2(AU_LEN+1)-1:0]
                                                 : AU_LEN[$clog2(AU_LEN+1)-1:0];
    wire [175:0] ck_body = {overrun_cnt, ck_frames, ck_run, ck_win};

    // byte at `idx` of the packet in flight
    logic [7:0] cur_byte;
    always_comb begin
        cur_byte = 8'h00;
        if (idx == 0)       cur_byte = is_ck ? SYNC_CKPT : SYNC_AUDIO;
        else if (idx == 1)  cur_byte = pk_seq;
        else if (idx == 2)  cur_byte = pk_flags;
        else if (idx < HDR_LEN) cur_byte = pk_sidx[8*(idx-3) +: 8];
        else if (idx == pk_len - 2) cur_byte = crc[7:0];
        else if (idx == pk_len - 1) cur_byte = crc[15:8];
        else if (is_ck)     cur_byte = ck_body[8*(idx-HDR_LEN) +: 8];
        else begin
            case (2'(idx[1:0] - HDR_LEN[1:0]))   // byte within the frame
                2'd0: cur_byte = cur[23:16];   // l lo
                2'd1: cur_byte = cur[31:24];   // l hi
                2'd2: cur_byte = cur[7:0];     // r lo
                default: cur_byte = cur[15:8]; // r hi
            endcase
        end
    end

    // next byte index needs a fresh frame?
    wire [$clog2(AU_LEN + 1)-1:0] idx_n = idx + 1'b1;
    wire in_body_next = !is_ck && (idx_n >= HDR_LEN) && (idx_n < HDR_LEN + AU_BODY);
    wire need_pop     = in_body_next && (idx_n[1:0] == HDR_LEN[1:0]);   // frame boundary

    assign s_boundary = (state == S_IDLE) || (idx == 0 && state != S_POP);

    wire [15:0] l_pop = rdata[31:16];
    wire [15:0] r_pop = rdata[15:0];
    wire        nz_pop = (rdata != 32'd0);
    wire [63:0] win_next = fold(win_hash, l_pop, r_pop, win_n);
    wire        fold_run = heard || nz_pop;
    wire [63:0] run_next = fold_run ? fold(run_hash, l_pop, r_pop, hash_frames) : run_hash;
    wire [31:0] hf_next  = fold_run ? hash_frames + 32'd1 : hash_frames;

    always_ff @(posedge sclk) begin
        if (srst) begin
            state <= S_IDLE; is_ck <= 1'b0;
            seq <= 8'd0; pk_seq <= 8'd0; pk_flags <= 8'd0; pk_sidx <= 32'd0;
            cur <= 32'd0; crc <= 16'hFFFF; idx <= '0;
            s_byte <= 8'd0; s_valid <= 1'b0; rpop <= 1'b0;
            run_hash <= 64'd0; win_hash <= 64'd0;
            hash_frames <= 32'd0; win_n <= 32'd0; sidx <= 32'd0; heard <= 1'b0;
            ck_pending <= 1'b0; ck_win <= 64'd0; ck_run <= 64'd0; ck_frames <= 32'd0;
            overrun_cnt <= 16'd0; overrun_sticky <= 1'b0;
        end else begin
            rpop <= 1'b0;
            if (drop_evt) begin
                overrun_cnt    <= overrun_cnt + 16'd1;
                overrun_sticky <= 1'b1;
            end

            case (state)
                S_IDLE: begin
                    // checkpoint first (it describes the window just closed),
                    // else an audio packet as soon as one frame is queued.
                    if (ck_pending || !rempty) begin
                        is_ck    <= ck_pending;
                        pk_seq   <= seq;
                        // include a drop that lands on this start cycle so
                        // the flag stays 1 on the packet that begins with it
                        pk_flags <= {7'd0, overrun_sticky | drop_evt};
                        pk_sidx  <= sidx;
                        overrun_sticky <= 1'b0;
                        if (ck_pending) ck_pending <= 1'b0;
                        crc   <= 16'hFFFF;
                        idx   <= '0;
                        state <= S_PRESENT;
                    end
                end

                S_POP: if (!rempty) begin
                    cur  <= rdata;
                    rpop <= 1'b1;
                    sidx <= sidx + 32'd1;
                    heard       <= fold_run;
                    run_hash    <= run_next;
                    hash_frames <= hf_next;
                    if (win_n == WINDOW_FRAMES - 1) begin
                        win_hash   <= 64'd0;
                        win_n      <= 32'd0;
                        ck_pending <= 1'b1;
                        ck_win     <= win_next;
                        ck_run     <= run_next;
                        ck_frames  <= hf_next;
                    end else begin
                        win_hash <= win_next;
                        win_n    <= win_n + 32'd1;
                    end
                    state <= S_PRESENT;
                end

                S_PRESENT: begin
                    s_byte  <= cur_byte;
                    s_valid <= 1'b1;
                    if (idx < pk_len - 2) crc <= crc16(crc, cur_byte);
                    state <= S_WAIT;
                end

                S_WAIT: if (s_ready) begin
                    s_valid <= 1'b0;
                    if (idx == pk_len - 1) begin
                        seq   <= seq + 8'd1;
                        state <= S_IDLE;
                    end else begin
                        idx   <= idx + 1'b1;
                        state <= need_pop ? S_POP : S_PRESENT;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
