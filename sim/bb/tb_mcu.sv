// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_mcu.sv: one bb_mcu with its program ROM, for the lockstep test against simavr.
`default_nettype none
module tb_mcu (
    input  wire        clk,
    input  wire        rst,
    input  wire [31:0] allow,
    input  wire [7:0]  pind_in,
    input  wire        rx_wr,
    input  wire [7:0]  rx_byte,
    input  wire [31:0] rx_due,
    output wire        rx_full,
    output wire [31:0] cyc,
    output wire        step_v,
    output wire [2:0]  step_n,
    output wire        step_irq,
    output wire [13:0] step_pc,
    output wire [7:0]  ocr0a, ocr0b, ocr1a, ocr1b
);
    reg [15:0] rom [0:16383];
    initial $readmemh("bb_fw.mem", rom);
    wire [13:0] pm_addr;
    reg  [15:0] pm_rdata;
    always @(posedge clk) pm_rdata <= rom[pm_addr];
    bb_mcu u (
        .clk(clk), .rst(rst), .allow(allow), .cyc(cyc),
        .pm_addr(pm_addr), .pm_rdata(pm_rdata),
        .pind_in(pind_in), .rx_wr(rx_wr), .rx_byte(rx_byte), .rx_due(rx_due), .rx_full(rx_full),
        .ocr0a(ocr0a), .ocr0b(ocr0b), .ocr1a(ocr1a), .ocr1b(ocr1b),
        .step_v(step_v), .step_n(step_n), .step_irq(step_irq), .step_pc(step_pc)
    );
endmodule
`default_nettype wire
