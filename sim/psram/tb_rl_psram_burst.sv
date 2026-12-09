// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_psram_burst.sv — rl_psram_ctrl's RD32 linear burst (req_blen) against
// the two behavioural APS6404L models with their protocol/timing checkers.
// =============================================================================
// Random 64-byte-aligned word addresses, blen 0..15, interleaved with single
// RD16/WR16/RD32 requests; every rb_valid word is checked against the chips'
// memories (chip0 = even halfword high byte first, chip1 = odd), the pulse
// count must be blen + 1, rd_word must be the last word, done_tgl toggles once
// per request, and the chips must report no protocol errors. Same plusargs as
// tb_rl_psram for the pad-delay corners.
// =============================================================================
module tb_rl_psram_burst;
    parameter int  PS_HALF_PS = 4069;     // 122.88 MHz
    parameter real CAP_DLY_NS = 1.695;
    parameter int  RD_LAT     = 3;
    real cap_dly = CAP_DLY_NS, a_dout = 0.0, a_din = 0.0, a_taclk = 3.0, a_tkoh = 1.5;
    initial begin
        void'($value$plusargs("cap=%f", cap_dly)); void'($value$plusargs("dout=%f", a_dout)); void'($value$plusargs("din=%f", a_din));
        void'($value$plusargs("taclk=%f", a_taclk)); void'($value$plusargs("tkoh=%f", a_tkoh));
        chip0.d_out = a_dout; chip1.d_out = a_dout; chip0.d_in = a_din; chip1.d_in = a_din;
        chip0.chip.t_aclk = a_taclk; chip1.chip.t_aclk = a_taclk; chip0.chip.t_koh = a_tkoh; chip1.chip.t_koh = a_tkoh;
    end
    logic clk_ps = 0, clk_cap = 0;
    always #(PS_HALF_PS / 1000.0) clk_ps = ~clk_ps;
    initial begin void'($value$plusargs("cap=%f", cap_dly)); #(cap_dly); forever #(PS_HALF_PS / 1000.0) clk_cap = ~clk_cap; end

    logic rst = 1, req_tgl = 0; logic [1:0] req_kind = 0; logic [22:0] req_addr = 0; logic [15:0] req_wdata = 0; logic [3:0] req_blen = 0;
    wire done_tgl, ready, rb_valid, wb_take_tgl; wire [31:0] rd_word, rb_data;
    wire [1:0] ps_clk, ps_ce_n; wire [3:0] ps0_sio, ps1_sio;
    rl_psram_ctrl #(.INIT_WAIT_CLKS(200), .RD_LAT(RD_LAT)) dut (
        .clk(clk_ps), .clk_cap(clk_cap), .rst(rst),
        .req_tgl(req_tgl), .req_kind(req_kind), .req_addr(req_addr), .req_wdata(req_wdata), .req_blen(req_blen),
        .rb_valid(rb_valid), .rb_data(rb_data), .done_tgl(done_tgl), .rd_word(rd_word), .ready(ready),
        .wb_tgl(1'b0), .wb_data(32'd0), .wb_end(1'b0), .wb_take_tgl(wb_take_tgl),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio));
    rl_sim_psram_pads #(.HALF(0)) chip0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.HALF(1)) chip1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));

    function automatic [31:0] mem_word(input int w);      // word w = halfwords 2w (chip0) and 2w+1 (chip1)
        return {chip1.chip.mem[2*w], chip1.chip.mem[2*w+1], chip0.chip.mem[2*w], chip0.chip.mem[2*w+1]};
    endfunction
    int errors = 0, nburst = 0, nwords = 0, pulses = 0; logic [31:0] got[16]; logic done_seen = 0;
    task automatic fail(input string s); errors++; if (errors <= 12) $display("FAIL @%0t: %s", $realtime, s); endtask
    always @(posedge clk_ps) if (rb_valid) begin if (pulses < 16) got[pulses] = rb_data; pulses++; end

    task automatic request(input [1:0] kind, input [22:0] a, input [15:0] d, input [3:0] blen);
        @(posedge clk_ps); req_kind <= kind; req_addr <= a; req_wdata <= d; req_blen <= blen; req_tgl <= ~req_tgl;
        @(posedge clk_ps); while (done_tgl == done_seen) @(posedge clk_ps);
        done_seen = done_tgl; @(posedge clk_ps);
    endtask

    initial begin
        // random contents: hierarchical writes once the models exist
        for (int i = 0; i < 1 << 16; i++) begin chip0.chip.mem[i] = $urandom; chip1.chip.mem[i] = $urandom; end
        repeat (5) @(posedge clk_ps); rst = 0;
        wait (ready); $display("[%0t] ready", $realtime);
        for (int n = 0; n < 400; n++) begin
            int w0; int blen; int kind;
            kind = $urandom % 4;
            if (kind == 0) begin                       // burst read
                blen = $urandom % 16; w0 = ($urandom % 2000) * 16;   // 64-byte aligned word index
                pulses = 0; request(2'd1, w0 * 2, 16'd0, blen); nburst++;
                if (pulses != blen + 1) fail($sformatf("burst @%0d blen %0d: %0d pulses", w0, blen, pulses));
                for (int k = 0; k <= blen && k < 16; k++) begin
                    nwords++;
                    if (got[k] !== mem_word(w0 + k)) fail($sformatf("burst @%0d blen %0d word %0d: got %08x want %08x", w0, blen, k, got[k], mem_word(w0 + k)));
                end
                if (rd_word !== mem_word(w0 + blen)) fail($sformatf("burst @%0d: rd_word %08x want last %08x", w0, rd_word, mem_word(w0 + blen)));
            end else if (kind == 1) begin               // single RD32 (blen 0 path must be unchanged)
                w0 = $urandom % 32000; pulses = 0; request(2'd1, w0 * 2, 16'd0, 4'd0);
                if (rd_word !== mem_word(w0)) fail($sformatf("rd32 @%0d: %08x want %08x", w0, rd_word, mem_word(w0)));
                if (pulses != 1) fail($sformatf("rd32: %0d pulses", pulses));
            end else if (kind == 2) begin               // RD16
                int a; a = $urandom % 64000; request(2'd0, a, 16'd0, 4'd0);
                if (rd_word[15:0] !== (a[0] ? {chip1.chip.mem[a - 1], chip1.chip.mem[a]} : {chip0.chip.mem[a], chip0.chip.mem[a + 1]}))
                    fail($sformatf("rd16 @%0d: %04x", a, rd_word[15:0]));
            end else begin                              // WR16 then read it back
                int a; logic [15:0] d; a = $urandom % 64000; d = $urandom;
                request(2'd2, a, d, 4'd0); request(2'd0, a, 16'd0, 4'd0);
                if (rd_word[15:0] !== d) fail($sformatf("wr16/rd16 @%0d: %04x want %04x", a, rd_word[15:0], d));
            end
        end
        if (chip0.chip.errors + chip1.chip.errors) fail($sformatf("chip protocol errors: %0d / %0d", chip0.chip.errors, chip1.chip.errors));
        $display("bursts %0d, burst words %0d checked; chips: reads %0d/%0d writes %0d/%0d", nburst, nwords, chip0.chip.reads, chip1.chip.reads, chip0.chip.writes, chip1.chip.writes);
        if (errors == 0) $display("tb_rl_psram_burst: ALL PASS"); else $display("tb_rl_psram_burst: %0d FAIL(S)", errors);
        $finish;
    end
    initial begin #20_000_000; $display("tb_rl_psram_burst: TIMEOUT st=%0d cyc=%0d", dut.st, dut.cyc); $finish; end
endmodule
