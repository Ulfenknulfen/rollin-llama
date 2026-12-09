// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mcs96_pacer.sv -- fabric-clock -> Intel state-time pacer for mcs96_top.
//
// `st_tick` is an input to the whole chip: the peripheral
// block is specified entirely in Intel state times and owns no divider of its
// own.  A lockstep-style harness pays one tick per state time the core had
// charged.  On silicon there is no harness, so something has to turn the
// card's fabric clock into a state-time tick train at exactly the rate the
// MT-32's 12.000 MHz crystal produces.
//
//   1 state time = 3 oscillator periods (AO p.1-5)
//   12.000 MHz / 3 = 4.000000 M state times per second
//
// The card clock is 24.576 MHz (audio-derived),
// and 24.576 MHz / 4.000 MHz = 6.144 = 768 / 125 exactly.
// So a Bresenham accumulator that adds ADD_NUM = 125 every fabric cycle and
// emits a tick each time it crosses ACC_DEN = 768 produces
//
//   24.576e6 * 125 / 768 = 4.000000e6 ticks/s, EXACTLY -- no rounding term.
//
// The card puts the CPU on clk_ctrl, which for the
// mt32 personas is the XO doubled: 49.152 MHz.  The SAME numerator works with
// the denominator doubled, because the ratio is what matters --
//
//   49.152e6 * 125 / 1536 = 4.000000e6 ticks/s, also EXACTLY.
//
// Both are parameters and both are unit-tested (`make pacer` builds and runs
// the 125/768 and 125/1536 configurations); nothing below assumes either.
// The gap bound scales with them: 768/125 -> 6 or 7 cycles at 24.576,
// 1536/125 -> 12 or 13 cycles at 49.152, i.e. the same 250 ns state time with
// the same one-fabric-cycle jitter, now 20 ns instead of 40 ns.
//
// Properties the unit test (sim/mcs96/pacer, `make pacer`) pins:
//
//   * every window of exactly ACC_DEN cycles carries exactly ADD_NUM ticks
//     (the accumulator is periodic with period ACC_DEN), so the rate is exact
//     over any horizon, not just on average;
//   * the gap between consecutive ticks is always floor(ACC_DEN/ADD_NUM) or
//     ceil(ACC_DEN/ADD_NUM) cycles -- the jitter is one fabric cycle, i.e.
//     40 ns at 24.576 / 20 ns at 49.152, against a 250 ns state time;
//   * ADD_NUM < ACC_DEN, so at most one tick is ever emitted per cycle and no
//     state time can be lost by a burst.
//
// A board-level sim may instead drive `st_tick` from its harness
// (which is what keeps the DUT's Timer 1 aligned with
// the instruction stream retire by retire).  This module is what replaces
// that when the core meets a real clock.

module mcs96_pacer #(
    // state times per second = FABRIC_HZ * ADD_NUM / ACC_DEN.
    //   24.576 MHz card root    : 125 / 768   (default)
    //   49.152 MHz card clk_ctrl : 125 / 1536  (the card tops)
    parameter int ADD_NUM = 125,   // numerator   -- fabric cycles per ...
    parameter int ACC_DEN = 768    // denominator -- ... state times
) (
    input  logic clk,
    input  logic rst_n,
    input  logic en,               // 1 = run; 0 = freeze the timebase
    // TURBO (live-mode boot only): emit a state time EVERY fabric cycle —
    // the whole chip (CPU, timers, serial, everything specified in state
    // times) runs ~ACC_DEN/ADD_NUM x faster, coherently. The MT-32 family's
    // firmware boots are dominated by state-time-calibrated delay loops
    // (measured: 1.07 spins 800 of 901 ms at one PC, v1.02 600
    // of 1405 ms), so the boot compresses by the same factor. No exit
    // bookkeeping: the accumulator simply resumes, and "at most one tick
    // per cycle" holds in both modes.
    input  logic turbo,
    output logic st_tick
);

    // ADD_NUM < ACC_DEN is what guarantees "at most one tick per cycle".
    // acc is always < ACC_DEN after the update, so ACC_DEN + ADD_NUM bounds
    // the intermediate sum.
    localparam int W = $clog2(ACC_DEN + ADD_NUM);

    logic [W-1:0] acc;
    logic [W:0]   sum;

    always_comb sum = {1'b0, acc} + (W + 1)'(ADD_NUM);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            acc     <= '0;
            st_tick <= 1'b0;
        end else begin
            st_tick <= 1'b0;
            if (en && turbo) begin
                st_tick <= 1'b1;           // one state time per fabric cycle
            end else if (en) begin
                if (sum >= (W + 1)'(ACC_DEN)) begin
                    acc     <= W'(sum - (W + 1)'(ACC_DEN));
                    st_tick <= 1'b1;
                end else begin
                    acc <= W'(sum);
                end
            end
        end
    end

`ifdef VERILATOR
    // Exposed so the unit test can assert the accumulator really is periodic
    // rather than inferring it from the tick train alone.
    /* verilator lint_off UNUSEDSIGNAL */
    wire [W-1:0] dbg_acc /*verilator public_flat_rd*/ = acc;
    /* verilator lint_on UNUSEDSIGNAL */
`endif

endmodule
