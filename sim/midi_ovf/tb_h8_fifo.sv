// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// 8K H8 MIDI FIFO must refuse the 8193rd push, count one drop, and
// keep the oldest byte at the head. CPU is stalled so it never takes.
module tb_h8_fifo;
    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    logic        uart_wr;
    logic [7:0]  uart_wdata;
    logic        rx_valid;
    logic [7:0]  midi_drop;

    h8532_core dut (
        .clk(clk), .rst_n(rst_n),
        .force_valid(1'b0), .force_boot(1'b0),
        .force_r0('0), .force_r1('0), .force_r2('0), .force_r3('0),
        .force_r4('0), .force_r5('0), .force_r6('0), .force_r7('0),
        .force_pc('0), .force_sr('0),
        .force_cp('0), .force_dp('0), .force_ep('0), .force_tp('0), .force_br('0),
        .force_cycles('0),
        .mem_req(), .mem_we(), .mem_addr(), .mem_wdata(),
        .mem_rdata(8'h0), .mem_ack(1'b0),
        .stall(1'b1),
        .uart_wr(uart_wr), .uart_wdata(uart_wdata),
        .irq0_wr(1'b0), .irq0_st(1'b0),
        .ga_wr(1'b0), .ga_line(3'd0), .ga_st(1'b0),
        .dbg_retire(), .sci_re(), .dbg_pc(), .dbg_cp(), .dbg_cycles(),
        .midi_drop(midi_drop)
    );
    assign rx_valid = dut.rx_valid;

    int errors = 0;

    task automatic push(input [7:0] b);
        uart_wdata = b;
        uart_wr = 1'b1;
        @(posedge clk);
        uart_wr = 1'b0;
    endtask

    initial begin
        uart_wr = 1'b0; uart_wdata = 8'h0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        push(8'hA5);
        for (int i = 1; i < 8192; i++)
            push(8'(i));

        if (midi_drop !== 8'd0) begin
            $display("FAIL after 8192: drop=%0d (want 0)", midi_drop);
            errors++;
        end

        push(8'h5A);
        @(posedge clk);
        if (midi_drop !== 8'd1) begin
            $display("FAIL after 8193: drop=%0d (want 1)", midi_drop);
            errors++;
        end
        if (!rx_valid || dut.rx_data !== 8'hA5) begin
            $display("FAIL head: valid=%0d data=%02x (want A5)",
                     rx_valid, dut.rx_data);
            errors++;
        end

        if (errors == 0) $display("tb_h8_fifo: ALL PASS");
        else             $display("tb_h8_fifo: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #200000;
        $display("tb_h8_fifo: TIMEOUT"); errors++; $finish;
    end
endmodule
