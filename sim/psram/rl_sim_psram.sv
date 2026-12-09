// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_sim_psram.sv — behavioural AP Memory APS6404L-SQN (64 Mbit quad-SPI PSRAM)
// for Verilator (--timing). First-party, written from the datasheet (rev 4.0);
// simulation only, never synthesised.
// =============================================================================
// Models what rl_psram_ctrl relies on, and CHECKS what it must not violate:
//   - power-up in SPI mode; 35h enters QPI (takes effect when CE# rises), F5h
//     (QPI-framed) leaves it; 66h then 99h = reset (back to SPI mode; the array
//     is kept here, but reset_count is exported so a test can forbid it)
//   - SPI mode decodes whole 8-bit commands on SIO[0]; a frame that ends with
//     fewer than 8 bits is dropped silently (the controller's QPI-framed F5h
//     lands as 2 stray bits when the chip is still in SPI mode)
//   - QPI read EBh: 2 cmd + 6 addr + 6 wait clocks, then one nibble per clock,
//     valid from T_ACLK after each FALLING edge until T_KOH after the next
//     one (garbage in between), high byte first as stored
//   - QPI write 38h: 2 cmd + 6 addr + 2 nibbles per byte
//   - bursts WRAP inside the 1 KB page (CA[9:0]) — a controller that crosses a
//     page boundary corrupts the start of the same page here, as on silicon
//   - checks: tCLK >= 7 ns, tCSP >= 2.5 ns, tCHD >= 3 ns, tCPH >= 18 ns,
//     CE# low <= T_CEM, setup/hold of driven data around the rising edge,
//     unknown commands, writes ending on a half byte. `errors` counts them.
//
// Preload: INIT_FILE is the card's memory image (one 32-bit word per line,
// e.g. sdram_init.mem); HALF picks which half of every word this chip
// holds (0 = [15:0], 1 = [31:16]), stored high byte first at byte 2*w — the
// rl_psram_ctrl convention.
// =============================================================================
module rl_sim_psram #(
    parameter int    HALF      = 0,
    parameter string INIT_FILE = "",
    parameter int    INIT_WORDS = 2097152,
    parameter int    INIT_OFFSET = 0,           // preload at word INIT_OFFSET (a persona at a non-zero PSRAM base)
    parameter real   T_ACLK    = 3.0,          // ns, within the datasheet's 2..5.5
    parameter real   T_KOH     = 1.5,          // ns, data hold after the next falling edge (datasheet min)
    parameter real   T_CEM_NS  = 8000.0,       // pessimistic reading of tCEM (8 us)
    parameter bit    START_QPI = 1'b0          // model a chip left in QPI mode by a previous persona
) (
    input  wire       clk,
    input  wire       ce_n,
    inout  wire [3:0] sio
);
    localparam int BYTES = 8 * 1024 * 1024;
    logic [7:0] mem [0:BYTES-1];
    int errors = 0;
    int reset_count = 0;
    int reads = 0, writes = 0;

    logic [31:0] init_w [0:INIT_WORDS-1];
    initial begin
        for (int i = 0; i < BYTES; i++) mem[i] = 8'h00;
        if (INIT_FILE != "") begin
            for (int i = 0; i < INIT_WORDS; i++) init_w[i] = 32'h0;
            $readmemh(INIT_FILE, init_w);
            for (int i = 0; i < INIT_WORDS && 2*(i + INIT_OFFSET) + 1 < BYTES; i++) begin
                mem[2*(i + INIT_OFFSET)]     = HALF ? init_w[i][31:24] : init_w[i][15:8];
                mem[2*(i + INIT_OFFSET) + 1] = HALF ? init_w[i][23:16] : init_w[i][7:0];
            end
        end
    end

    // ---- state -------------------------------------------------------------------
    logic        qpi = START_QPI;
    logic        rst_en = 1'b0;                 // 66h seen, waiting for 99h
    logic [3:0]  out = 4'h0;
    logic        oe  = 1'b0;
    // run-time copies, so a testbench can sweep the output timing without a
    // rebuild (hierarchical write at time 0)
    real t_aclk = T_ACLK, t_koh = T_KOH;
    assign sio = oe ? out : 4'bz;

    int          nclk;                          // rising edges in this frame
    logic [7:0]  cmd;
    logic [23:0] addr;
    logic [7:0]  sh;                            // SPI bit / QPI nibble assembly
    logic        wr_half;                       // a write nibble is pending
    logic [3:0]  wr_hi;
    logic [22:0] ca;                            // current byte address
    logic        rd_lo;                         // next read nibble is the low one
    logic        enter_qpi, exit_qpi, do_reset;

    realtime t_ce_fall = 0, t_ce_rise = -1000.0, t_last_rise = 0, t_last_clk_rise = -1000.0;
    realtime t_sio_change = 0;

    function automatic void fail(input string what);
        errors++;
        if (errors <= 10) $display("PSRAM%0d FAIL @%0t: %s", HALF, $realtime, what);
    endfunction

    function automatic [22:0] next_addr(input [22:0] a);   // wrap inside the 1 KB page
        next_addr = {a[22:10], a[9:0] + 10'd1};
    endfunction

    always @(sio) t_sio_change = $realtime;

    always @(negedge ce_n) begin
        if ($realtime - t_ce_rise < 18.0 && t_ce_rise >= 0) fail("tCPH < 18 ns");
        if (clk !== 1'b0) fail("CLK not low when CE# falls");
        t_ce_fall = $realtime;
        nclk = 0; cmd = 8'h00; addr = 24'h0; sh = 8'h00; wr_half = 1'b0; rd_lo = 1'b0;
        enter_qpi = 1'b0; exit_qpi = 1'b0; do_reset = 1'b0;
    end

    always @(posedge ce_n) begin
        t_ce_rise = $realtime;
        oe <= 1'b0;
        if ($realtime - t_ce_fall > T_CEM_NS) fail("CE# low longer than tCEM");
        if ($realtime - t_last_rise < 3.0 && nclk > 0) fail("tCHD < 3 ns");
        if (wr_half) fail("write ended on a half byte");
        if (enter_qpi) qpi <= 1'b1;
        if (exit_qpi)  qpi <= 1'b0;
        if (do_reset)  begin qpi <= 1'b0; reset_count++; end
        // an SPI-mode frame with < 8 clocks decodes nothing: dropped silently
    end

    always @(posedge clk) if (!ce_n) begin
        if (nclk == 0 && $realtime - t_ce_fall < 2.5) fail("tCSP < 2.5 ns");
        if (nclk > 0 && $realtime - t_last_clk_rise < 7.0) fail("tCLK < 7 ns (> 144 MHz)");
        t_last_clk_rise = $realtime; t_last_rise = $realtime;
        nclk++;
        if (!oe && $realtime - t_sio_change < 2.0 && nclk > 0 &&
            !(cmd == 8'hEB && qpi && nclk > 8)) fail("data setup < 2 ns before CLK rise");

        if (!qpi) begin
            // ---- SPI mode: commands only, bit-serial on SIO[0] ----
            sh = {sh[6:0], sio[0]};
            if (nclk == 8) begin
                cmd = sh;
                case (sh)
                    8'h35: enter_qpi = 1'b1;
                    8'h66: rst_en <= 1'b1;
                    8'h99: if (rst_en) begin do_reset = 1'b1; rst_en <= 1'b0; end
                           else fail("99h without 66h");
                    default: fail($sformatf("unsupported SPI command %02x", sh));
                endcase
                if (sh != 8'h66 && sh != 8'h99) rst_en <= 1'b0;
            end else if (nclk > 8) fail("clocks after an SPI command byte");
        end else begin
            // ---- QPI mode: one nibble per clock ----
            if (nclk <= 2) begin
                cmd = {cmd[3:0], sio};
                if (nclk == 2) begin
                    case (cmd)
                        8'hEB, 8'h38: ;
                        8'hF5: exit_qpi = 1'b1;
                        default: fail($sformatf("unsupported QPI command %02x", cmd));
                    endcase
                end
            end else if (nclk <= 8) begin
                addr = {addr[19:0], sio};
                if (nclk == 8) begin
                    if (addr[23]) fail("address beyond 8 MB");
                    ca = addr[22:0];
                    if (cmd == 8'hEB) reads++; else if (cmd == 8'h38) writes++;
                end
            end else if (cmd == 8'h38) begin
                if (!wr_half) begin wr_hi = sio; wr_half = 1'b1; end
                else begin mem[ca] = {wr_hi, sio}; ca = next_addr(ca); wr_half = 1'b0; end
            end else if (cmd == 8'hF5) fail("clocks after F5h");
            // EBh: clocks 9..14 are wait cycles; data goes out on falling edges
        end
    end

    // Output window as the datasheet bounds it: the previous nibble is only
    // guaranteed until t_koh after the falling edge, the new one from t_aclk.
    // In between the pins carry GARBAGE here (Verilator is 2-state, so an X
    // would not show) — a capture inside the invalid window reads wrong data.
    always @(negedge clk) if (!ce_n && qpi && cmd == 8'hEB && nclk >= 14) begin
        if (t_koh < t_aclk) out <= #(t_koh) 4'($urandom);
        oe  <= #(t_aclk) 1'b1;
        out <= #(t_aclk) (rd_lo ? mem[ca][3:0] : mem[ca][7:4]);
        if (rd_lo) ca = next_addr(ca);
        rd_lo = ~rd_lo;
    end

endmodule
