// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// mu50_ram.sv: the MU50's 64 KB RAM as block RAM: one byte-wide true dual-port
// memory per byte lane (Vivado's template: one process per port), port A the
// CPU, port B the host (battery fill and read-out). Reads are registered.
module mu50_ram_lane (
    input  wire        clk,
    input  wire        a_we, input wire [14:0] a_addr, input wire [7:0] a_d, output reg [7:0] a_q,
    input  wire        b_we, input wire [14:0] b_addr, input wire [7:0] b_d, output reg [7:0] b_q
);
    (* ram_style = "block" *) reg [7:0] mem [0:32767];
    always @(posedge clk) begin
        if (a_we) mem[a_addr] <= a_d;
        a_q <= mem[a_addr];
    end
    always @(posedge clk) begin
        if (b_we) mem[b_addr] <= b_d;
        b_q <= mem[b_addr];
    end
endmodule
`default_nettype wire
