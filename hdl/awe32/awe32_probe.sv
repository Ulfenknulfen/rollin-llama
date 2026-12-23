// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// awe32_probe.sv: the AWE32 sound path alone (voices, wave cache, effects) for an
// out-of-context Vivado run: block RAM, LUTs and timing at 64.512 MHz before the card top exists.
module awe32_probe (
    input  wire        clk, rst,
    input  wire        wr_v, input wire [1:0] wr_port, input wire wr_hi, input wire [7:0] wr_cmd, input wire [15:0] wr_data,
    output wire        wr_rdy,
    input  wire        go,
    input  wire        cfg_v, input wire [2:0] cfg_what, input wire [31:0] cfg_val,
    output wire        b_req, output wire [23:0] b_addr, input wire b_gnt, input wire b_valid, input wire [31:0] b_word,
    output wire        done,
    output wire signed [15:0] out_l, out_r
);
    wire rd_req, rd_ack, busy, vdone; wire [23:0] rd_addr; wire [31:0] rd_word; wire [15:0] frames;
    wire signed [31:0] mix_l, mix_r, rev, cho; wire [31:0] hits, misses;
    emu8k_voice u_v (.clk, .rst, .wr_v, .wr_port, .wr_hi, .wr_cmd, .wr_data, .wr_rdy, .go, .busy, .done(vdone),
        .mix_l, .mix_r, .rev, .cho, .frames, .rd_req, .rd_addr, .rd_ack, .rd_word);
    swp00_wcache u_c (.clk, .rst, .rd_req, .rd_addr, .rd_ack, .rd_word, .b_req, .b_addr, .b_gnt, .b_valid, .b_word, .hits, .misses);
    emu8k_fxu u_fx (.clk, .rst, .cfg_v, .cfg_what, .cfg_val, .go(vdone), .in_l(mix_l), .in_r(mix_r), .in_rev(rev), .in_cho(cho),
        .done, .out_l, .out_r);
endmodule
