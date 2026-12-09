// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_afifo.sv — small asynchronous FIFO (gray pointers, 2FF sync)
// =============================================================================
// Standard Cummings-style dual-clock FIFO for the MT-32 fetch service's
// cmd/resp crossings (MCLK <-> sys). Depth 2^LOG2DEPTH; registered output.
// =============================================================================

`default_nettype none

module rl_afifo #(
    parameter int WIDTH     = 16,
    parameter int LOG2DEPTH = 2,
    // 1 = block-RAM storage with a registered read: the output register is
    // re-loaded from mem[NEXT rbin] every rclk, so after each edge it holds
    // mem[rbin] exactly as the combinational read would — same cycle
    // behaviour at the ports, but inferable as BRAM (an async read is not).
    // Deep FIFOs want this; the tiny fetch-service crossings stay LUT.
    parameter bit BRAM      = 1'b0
) (
    input  wire              wclk,
    input  wire              wrst,
    input  wire              wpush,
    input  wire [WIDTH-1:0]  wdata,
    output wire              wfull,

    input  wire              rclk,
    input  wire              rrst,
    input  wire              rpop,
    output wire [WIDTH-1:0]  rdata,
    output wire              rempty
);
    localparam int D = 1 << LOG2DEPTH;
    localparam int P = LOG2DEPTH + 1;


    logic [P-1:0] wbin, wgray, rbin, rgray;
    // ASYNC_REG so each 2FF pair is placed in one slice. Without it
    // report_cdc rates these CDC-2/CDC-5 "synchronized with missing
    // ASYNC_REG property".
    (* ASYNC_REG = "TRUE" *) logic [P-1:0] rgray_w1, rgray_w2;   // rgray -> wclk
    (* ASYNC_REG = "TRUE" *) logic [P-1:0] wgray_r1, wgray_r2;   // wgray -> rclk
    logic         wfull_r, rempty_r;

    // Registered full/empty (canonical Cummings form — flags computed from
    // the NEXT pointers and flopped, so there is no comb path through them)
    wire [P-1:0] wbin_n  = wbin + {{P-1{1'b0}}, (wpush && !wfull_r)};
    wire [P-1:0] wgray_n = (wbin_n >> 1) ^ wbin_n;
    wire [P-1:0] rbin_n  = rbin + {{P-1{1'b0}}, (rpop && !rempty_r)};
    wire [P-1:0] rgray_n = (rbin_n >> 1) ^ rbin_n;

    assign wfull  = wfull_r;
    assign rempty = rempty_r;
    generate if (BRAM) begin : g_bram
        (* ram_style = "block" *) logic [WIDTH-1:0] mem [0:D-1];
        logic [WIDTH-1:0] rq;
        always_ff @(posedge wclk)
            if (wpush && !wfull_r) mem[wbin[P-2:0]] <= wdata;
        // pre-fetch the next head every cycle; a slot still being written
        // is only ever pre-fetched while rempty holds it back, and it is
        // re-read on the cycles before rempty can deassert.
        always_ff @(posedge rclk) rq <= mem[rbin_n[P-2:0]];
        assign rdata = rq;
    end else begin : g_lut
        logic [WIDTH-1:0] mem [0:D-1];
        always_ff @(posedge wclk)
            if (wpush && !wfull_r) mem[wbin[P-2:0]] <= wdata;
        assign rdata = mem[rbin[P-2:0]];
    end endgenerate

    always_ff @(posedge wclk) begin
        if (wrst) begin
            wbin <= '0; wgray <= '0; wfull_r <= 1'b0;
            rgray_w1 <= '0; rgray_w2 <= '0;
        end else begin
            wbin  <= wbin_n;
            wgray <= wgray_n;
            {rgray_w2, rgray_w1} <= {rgray_w1, rgray};
            wfull_r <= (wgray_n == {~rgray_w2[P-1:P-2], rgray_w2[P-3:0]});
        end
    end

    always_ff @(posedge rclk) begin
        if (rrst) begin
            rbin <= '0; rgray <= '0; rempty_r <= 1'b1;
            wgray_r1 <= '0; wgray_r2 <= '0;
        end else begin
            rbin  <= rbin_n;
            rgray <= rgray_n;
            {wgray_r2, wgray_r1} <= {wgray_r1, wgray};
            rempty_r <= (rgray_n == wgray_r2);
        end
    end

endmodule

`default_nettype wire
