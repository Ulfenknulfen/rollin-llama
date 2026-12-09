// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// Directed check for N5: a compulsory miss must not also increment wv_hit_ctr
// (pcm_engine holds wv_req the cycle after wv_ack; the fill leaves WI+hit).
// Then a replay of the same line is a real hit.
module tb_wv_hit;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;

    logic        wvb_req, wvb_gnt, wvb_rvalid;
    logic [23:0] wvb_addr;
    logic [15:0] wvb_rdata;
    logic [31:0] wvb_rword;
    logic [23:0] wv_miss_ctr, wv_hit_ctr;

    sc55mk1_core dut (
        .clk(clk), .rst(rst), .boot_done(1'b0),
        .bl_hi_req(1'b0), .bl_hi_addr('0), .bl_hi_wdata('0), .bl_hi_ack(), .sel(8'h00),
        .br_addr(), .br_wdata(), .br_rdata('0),
        .br_wreq(), .br_rreq(), .br_enref(), .br_wflag(1'b0), .br_rflag(1'b0),
        .wvb_req(wvb_req), .wvb_addr(wvb_addr),
        .wvb_gnt(wvb_gnt), .wvb_rvalid(wvb_rvalid),
        .wvb_rdata(wvb_rdata), .wvb_rword(wvb_rword),
        .piece(), .arstate(), .done_mask(), .pass_mask(),
        .cur_frames(), .cur_hash(), .injected(),
        .res_sel('0), .res_hash(), .res_frames(),
        .clk_ctr(), .tick_ctr(),
        .wv_miss_ctr(wv_miss_ctr), .wv_hit_ctr(wv_hit_ctr), .wv_wait_ctr(),
        .wv_wait_max(), .wv_gt256_ctr(), .wv_gt2k_ctr(),
        .r2_miss_ctr(), .r2_cyc(), .busy_ctr(), .sv_cyc(), .sr_cyc(), .dr_cyc(),
        .dbg_pc(), .dbg_cp(), .fw_ready(), .turbo(),
        .dbg_pace_stall(), .dbg_pcm_busy(),
        .aud_hold(1'b0), .ext_midi_wr(1'b0), .ext_midi_byte('0),
        .aud_tick(), .aud_n(), .aud_l0(), .aud_r0(), .aud_l1(), .aud_r1()
    );

    // Dummy wave port: grant next cycle, data the cycle after.
    always_ff @(posedge clk) begin
        if (rst) begin
            wvb_gnt <= 1'b0; wvb_rvalid <= 1'b0;
            wvb_rdata <= '0; wvb_rword <= '0;
        end else begin
            wvb_gnt    <= wvb_req;
            wvb_rvalid <= wvb_gnt;
            wvb_rword  <= 32'hA5A5_5A5A;
            wvb_rdata  <= 16'h5A5A;
        end
    end

    int errors = 0;

    initial begin
        repeat (4) @(posedge clk);
        rst = 0;
        repeat (2) @(posedge clk);

        // Compulsory miss: hold wv_req through the fill (engine behavior).
        force dut.wv_req  = 1'b1;
        force dut.wv_a    = 24'h000010;
        force dut.wv_slot = 5'd3;
        wait (dut.wv_ack);
        @(posedge clk);          // engine still high the cycle after ack
        release dut.wv_req;
        force dut.wv_req = 1'b0;
        @(posedge clk);
        if (wv_hit_ctr !== 24'd0 || wv_miss_ctr !== 24'd1) begin
            $display("FAIL after miss: hits=%0d misses=%0d (want 0/1)",
                     wv_hit_ctr, wv_miss_ctr);
            errors++;
        end

        // Replay of the same line: one hit, no new miss.
        force dut.wv_req = 1'b1;
        wait (dut.wv_ack);
        @(posedge clk);
        release dut.wv_req;
        force dut.wv_req = 1'b0;
        @(posedge clk);
        if (wv_hit_ctr !== 24'd1 || wv_miss_ctr !== 24'd1) begin
            $display("FAIL after replay: hits=%0d misses=%0d (want 1/1)",
                     wv_hit_ctr, wv_miss_ctr);
            errors++;
        end

        release dut.wv_req; release dut.wv_a; release dut.wv_slot;
        if (errors == 0) $display("tb_wv_hit: ALL PASS");
        else             $display("tb_wv_hit: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #10000;
        $display("tb_wv_hit: TIMEOUT"); errors++; $finish;
    end
endmodule
