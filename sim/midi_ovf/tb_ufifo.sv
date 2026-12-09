// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// mk2 live path is ufifo (H8 uart_wr is tied off). Fill 8192+1, drop==1,
// head still the oldest byte. pace_stall holds CPU/SM so nothing consumes.
module tb_ufifo;
    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    logic        uart_wr;
    logic [7:0]  uart_wdata;
    logic [7:0]  midi_drop;

    synth_top_mk2 dut (
        .clk(clk), .rst_n(rst_n),
        .rom_sm_we(1'b0), .rom_sm_waddr('0), .rom_sm_wdata('0),
        .force_valid(1'b0), .force_pc('0), .force_cp('0),
        .uart_wr(uart_wr), .uart_wdata(uart_wdata),
        .pace_stall(1'b1), .overlap(1'b0),
        .mem_req(), .mem_we(), .mem_addr(), .mem_wdata(),
        .mem_rdata(8'h0), .mem_ack(1'b0),
        .wv_req(), .wv_a(), .wv_slot(), .wv_data(8'h0), .wv_ack(1'b0),
        .samp_tick(), .samp_n(), .samp_l0(), .samp_r0(), .samp_l1(), .samp_r1(),
        .pcm_busy(), .pcm_section(), .wq_draining(),
        .dbg_retire(), .u1_rxen(), .dbg_pc(), .dbg_cp(), .dbg_cycles(),
        .dbg_sm_cycles(),
        .midi_drop(midi_drop)
    );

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
        if (!dut.sm_uart_avail || dut.sm_uart_byte !== 8'hA5) begin
            $display("FAIL head: avail=%0d data=%02x (want A5)",
                     dut.sm_uart_avail, dut.sm_uart_byte);
            errors++;
        end

        if (errors == 0) $display("tb_ufifo: ALL PASS");
        else             $display("tb_ufifo: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #200000;
        $display("tb_ufifo: TIMEOUT"); errors++; $finish;
    end
endmodule
