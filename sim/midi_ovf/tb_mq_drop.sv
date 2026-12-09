// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// 65-cycle rx_valid burst into the LA 64-deep live-MIDI FIFO must raise
// mq_drop. Slice matches rl_top_mt32.sv / rl_top_cm32l.sv (skid + mq_full
// refuse). Card +mqburst / live drive the same signals on the real tops.
module tb_mq_drop;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;

    logic        rx_valid;
    logic [7:0]  rx_byte;

    localparam int MQD = 64;
    logic [7:0] mq [0:MQD-1];
    logic [6:0] mq_wp, mq_rp;
    wire        mq_empty = (mq_wp == mq_rp);
    wire        mq_full  = (mq_wp[5:0] == mq_rp[5:0]) && (mq_wp[6] != mq_rp[6]);
    logic [7:0] mq_drop;
    logic       mr_midi_v = 1'b0;

    logic       ext_pend;
    logic [7:0] ext_pend_b;
    always_ff @(posedge clk) begin
        if (rst) ext_pend <= 1'b0;
        else if (rx_valid) begin ext_pend <= 1'b1; ext_pend_b <= rx_byte; end
        else if (ext_pend && !mr_midi_v && !mq_full) ext_pend <= 1'b0;
    end
    wire       ext_fire = ext_pend && !mr_midi_v && !mq_full;
    wire       mq_push  = (mr_midi_v && !mq_full) || ext_fire;
    wire [7:0] mq_din   = mr_midi_v ? 8'h00 : ext_pend_b;

    always_ff @(posedge clk) begin
        if (rst) begin
            mq_wp <= '0; mq_drop <= '0;
        end else begin
            if (mq_push) begin
                mq[mq_wp[5:0]] <= mq_din;
                mq_wp <= mq_wp + 7'd1;
            end
            if (((mr_midi_v && mq_full) || (rx_valid && ext_pend))
                && mq_drop != 8'hFF)
                mq_drop <= mq_drop + 8'd1;
        end
    end

    int errors = 0;

    initial begin
        rx_valid = 1'b0; rx_byte = 8'h0;
        mq_rp = '0;
        repeat (4) @(posedge clk);
        rst = 1'b0;
        repeat (2) @(posedge clk);

        for (int i = 0; i < 65; i++) begin
            @(posedge clk);
            rx_valid = 1'b1;
            rx_byte  = 8'(i);
        end
        @(posedge clk);
        rx_valid = 1'b0;
        @(posedge clk);

        if (mq_drop == 8'd0) begin
            $display("FAIL: mq_drop stayed 0 after 65-beat rx_valid burst");
            errors++;
        end else
            $display("mq_drop=%0d after 65-beat rx_valid burst (empty=%0d full=%0d)",
                     mq_drop, mq_empty, mq_full);

        if (errors == 0) $display("tb_mq_drop: ALL PASS");
        else             $display("tb_mq_drop: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #10000;
        $display("tb_mq_drop: TIMEOUT"); errors++; $finish;
    end
endmodule
