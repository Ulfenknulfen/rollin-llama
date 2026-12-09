// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_uart.sv — unit test for the card service UART (4.096 Mbaud 8N1).
//
// Runs via -GCLK_HZ/-GBAUD at both persona clocks (40.96 / 49.152 MHz,
// 4.096 Mbaud, an exact division) and at 36.864 / 49.152 MHz with 1 Mbaud,
// where the fractional-N baud accumulator has to dither. Tests:
//   RX: exact-baud byte stream (MIDI-ish, back-to-back), +2% and -2% sender
//       baud offset, framing error (break) counted + clean recovery
//   TX: frame decode at the pin (sync, incrementing seq, payload bytes in
//       order, byte-sum == 0), payload snapshot updates between frames,
//       tx_trig immediate frame, periodic cadence
// =============================================================================

module tb_rl_uart;
    parameter int unsigned CLK_HZ = 36_864_000;
    parameter int unsigned BAUD   = 1_000_000;
    localparam real BIT_NS = 1.0e9 / real'(BAUD);
    localparam real CLK_HALF_NS = 1.0e9 / (2.0 * CLK_HZ);

    localparam int unsigned PAYB = 16;
    localparam int unsigned PERIOD_CLKS = 40_000;   // short period for sim

    logic clk = 0; always #(CLK_HALF_NS) clk = ~clk;
    logic rst = 1;

    logic uart_rx_pin = 1;
    logic uart_tx_pin;
    logic [7:0]  rx_byte;
    logic        rx_valid;
    logic [7:0]  rx_ferr_cnt;
    logic [8*PAYB-1:0] tx_payload;
    logic        tx_trig = 0;
    logic        tx_busy;

    rl_uart #(.CLK_HZ(CLK_HZ), .BAUD(BAUD),
              .TX_PAYLOAD_BYTES(PAYB), .TX_PERIOD_CLKS(PERIOD_CLKS)) dut (
        .clk(clk), .rst(rst),
        .uart_rx(uart_rx_pin), .uart_tx(uart_tx_pin),
        .rx_byte(rx_byte), .rx_valid(rx_valid), .rx_ferr_cnt(rx_ferr_cnt),
        .tx_payload(tx_payload), .tx_trig(tx_trig), .tx_busy(tx_busy),
        .aux_byte(8'h00), .aux_valid(1'b0), .aux_boundary(1'b1), .aux_ready()
    );

    int errors = 0;

    // ------------------------------------------------------------------------
    // RX-side BFM: drive the pin as the RP2040 UART would.
    // ------------------------------------------------------------------------
    task automatic send_byte(input [7:0] b, input real bit_ns = BIT_NS,
                             input bit break_stop = 0);
        int i;
        uart_rx_pin = 0; #(bit_ns);                 // start
        for (i = 0; i < 8; i++) begin
            uart_rx_pin = b[i]; #(bit_ns);          // LSB first
        end
        uart_rx_pin = break_stop ? 1'b0 : 1'b1;     // stop (or framing error)
        #(bit_ns);
        if (break_stop) begin uart_rx_pin = 1; #(2.0 * BIT_NS); end  // line recovers
    endtask

    // received-byte recorder
    logic [7:0] got [$];
    always @(posedge clk) if (rx_valid) got.push_back(rx_byte);

    task automatic chk_rx(input logic [7:0] exp [$], input string what);
        int k;
        if (got.size() != exp.size()) begin
            $display("FAIL %s: got %0d bytes, expected %0d", what, got.size(), exp.size());
            errors++;
        end else
            for (k = 0; k < exp.size(); k++)
                if (got[k] !== exp[k]) begin
                    $display("FAIL %s byte %0d: %02x != %02x", what, k, got[k], exp[k]);
                    errors++;
                end
        got.delete();
    endtask

    // ------------------------------------------------------------------------
    // TX-side BFM: recover bytes from the pin at BAUD.
    // ------------------------------------------------------------------------
    time byte_start_t;
    task automatic recv_byte(output [7:0] b, output bit ok);
        int i;
        @(negedge uart_tx_pin);                     // start edge
        byte_start_t = $time;
        #(BIT_NS / 2.0);
        ok = (uart_tx_pin == 1'b0);
        for (i = 0; i < 8; i++) begin
            #(BIT_NS); b[i] = uart_tx_pin;
        end
        #(BIT_NS);
        if (uart_tx_pin !== 1'b1) ok = 0;           // stop bit
    endtask

    task automatic recv_frame(output [7:0] fr [$], output bit ok,
                              output time tstart);
        int k; logic [7:0] b; bit bok; logic [7:0] sum;
        fr.delete(); sum = 0; ok = 1;
        for (k = 0; k < PAYB + 3; k++) begin
            recv_byte(b, bok);
            if (k == 0) tstart = byte_start_t;      // frame start = sync's edge
            if (!bok) ok = 0;
            fr.push_back(b); sum += b;
        end
        if (fr[0] !== 8'hA5) ok = 0;
        if (sum !== 8'd0)    ok = 0;                // checksum closes the frame
    endtask

    function automatic logic [7:0] payb(input int i, input int gen);
        payb = 8'(8'h11 * i + gen * 8'h47 + 8'h05);
    endfunction

    logic [7:0] exp_q [$];
    logic [7:0] fr [$], fr2 [$];
    bit fok;
    int k;
    time t0, t1;
    initial begin
        tx_payload = '0;
        repeat (10) @(posedge clk);
        rst = 0;
        for (k = 0; k < PAYB; k++) tx_payload[8*k +: 8] = payb(k, 0);
        repeat (10) @(posedge clk);

        // ---- RX: back-to-back MIDI stream at exact baud --------------------
        exp_q.delete();
        exp_q.push_back(8'h90); exp_q.push_back(8'h40); exp_q.push_back(8'h7F);
        exp_q.push_back(8'h80); exp_q.push_back(8'h40); exp_q.push_back(8'h00);
        exp_q.push_back(8'hF8); exp_q.push_back(8'h55); exp_q.push_back(8'hAA);
        foreach (exp_q[i]) send_byte(exp_q[i]);
        #5000;
        chk_rx(exp_q, "exact-baud stream");

        // ---- RX: sender baud offset +/-2% ----------------------------------
        exp_q.delete();
        exp_q.push_back(8'hC3); exp_q.push_back(8'h3C); exp_q.push_back(8'h81);
        foreach (exp_q[i]) send_byte(exp_q[i], 0.98 * BIT_NS);
        foreach (exp_q[i]) send_byte(exp_q[i], 1.02 * BIT_NS);
        #5000;
        begin
            logic [7:0] e2 [$];
            e2 = {exp_q, exp_q};
            chk_rx(e2, "baud-offset stream");
        end

        // ---- RX: framing error + recovery ----------------------------------
        if (rx_ferr_cnt !== 8'd0) begin $display("FAIL: ferr before break"); errors++; end
        send_byte(8'hE7, BIT_NS, 1);                // stop bit low
        send_byte(8'h42);                            // clean byte after
        #5000;
        exp_q.delete(); exp_q.push_back(8'h42);
        chk_rx(exp_q, "post-break recovery");
        if (rx_ferr_cnt !== 8'd1) begin
            $display("FAIL: ferr_cnt %0d after break (want 1)", rx_ferr_cnt); errors++;
        end

        // ---- TX: periodic frame decode -------------------------------------
        recv_frame(fr, fok, t0);
        if (!fok) begin $display("FAIL: TX frame 1 malformed"); errors++; end
        for (k = 0; k < PAYB; k++)
            if (fr[2+k] !== payb(k, 0)) begin
                $display("FAIL: TX frame 1 payload[%0d] %02x != %02x", k, fr[2+k], payb(k, 0));
                errors++;
            end

        // change payload -> next frame carries it; seq increments
        for (k = 0; k < PAYB; k++) tx_payload[8*k +: 8] = payb(k, 1);
        recv_frame(fr2, fok, t0);
        if (!fok) begin $display("FAIL: TX frame 2 malformed"); errors++; end
        if (fr2[1] !== 8'(fr[1] + 8'd1)) begin
            $display("FAIL: seq %02x -> %02x (want +1)", fr[1], fr2[1]); errors++;
        end
        for (k = 0; k < PAYB; k++)
            if (fr2[2+k] !== payb(k, 1)) begin
                $display("FAIL: TX frame 2 payload[%0d] %02x != %02x", k, fr2[2+k], payb(k, 1));
                errors++;
            end

        // ---- TX: cadence ~ TX_PERIOD_CLKS between frame starts -------------
        recv_frame(fr, fok, t0);
        if (!fok) begin $display("FAIL: cadence frame A malformed"); errors++; end
        recv_frame(fr, fok, t1);
        if (!fok) begin $display("FAIL: cadence frame B malformed"); errors++; end
        begin
            real period_ns, exp_ns;
            period_ns = real'(t1 - t0);
            exp_ns    = real'(PERIOD_CLKS) * 1.0e9 / real'(CLK_HZ);
            // frame start-to-start: period is counted while idle, so the gap is
            // period + frame airtime; just sanity-bound it
            if (period_ns < exp_ns || period_ns > exp_ns + 300000.0) begin
                $display("FAIL: cadence %.0f ns vs period %.0f ns", period_ns, exp_ns);
                errors++;
            end
        end

        // ---- TX: tx_trig immediate frame -----------------------------------
        // wait until just after a frame completes, then trigger
        while (tx_busy) @(posedge clk);
        repeat (100) @(posedge clk);
        t0 = $time;
        tx_trig = 1; @(posedge clk); tx_trig = 0;
        recv_frame(fr, fok, t1);
        if (!fok) begin $display("FAIL: triggered frame malformed"); errors++; end
        if (real'(t1 - t0) > 50000.0) begin
            $display("FAIL: tx_trig latency %.0f ns", real'(t1 - t0)); errors++;
        end

        if (errors == 0) $display("tb_rl_uart (CLK_HZ=%0d BAUD=%0d): ALL PASS", CLK_HZ, BAUD);
        else             $display("tb_rl_uart (CLK_HZ=%0d BAUD=%0d): %0d FAIL(S)", CLK_HZ, BAUD, errors);
        $finish;
    end

    initial begin
        #8000000;
        $display("tb_rl_uart: GLOBAL TIMEOUT");
        errors++;
        $finish;
    end
endmodule
