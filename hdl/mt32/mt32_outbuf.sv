// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// mt32_outbuf.sv: elastic buffer between the LA32 chip and the fixed 32 kHz
// output cadence (clk_root).
// =============================================================================
// The chip renders one sample per tick, but a tick with many PCM cache misses
// can take longer than the 768-clock frame. With a single holding register
// behind the chip, every such tick put out the previous sample again and, when
// the chip caught up, overwrote one before it was played: repeat + skip, an
// audible click, and crackle when it came in bursts. Two parts prevent that:
//
//   - the tick queue: strobes that arrive while the chip is busy are counted,
//     not merged, so the chip renders every sample and catches up;
//   - the FIFO: samples are played in order, PRIME frames behind the chip, so
//     a tick may be up to about PRIME frames late without being heard.
//
// If the chip falls further behind, the last sample repeats as before, but the
// late one still plays next: nothing is skipped, and the buffer is one frame
// deeper from then on (up to 2^LOG2DEPTH). A strobe is only lost when the
// queue is full (tick_drop).
//
// out_* change on the clock after `tick`, every frame, whatever the chip does.
// =============================================================================
`default_nettype none

module mt32_outbuf #(
    parameter int unsigned W         = 96,
    parameter int unsigned LOG2DEPTH = 5,
    parameter int unsigned PRIME     = 8       // frames of latency, 1..2^LOG2DEPTH-1
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          tick,        // 32 kHz sample strobe
    // ---- to and from the chip
    output wire          pend,        // a tick waits for the chip
    input  wire          go,          // the chip takes it (only while pend)
    input  wire          s_valid,     // the chip's sample is on s_data
    input  wire  [W-1:0] s_data,
    // ---- output
    output logic [W-1:0] out_data,
    output logic         out_valid,
    // ---- instruments
    output logic         repeat_p,    // pulse: a frame repeated
    output logic         fresh_p,     // pulse: a frame with a new sample
    output logic         drop_p       // pulse: a strobe lost, or a sample (never, by design)
);
    localparam int unsigned DEPTH = 1 << LOG2DEPTH;

    // ---- tick queue ----------------------------------------------------------
    logic [LOG2DEPTH-1:0] owed;
    wire                  owed_full = &owed;
    assign pend = (owed != '0);
    always_ff @(posedge clk) begin
        if (rst)                             owed <= '0;
        else if (tick && !go && !owed_full)  owed <= owed + 1'b1;
        else if (go && !tick)                owed <= owed - 1'b1;
    end

    // ---- sample FIFO (distributed RAM) ---------------------------------------
    (* ram_style = "distributed" *) logic [W-1:0] mem [0:DEPTH-1];
    logic [LOG2DEPTH:0] wp, rp;
    logic               primed;
    wire [LOG2DEPTH:0]  level = wp - rp;
    wire                full  = level[LOG2DEPTH];
    wire                empty = (level == '0);
    wire                push  = s_valid && !full;
    wire                pop   = tick && !empty && (primed || level >= (LOG2DEPTH + 1)'(PRIME));

    always_ff @(posedge clk) if (push) mem[wp[LOG2DEPTH-1:0]] <= s_data;

    always_ff @(posedge clk) begin
        if (rst) begin
            wp <= '0; rp <= '0; primed <= 1'b0;
            out_data <= '0; out_valid <= 1'b0;
            repeat_p <= 1'b0; fresh_p <= 1'b0; drop_p <= 1'b0;
        end else begin
            out_valid <= tick;
            fresh_p   <= pop;
            repeat_p  <= tick && primed && empty;
            drop_p    <= (tick && !go && owed_full) || (s_valid && full);
            if (push) wp <= wp + 1'b1;
            if (pop) begin
                out_data <= mem[rp[LOG2DEPTH-1:0]];
                rp       <= rp + 1'b1;
                primed   <= 1'b1;
            end
        end
    end
endmodule

`default_nettype wire
