// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mt32_outbuf with a chip model that renders a running count and takes a
// varying number of clocks per tick. Beside it, the single holding register
// the buffer replaced, on the same load, to show what it cost.
`timescale 1ns/1ps
`default_nettype none
module tb_mt32_outbuf;
    localparam int FRAME = 768;
    logic clk = 0, rst = 1; always #20 clk = ~clk;

    logic [9:0] div = 0; logic tick = 0;
    always @(posedge clk) begin
        if (rst) begin div <= 0; tick <= 0; end
        else begin tick <= (div == FRAME - 1); div <= (div == FRAME - 1) ? 10'd0 : div + 10'd1; end
    end

    int load = 400;                      // clocks the next tick takes
    // ---- new: queue + FIFO
    logic busy = 0, sv = 0; int left = 0; logic [95:0] n = 0;
    wire pend, ov, rep, fresh, drop; wire [95:0] q;
    wire go = pend && !busy;
    always @(posedge clk) begin
        sv <= 0;
        if (rst) begin busy <= 0; n <= 0; end
        else if (go) begin busy <= 1; left <= load; end
        else if (busy) begin left <= left - 1; if (left == 1) begin busy <= 0; sv <= 1; n <= n + 1; end end
    end
    mt32_outbuf dut (.clk, .rst, .tick, .pend, .go, .s_valid(sv), .s_data(n),
        .out_data(q), .out_valid(ov), .repeat_p(rep), .fresh_p(fresh), .drop_p(drop));
    // ---- old: one pending flag, one holding register
    logic obusy = 0, osv = 0, opend = 0; int oleft = 0; logic [95:0] on = 0, oh = 0, oo = 0; logic oov = 0;
    wire ogo = opend && !obusy;
    always @(posedge clk) begin
        osv <= 0; oov <= tick;
        if (rst) begin obusy <= 0; on <= 0; opend <= 0; oh <= 0; end
        else begin
            if (tick && !ogo) opend <= 1; else if (ogo && !tick) opend <= 0;
            if (ogo) begin obusy <= 1; oleft <= load; end
            else if (obusy) begin oleft <= oleft - 1; if (oleft == 1) begin obusy <= 0; osv <= 1; on <= on + 1; end end
            if (osv) oh <= on;
        end
    end

    int fails = 0, frames = 0, reps = 0, skips = 0, oreps = 0, oskips = 0, drops = 0, since = 0;
    logic [95:0] last = 0, olast = 0;
    always @(posedge clk) if (!rst) begin
        since <= since + 1;
        if (drop) drops++;
        if (ov) begin
            if (frames > 0 && since != FRAME - 1) begin fails++; $display("FAIL cadence %0d", since); end
            since <= 0; frames++;
            if (last != 0) begin if (q == last) reps++; else if (q != last + 1) skips++; end
            last = q;
        end
        if (oov) begin
            if (olast != 0) begin if (oh == olast) oreps++; else if (oh != olast + 1) oskips++; end
            olast = oh;
        end
    end
    task automatic ck(input bit ok, input string s);
        if (!ok) begin fails++; $display("FAIL %s: repeats %0d skips %0d drops %0d", s, reps, skips, drops); end
    endtask
    task automatic clr; reps = 0; skips = 0; oreps = 0; oskips = 0; drops = 0; endtask
    // frames ticks at a load; late of every `of` frames take `slow` clocks
    task automatic run(input int nf, input int base, input int slow, input int late, input int of);
        for (int i = 0; i < nf; i++) begin load = (i % of) < late ? slow : base; @(posedge tick); end
    endtask

    initial begin
        repeat (5) @(posedge clk); rst <= 0;
        run(200, 400, 400, 0, 1); ck(reps == 0 && skips == 0 && drops == 0 && last > 180, "light load");
        ck(frames - int'(last) <= 10, "latency");
        clr(); run(4000, 500, 1100, 1, 16); run(40, 400, 400, 0, 1);
        $display("single late ticks:  old %0d repeats %0d skips, new %0d %0d", oreps, oskips, reps, skips);
        ck(oreps > 100 && oskips > 100, "the old scheme shows the fault"); ck(reps == 0 && skips == 0 && drops == 0, "single late ticks");
        clr(); run(4000, 600, 1500, 5, 60); run(40, 400, 400, 0, 1);
        $display("bursts of late ticks: old %0d repeats %0d skips, new %0d %0d", oreps, oskips, reps, skips);
        ck(reps == 0 && skips == 0 && drops == 0, "bursts");
        clr(); for (int i = 0; i < 20000; i++) begin load = ($urandom_range(0, 9) < 2) ? $urandom_range(800, 1600) : $urandom_range(300, 740); @(posedge tick); end
        run(40, 400, 400, 0, 1);
        $display("random load:        old %0d repeats %0d skips, new %0d %0d", oreps, oskips, reps, skips);
        ck(reps == 0 && skips == 0 && drops == 0, "random load");
        // one stall longer than the buffer: repeats, but nothing is skipped, and deeper afterwards
        clr(); load = FRAME * 11; @(posedge tick); run(100, 400, 400, 0, 1);
        ck(reps > 0 && reps < 8 && skips == 0 && drops == 0, "a long stall");
        clr(); load = FRAME * 11; @(posedge tick); run(100, 400, 400, 0, 1); ck(reps == 0 && skips == 0 && drops == 0, "the same stall again");
        // hopeless overload: samples lost, cadence kept, clean afterwards
        clr(); run(400, 1000, 1000, 0, 1); ck(drops > 0, "overload counted"); run(60, 400, 400, 0, 1);
        clr(); run(500, 400, 400, 0, 1); ck(reps == 0 && skips == 0 && drops == 0, "clean after the overload");
        if (fails == 0) $display("MT32-OUTBUF-PASS (%0d frames)", frames); else $fatal(1, "MT32-OUTBUF-FAIL %0d", fails);
        $finish;
    end
endmodule
`default_nettype wire
