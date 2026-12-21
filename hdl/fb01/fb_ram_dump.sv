// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// fb_ram_dump.sv: the FB-01's 16 KB RAM out to the RP2040, for its "battery".
// =============================================================================
// On req (a pulse; ignored while a dump runs) the whole RAM goes out as 256
// packets of 64 bytes on an aux byte stream (rl_aux_mux / rl_uart), read
// through the RAM's second port while the FB-01 runs. The RP2040 stores it
// in flash and pushes it back before the next start (fw/rp2040/core/
// fb01_bat.c), so the FB-01 keeps its setups and voices like one with a
// battery. A dump is no snapshot: what the firmware writes meanwhile may be
// in it or not, as with a real FB-01 switched off while it plays.
//
// Packet (fixed length 69, delimited by its sync byte; CRC-16/CCITT-FALSE
// over every preceding byte, low byte first):
//   0      0xAA sync
//   1      seq     8-bit, counts packets
//   2      page    0..255: RAM bytes page*64 .. page*64+63
//   3..66  the 64 bytes
//   67..68 crc16
//
// RAM read: rd_a out, rd_q two cycles later (rl_fb01's port B).
// =============================================================================
`default_nettype none

module fb_ram_dump (
    input  wire        clk,
    input  wire        rst,
    input  wire        req,
    output reg  [13:0] rd_a,
    input  wire [7:0]  rd_q,
    output reg  [7:0]  s_byte,
    output reg         s_valid,      // level: s_byte may be taken
    input  wire        s_ready,      // pulse: s_byte was taken
    output wire        s_boundary,   // no packet in flight
    output wire        busy
);
    localparam [7:0] SYNC   = 8'hAA;
    localparam int   PK_LEN = 69;

    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x;
        x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++)
            x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        crc16 = x;
    endfunction

    typedef enum logic [1:0] { S_IDLE, S_FETCH, S_PRESENT, S_WAIT } st_e;
    st_e        state;
    reg  [7:0]  page, seq;
    reg  [6:0]  k;                 // fetch: address count 0..65 (latency 2)
    reg  [7:0]  buf_ [0:63];
    reg  [6:0]  idx;
    reg  [15:0] crc;

    assign busy       = state != S_IDLE;
    assign s_boundary = state == S_IDLE || state == S_FETCH || (state == S_PRESENT && idx == 7'd0);

    logic [7:0] cur_byte;
    always_comb begin
        if      (idx == 7'd0)  cur_byte = SYNC;
        else if (idx == 7'd1)  cur_byte = seq;
        else if (idx == 7'd2)  cur_byte = page;
        else if (idx == 7'd67) cur_byte = crc[7:0];
        else if (idx == 7'd68) cur_byte = crc[15:8];
        else                   cur_byte = buf_[6'(idx - 7'd3)];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; page <= '0; seq <= '0; k <= '0; idx <= '0; crc <= 16'hFFFF;
            rd_a <= '0; s_byte <= '0; s_valid <= 1'b0;
        end else case (state)
            S_IDLE: if (req) begin page <= '0; k <= '0; state <= S_FETCH; end

            S_FETCH: begin
                if (k < 7'd64) rd_a <= {page, k[5:0]};
                if (k >= 7'd3) buf_[6'(k - 7'd3)] <= rd_q;   // rd_a registered here, then two cycles
                if (k == 7'd66) begin idx <= '0; crc <= 16'hFFFF; state <= S_PRESENT; end
                else k <= k + 7'd1;
            end

            S_PRESENT: begin
                s_byte  <= cur_byte;
                s_valid <= 1'b1;
                if (idx < 7'(PK_LEN - 2)) crc <= crc16(crc, cur_byte);
                state <= S_WAIT;
            end

            S_WAIT: if (s_ready) begin
                s_valid <= 1'b0;
                if (idx == 7'(PK_LEN - 1)) begin
                    seq <= seq + 8'd1;
                    if (page == 8'd255) state <= S_IDLE;
                    else begin page <= page + 8'd1; k <= '0; state <= S_FETCH; end
                end else begin
                    idx <= idx + 7'd1;
                    state <= S_PRESENT;
                end
            end

            default: state <= S_IDLE;
        endcase
    end
endmodule

`default_nettype wire
