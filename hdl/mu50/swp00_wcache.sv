// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// swp00_wcache.sv: the wave-ROM cache in front of the PSRAM for swp00_awm:
// 8 KB, 2-way set associative, 16-byte lines (256 sets), LRU, read only.
//
// Word port (the AWM's): rd_req held with rd_addr (byte address; the aligned
// 32-bit word that holds it is read) until rd_ack, which is high for one clock
// with rd_word valid. A hit acks the clock after the request is seen, so a
// word every two clocks; a miss fills the line with one 4-word burst first.
//
// Burst port: b_req held with b_addr (byte address of the line) until b_gnt;
// then four b_valid pulses bring the line's 32-bit words in order, each
// little-endian (byte 0 of the line in bits 7:0 of the first word).
// =============================================================================
module swp00_wcache (
    input  wire        clk, rst,
    input  wire        rd_req,
    input  wire [23:0] rd_addr,
    output wire        rd_ack,
    output wire [31:0] rd_word,
    output reg         b_req,
    output reg  [23:0] b_addr,
    input  wire        b_gnt,
    input  wire        b_valid,
    input  wire [31:0] b_word,
    output reg  [31:0] hits, misses
);
    (* ram_style = "distributed" *) reg [12:0] tag0 [0:255], tag1 [0:255];   // {valid, tag[11:0]}
    reg [255:0] lru;                                                        // 1: way 0 was used last
    (* ram_style = "block" *) reg [31:0] data [0:2047];                    // {way, set, word}
    initial for (int n = 0; n < 256; n++) begin tag0[n] = 13'd0; tag1[n] = 13'd0; end

    wire [7:0]  set = rd_addr[11:4];
    wire [11:0] tg  = rd_addr[23:12];
    wire        h0  = tag0[set] == {1'b1, tg};
    wire        h1  = tag1[set] == {1'b1, tg};

    localparam [2:0] C_IDLE = 0, C_READ = 1, C_OUT = 2, C_BURST = 3, C_FILL = 4, C_DONE = 5;
    reg [2:0]  st;
    reg        way;
    reg [1:0]  fw;                                     // fill word
    reg [31:0] q;
    assign rd_ack = (st == C_OUT);
    assign rd_word = q;

    always @(posedge clk) begin
        if (rst) begin
            st <= C_IDLE; b_req <= 1'b0; lru <= '0; hits <= 0; misses <= 0;
        end else case (st)
        C_IDLE: if (rd_req) begin
            if (h0 || h1) begin
                way <= h1; lru[set] <= h0; q <= data[{h1, set, rd_addr[3:2]}];
                hits <= hits + 1; st <= C_OUT;
            end else begin
                way <= lru[set];                       // the way not used last
                b_req <= 1'b1; b_addr <= {rd_addr[23:4], 4'd0};
                misses <= misses + 1; st <= C_BURST;
            end
        end
        C_OUT: st <= C_IDLE;                           // the requester takes rd_word and moves on
        C_BURST: if (b_gnt) begin b_req <= 1'b0; fw <= 2'd0; st <= C_FILL; end
        C_FILL: if (b_valid) begin
            data[{way, set, fw}] <= b_word;
            fw <= fw + 2'd1;
            if (fw == 2'd3) begin
                if (way) tag1[set] <= {1'b1, tg}; else tag0[set] <= {1'b1, tg};
                st <= C_IDLE;                          // the lookup now hits
            end
        end
        default: st <= C_IDLE;
        endcase
    end
endmodule
`default_nettype wire
