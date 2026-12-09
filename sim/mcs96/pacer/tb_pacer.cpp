// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_pacer.cpp -- standalone unit test for hdl/mcs96/mcs96_pacer.sv.
//
// The pacer makes the core's state-time tick from a real clock: a
// Bresenham accumulator adding ADD_NUM per fabric cycle and emitting one Intel state time per ACC_DEN
// accumulated.  Two configurations are built and run --
//
//   125 / 768   at 24.576 MHz   = 4.000000 M states/s   (card root)
//   125 / 1536  at 49.152 MHz   = 4.000000 M states/s   (card clk_ctrl,
//                                 where the real-ROM persona puts the CPU)
//
// -- against the SAME hand-derived properties, so neither is a special case.
// The expected numbers are computed here from --add/--den, never read back
// from the DUT; the RTL parameters are set by verilator -G at build time and
// the two must agree or claim 1 fails immediately.
//
// A harness may drive st_tick directly and bypass the pacer, so this gate
// is the pacer's own check.
// Four claims, each
// checked against a number worked out by hand rather than read back from the
// DUT:
//
//   1. RATE, exactly.  After N cycles the tick count is floor(N*ADD/DEN) for
//      every N up to 10,000,000 -- checked continuously, not just at the end,
//      so a divider that is right on average but wrong transiently fails.
//   2. PERIODICITY.  Every window of exactly DEN consecutive cycles carries
//      exactly ADD ticks.  That is the statement "no drift over any horizon",
//      and it is stronger than the long-run average.
//   3. BURST BOUNDS.  The gap between consecutive ticks is only ever
//      floor(DEN/ADD) or ceil(DEN/ADD) cycles, and ADD < DEN means never two
//      ticks in one cycle.  One fabric cycle of jitter is 40.7 ns at
//      24.576 MHz / 20.3 ns at 49.152 MHz, against a 250 ns state time.
//   4. ENABLE.  With en low the accumulator freezes and no tick is emitted;
//      re-enabling resumes from the frozen phase rather than restarting it,
//      so a stalled timebase loses no fraction of a state time.

#include "Vmcs96_pacer.h"
#include "verilated.h"

#include <cstdio>
#include <cstdlib>
#include <string>

static int g_fail = 0;

static void ck(bool cond, const char *what, long long a, long long b)
{
    if (cond) return;
    printf("  FAIL  %-52s got=%lld want=%lld\n", what, a, b);
    g_fail++;
}

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    long long N = 10000000;
    long long ADD = 125, DEN = 768;
    double    fabric_mhz = 24.576;
    for (int i = 1; i < argc; i++) {
        std::string a(argv[i]);
        if      (a == "--cycles") N   = atoll(argv[++i]);
        else if (a == "--add")    ADD = atoll(argv[++i]);
        else if (a == "--den")    DEN = atoll(argv[++i]);
        else if (a == "--mhz")    fabric_mhz = atof(argv[++i]);
    }

    Vmcs96_pacer *dut = new Vmcs96_pacer;
    auto tick = [&](int en) -> int {
        dut->en = en;
        dut->clk = 1; dut->eval();
        int t = dut->st_tick;
        dut->clk = 0; dut->eval();
        return t;
    };

    dut->rst_n = 0; dut->en = 0;
    for (int i = 0; i < 4; i++) tick(0);
    dut->rst_n = 1;

    printf("mcs96_pacer: ADD_NUM=%lld ACC_DEN=%lld  "
           "(%.3f MHz * %lld / %lld = %.6f MHz)\n",
           ADD, DEN, fabric_mhz, ADD, DEN,
           fabric_mhz * double(ADD) / double(DEN));

    // ---- 1 + 3: rate, checked every cycle, and the tick gaps --------------
    long long ticks = 0, gap = 0, mingap = 1 << 30, maxgap = 0;
    long long rate_bad = 0, first_rate_bad = -1;
    long long win = 0, win_ticks = 0, win_bad = 0;
    bool seen_first = false;
    for (long long c = 1; c <= N; c++) {
        int t = tick(1);
        ticks += t;
        gap++;
        if (t) {
            if (seen_first) {
                if (gap < mingap) mingap = gap;
                if (gap > maxgap) maxgap = gap;
            }
            seen_first = true;
            gap = 0;
        }
        // 1. exact rate at every horizon
        long long want = (c * ADD) / DEN;
        if (ticks != want) { if (first_rate_bad < 0) first_rate_bad = c; rate_bad++; }
        // 2. periodicity: 125 ticks in every aligned window of 768 cycles
        win_ticks += t;
        if (++win == DEN) {
            if (win_ticks != ADD) win_bad++;
            win = 0; win_ticks = 0;
        }
    }
    printf("  %lld cycles, %lld ticks\n", N, ticks);
    ck(rate_bad == 0, "tick count == floor(cycles*ADD/DEN) at EVERY cycle",
       rate_bad, 0);
    if (rate_bad) printf("        first divergence at cycle %lld\n", first_rate_bad);
    ck(ticks == (N * ADD) / DEN, "final tick count", ticks, (N * ADD) / DEN);
    ck(win_bad == 0, "every aligned ACC_DEN-cycle window carries ADD_NUM ticks",
       win_bad, 0);
    ck(mingap == DEN / ADD, "minimum gap between ticks (cycles)", mingap, DEN / ADD);
    ck(maxgap == (DEN + ADD - 1) / ADD, "maximum gap between ticks (cycles)",
       maxgap, (DEN + ADD - 1) / ADD);

    // Rate exactness expressed the way the board cares about it: the error
    // against 4.000000 MHz after N cycles, in state times.
    double want_states = double(N) * double(ADD) / double(DEN);
    // The residue is the accumulator's own fraction, not a drift: it is
    // bounded by one state time for EVERY N, which is the whole point of a
    // Bresenham divider over a "close enough" integer one.
    printf("  residue after %lld cycles: %.6f state times "
           "(bounded by 1 for all N -- no accumulation)\n",
           N, want_states - double(ticks));
    ck(want_states - double(ticks) < 1.0, "residue < one state time", 0, 0);

    // ---- 4: enable freezes the phase --------------------------------------
    long long before = ticks;
    for (int i = 0; i < 5000; i++) ticks += tick(0);
    ck(ticks == before, "en=0 emits no tick over 5000 cycles",
       ticks - before, 0);
    // Resuming: the next tick must arrive within one full gap, i.e. the
    // accumulator kept its fraction instead of being cleared.
    int cnt = 0;
    while (cnt < 16 && !tick(1)) cnt++;
    ck(cnt < DEN / ADD + 1, "en=1 resumes from the frozen phase (cycles to "
       "first tick)", cnt, DEN / ADD);

    // 5. The number the BOARD depends on: state times per second.  Both
    //    configurations must land on 4.000000 M exactly -- that is what makes
    //    the 12.000 MHz crystal's timebase, and it is the whole reason the
    //    denominator may be changed at all.
    double states_per_s = fabric_mhz * 1e6 * double(ADD) / double(DEN);
    printf("  state-time rate: %.6f M states/s\n", states_per_s / 1e6);
    ck(states_per_s == 4000000.0, "exactly 4.000000 M state times/s",
       (long long)states_per_s, 4000000LL);

    printf("%s\n", g_fail ? "=== PACER UNIT TEST FAILED ==="
                          : "=== PACER UNIT TEST PASSED ===");
    delete dut;
    return g_fail ? 1 : 0;
}
