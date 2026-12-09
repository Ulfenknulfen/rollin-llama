// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_uart.sv — Rollin' Llama card UART: RP2040 <-> FPGA service link, 4.096 Mbaud 8N1.
// =============================================================================
// The card's service link (MIDI in, telemetry out):
// card's dedicated UART pair (FPGA_UART_TX/RX <-> RP2040 UART1).
//
// RX (RP2040 -> FPGA): a TRANSPARENT MIDI byte pipe. The RP2040 merges its
// MIDI sources (USB-MIDI, DIN jack, WT header) into one running-status-legal
// byte stream; this module only recovers bytes (rx_valid pulse + rx_byte).
// MIDI parsing/framing lives downstream (persona firmware / injection logic),
// exactly like the real instruments' serial front-ends. Framing errors (stop
// bit low) drop the byte and bump rx_ferr_cnt.
//
// TX (FPGA -> RP2040): periodic telemetry frames (audio hash + status + bulk-link counters). Generic framer:
// the shell packs TX_PAYLOAD_BYTES of live status into tx_payload; a frame is
//   [0xA5 sync] [seq] [payload bytes, tx_payload[7:0] first] [checksum]
// where checksum makes the byte-sum of the whole frame == 0 (mod 256).
// The payload is snapshotted atomically at frame start. Frames repeat every
// TX_PERIOD_CLKS; pulse tx_trig for an immediate extra frame (e.g. hash_valid).
//
// Between telemetry frames the transmitter drains an auxiliary byte stream
// (the audio capture packets of rl_audio_stream) with a valid/ready
// handshake: a byte is taken (aux_ready pulse) whenever no frame is in
// flight. A telemetry frame starts only while aux_boundary is high — the
// aux source's "no packet in progress" — so frames never split a packet.
// Tie aux_valid=0 / aux_boundary=1 for a telemetry-only link.
//
// Baud generation: a fractional-N phase accumulator gives an exact-mean baud
// with <= 1 clk of per-edge jitter for any CLK_HZ; the card's 4.096 Mbaud
// divides every persona clock exactly (zero jitter). CLK_HZ is required.
// =============================================================================
`default_nettype none

module rl_uart #(
    parameter int unsigned CLK_HZ           = 36_864_000,
    parameter int unsigned BAUD             = 1_000_000,
    parameter int unsigned TX_PAYLOAD_BYTES = 16,
    parameter int unsigned TX_PERIOD_CLKS   = 368_640    // placeholder; every top passes its own TELEM_PERIOD_CLKS
) (
    input  wire                            clk,
    input  wire                            rst,

    // pins
    input  wire                            uart_rx,
    output reg                             uart_tx,

    // RX byte stream (MIDI)
    output reg  [7:0]                      rx_byte,
    output reg                             rx_valid,     // 1-cycle pulse
    output reg  [7:0]                      rx_ferr_cnt,  // framing errors (mod 256)

    // TX telemetry
    input  wire [8*TX_PAYLOAD_BYTES-1:0]   tx_payload,   // live; snapshotted per frame
    input  wire                            tx_trig,      // pulse: send a frame now
    output wire                            tx_busy,

    // TX auxiliary byte stream (audio capture packets)
    input  wire [7:0]                      aux_byte,
    input  wire                            aux_valid,    // level
    input  wire                            aux_boundary, // 1 = no aux packet in flight
    output reg                             aux_ready     // pulse: aux_byte taken
);

    // ------------------------------------------------------------------------
    // Fractional-N baud accumulators. ACCW=16: rate error <= 2^-16 of a bit.
    // ------------------------------------------------------------------------
    localparam int unsigned ACCW   = 16;
    // round(2^ACCW * BAUD / CLK_HZ), computed in 64-bit at elaboration
    localparam longint unsigned INC64 = ((longint'(BAUD) << ACCW) + CLK_HZ/2) / CLK_HZ;
    localparam [ACCW-1:0] BAUD_INC = INC64[ACCW-1:0];
    localparam [ACCW-1:0] HALF_BIT = {1'b1, {(ACCW-1){1'b0}}};   // 0.5 bit phase

    // ------------------------------------------------------------------------
    // RX: 2FF sync, start-edge phase lock, mid-bit sampling.
    // ------------------------------------------------------------------------
    (* ASYNC_REG = "true" *) reg rx_s1, rx_s2;
    always @(posedge clk) begin
        rx_s1 <= uart_rx;
        rx_s2 <= rx_s1;
    end

    localparam [1:0] R_IDLE = 2'd0, R_START = 2'd1, R_DATA = 2'd2, R_STOP = 2'd3;
    reg [1:0]      r_state;
    reg [ACCW-1:0] r_acc;
    reg            r_tick;         // mid-bit sample strobe (accumulator carry)
    reg [2:0]      r_bit;
    reg [7:0]      r_shift;

    always @(posedge clk) begin
        if (rst) begin
            r_state     <= R_IDLE;
            r_acc       <= '0;
            r_tick      <= 1'b0;
            r_bit       <= 3'd0;
            r_shift     <= 8'd0;
            rx_byte     <= 8'd0;
            rx_valid    <= 1'b0;
            rx_ferr_cnt <= 8'd0;
        end else begin
            rx_valid <= 1'b0;
            // free-running in-frame phase accumulator; carry = mid-bit strobe
            {r_tick, r_acc} <= {1'b0, r_acc} + {1'b0, BAUD_INC};
            case (r_state)
                R_IDLE: begin
                    r_tick <= 1'b0;
                    if (!rx_s2) begin
                        // start edge: phase so the first carry lands mid-start-bit
                        r_acc   <= HALF_BIT;
                        r_state <= R_START;
                    end
                end
                R_START: if (r_tick) begin
                    if (!rx_s2) begin          // start bit still low: locked
                        r_bit   <= 3'd0;
                        r_state <= R_DATA;
                    end else
                        r_state <= R_IDLE;     // glitch: abandon
                end
                R_DATA: if (r_tick) begin
                    r_shift <= {rx_s2, r_shift[7:1]};   // LSB first
                    r_bit   <= r_bit + 3'd1;
                    if (r_bit == 3'd7) r_state <= R_STOP;
                end
                R_STOP: if (r_tick) begin
                    if (rx_s2) begin
                        rx_byte  <= r_shift;
                        rx_valid <= 1'b1;
                    end else
                        rx_ferr_cnt <= rx_ferr_cnt + 8'd1;   // framing error: drop
                    r_state <= R_IDLE;
                end
                default: r_state <= R_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // TX: periodic (or triggered) frame; payload snapshot at frame start.
    // ------------------------------------------------------------------------
    localparam int unsigned FRAME_BYTES = TX_PAYLOAD_BYTES + 3;  // sync+seq+payload+csum
    localparam [7:0] SYNC = 8'hA5;

    reg [ACCW-1:0] t_acc;
    reg            t_tick;
    reg [31:0]     period_cnt;
    reg            trig_lat;       // tx_trig while a frame is in flight
    reg [7:0]      seq;

    reg  [8*TX_PAYLOAD_BYTES-1:0] snap;
    reg  [$clog2(FRAME_BYTES+1)-1:0] byte_idx;
    reg  [7:0]     csum;           // running sum; checksum byte = two's complement
    reg  [9:0]     t_shift;        // {stop, data[7:0], start}
    reg  [3:0]     t_bits;         // bits left in the current UART character
    reg            sending;        // frame in flight

    assign tx_busy = sending;

    // current frame byte (combinational pick). pay_idx is always in-range
    // (byte_idx 0/1 and the checksum slot are muxed out of cur_byte).
    localparam int PAYW = $clog2(TX_PAYLOAD_BYTES);
    wire [PAYW-1:0] pay_idx = (byte_idx >= 2 && byte_idx < FRAME_BYTES - 1)
                            ? PAYW'(byte_idx - 2) : '0;
    wire [7:0] pay_byte = snap[8*pay_idx +: 8];
    wire [7:0] cur_byte = (byte_idx == 0)               ? SYNC
                        : (byte_idx == 1)               ? seq
                        : (byte_idx == FRAME_BYTES - 1) ? (~csum + 8'd1)
                                                        : pay_byte;

    // The bit clock free-runs; a character loaded between ticks starts on the
    // next tick (an idle stretch reads as a longer stop bit — legal 8N1).
    wire frame_due = (period_cnt >= TX_PERIOD_CLKS - 1) || trig_lat;

    always @(posedge clk) begin
        if (rst) begin
            uart_tx    <= 1'b1;
            t_acc      <= '0;
            t_tick     <= 1'b0;
            period_cnt <= 32'd0;
            trig_lat   <= 1'b0;
            seq        <= 8'd0;
            snap       <= '0;
            byte_idx   <= '0;
            csum       <= 8'd0;
            t_shift    <= 10'h3FF;
            t_bits     <= 4'd0;
            sending    <= 1'b0;
            aux_ready  <= 1'b0;
        end else begin
            {t_tick, t_acc} <= {1'b0, t_acc} + {1'b0, BAUD_INC};
            aux_ready <= 1'b0;
            if (tx_trig) trig_lat <= 1'b1;
            if (!sending && !frame_due) period_cnt <= period_cnt + 32'd1;

            if (t_bits != 4'd0) begin
                if (t_tick) begin                  // shift the character out
                    uart_tx <= t_shift[0];
                    t_shift <= {1'b1, t_shift[9:1]};
                    t_bits  <= t_bits - 4'd1;
                end
            end else if (sending) begin
                // next telemetry frame byte (start low, data LSB-first, stop high)
                if (byte_idx == FRAME_BYTES) begin
                    sending <= 1'b0;               // frame complete
                    seq     <= seq + 8'd1;
                end else begin
                    t_shift  <= {1'b1, cur_byte, 1'b0};
                    t_bits   <= 4'd10;
                    csum     <= csum + cur_byte;   // checksum term folds in
                    byte_idx <= byte_idx + 1'b1;
                end
            end else if (frame_due && aux_boundary) begin
                period_cnt <= 32'd0;
                trig_lat   <= 1'b0;
                snap       <= tx_payload;          // atomic snapshot
                byte_idx   <= '0;
                csum       <= 8'd0;
                sending    <= 1'b1;
            end else if (aux_valid) begin
                t_shift   <= {1'b1, aux_byte, 1'b0};
                t_bits    <= 4'd10;
                aux_ready <= 1'b1;
            end
        end
    end

endmodule

`default_nettype wire
