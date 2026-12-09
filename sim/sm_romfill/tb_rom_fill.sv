// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// sm37450_core ROM-cache tag must stay the fill_p1 address even if
// pm_addr changes mid-fill (the CPU holds it; this bench does not).
module tb_rom_fill;
    logic clk = 0; always #5 clk = ~clk;
    logic rst_n = 0;

    logic        rom_sm_we;
    logic [9:0]  rom_sm_waddr;
    logic [31:0] rom_sm_wdata;

    sm37450_core dut (
        .clk(clk), .rst_n(rst_n),
        .rom_sm_we(rom_sm_we), .rom_sm_waddr(rom_sm_waddr),
        .rom_sm_wdata(rom_sm_wdata),
        .h8_req(1'b0), .h8_we(1'b0), .h8_addr('0), .h8_wdata('0),
        .h8_rdata(), .h8_ack(),
        .uart_avail(1'b0), .uart_byte('0), .uart_consume(), .u1_rxen(),
        .ga5(),
        .step(1'b0), .busy(), .retire(), .dbg_pc(), .dbg_cycles()
    );

    int errors = 0;

    task automatic poke_rom(input [9:0] a, input [31:0] d);
        rom_sm_waddr = a;
        rom_sm_wdata = d;
        rom_sm_we = 1'b1;
        @(posedge clk);
        rom_sm_we = 1'b0;
    endtask

    initial begin
        rom_sm_we = 1'b0; rom_sm_waddr = '0; rom_sm_wdata = '0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;

        poke_rom(10'h010, 32'hA1B2_C3D4);
        poke_rom(10'h020, 32'h1122_3344);

        // Reset-vector fetch (0xFFFE/FFFF) owns the cache first; wait it out.
        repeat (16) @(posedge clk);
        wait (!dut.busy && !dut.fill_p1 && !dut.fill_p2);
        @(posedge clk);

        force dut.u_cpu.pm_req  = 1'b1;
        force dut.u_cpu.pm_addr = 12'h040;    // word 0x10

        wait (dut.fill_p1);                   // in fill_p1
        force dut.u_cpu.pm_addr = 12'h080;    // word 0x20, still p1

        wait (dut.fill_p2);
        wait (!dut.fill_p2);                  // commit NBA has landed
        @(negedge clk);
        if (dut.cache_a !== 10'h010 || dut.cache_w !== 32'hA1B2_C3D4) begin
            $display("FAIL mid-fill: cache_a=%03x cache_w=%08x (want 010/A1B2C3D4)",
                     dut.cache_a, dut.cache_w);
            errors++;
        end

        if (dut.hit) begin
            $display("FAIL: word 0x20 hit after a fill of word 0x10");
            errors++;
        end

        force dut.u_cpu.pm_addr = 12'h040;
        @(negedge clk);
        if (!dut.hit || dut.pm_data !== 8'hD4) begin
            $display("FAIL replay: hit=%0d pm_data=%02x (want 1/D4)",
                     dut.hit, dut.pm_data);
            errors++;
        end

        release dut.u_cpu.pm_req; release dut.u_cpu.pm_addr;
        if (errors == 0) $display("tb_rom_fill: ALL PASS");
        else             $display("tb_rom_fill: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #10000;
        $display("tb_rom_fill: TIMEOUT"); errors++; $finish;
    end
endmodule
