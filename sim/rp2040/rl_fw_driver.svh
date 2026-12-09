// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_fw_driver.svh: shared firmware-request service loop for the firmware
// testbenches. Include INSIDE the tb module, after the dut, after
// defining two hook functions/tasks:
//
//   function longint status_peek(input longint id);   // HAL_STATUS_* values
//   function longint mem_peek(input longint hw_addr); // sdram halfword or -1
//
// and the pins: bl_clk/bl_cs/bl_d (bulk), uart_rx_i/uart_tx_o (uart).
// Request kinds mirror sim/rp2040/hal_sim.c.
// =============================================================================
localparam int REQ_SLEEP_US  = 1;
localparam int REQ_SLEEP_NS  = 2;
localparam int REQ_BULK_CS   = 3;
localparam int REQ_BULK_PAIR = 4;
localparam int REQ_UART_SEND = 5;
localparam int REQ_UART_RECV = 6;
localparam int REQ_STATUS    = 7;
localparam int REQ_EXIT      = 8;
localparam int REQ_PEEK      = 9;
localparam int REQ_CFG_PROG  = 10;
localparam int REQ_CFG_SENSE = 11;
localparam int REQ_CFG_BYTE  = 12;
localparam int REQ_CFG_CLKS  = 13;
localparam int REQ_MUTE      = 14;
localparam int REQ_MILLIS    = 15;
localparam int REQ_LED       = 16;

import "DPI-C" function void fw_start(input int test_id);
import "DPI-C" function int  fw_next(output longint a0);
import "DPI-C" function void fw_complete(input longint result);

// ---- timed pin primitives (same shapes as the proven card-top BFMs) ---------
task automatic drv_bulk_pair(input [7:0] a, input [7:0] b);
    bl_d = a[7:4]; #25.0; bl_clk = 1; #25.0; bl_clk = 0;
    bl_d = a[3:0]; #25.0; bl_clk = 1; #25.0; bl_clk = 0;
    bl_d = b[7:4]; #25.0; bl_clk = 1; #25.0; bl_clk = 0;
    bl_d = b[3:0]; #25.0; bl_clk = 1; #25.0; bl_clk = 0;
    #600.0;                               // the inter-halfword pacing contract
endtask
task automatic drv_bulk_cs(input bit assert_low);
    if (assert_low) begin bl_cs = 0; #50.0; end
    else            begin #50.0; bl_cs = 1; #100.0; end
endtask
// service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)
localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
task automatic drv_uart_send(input [7:0] b);      // 4.096 Mbaud 8N1 into rl_uart RX
    int i;
    uart_rx_i = 0; #(UBIT_NS);
    for (i = 0; i < 8; i++) begin uart_rx_i = b[i]; #(UBIT_NS); end
    uart_rx_i = 1; #(UBIT_NS);
endtask
// background collector: the FPGA's uart TX runs continuously; bytes queue
// here so REQ_UART_RECV can be a (possibly zero-time) queue pop — the main
// loop polls with timeout 0.
byte unsigned uart_rx_q [$];
initial forever begin
    logic [7:0] b;
    int i;
    @(negedge uart_tx_o);
    #(UBIT_NS / 2.0);
    if (uart_tx_o == 1'b0) begin
        for (i = 0; i < 8; i++) begin #(UBIT_NS); b[i] = uart_tx_o; end
        #(UBIT_NS);
        if (uart_tx_o === 1'b1) uart_rx_q.push_back(b);
    end
end
task automatic drv_uart_recv(input longint timeout_us, output longint res);
    longint waited;
    waited = 0;
    while (uart_rx_q.size() == 0 && waited < timeout_us * 1000) begin
        #1000.0;                                   // 1 us steps (baud-independent)
        waited += 1000;
    end
    if (uart_rx_q.size() > 0) begin
        res = longint'(uart_rx_q.pop_front());
    end else
        res = -1;
endtask

// LED state (last hal_led), for test asserts
int led_rgb = 0;

// ---- config-port primitives (pins cfg_prog_b/cfg_cclk/cfg_din in the tb) ----
task automatic drv_cfg_byte(input [7:0] b);
    int i;
    for (i = 7; i >= 0; i--) begin
        cfg_din = b[i]; #12.5; cfg_cclk = 1; #12.5; cfg_cclk = 0;
    end
endtask
task automatic drv_cfg_clks(input int n);
    int i;
    for (i = 0; i < n; i++) begin #12.5; cfg_cclk = 1; #12.5; cfg_cclk = 0; end
endtask

// audio-pop discipline: unmuting before the card reports boot_done is a bug
int muted = 1;
int mute_violations = 0;

// ---- request service loop ---------------------------------------------------
int fw_test_id;
initial begin
    longint a0, res;
    int kind;
    if (!$value$plusargs("test=%d", fw_test_id)) fw_test_id = 0;
    $display("[%0t] fw harness: test %0d", $time, fw_test_id);
    fw_start(fw_test_id);
    forever begin
        kind = fw_next(a0);
        res = 0;
        case (kind)
            REQ_SLEEP_US:  #(a0 * 1000.0);
            REQ_SLEEP_NS:  #(a0 * 1.0);
            REQ_BULK_CS:   drv_bulk_cs(a0 != 0);
            REQ_BULK_PAIR: drv_bulk_pair(a0[15:8], a0[7:0]);
            REQ_UART_SEND: drv_uart_send(a0[7:0]);
            REQ_UART_RECV: drv_uart_recv(a0, res);
            REQ_STATUS:    res = (a0 == 100) ? longint'(mute_violations) :
                            (a0 == 101) ? longint'(led_rgb) : status_peek(a0);
            REQ_PEEK:      res = mem_peek(a0);
            REQ_CFG_PROG:  begin cfg_prog_b = (a0 == 0); #100.0; end
            REQ_CFG_SENSE: res = (a0 == 0) ? longint'(cfg_init_b) : longint'(cfg_done);
            REQ_CFG_BYTE:  drv_cfg_byte(a0[7:0]);
            REQ_CFG_CLKS:  drv_cfg_clks(int'(a0));
            REQ_MUTE: begin
                if (a0 == 0 && !dut.boot_done) mute_violations++;
                muted = (a0 != 0);
            end
            REQ_MILLIS: res = longint'($time / 1_000_000);
            REQ_LED:    led_rgb = int'(a0);
            REQ_EXIT: begin
                if (a0 == 0) $display("*** RP2040-FW PASS (test %0d) ***", fw_test_id);
                else         $display("*** RP2040-FW FAIL (test %0d, rc=%0d) ***", fw_test_id, a0);
                $finish;
            end
            default: begin
                $display("FATAL: unknown fw request %0d", kind);
                $finish;
            end
        endcase
        if (kind != REQ_EXIT) fw_complete(res);
    end
end

// watchdog: nothing here should run longer than 4 s of sim time (+wdog_s=N
// for a test that legitimately does — the resident test boots four times)
initial begin
    longint wdog_s = 4;
    void'($value$plusargs("wdog_s=%d", wdog_s));
    #(wdog_s * 1_000_000_000);
    $display("*** RP2040-FW WATCHDOG TIMEOUT ***");
    $finish;
end
