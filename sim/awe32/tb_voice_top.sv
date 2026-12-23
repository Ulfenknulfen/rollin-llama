// tb_voice_top.sv: emu8k_voice with the wave cache (swp00_wcache) in front of a modelled PSRAM burst port
`default_nettype none
module tb_voice_top #(parameter string TDIR = "") (
    input  wire clk, rst,
    input  wire wr_v, input wire [1:0] wr_port, input wire wr_hi, input wire [7:0] wr_cmd, input wire [15:0] wr_data,
    output wire wr_rdy,
    input  wire go, output wire busy, output wire done,
    output wire signed [31:0] mix_l, mix_r, rev, cho,
    output wire b_req, output wire [23:0] b_addr, input wire b_gnt, input wire b_valid, input wire [31:0] b_word,
    output wire [31:0] hits, misses
);
    wire rd_req, rd_ack; wire [23:0] rd_addr; wire [31:0] rd_word; wire [15:0] frames;
    emu8k_voice #(.TDIR(TDIR)) u_v (.clk, .rst, .wr_v, .wr_port, .wr_hi, .wr_cmd, .wr_data, .wr_rdy, .go, .busy, .done,
        .mix_l, .mix_r, .rev, .cho, .frames, .rd_req, .rd_addr, .rd_ack, .rd_word);
    swp00_wcache u_c (.clk, .rst, .rd_req, .rd_addr, .rd_ack, .rd_word, .b_req, .b_addr, .b_gnt, .b_valid, .b_word, .hits, .misses);
endmodule
