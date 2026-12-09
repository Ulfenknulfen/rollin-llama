// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_bulk_rx.sv — unit test for the Rollin' Llama bulk-link receiver.
//
// A master BFM drives the quad link pins exactly as the RP2040 PIO will
// (nibbles changed on the falling edge, sampled by the DUT on the rising
// edge, CS raised only after the clock stops); a core BFM answers the
// bl_hi_* handshake like sc55mk1_core or rl_top_mt32 (registered 1-cycle ack after
// a programmable service delay) and records every write. Tests:
//   1. paced WRITE frame: exact {addr,data} sequence, auto-increment
//   2. mid-frame clock pause (DMA stall) — data intact
//   3. two frames continuing an address range
//   4. DONE ordering: boot_done only after ALL prior writes are acked
//   5. unknown CMD frame: swallowed, err_cnt++
//   6. dangling odd payload byte: halfwords before it land, err_cnt++
//   7. full-rate overrun with a slow core: drops counted, survivors intact
//      (wr_cnt == delivered, err_cnt == sent - delivered), link recovers
// =============================================================================

module tb_rl_bulk_rx;
    // clk_sys at 36.864 MHz, below the card's 40.96 / 49.152; the
    // drain-vs-push ratio under test has the same shape at all three
    logic clk = 0; always #13.5635 clk = ~clk;
    logic rst = 1;

    // bulk link pins, driven by the master BFM (no free-running clock)
    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;

    // bl_hi port + status
    logic        bl_hi_req;
    logic [23:0] bl_hi_addr;
    logic [15:0] bl_hi_wdata;
    logic        bl_hi_ack;
    logic        boot_done;
    logic [7:0]  err_cnt;
    logic [15:0] wr_cnt;

    rl_bulk_rx dut (
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .clk(clk), .rst(rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done), .err_cnt(err_cnt), .wr_cnt(wr_cnt),
        .vol_idx(vol_idx), .vol_tgl(vol_tgl), .ps_base(ps_base),
        .an_mode(an_mode), .an_tgl(an_tgl), .sel(sel), .knob(knob)
    );
    wire [6:0] vol_idx;
    wire       vol_tgl;
    wire [6:0] ps_base;
    wire [1:0] an_mode;
    wire       an_tgl;
    wire [7:0] sel;
    wire [9:0] knob;

    int errors = 0;

    // ------------------------------------------------------------------------
    // Core BFM: the sc55mk1_core / rl_top_mt32 bl_hi service loop: sees req, waits
    // svc_delay clocks (the PSRAM write round-trip), pulses ack one cycle.
    // Records every accepted write.
    // ------------------------------------------------------------------------
    int svc_delay = 8;
    logic [23:0] got_addr [$];
    logic [15:0] got_data [$];

    initial begin
        bl_hi_ack = 0;
        forever begin
            @(posedge clk);
            if (bl_hi_req && !bl_hi_ack) begin
                repeat (svc_delay) @(posedge clk);
                got_addr.push_back(bl_hi_addr);
                got_data.push_back(bl_hi_wdata);
                bl_hi_ack <= 1'b1;
                @(posedge clk);
                bl_hi_ack <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------------
    // Master BFM (RP2040 PIO model). half_ns = half bit-clock period
    // (25 ns = 20 MHz). Data changes on the falling edge, DUT samples rising.
    // ------------------------------------------------------------------------
    task automatic clock_nibble(input [3:0] n, input int half_ns);
        bl_d = n;  #(half_ns);
        bl_clk = 1; #(half_ns);
        bl_clk = 0;
    endtask

    task automatic send_byte(input [7:0] b, input int half_ns);
        clock_nibble(b[7:4], half_ns);   // high nibble first
        clock_nibble(b[3:0], half_ns);
    endtask

    // gap_ns: extra idle inserted after each halfword (sender pacing)
    task automatic send_frame(input [7:0] cmd_b, input [23:0] addr,
                              input byte payload [$], input int half_ns,
                              input int gap_ns, input int pause_at = -1);
        int k;
        bl_cs = 0; #(2*half_ns);
        send_byte(cmd_b, half_ns);
        send_byte(addr[23:16], half_ns);
        send_byte(addr[15:8],  half_ns);
        send_byte(addr[7:0],   half_ns);
        for (k = 0; k < payload.size(); k++) begin
            if (k == pause_at) #4000;                 // mid-frame DMA stall
            send_byte(payload[k], half_ns);
            if ((k % 2) == 1 && gap_ns > 0) #(gap_ns);
        end
        #(2*half_ns);                                 // clock stopped...
        bl_cs = 1; #(4*half_ns);                      // ...then CS rises
    endtask

    task automatic send_write(input [23:0] addr, input logic [15:0] hws [$],
                              input int half_ns, input int gap_ns,
                              input int pause_at = -1);
        byte p [$];
        foreach (hws[k]) begin
            p.push_back(hws[k][7:0]);                 // low byte first
            p.push_back(hws[k][15:8]);
        end
        send_frame(8'hA5, addr, p, half_ns, gap_ns, pause_at);
    endtask

    task automatic send_done(input int half_ns);
        byte none [$];
        send_frame(8'h5A, 24'd0, none, half_ns, 0);
    endtask

    // wait until the drain side is quiet, plus counter-sync settle
    task automatic drain_settle();
        int quiet;
        quiet = 0;
        while (quiet < 40) begin
            @(posedge clk);
            quiet = (bl_hi_req || bl_hi_ack) ? 0 : quiet + 1;
        end
    endtask

    function automatic logic [15:0] pat(input int i);
        pat = 16'hC0DE ^ 16'(i * 16'h2317);
    endfunction

    task automatic chk_seq(input [23:0] base, input int n, input int ofs,
                           input string what);
        int k;
        if (got_addr.size() != ofs + n) begin
            $display("FAIL %s: got %0d writes, expected %0d", what,
                     got_addr.size() - ofs, n);
            errors++;
            return;
        end
        for (k = 0; k < n; k++)
            if (got_addr[ofs+k] !== base + k || got_data[ofs+k] !== pat(ofs+k)) begin
                $display("FAIL %s word %0d: @%06x=%04x, expected @%06x=%04x", what, k,
                         got_addr[ofs+k], got_data[ofs+k], base + k, pat(ofs+k));
                errors++;
            end
    endtask

    logic [15:0] hws [$];
    int k, base_cnt;
    logic [7:0] err_base;
    initial begin
        repeat (6) @(posedge clk);
        rst = 0;
        repeat (6) @(posedge clk);

        // ---- 1. paced write, 32 halfwords (gap ~ core drain rate) ----------
        hws.delete(); for (k = 0; k < 32; k++) hws.push_back(pat(k));
        send_write(24'h001000, hws, 25, 400);
        drain_settle();
        chk_seq(24'h001000, 32, 0, "paced frame");
        if (err_cnt !== 8'd0) begin $display("FAIL: err_cnt %0d after clean frame", err_cnt); errors++; end

        // ---- 2. mid-frame clock pause ---------------------------------------
        hws.delete(); for (k = 32; k < 48; k++) hws.push_back(pat(k));
        send_write(24'h001020, hws, 25, 400, 16);     // stall mid-payload
        drain_settle();
        chk_seq(24'h001020, 16, 32, "paused frame");

        // ---- 3. continuation frame (new header, contiguous range) ----------
        hws.delete(); for (k = 48; k < 56; k++) hws.push_back(pat(k));
        send_write(24'h001030, hws, 25, 400);
        drain_settle();
        chk_seq(24'h001030, 8, 48, "continuation frame");

        // ---- 4. DONE ordering ----------------------------------------------
        if (boot_done) begin $display("FAIL: boot_done before DONE frame"); errors++; end
        hws.delete(); for (k = 56; k < 64; k++) hws.push_back(pat(k));
        fork
            begin
                send_write(24'h001038, hws, 25, 0);   // unpaced small frame
                send_done(25);
            end
            begin
                @(posedge boot_done);
                if (got_data.size() != 64) begin
                    $display("FAIL: boot_done with %0d/64 writes delivered", got_data.size());
                    errors++;
                end
            end
        join
        drain_settle();
        chk_seq(24'h001038, 8, 56, "pre-DONE frame");
        if (!boot_done) begin $display("FAIL: boot_done never rose"); errors++; end

        // ---- 5. unknown CMD -------------------------------------------------
        base_cnt = got_addr.size();
        hws.delete(); for (k = 0; k < 4; k++) hws.push_back(16'hDEAD);
        begin
            byte p [$];
            foreach (hws[k2]) begin p.push_back(hws[k2][7:0]); p.push_back(hws[k2][15:8]); end
            send_frame(8'hFF, 24'h002000, p, 25, 0);
        end
        drain_settle();
        if (got_addr.size() != base_cnt) begin
            $display("FAIL: bad-CMD frame delivered %0d writes", got_addr.size() - base_cnt);
            errors++;
        end
        if (err_cnt !== 8'd1) begin $display("FAIL: err_cnt %0d after bad CMD (want 1)", err_cnt); errors++; end

        // ---- 6. dangling odd byte ------------------------------------------
        base_cnt = got_addr.size();
        begin
            byte p [$];
            p.push_back(8'h11); p.push_back(8'h22);   // one full halfword 0x2211
            p.push_back(8'h33);                       // dangling
            send_frame(8'hA5, 24'h003000, p, 25, 400);
        end
        drain_settle();
        if (got_addr.size() != base_cnt + 1 || got_data[base_cnt] !== 16'h2211) begin
            $display("FAIL: dangling-byte frame delivery wrong"); errors++;
        end
        if (err_cnt !== 8'd2) begin $display("FAIL: err_cnt %0d after dangling byte (want 2)", err_cnt); errors++; end

        // ---- 7. full-rate overrun with slow core, then recovery ------------
        svc_delay = 40;                               // ~15x link halfword rate
        base_cnt = got_addr.size();
        hws.delete(); for (k = 0; k < 96; k++) hws.push_back(pat(k));
        send_write(24'h004000, hws, 25, 0);           // no pacing: must overrun
        drain_settle();
        begin
            int delivered, dropped;
            delivered = got_addr.size() - base_cnt;   // assigned at runtime — a
            dropped   = 96 - delivered;               // static initializer runs at t=0
            if (dropped <= 0) begin
                $display("FAIL: overrun test did not overrun (delivered %0d)", delivered);
                errors++;
            end
            if (err_cnt !== 8'(2 + dropped)) begin
                $display("FAIL: err_cnt %0d, want 2+%0d drops", err_cnt, dropped);
                errors++;
            end
            // survivors must be a prefix-free ordered subsequence with correct
            // addr/data pairing (holes allowed, corruption not)
            for (k = 0; k < delivered; k++) begin
                automatic int idx = got_addr[base_cnt+k] - 24'h004000;
                if (idx < 0 || idx >= 96 || got_data[base_cnt+k] !== pat(idx)) begin
                    $display("FAIL: overrun survivor %0d corrupt (@%06x=%04x)",
                             k, got_addr[base_cnt+k], got_data[base_cnt+k]);
                    errors++;
                end
            end
            // wr_cnt counts ALL accepted halfwords since reset:
            // 32+16+8+8 (tests 1-4) + 1 (test 6) + delivered (test 7)
            if (wr_cnt !== 16'(65 + delivered)) begin
                $display("FAIL: wr_cnt %0d, want %0d", wr_cnt, 65 + delivered);
                errors++;
            end
        end

        // recovery: a clean paced frame after the overrun
        svc_delay = 8;
        base_cnt = got_addr.size();
        hws.delete(); for (k = 0; k < 8; k++) hws.push_back(pat(k));
        send_write(24'h005000, hws, 25, 400);
        drain_settle();
        if (got_addr.size() != base_cnt + 8 || got_data[base_cnt] !== pat(0)) begin
            $display("FAIL: post-overrun recovery frame wrong"); errors++;
        end

        // ---- 8. DAC volume register (post-DONE): consumed, never forwarded ----
        if (vol_idx !== 7'd127 || vol_tgl !== 1'b0) begin
            $display("FAIL: vol reset state %0d/%0d (want 127/0)", vol_idx, vol_tgl); errors++;
        end
        base_cnt = got_addr.size();
        err_base = err_cnt;
        hws.delete(); hws.push_back(16'h0040);
        send_write(24'hFFFF00, hws, 25, 0);
        drain_settle();
        if (vol_idx !== 7'd64 || vol_tgl !== 1'b1) begin
            $display("FAIL: vol write 64: idx %0d tgl %0d", vol_idx, vol_tgl); errors++;
        end
        hws.delete(); hws.push_back(16'hFF80);            // upper bits ignored: 0x80 & 0x7F = 0
        send_write(24'hFFFF00, hws, 25, 0);
        drain_settle();
        if (vol_idx !== 7'd0 || vol_tgl !== 1'b0) begin
            $display("FAIL: vol write 0: idx %0d tgl %0d", vol_idx, vol_tgl); errors++;
        end
        if (got_addr.size() != base_cnt) begin
            $display("FAIL: volume writes reached bl_hi (%0d extra)", got_addr.size() - base_cnt); errors++;
        end
        // a neighbouring address is NOT the register: forwarded as a normal write
        hws.delete(); hws.push_back(16'h007F);
        send_write(24'hFFFF01, hws, 25, 0);
        drain_settle();
        if (got_addr.size() != base_cnt + 1 || got_addr[base_cnt] !== 24'hFFFF01 || vol_idx !== 7'd0) begin
            $display("FAIL: 0xFFFF01 not forwarded / altered vol"); errors++;
        end
        if (err_cnt !== err_base) begin $display("FAIL: err_cnt moved %0d -> %0d on volume writes", err_base, err_cnt); errors++; end

        // ---- 9. PSRAM base register (resident map): consumed, never forwarded,
        //         ordered with the data around it through the fifo ----
        if (ps_base !== 7'd0) begin $display("FAIL: ps_base reset %0d (want 0)", ps_base); errors++; end
        base_cnt = got_addr.size();
        hws.delete(); hws.push_back(16'h002A);
        send_write(24'hFFFF02, hws, 25, 0);
        drain_settle();
        if (ps_base !== 7'h2A) begin $display("FAIL: base write 0x2A: got %0h", ps_base); errors++; end
        if (got_addr.size() != base_cnt) begin
            $display("FAIL: base write reached bl_hi (%0d extra)", got_addr.size() - base_cnt); errors++;
        end
        // base, data, base, data in ONE frame burst: the drain must apply each
        // base before the writes that follow it (it does: the fifo is in order
        // and the register is consumed at the pop)
        svc_delay = 40;                                   // slow core: entries queue in the fifo
        hws.delete(); hws.push_back(16'h0001); hws.push_back(16'h0002); hws.push_back(16'h0003);
        send_write(24'h010000, hws, 25, 0);
        hws.delete(); hws.push_back(16'h0047);
        send_write(24'hFFFF02, hws, 25, 0);
        hws.delete(); hws.push_back(16'h0004);
        send_write(24'h010003, hws, 25, 0);
        drain_settle();
        if (ps_base !== 7'h47) begin $display("FAIL: base write 0x47: got %0h", ps_base); errors++; end
        if (got_addr.size() != base_cnt + 4 || got_addr[base_cnt] !== 24'h010000 || got_data[base_cnt + 3] !== 16'h0004) begin
            $display("FAIL: data around the base writes (%0d forwarded)", got_addr.size() - base_cnt); errors++;
        end
        if (vol_idx !== 7'd0) begin $display("FAIL: base write altered vol"); errors++; end
        if (err_cnt !== err_base) begin $display("FAIL: err_cnt moved on base writes"); errors++; end
        svc_delay = 8;

        // ---- 10. Vintage output stage register: consumed, never forwarded ----
        if (an_mode !== 2'b00 || an_tgl !== 1'b0) begin $display("FAIL: an reset %0d/%0d", an_mode, an_tgl); errors++; end
        base_cnt = got_addr.size();
        hws.delete(); hws.push_back(16'h0001);
        send_write(24'hFFFF04, hws, 25, 0);
        drain_settle();
        if (an_mode !== 2'b01 || an_tgl !== 1'b1) begin $display("FAIL: an write 1: mode %0d tgl %0d", an_mode, an_tgl); errors++; end
        hws.delete(); hws.push_back(16'hFFFB);            // upper bits ignored: 0xFFFB & 3 = 3
        send_write(24'hFFFF04, hws, 25, 0);
        drain_settle();
        if (an_mode !== 2'b11 || an_tgl !== 1'b0) begin $display("FAIL: an write 3: mode %0d tgl %0d", an_mode, an_tgl); errors++; end
        hws.delete(); hws.push_back(16'h0000);
        send_write(24'hFFFF04, hws, 25, 0);
        drain_settle();
        if (an_mode !== 2'b00 || an_tgl !== 1'b1) begin $display("FAIL: an write 0: mode %0d tgl %0d", an_mode, an_tgl); errors++; end
        if (got_addr.size() != base_cnt) begin
            $display("FAIL: an writes reached bl_hi (%0d extra)", got_addr.size() - base_cnt); errors++;
        end
        hws.delete(); hws.push_back(16'h0001);            // neighbours are plain addresses
        send_write(24'hFFFF03, hws, 25, 0);
        send_write(24'hFFFF05, hws, 25, 0);
        drain_settle();
        if (got_addr.size() != base_cnt + 2 || got_addr[base_cnt] !== 24'hFFFF03 || got_addr[base_cnt + 1] !== 24'hFFFF05 || an_mode !== 2'b00) begin
            $display("FAIL: 0xFFFF03/05 not forwarded / altered an_mode"); errors++;
        end
        if (vol_idx !== 7'd0 || ps_base !== 7'h47) begin $display("FAIL: an writes altered vol/base"); errors++; end
        if (err_cnt !== err_base) begin $display("FAIL: err_cnt moved on an writes"); errors++; end


        // ---- 11. Piece-select register: reset LIVE, consumed, never forwarded ----
        if (sel !== 8'h10) begin $display("FAIL: sel reset %02x (want 10 = LIVE)", sel); errors++; end
        base_cnt = got_addr.size();
        hws.delete(); hws.push_back(16'hAB04);            // low byte only: piece 4, acceptance
        send_write(24'hFFFF06, hws, 25, 0);
        drain_settle();
        if (sel !== 8'h04) begin $display("FAIL: sel write 0x04: got %02x", sel); errors++; end
        hws.delete(); hws.push_back(16'h0010);
        send_write(24'hFFFF06, hws, 25, 0);
        drain_settle();
        if (sel !== 8'h10) begin $display("FAIL: sel write 0x10: got %02x", sel); errors++; end
        if (got_addr.size() != base_cnt) begin
            $display("FAIL: sel writes reached bl_hi (%0d extra)", got_addr.size() - base_cnt); errors++;
        end
        hws.delete(); hws.push_back(16'h0001);            // neighbours are plain addresses
        send_write(24'hFFFF07, hws, 25, 0);
        drain_settle();
        if (got_addr.size() != base_cnt + 1 || got_addr[base_cnt] !== 24'hFFFF07 || sel !== 8'h10) begin
            $display("FAIL: 0xFFFF07 not forwarded / altered sel"); errors++;
        end
        // the old PSRAM select addresses are plain data now (gs2k samples live there)
        hws.delete(); hws.push_back(16'h0004);
        send_write(24'h233FFF, hws, 25, 0);
        send_write(24'h23FFFF, hws, 25, 0);
        send_write(24'h3FFFFF, hws, 25, 0);
        drain_settle();
        if (got_addr.size() != base_cnt + 4 || sel !== 8'h10) begin
            $display("FAIL: old PSRAM select addresses not forwarded as data / altered sel"); errors++;
        end
        if (vol_idx !== 7'd0 || ps_base !== 7'h47 || an_mode !== 2'b00) begin $display("FAIL: sel writes altered vol/base/an"); errors++; end
        if (err_cnt !== err_base) begin $display("FAIL: err_cnt moved on sel writes"); errors++; end

        // ---- 12. Volume-knob register (MT-32 / CM-32L ACH7): reset full scale, 10 bits, consumed ----
        if (knob !== 10'h3FF) begin $display("FAIL: knob reset %03x (want 3FF = vol:100)", knob); errors++; end
        base_cnt = got_addr.size();
        hws.delete(); hws.push_back(16'hFE00);            // upper bits ignored: 0x200 (the old mid-scale park)
        send_write(24'hFFFF08, hws, 25, 0);
        drain_settle();
        if (knob !== 10'h200) begin $display("FAIL: knob write 0x200: got %03x", knob); errors++; end
        hws.delete(); hws.push_back(16'h03FF);
        send_write(24'hFFFF08, hws, 25, 0);
        drain_settle();
        if (knob !== 10'h3FF) begin $display("FAIL: knob write 0x3FF: got %03x", knob); errors++; end
        if (got_addr.size() != base_cnt) begin $display("FAIL: knob writes reached bl_hi"); errors++; end
        hws.delete(); hws.push_back(16'h0001);            // the neighbour is a plain address
        send_write(24'hFFFF09, hws, 25, 0);
        drain_settle();
        if (got_addr.size() != base_cnt + 1 || got_addr[base_cnt] !== 24'hFFFF09 || knob !== 10'h3FF) begin
            $display("FAIL: 0xFFFF09 not forwarded / altered knob"); errors++;
        end
        if (sel !== 8'h10 || vol_idx !== 7'd0 || ps_base !== 7'h47 || an_mode !== 2'b00) begin $display("FAIL: knob writes altered other registers"); errors++; end
        if (err_cnt !== err_base) begin $display("FAIL: err_cnt moved on knob writes"); errors++; end

        if (errors == 0) $display("tb_rl_bulk_rx: ALL PASS (bulk-link receiver OK)");
        else             $display("tb_rl_bulk_rx: %0d FAIL(S)", errors);
        $finish;
    end

    initial begin
        #3000000;
        $display("tb_rl_bulk_rx: GLOBAL TIMEOUT");
        errors++;
        $finish;
    end
endmodule
