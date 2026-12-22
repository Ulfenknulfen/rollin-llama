// awm_top.sv (sim only): swp00_awm with its wave cache, the burst port out
`default_nettype none
module awm_top (
    input  wire clk, rst,
    input  wire wr_v, input wire [10:0] wr_addr, input wire [7:0] wr_data,
    input  wire go, input wire [31:0] sample_counter,
    output wire busy, output wire done,
    output wire signed [31:0] o_dry_l, o_dry_r, o_rev, o_cho_l, o_cho_r, o_var_l, o_var_r,
    output wire b_req, output wire [23:0] b_addr, input wire b_gnt, input wire b_valid, input wire [31:0] b_word,
    output wire [31:0] hits, misses
);
    wire rd_req, rd_ack; wire [23:0] rd_addr; wire [31:0] rd_word; wire [7:0] rd_data;
    swp00_awm u_awm (.clk, .rst, .wr_v, .wr_addr, .wr_data, .rd_addr(11'd0), .rd_data, .go, .sample_counter, .busy, .done,
        .o_dry_l, .o_dry_r, .o_rev, .o_cho_l, .o_cho_r, .o_var_l, .o_var_r,
        .rd_req, .rd_byte_addr(rd_addr), .rd_ack, .rd_word);
    swp00_wcache u_wc (.clk, .rst, .rd_req, .rd_addr, .rd_ack, .rd_word, .b_req, .b_addr, .b_gnt, .b_valid, .b_word, .hits, .misses);
endmodule
`default_nettype wire
