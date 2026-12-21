// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// fb_cpu.sv: the FB-01's Z80. hdl/fb01/tv80 (tv80_core) with a clock enable
// per T state and the bus strobes of tv80s.v. Everything is registered on clk;
// with cen at most every 6th clock (6 MHz of 40.96) a block RAM addressed by
// `a` has its data at `di` long before the T state that takes it.
//
// wr is one clk long, at the start of the T state in which wr_n is low: a and
// dout are valid with it (an I/O write holds wr_n for two T states, its wait
// state included, but gives one wr). During an interrupt acknowledge iorq_n is low with
// rd_n high; di must read FF then (nothing drives the FB-01's bus, which is
// RST 38h in IM 0 and ignored in IM 1).
// =============================================================================
`default_nettype none

module fb_cpu (
    input  wire        clk,
    input  wire        rst,
    input  wire        cen,             // one T state
    input  wire        int_n,
    input  wire [7:0]  di,
    output wire [15:0] a,
    output wire [7:0]  dout,
    output reg         mreq_n,
    output reg         iorq_n,
    output reg         rd_n,
    output reg         wr_n,
    output reg         wr,
    output wire        fetch            // T1 of an opcode fetch
);
    wire       intcycle_n, no_read, write, iorq;
    wire [6:0] mcycle, tstate;
    reg  [7:0] di_reg;

    tv80_core #(.Mode(0), .IOWait(1)) u_core (
        .cen(cen), .m1_n(), .iorq(iorq), .no_read(no_read), .write(write),
        .rfsh_n(), .halt_n(), .wait_n(1'b1), .int_n(int_n), .nmi_n(1'b1),
        .reset_n(!rst), .busrq_n(1'b1), .busak_n(), .clk(clk), .IntE(), .stop(),
        .A(a), .dinst(di), .di(di_reg), .dout(dout), .mc(mcycle), .ts(tstate),
        .intcycle_n(intcycle_n)
    );
    assign fetch = mcycle[0] && tstate[1] && intcycle_n;

    always_ff @(posedge clk) begin
        wr <= 1'b0;
        if (rst) begin
            rd_n <= 1'b1; wr_n <= 1'b1; iorq_n <= 1'b1; mreq_n <= 1'b1; di_reg <= 8'd0;
        end else if (cen) begin
            rd_n <= 1'b1; wr_n <= 1'b1; iorq_n <= 1'b1; mreq_n <= 1'b1;
            if (tstate[1]) begin
                if (mcycle[0]) begin
                    rd_n <= !intcycle_n; mreq_n <= !intcycle_n; iorq_n <= intcycle_n;
                end else if (write) begin
                    wr_n <= 1'b0; wr <= wr_n; iorq_n <= !iorq; mreq_n <= iorq;
                end else if (!no_read) begin
                    rd_n <= 1'b0; iorq_n <= !iorq; mreq_n <= iorq;
                end
            end
            if (tstate[2] && !write && !no_read) di_reg <= di;
        end
    end
endmodule

`default_nettype wire
