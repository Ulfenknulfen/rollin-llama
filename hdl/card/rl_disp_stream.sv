// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_disp_stream.sv — front-panel display write stream (FPGA -> RP2040 UART).
// =============================================================================
// A pure observer on the persona's display port: every write the control
// CPU makes to its LCD controller (HD44780 on the SC-55s, the gate array's
// LCD FIFO on the MT-32 / CM-32L) is queued with a timestamp and packetised
// into a byte stream that rl_aux_mux merges with the audio capture packets
// for rl_uart. The card has no display fitted; the RP2040 (and, through the
// vendor USB interface, a host) replays this stream on a panel of its own.
// Nothing in the persona depends on whether anyone is listening.
//
// Measured traffic (sim census): the
// MT-32 writes in bursts of up to ~50 bytes 7 us apart, then nothing for
// hundreds of ms; the SC-55s trickle one write per 100..320 us through a
// full redraw every 64 ms (mk1) / ~97 ms (mk2), ~700-800 writes/s. Depth 64
// absorbs the bursts; a packet closes when it holds WRITES_PER_PKT writes
// or the port has been idle for IDLE_MS.
//
// Packet (FIXED length HDR 6 + 2*WRITES_PER_PKT + CRC 2 = 72 bytes at 32,
// so the link demux can delimit it by its sync byte alone; CRC-16/
// CCITT-FALSE over every preceding byte, low byte first; LE fields):
//   0      0xA9 sync
//   1      seq      8-bit, this stream's own counter (gap = loss)
//   2      flags    bit0: writes were dropped (FIFO overrun) since the
//                   previous packet
//   3      count    writes in this packet, 1..WRITES_PER_PKT
//   4..5   ts       time of the first write in 125 us ticks (8 kHz), mod 2^16
//   6..    writes   per write {delta[6:0], rs} then the data byte:
//                   delta = ticks since the previous write IN THIS PACKET
//                   (0 for the first), saturating at 127; rs = the
//                   controller's register select (1 = data, 0 = command);
//                   unused slots are zero
//   ..     crc16
// 125 us divides every persona clock exactly (40.96 / 49.152 MHz).
//
// Single clock: the display tap and the UART side share clk (true on every
// top: the control CPU and rl_uart both run on clk_sys / clk_ctrl).
// =============================================================================
`default_nettype none

module rl_disp_stream #(
    parameter int unsigned CLK_HZ         = 40_960_000,
    parameter int unsigned LOG2DEPTH      = 6,       // FIFO writes = 2^N
    parameter int unsigned WRITES_PER_PKT = 32,      // <= 2^LOG2DEPTH, <= 255
    parameter int unsigned IDLE_MS        = 2
) (
    input  wire        clk,
    input  wire        rst,

    // ---- display write tap (one-cycle pulse) --------------------------------
    input  wire        dv,
    input  wire        drs,          // 1 = data, 0 = command
    input  wire [7:0]  ddata,

    // ---- byte stream (rl_uart / rl_aux_mux handshake) -----------------------
    output reg  [7:0]  s_byte,
    output reg         s_valid,      // level: s_byte may be taken
    input  wire        s_ready,      // pulse: s_byte was taken
    output wire        s_boundary,   // no packet in flight (telemetry may go)
    output reg  [15:0] overrun_cnt   // writes dropped since reset
);

    localparam [7:0]        SYNC       = 8'hA9;
    localparam int unsigned HDR_LEN    = 6;
    localparam int unsigned BODY_LEN   = 2 * WRITES_PER_PKT;
    localparam int unsigned PK_LEN     = HDR_LEN + BODY_LEN + 2;      // 72 @32
    localparam int unsigned TICK_HZ    = 8000;                        // 125 us
    localparam int unsigned TICK_DIV   = CLK_HZ / TICK_HZ;
    localparam int unsigned IDLE_TICKS = IDLE_MS * TICK_HZ / 1000;
    localparam int unsigned DEPTH      = 1 << LOG2DEPTH;
    localparam int unsigned IW         = $clog2(PK_LEN + 1);
    localparam int unsigned TDW        = $clog2(TICK_DIV);
    localparam [TDW-1:0]    TDIV_MAX   = TDW'(TICK_DIV - 1);

    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x;
        x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++)
            x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        crc16 = x;
    endfunction

    function automatic logic [6:0] sat7(input logic [15:0] d);
        sat7 = (d > 16'd127) ? 7'd127 : d[6:0];
    endfunction

    // ------------------------------------------------------------------------
    // 125 us tick (free-running, 16-bit)
    // ------------------------------------------------------------------------
    reg [TDW-1:0] tdiv;
    reg [15:0]    tick;
    always_ff @(posedge clk) begin
        if (rst) begin
            tdiv <= '0; tick <= 16'd0;
        end else if (tdiv == TDIV_MAX) begin
            tdiv <= '0; tick <= tick + 16'd1;
        end else
            tdiv <= tdiv + 1'b1;
    end

    // ------------------------------------------------------------------------
    // Write FIFO: {tick, rs, data}, distributed RAM. A full FIFO drops the
    // write (never stalls the CPU) and counts it.
    // ------------------------------------------------------------------------
    reg  [24:0]        mem [0:DEPTH-1];
    reg  [LOG2DEPTH:0] wptr, rptr;
    wire [LOG2DEPTH:0] count = wptr - rptr;
    wire               full  = count[LOG2DEPTH];
    wire               empty = (count == '0);
    wire [24:0]        head  = mem[rptr[LOG2DEPTH-1:0]];
    wire [15:0]        head_tick = head[24:9];
    wire               push  = dv && !full;
    wire               drop  = dv && full;
    reg  [15:0]        last_push;
    reg                overrun_sticky;

    always_ff @(posedge clk) if (push) mem[wptr[LOG2DEPTH-1:0]] <= {tick, drs, ddata};

    wire idle_due = !empty && ((tick - last_push) >= 16'(IDLE_TICKS));
    wire go       = (count >= (LOG2DEPTH + 1)'(WRITES_PER_PKT)) || idle_due;
    wire [7:0] take = (count >= (LOG2DEPTH + 1)'(WRITES_PER_PKT)) ? 8'(WRITES_PER_PKT) : 8'(count);

    // ------------------------------------------------------------------------
    // Packetiser
    // ------------------------------------------------------------------------
    typedef enum logic [1:0] { S_IDLE, S_POP, S_PRESENT, S_WAIT } st_e;
    st_e         state;
    reg  [7:0]   seq, pk_seq, pk_flags, pk_count;
    reg  [15:0]  pk_ts, prev_tick;
    reg  [6:0]   delta;
    reg          cur_rs;
    reg  [7:0]   cur_data;
    reg          first;
    reg  [15:0]  crc;
    reg  [IW-1:0] idx;

    wire [IW-1:0] idx_n    = idx + 1'b1;
    wire          in_body  = (idx   >= IW'(HDR_LEN)) && (idx   < IW'(HDR_LEN + BODY_LEN));
    wire          in_body_n = (idx_n >= IW'(HDR_LEN)) && (idx_n < IW'(HDR_LEN + BODY_LEN));
    wire [7:0]    slot     = 8'((idx   - IW'(HDR_LEN)) >> 1);
    wire [7:0]    slot_n   = 8'((idx_n - IW'(HDR_LEN)) >> 1);
    // the first slot is popped from S_IDLE (its tick is the packet's ts);
    // every later slot pops when its control byte comes up
    wire          need_pop = in_body_n && !idx_n[0] && (slot_n != 8'd0) && (slot_n < pk_count);

    logic [7:0] cur_byte;
    always_comb begin
        cur_byte = 8'h00;
        if      (idx == IW'(0))           cur_byte = SYNC;
        else if (idx == IW'(1))           cur_byte = pk_seq;
        else if (idx == IW'(2))           cur_byte = pk_flags;
        else if (idx == IW'(3))           cur_byte = pk_count;
        else if (idx == IW'(4))           cur_byte = pk_ts[7:0];
        else if (idx == IW'(5))           cur_byte = pk_ts[15:8];
        else if (idx == IW'(PK_LEN - 2))  cur_byte = crc[7:0];
        else if (idx == IW'(PK_LEN - 1))  cur_byte = crc[15:8];
        else if (in_body && slot < pk_count) cur_byte = idx[0] ? cur_data : {delta, cur_rs};
    end

    assign s_boundary = (state == S_IDLE) || (idx == IW'(0) && state != S_POP);

    always_ff @(posedge clk) begin
        if (rst) begin
            wptr <= '0; rptr <= '0; last_push <= 16'd0;
            overrun_cnt <= 16'd0; overrun_sticky <= 1'b0;
            state <= S_IDLE; seq <= 8'd0; pk_seq <= 8'd0; pk_flags <= 8'd0; pk_count <= 8'd0;
            pk_ts <= 16'd0; prev_tick <= 16'd0; delta <= 7'd0; cur_rs <= 1'b0; cur_data <= 8'd0;
            first <= 1'b0; crc <= 16'hFFFF; idx <= '0;
            s_byte <= 8'd0; s_valid <= 1'b0;
        end else begin
            if (push) begin
                wptr      <= wptr + 1'b1;
                last_push <= tick;
            end else if (drop) begin
                overrun_cnt    <= overrun_cnt + 16'd1;
                overrun_sticky <= 1'b1;
            end

            case (state)
                S_IDLE: if (go) begin
                    pk_seq   <= seq;
                    // a drop on this very cycle rides on this packet's flag
                    pk_flags <= {7'd0, overrun_sticky | drop};
                    overrun_sticky <= 1'b0;
                    pk_count <= take;
                    crc      <= 16'hFFFF;
                    idx      <= '0;
                    first    <= 1'b1;
                    state    <= S_POP;
                end

                S_POP: begin
                    // never empty here: S_IDLE needs a write, later pops are
                    // bounded by pk_count <= count at latch time
                    {cur_rs, cur_data} <= head[8:0];
                    rptr  <= rptr + 1'b1;
                    delta <= first ? 7'd0 : sat7(head_tick - prev_tick);
                    if (first) pk_ts <= head_tick;
                    prev_tick <= head_tick;
                    first <= 1'b0;
                    state <= S_PRESENT;
                end

                S_PRESENT: begin
                    s_byte  <= cur_byte;
                    s_valid <= 1'b1;
                    if (idx < IW'(PK_LEN - 2)) crc <= crc16(crc, cur_byte);
                    state <= S_WAIT;
                end

                S_WAIT: if (s_ready) begin
                    s_valid <= 1'b0;
                    if (idx == IW'(PK_LEN - 1)) begin
                        seq   <= seq + 8'd1;
                        state <= S_IDLE;
                    end else begin
                        idx   <= idx_n;
                        state <= need_pop ? S_POP : S_PRESENT;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
