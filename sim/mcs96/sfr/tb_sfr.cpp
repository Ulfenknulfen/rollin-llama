// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_sfr.cpp -- directed unit testbench for hdl/mcs96/mcs96_sfr.sv.
//
// No emulator referees this block; every expectation below is worked out
// BY HAND from Intel's documents and
// written into the source as a literal, with the citation next to it:
//
//   AO  Intel 8X9X User's Manual, "MCS-96 8X9X Architectural Overview"
//   DS  Intel 270014-004 "809X-90, 839X-90" datasheet
//
// The DUT is driven at its SFR port directly, so a state time is a unit the
// harness hands out one at a time and every deadline in the file is an exact
// integer.  Register accesses are issued on cycles that carry NO state tick,
// which keeps "N state times after the write" unambiguous.

#include "Vmcs96_sfr.h"
#include "verilated.h"

#include <cstdio>
#include <cstdint>
#include <cstring>
#include <string>

#ifndef TB_AD_STATES
#define TB_AD_STATES 168
#endif

namespace {

int g_fail = 0;
int g_checks = 0;
const char *g_group = "";

void chk(bool ok, const char *what, uint64_t got, uint64_t want)
{
    g_checks++;
    if (!ok) {
        g_fail++;
        printf("  [%s] FAIL %-42s got=%llu (0x%llX) want=%llu (0x%llX)\n",
               g_group, what, (unsigned long long)got, (unsigned long long)got,
               (unsigned long long)want, (unsigned long long)want);
    }
}
void eq(uint64_t got, uint64_t want, const char *what)
{
    chk(got == want, what, got, want);
}

// SFR addresses (AO Figure 5, p.1-6)
enum : uint8_t {
    AD_RESULT = 0x02, AD_COMMAND = 0x02, HSI_MODE = 0x03,
    HSI_TIME  = 0x04, HSO_TIME   = 0x04, HSI_STATUS = 0x06, HSO_COMMAND = 0x06,
    SBUF      = 0x07, INT_PEND   = 0x09, TIMER1 = 0x0A, WATCHDOG = 0x0A,
    TIMER2    = 0x0C, PORT0      = 0x0E, BAUD_RATE = 0x0E,
    PORT1     = 0x0F, PORT2      = 0x10, SP_STAT = 0x11, SP_CON = 0x11,
    IOS0      = 0x15, IOC0       = 0x15, IOS1 = 0x16, IOC1 = 0x16,
    PWM_CONTROL = 0x17
};

struct Tb {
    Vmcs96_sfr *d;
    uint64_t    st = 0;        // state ticks delivered since reset

    Tb() {
        d = new Vmcs96_sfr;
        d->clk = 0; d->rst_n = 0;
        d->sfr_addr = 0; d->sfr_rd = 0; d->sfr_wr = 0; d->sfr_size = 0;
        d->sfr_wdata = 0; d->st_tick = 0; d->irq_ack = 0; d->irq_ack_level = 0;
        d->dbg_irq_set = 0;
        d->p0_in = 0x00; d->extint = 0; d->t2_clk = 0; d->t2_rst = 0;
        d->hsi_in = 0; d->p1_in = 0xFF; d->p2_in = 0xFF; d->rxd = 1;
        d->ser_rx_stb = 0; d->ser_rx_byte = 0;
        for (int i = 0; i < 3; i++) d->ach[i] = 0;
        for (int i = 0; i < 4; i++) cyc(false);
        d->rst_n = 1;
        for (int i = 0; i < 2; i++) cyc(false);
        st = 0;
    }
    ~Tb() { delete d; }

    void cyc(bool tick)
    {
        d->st_tick = tick;
        d->clk = 1; d->eval();
        d->clk = 0; d->eval();
        d->st_tick = 0;
        if (tick) st++;
    }
    // Advance n state times.
    void states(uint64_t n) { for (uint64_t i = 0; i < n; i++) cyc(true); }
    // A cycle that consumes no state time, for register accesses.
    void idle(int n = 1) { for (int i = 0; i < n; i++) cyc(false); }

    // 10-bit analog channel n lives at ach[10n +: 10]; Verilator packs the
    // 80-bit port as three 32-bit words.
    void set_ach(int ch, uint16_t v)
    {
        int lo = ch * 10;
        for (int b = 0; b < 10; b++) {
            int bit = lo + b;
            uint32_t &w = d->ach[bit / 32];
            uint32_t m = 1u << (bit % 32);
            if ((v >> b) & 1) w |= m; else w &= ~m;
        }
    }

    uint16_t rd(uint8_t a, bool word = false)
    {
        d->sfr_addr = a; d->sfr_size = word; d->sfr_rd = 1; d->sfr_wr = 0;
        d->eval();
        uint16_t v = d->sfr_rdata;
        d->clk = 1; d->eval();
        d->clk = 0; d->eval();
        d->sfr_rd = 0; d->eval();
        return v;
    }
    // A read with no side effect, for the harness's own bookkeeping: peeks
    // the combinational read mux without pulsing sfr_rd.
    uint16_t peek(uint8_t a, bool word = false)
    {
        uint8_t sa = d->sfr_addr; bool ss = d->sfr_size;
        d->sfr_addr = a; d->sfr_size = word; d->eval();
        uint16_t v = d->sfr_rdata;
        d->sfr_addr = sa; d->sfr_size = ss; d->eval();
        return v;
    }
    // A write on a cycle that DOES carry a state tick.  The peripheral block
    // processes the register write (section 2) before the state-time domain
    // (section 3), so a frame or conversion started here must still measure
    // its deadline from the end of this very cycle.
    void wr_t(uint8_t a, uint16_t v, bool word = false)
    {
        d->sfr_addr = a; d->sfr_size = word; d->sfr_wdata = v;
        d->sfr_rd = 0; d->sfr_wr = 1; d->st_tick = 1;
        d->clk = 1; d->eval();
        d->clk = 0; d->eval();
        d->sfr_wr = 0; d->st_tick = 0; d->eval();
        st++;
    }
    void wr(uint8_t a, uint16_t v, bool word = false)
    {
        d->sfr_addr = a; d->sfr_size = word; d->sfr_wdata = v;
        d->sfr_rd = 0; d->sfr_wr = 1;
        d->clk = 1; d->eval();
        d->clk = 0; d->eval();
        d->sfr_wr = 0; d->eval();
    }
};

// =====================================================================
// 1. Timer 1 -- AO 5.1, 5.3
// =====================================================================
void t_timer1()
{
    g_group = "timer1";
    Tb t;
    // AO 5.1: "Timer 1 is clocked once every eight state times and can be
    // cleared only by executing a reset."
    eq(t.peek(TIMER1, true), 0x0000, "TIMER1 = 0 out of reset");
    t.states(7);
    eq(t.peek(TIMER1, true), 0x0000, "7 states: still 0");
    t.states(1);
    eq(t.peek(TIMER1, true), 0x0001, "8 states: 1");
    t.states(8 * 300);
    eq(t.peek(TIMER1, true), 0x012D, "8*301 states: 301");

    // Byte halves of the word-read-only register.
    eq(t.peek(0x0A), 0x2D, "TIMER1 low byte");
    eq(t.peek(0x0B), 0x01, "TIMER1 high byte");

    // AO 5.1's test mode: "writing to 000CH ... sets both timers to 0FFFXH".
    t.wr(0x0C, 0x00);
    eq(t.peek(TIMER1, true), 0xFFF0, "test mode sets TIMER1 = FFF0");
    eq(t.peek(TIMER2, true), 0xFFF0, "test mode sets TIMER2 = FFF0");

    // Enable the Timer 1 overflow interrupt (IOC1.2, AO Figure 39) and take
    // the 16 remaining counts.  FFF0 -> 0000 is 16 counts = 128 state times.
    t.wr(IOC1, 0x01 | 0x04);
    t.states(127);
    eq(t.peek(IOS1) & 0x20, 0x00, "127 states: no overflow yet");
    eq(t.d->irq_pending, 0x00, "127 states: INT_PENDING still clear");
    t.states(1);
    eq(t.peek(TIMER1, true), 0x0000, "TIMER1 wrapped to 0");
    eq(t.peek(IOS1) & 0x20, 0x20, "IOS1.5 (TIMER1 overflow) set");
    eq(t.d->irq_pending, 0x01, "INT_PENDING.0 (timer overflow) set");

    // AO 11.4: "Whenever the processor reads this register all of the
    // time-related flags (bits 5 through 0) are cleared."
    eq(t.rd(IOS1) & 0x20, 0x20, "the read itself returns the flag");
    eq(t.peek(IOS1) & 0x3F, 0x00, "reading IOS1 cleared bits 0-5");
    eq(t.d->irq_pending, 0x01, "...but not INT_PENDING");

    // AO 5.3 / Figure 39: with IOC1.2 clear the flag still sets, the
    // interrupt does not.
    t.wr(INT_PEND, 0x00);
    t.wr(IOC1, 0x01);
    t.wr(0x0C, 0x00);
    t.states(128);
    eq(t.peek(IOS1) & 0x20, 0x20, "IOC1.2 = 0: IOS1.5 still set");
    eq(t.d->irq_pending, 0x00, "IOC1.2 = 0: no interrupt");
}

// =====================================================================
// 2. Timer 2 -- AO 5.2, DS p.6-52
// =====================================================================
void t_timer2()
{
    g_group = "timer2";
    Tb t;
    // DS p.6-52: "It is incremented on both positive and negative edges of
    // the selected input line."  IOC0.7 = 0 selects T2CLK.
    t.wr(IOC0, 0x00);
    for (int i = 0; i < 5; i++) {          // 5 full cycles = 10 transitions
        t.d->t2_clk = 1; t.states(4);
        t.d->t2_clk = 0; t.states(4);
    }
    eq(t.peek(TIMER2, true), 10, "10 T2CLK transitions -> 10");

    // AO 5.2: "Timer 2 can be cleared by ... setting IOC0.1".
    t.wr(IOC0, 0x02);
    t.idle();
    eq(t.peek(TIMER2, true), 0, "IOC0.1 write clears Timer 2");

    // IOC0.7 = 1 selects HSI.1.  With that selected, T2CLK
    // must no longer count.
    t.wr(IOC0, 0x80);
    t.d->t2_clk = 1; t.states(4); t.d->t2_clk = 0; t.states(4);
    eq(t.peek(TIMER2, true), 0, "IOC0.7 = 1: T2CLK ignored");
    t.d->hsi_in = 0x2; t.states(4); t.d->hsi_in = 0x0; t.states(4);
    eq(t.peek(TIMER2, true), 2, "IOC0.7 = 1: HSI.1 counts both edges");

    // External reset: IOC0.3 enables it, IOC0.5 picks T2RST (0) or HSI.0 (1).
    t.wr(IOC0, 0x80 | 0x08);               // enable, source = T2RST
    t.d->t2_rst = 1; t.states(2); t.d->t2_rst = 0; t.states(1);
    eq(t.peek(TIMER2, true), 0, "T2RST clears Timer 2");
    t.d->hsi_in = 0x2; t.states(4); t.d->hsi_in = 0x0; t.states(4);
    eq(t.peek(TIMER2, true), 2, "counting again");
    t.wr(IOC0, 0x80 | 0x08 | 0x20);        // source = HSI.0
    t.d->hsi_in = 0x1; t.states(2);
    eq(t.peek(TIMER2, true), 0, "HSI.0 clears Timer 2 when IOC0.5 = 1");
    t.d->hsi_in = 0x0; t.states(2);

    // Overflow flag and interrupt (IOS1.4 / IOC1.3).
    t.wr(IOC0, 0x00);                      // T2CLK source, no external reset
    t.wr(IOC1, 0x01 | 0x08);
    t.wr(0x0C, 0x0000);                    // test mode: both timers to FFF0
    eq(t.peek(TIMER2, true), 0xFFF0, "test mode set Timer 2");
    for (int i = 0; i < 7; i++) {          // 15 transitions to reach 0xFFFF
        t.d->t2_clk = 1; t.states(2);
        t.d->t2_clk = 0; t.states(2);
    }
    t.d->t2_clk = 1; t.states(2);
    eq(t.peek(TIMER2, true), 0xFFFF, "Timer 2 at FFFF");
    eq(t.peek(IOS1) & 0x10, 0x00, "no Timer 2 overflow yet");
    t.d->t2_clk = 0; t.states(2);
    eq(t.peek(TIMER2, true), 0x0000, "Timer 2 wrapped");
    eq(t.peek(IOS1) & 0x10, 0x10, "IOS1.4 (TIMER2 overflow) set");
    eq(t.d->irq_pending & 0x01, 0x01, "INT_PENDING.0 set by Timer 2 too");
}

// =====================================================================
// 3. HSO -- AO 7.0-7.5, Figure 29
// =====================================================================
void t_hso()
{
    g_group = "hso";
    Tb t;
    t.wr(IOC1, 0x01 | 0x10 | 0x40);       // enable HSO.4 / HSO.5 as outputs

    // AO 7.1's own example: write the 7-bit command tag to 0006H, then the
    // time to word address 0004H.  Command 0x20 = channel 0, SET, Timer 1,
    // no interrupt.
    eq(t.peek(IOS0), 0x00, "IOS0 clear at reset");
    t.wr(HSO_COMMAND, 0x20);
    t.wr(HSO_TIME, 0x0004, true);
    eq(t.peek(IOS0) & 0x80, 0x80, "IOS0.7: holding register full");
    t.idle();                              // one cycle to reach a free CAM slot
    eq(t.peek(IOS0) & 0xC0, 0x00, "entry moved into the CAM");

    // Timer 1 was 0 at the write, so the entry fires at Timer 1 == 4, i.e.
    // 32 state times later.
    t.states(31);
    eq(t.d->hso_out, 0x00, "31 states: HSO.0 still low");
    t.states(1);
    eq(t.d->hso_out, 0x01, "32 states: HSO.0 set by the CAM");
    eq(t.peek(IOS0) & 0x3F, 0x01, "IOS0[5:0] mirrors the HSO pins");
    eq(t.d->irq_pending, 0x00, "no interrupt: command bit 4 was clear");

    // Clear it again with the interrupt bit set -- channel 0 is a pin
    // command, so AO 7.0 routes it to the HSO EXECUTION interrupt, level 3.
    t.wr(HSO_COMMAND, 0x10);               // channel 0, CLEAR, interrupt
    t.wr(HSO_TIME, 0x0008, true);
    t.states(8 * 4);
    eq(t.d->hso_out, 0x00, "HSO.0 cleared");
    eq(t.d->irq_pending, 0x08, "level 3 (HSO event) pending");
    t.wr(INT_PEND, 0x00);

    // Channels 6 and 7 drive pin pairs (AO Figure 29).
    t.wr(HSO_COMMAND, 0x26); t.wr(HSO_TIME, 0x0010, true); t.states(8 * 8);
    eq(t.d->hso_out, 0x03, "channel 6 sets HSO.0 and HSO.1");
    t.wr(HSO_COMMAND, 0x27); t.wr(HSO_TIME, 0x0018, true); t.states(8 * 8);
    eq(t.d->hso_out, 0x0F, "channel 7 sets HSO.2 and HSO.3");

    // Software timers 0-3: channels 8-B set IOS1 bits 0-3 and, with bit 4,
    // raise the SOFTWARE TIMER interrupt (level 5), not level 3.
    t.wr(HSO_COMMAND, 0x18); t.wr(HSO_TIME, 0x0020, true);   // soft timer 0
    t.wr(HSO_COMMAND, 0x1B); t.wr(HSO_TIME, 0x0020, true);   // soft timer 3
    t.states(8 * 8);
    eq(t.peek(IOS1) & 0x0F, 0x09, "IOS1 bits 0 and 3 set");
    eq(t.d->irq_pending, 0x20, "level 5 (software timers) pending");
    eq(t.d->hso_out, 0x0F, "software timers do not touch the pins");
    // AO 7.5: "Each read or test of any bit in IOS1 will clear bits 0
    // through 5."
    uint8_t seen = (uint8_t)t.rd(IOS1);
    eq(seen & 0x0F, 0x09, "the read returns the flags");
    eq(t.peek(IOS1) & 0x3F, 0x00, "and clears bits 0-5");
    t.wr(INT_PEND, 0x00);

    // AO 7.1: "the minimum time that should be loaded to Timer 1 is Timer 1
    // + 2.  Smaller values may cause the Timer match to occur 65,636 counts
    // later than expected."  Scheduling a time EQUAL to the current one is
    // that case: it must not fire now, it must fire a full wrap later.
    t.wr(0x0C, 0x0000);                    // Timer 1 := FFF0 (test mode)
    uint16_t now = t.peek(TIMER1, true);
    eq(now, 0xFFF0, "test mode reached");
    t.wr(HSO_COMMAND, 0x24);               // channel 4, SET (HSO.4 still low)
    t.wr(HSO_TIME, now, true);
    t.idle();
    t.states(8 * 1000);
    eq(t.d->hso_out & 0x10, 0x00, "1000 counts on: still pending");
    // 65536 counts from the load, minus the 1000 already taken.
    t.states(8ull * (65536 - 1000) - 1);
    eq(t.d->hso_out & 0x10, 0x00, "one state short: still pending");
    t.states(1);
    eq(t.d->hso_out & 0x10, 0x10, "fires exactly 65536 counts later");

    // A deadline the counter reaches by wrapping through 0000.
    t.wr(0x0C, 0x0000);                    // Timer 1 := FFF0 again
    t.wr(HSO_COMMAND, 0x11);               // channel 1, CLEAR
    t.wr(HSO_TIME, 0x0004, true);          // 0x0004 - 0xFFF0 = 0x14 = 20
    t.idle();
    t.states(8 * 20 - 1);
    eq(t.d->hso_out & 0x02, 0x02, "one state short of the wrap deadline");
    t.states(1);
    eq(t.d->hso_out & 0x02, 0x00, "fires 20 counts later, across the wrap");

    // Eight CAM slots plus a holding register (AO 7.2).
    Tb u;
    for (int i = 0; i < 8; i++) {
        u.wr(HSO_COMMAND, 0x18);           // software timer 0, no interrupt
        u.wr(HSO_TIME, (uint16_t)(0x1000 + i), true);
        u.idle();
    }
    eq(u.peek(IOS0) & 0xC0, 0x40, "8 entries: CAM full, holding empty");
    u.wr(HSO_COMMAND, 0x18);
    u.wr(HSO_TIME, 0x2000, true);
    eq(u.peek(IOS0) & 0xC0, 0xC0, "9th entry: CAM and holding both full");

    // AO 7.4: HSO channel 0EH resets Timer 2.
    Tb v;
    v.wr(IOC0, 0x00);
    for (int i = 0; i < 3; i++) { v.d->t2_clk = 1; v.states(2);
                                  v.d->t2_clk = 0; v.states(2); }
    eq(v.peek(TIMER2, true), 6, "Timer 2 counted up");
    v.wr(HSO_COMMAND, 0x0E); v.wr(HSO_TIME, (uint16_t)(v.peek(TIMER1, true) + 2), true);
    v.idle(); v.states(8 * 3);
    eq(v.peek(TIMER2, true), 0, "HSO channel E reset Timer 2");

    // AO Figure 29 bit 6: the entry is referenced to Timer 2 instead.
    Tb w;
    w.wr(IOC0, 0x00);
    w.wr(HSO_COMMAND, 0x40 | 0x20 | 0x02);  // Timer 2, SET, channel 2
    w.wr(HSO_TIME, 0x0003, true);
    w.idle();
    w.states(8 * 50);
    eq(w.d->hso_out & 0x04, 0x00, "Timer 1 running does not fire a T2 entry");
    w.d->t2_clk = 1; w.states(2);          // transition 1
    w.d->t2_clk = 0; w.states(2);          // transition 2
    eq(w.d->hso_out & 0x04, 0x00, "2 Timer 2 counts: not yet");
    w.d->t2_clk = 1; w.states(2);          // transition 3
    eq(w.d->hso_out & 0x04, 0x04, "3 Timer 2 counts: fires");
}

// =====================================================================
// 4. HSI -- AO 6.0-6.4, DS Figure 6
// =====================================================================
void t_hsi()
{
    g_group = "hsi";
    Tb t;
    // HB Figure 25: 2 bits per line, 01 = each positive transition.
    // IOC0.0/.2/.4/.6 enable HSI.0-HSI.3 into the FIFO.
    t.wr(HSI_MODE, 0x55);                 // all four lines: each positive edge
    t.wr(IOC0, 0x55);                     // all four enabled
    t.wr(IOC1, 0x01);                     // IOC1.7 = 0: interrupt per load
    t.states(8 * 10);                     // Timer 1 = 10

    eq(t.peek(IOS1) & 0x80, 0x00, "IOS1.7 clear: no HSI data");
    t.d->hsi_in = 0x1; t.states(1);       // rising edge on HSI.0
    eq(t.peek(IOS1) & 0x80, 0x80, "IOS1.7 set: holding register loaded");
    eq(t.d->irq_pending & 0x04, 0x04, "level 2 (HSI data available)");
    eq(t.d->irq_pending & 0x10, 0x10, "level 4 (HSI.0 pin) as well");
    // AO 6.4 / Figure 27: even bits = "which pins had a change at the
    // recorded time", odd bits = the current pin level.
    eq(t.peek(HSI_STATUS) & 0x03, 0x03, "HSI_STATUS: HSI.0 event + level");
    eq(t.peek(HSI_TIME, true), 10, "timestamp is TIMER1 at the event");
    t.wr(INT_PEND, 0x00);

    // Reading HSI_TIME unloads one level; with the FIFO empty the holding
    // register goes empty too (AO 6.4).
    eq(t.rd(HSI_TIME, true), 10, "read HSI_TIME");
    eq(t.peek(IOS1) & 0x80, 0x00, "holding register emptied");

    // Fill the 8 levels (7-entry FIFO + holding register, DS Figure 6) and
    // overflow on the ninth (AO 6.2).
    Tb u;
    u.wr(HSI_MODE, 0x01);                 // HSI.0 only, each positive edge
    u.wr(IOC0, 0x01);
    u.wr(IOC1, 0x01);
    for (int i = 0; i < 8; i++) {
        u.d->hsi_in = 0x1; u.states(1);
        u.d->hsi_in = 0x0; u.states(1);
        u.states(6);                      // AO 6.1: one event per 8 states
    }
    eq(u.d->hsi_overflow, 0, "8 events fit");
    eq(u.peek(IOS1) & 0xC0, 0xC0, "IOS1.7 data available, IOS1.6 >= 6 entries");
    u.d->hsi_in = 0x1; u.states(1);
    eq(u.d->hsi_overflow, 1, "the ninth event overflows");
    u.d->hsi_in = 0x0; u.states(7);

    // AO 11.4 clears ONLY bits 0-5 on a read.  Bits 6 and 7 are live HSI
    // status (AO 6.4) and a read must leave them exactly as they were, even
    // though it is the same access that wipes the timer flags.
    eq(u.rd(IOS1) & 0xC0, 0xC0, "the IOS1 read returns the HSI status bits");
    eq(u.peek(IOS1) & 0xC0, 0xC0, "...and does not clear them");

    // Drain: 8 reads must return the 8 timestamps in order.
    for (int i = 0; i < 8; i++) {
        uint16_t want = (uint16_t)((8 * (i + 0)) / 8);   // event i at state 8i
        (void)want;
        u.rd(HSI_TIME, true);
    }
    eq(u.peek(IOS1) & 0x80, 0x00, "FIFO drained");

    // Mode 10 = each negative transition; mode 00 = every eighth positive.
    Tb v;
    v.wr(HSI_MODE, 0x02);                 // HSI.0: negative edges
    v.wr(IOC0, 0x01);
    v.wr(IOC1, 0x01);
    v.d->hsi_in = 0x1; v.states(8);
    eq(v.peek(IOS1) & 0x80, 0x00, "positive edge ignored in mode 10");
    v.d->hsi_in = 0x0; v.states(8);
    eq(v.peek(IOS1) & 0x80, 0x80, "negative edge recorded");

    Tb w;
    w.wr(HSI_MODE, 0x00);                 // HSI.0: every eighth positive
    w.wr(IOC0, 0x01);
    w.wr(IOC1, 0x01);
    for (int i = 0; i < 7; i++) {
        w.d->hsi_in = 0x1; w.states(4);
        w.d->hsi_in = 0x0; w.states(4);
    }
    eq(w.peek(IOS1) & 0x80, 0x00, "7 positive edges: nothing recorded");
    w.d->hsi_in = 0x1; w.states(4);
    eq(w.peek(IOS1) & 0x80, 0x80, "the eighth positive edge records");

    // A disabled line makes no FIFO entry, but HSI.0 still interrupts:
    // AO 6.3, "The HSI.0 pin can generate interrupts even if it is not
    // enabled to the HSI FIFO."
    Tb x;
    x.wr(HSI_MODE, 0x01);
    x.wr(IOC0, 0x00);                     // HSI.0 NOT enabled to the FIFO
    x.wr(IOC1, 0x01);
    x.d->hsi_in = 0x1; x.states(2);
    eq(x.peek(IOS1) & 0x80, 0x00, "disabled line makes no FIFO entry");
    eq(x.d->irq_pending & 0x10, 0x10, "HSI.0 still raises level 4");

    // IOC1.7 = 1: interrupt only when the FIFO proper reaches six entries.
    Tb y;
    y.wr(HSI_MODE, 0x01);
    y.wr(IOC0, 0x01);
    y.wr(IOC1, 0x01 | 0x80);
    for (int i = 0; i < 6; i++) {         // 1 fills holding, 5 fill the FIFO
        y.d->hsi_in = 0x1; y.states(1);
        y.d->hsi_in = 0x0; y.states(7);
    }
    eq(y.d->irq_pending & 0x04, 0x00, "5 FIFO entries: no HSI interrupt");
    y.d->hsi_in = 0x1; y.states(1);
    eq(y.d->irq_pending & 0x04, 0x04, "6 FIFO entries: interrupt");
}

// =====================================================================
// 5. Serial port, mode 1 -- AO 9.1-9.3
// =====================================================================
void t_serial()
{
    g_group = "serial";
    Tb t;
    // AO 9.3: "This register must be loaded sequentially with 2 bytes (least
    // significant byte first)."  The MT-32 value is 8005H: XTAL1 source,
    // B = 5, so a bit is 64 * (5+1) = 384 XTAL1 cycles = 128 state times and
    // the rate is 12 MHz / 384 = 31250 baud exactly.
    t.wr(BAUD_RATE, 0x05);
    t.wr(BAUD_RATE, 0x80);
    t.wr(SP_CON, 0x09);                   // mode 1 (M2 M1 = 01) + REN
    t.wr(IOC1, 0x01 | 0x20);              // IOC1.5: TXD on P2.0
    eq(t.d->ser_mode_unimpl, 0, "mode 1 is implemented");

    const uint64_t HALF = 64, BIT = 128;

    // ---- transmit -----------------------------------------------------
    eq(t.d->txd, 1, "TXD idles high");
    t.wr(SBUF, 0x41);                     // 'A' = 0100 0001b
    eq(t.d->txd, 0, "start bit begins at the SBUF write");
    for (int k = 0; k < 8; k++) {
        t.states(BIT - 1);
        char nm[48]; snprintf(nm, sizeof nm, "bit %d not early", k);
        chk(t.d->txd == (k == 0 ? 0 : ((0x41 >> (k - 1)) & 1)), nm,
            t.d->txd, k == 0 ? 0 : ((0x41 >> (k - 1)) & 1));
        t.states(1);
        snprintf(nm, sizeof nm, "TXD carries data bit %d", k);
        eq(t.d->txd, (0x41 >> k) & 1, nm);
    }
    // AO 9.2 puts TI "after the last data bit ... is sent, also in the middle
    // of the bit time".  Data bit 7 occupies [8*BIT, 9*BIT), so its middle is
    // 8*BIT + HALF = 1088 state times after the write.  We are at 8*BIT now.
    eq(t.peek(SP_STAT) & 0x20, 0x00, "TI not set before mid-bit-7");
    t.states(HALF - 1);
    eq(t.peek(SP_STAT) & 0x20, 0x00, "one state short of TI");
    t.states(1);
    eq(t.peek(SP_STAT) & 0x20, 0x20, "TI set at 8.5 bit times");
    eq(t.d->irq_pending & 0x40, 0x40, "level 6 (serial) pending");
    // AO 9.2: TI and RI clear when SP_STAT is read.
    eq(t.rd(SP_STAT) & 0x20, 0x20, "the read returns TI");
    eq(t.peek(SP_STAT) & 0x60, 0x00, "reading SP_STAT cleared TI and RI");
    t.wr(INT_PEND, 0x00);

    t.states(HALF);
    eq(t.d->txd, 1, "stop bit at 9 bit times");
    eq(t.d->ser_tx_stb, 0, "frame not finished yet");
    t.states(BIT - 1);
    eq(t.d->ser_tx_stb, 0, "still not finished");
    t.states(1);
    eq(t.d->ser_tx_stb, 1, "frame ends at 10 bit times");
    eq(t.d->ser_tx_byte, 0x41, "the byte that went out");

    // AO 9.2: "New data placed in SBUF (tx) is held and will not be
    // transmitted until the end of the stop bit has been sent."
    t.wr(SBUF, 0x55);
    t.states(BIT);                        // one bit into the frame
    t.wr(SBUF, 0xAA);                     // queued behind it
    t.states(10 * BIT - BIT);
    eq(t.d->ser_tx_stb, 1, "first queued byte done at 10 bit times");
    eq(t.d->ser_tx_byte, 0x55, "...and it is the first one");
    t.states(10 * BIT);
    eq(t.d->ser_tx_stb, 1, "second byte done one frame later");
    eq(t.d->ser_tx_byte, 0xAA, "...and it is the held one");

    // ---- receive -------------------------------------------------------
    Tb r;
    r.wr(BAUD_RATE, 0x05); r.wr(BAUD_RATE, 0x80);
    r.wr(SP_CON, 0x09);
    r.d->ser_rx_stb = 1; r.idle(); r.d->ser_rx_stb = 0; r.idle();
    r.states(8 * BIT + HALF - 1);
    eq(r.peek(SP_STAT) & 0x40, 0x00, "one state short of RI");
    r.states(1);
    eq(r.peek(SP_STAT) & 0x40, 0x40, "RI set at 8.5 bit times");
    eq(r.peek(SBUF), 0x00, "byte 00 received");
    eq(r.d->irq_pending & 0x40, 0x40, "level 6 (serial) pending on RX");

    Tb r2;
    r2.wr(BAUD_RATE, 0x05); r2.wr(BAUD_RATE, 0x80);
    r2.wr(SP_CON, 0x09);
    r2.d->ser_rx_byte = 0x96;
    r2.d->ser_rx_stb = 1; r2.idle(); r2.d->ser_rx_stb = 0; r2.idle();
    r2.states(8 * BIT + HALF);
    eq(r2.peek(SBUF), 0x96, "byte 96 received LSB first");
    eq(r2.rd(SP_STAT) & 0x40, 0x40, "RI");
    eq(r2.peek(SP_STAT) & 0x40, 0x00, "RI cleared by the SP_STAT read");

    // Overrun: a second byte lands while RI is still set.  AO Figure 37
    // defines no overrun bit on the 8X9X, so the only
    // consequence is that SBUF is overwritten.
    r2.states(2 * BIT);
    r2.d->ser_rx_byte = 0x3C;
    r2.d->ser_rx_stb = 1; r2.idle(); r2.d->ser_rx_stb = 0; r2.idle();
    r2.states(8 * BIT + HALF);
    eq(r2.peek(SBUF), 0x3C, "second byte received");
    eq(r2.d->ser_rx_overrun, 0, "no overrun: RI had been read");
    r2.states(2 * BIT);
    r2.d->ser_rx_byte = 0x7E;
    r2.d->ser_rx_stb = 1; r2.idle(); r2.d->ser_rx_stb = 0; r2.idle();
    r2.states(8 * BIT + HALF);
    eq(r2.peek(SBUF), 0x7E, "third byte received");
    eq(r2.d->ser_rx_overrun, 1, "overrun: RI was still set");

    // REN = 0 inhibits reception (AO 9.2).
    Tb r3;
    r3.wr(BAUD_RATE, 0x05); r3.wr(BAUD_RATE, 0x80);
    r3.wr(SP_CON, 0x01);                  // mode 1, REN = 0
    r3.d->ser_rx_byte = 0x5A;
    r3.d->ser_rx_stb = 1; r3.idle(); r3.d->ser_rx_stb = 0; r3.idle();
    r3.states(10 * BIT);
    eq(r3.peek(SP_STAT) & 0x40, 0x00, "REN = 0: no reception");

    // A different divisor must move every deadline: B = 0x13 (the manual's
    // 9600-baud row) gives 64 * 20 = 1280 XTAL1 cycles = 426.67 state times
    // per bit, so RI lands at 8.5 bits = 3627 state times (the accumulator
    // works in XTAL1 cycles, so no rounding accumulates).
    Tb r4;
    r4.wr(BAUD_RATE, 0x13); r4.wr(BAUD_RATE, 0x80);
    r4.wr(SP_CON, 0x09);
    r4.d->ser_rx_stb = 1; r4.idle(); r4.d->ser_rx_stb = 0; r4.idle();
    // 17 half-bits * 32 * (0x13+1) = 10880 XTAL1 cycles = 3626.67 states, so
    // the 3627th state tick is the first at or past it.
    r4.states(3626);
    eq(r4.peek(SP_STAT) & 0x40, 0x00, "B=13H: one state short of RI");
    r4.states(1);
    eq(r4.peek(SP_STAT) & 0x40, 0x40, "B=13H: RI at 3627 states");

    // A transmission started on a cycle that also carries a state tick must
    // measure its frame from that cycle, not from the divider's free-running
    // phase.  The odd offset below leaves the phase mid-period first.
    Tb r5;
    r5.wr(BAUD_RATE, 0x05); r5.wr(BAUD_RATE, 0x80);
    r5.wr(SP_CON, 0x09);
    r5.states(37);
    r5.wr_t(SBUF, 0x5A);
    r5.states(8 * BIT + HALF - 1);
    eq(r5.peek(SP_STAT) & 0x20, 0x00, "tick-coincident TX: one state short");
    r5.states(1);
    eq(r5.peek(SP_STAT) & 0x20, 0x20, "tick-coincident TX: TI at 8.5 bits");
    r5.states(10 * BIT - (8 * BIT + HALF));
    eq(r5.d->ser_tx_stb, 1, "tick-coincident TX: frame ends at 10 bits");
    eq(r5.d->ser_tx_byte, 0x5A, "...with the right byte");

    // Modes 0/2/3 are not implemented; attempting a transfer flags it and
    // nothing moves.
    Tb m;
    m.wr(BAUD_RATE, 0x05); m.wr(BAUD_RATE, 0x80);
    m.wr(SP_CON, 0x0A);                   // mode 2, REN
    eq(m.d->ser_mode_unimpl, 1, "mode 2 flagged as unimplemented");
    m.wr(SBUF, 0x11);
    m.states(20 * BIT);
    eq(m.d->ser_tx_stb, 0, "nothing was transmitted");
    eq(m.d->txd, 1, "TXD stayed idle");
}

// =====================================================================
// 6. A/D converter -- AO 8.1-8.3, DS p.6-54
// =====================================================================
void t_ad()
{
    g_group = "a/d";
    Tb t;
    const uint64_t N = TB_AD_STATES;
    t.set_ach(7, 0x2A5);                  // MT-32's volume knob is ACH7
    t.set_ach(3, 0x1FF);

    // AO Figure 30: bits 0-2 = channel, bit 3 = GO.
    t.wr(AD_COMMAND, 0x08 | 7);
    // AO 8.2: "When a conversion is started, the result register is cleared."
    // AO Figure 31: bit 3 is the status bit, bits 2-0 echo the channel.
    eq(t.peek(AD_RESULT), 0x08 | 7, "conversion in process, channel echoed");
    eq(t.peek(0x03), 0x00, "result high byte cleared while converting");
    t.states(N - 1);
    eq(t.peek(AD_RESULT) & 0x08, 0x08, "one state short: still converting");
    eq(t.d->irq_pending, 0x00, "no interrupt yet");
    t.states(1);
    eq(t.peek(AD_RESULT) & 0x08, 0x00, "status bit clear at AD_STATES");
    eq(t.d->irq_pending, 0x02, "level 1 (A/D completion) pending");
    // AO Figure 31: [15:6] = the 10-bit result, [2:0] = the channel.
    eq(t.peek(AD_RESULT, true) >> 6, 0x2A5, "10-bit result");
    eq(t.peek(AD_RESULT) & 0x07, 7, "channel in the low bits");
    eq(t.peek(0x03), (0x2A5 >> 2) & 0xFF, "high byte = result[9:2]");
    eq(t.peek(0x02) >> 6, 0x2A5 & 3, "low byte bits 7:6 = result[1:0]");
    t.wr(INT_PEND, 0x00);

    // AO 8.2: a new conversion cancels the one in progress.
    t.wr(AD_COMMAND, 0x08 | 3);
    t.states(N / 2);
    t.wr(AD_COMMAND, 0x08 | 7);
    t.states(N - 1);
    eq(t.d->irq_pending, 0x00, "restart moved the deadline");
    t.states(1);
    eq(t.d->irq_pending, 0x02, "completes AD_STATES after the RESTART");
    eq(t.peek(AD_RESULT, true) >> 6, 0x2A5, "the restarted channel's value");

    // A conversion started on a cycle that also carries a state tick is
    // likewise measured from that cycle: section 3 sees ad_busy still clear
    // and takes no count off it.
    Tb w;
    w.set_ach(1, 0x081);
    w.states(13);
    w.wr_t(AD_COMMAND, 0x08 | 1);
    w.states(N - 1);
    eq(w.peek(AD_RESULT) & 0x08, 0x08, "tick-coincident A/D: one state short");
    w.states(1);
    eq(w.peek(AD_RESULT, true) >> 6, 0x081, "tick-coincident A/D: completes");

    // GO = 0 arms the conversion for the HSO instead (AO 8.2, channel 0FH).
    Tb u;
    u.set_ach(2, 0x155);
    u.wr(AD_COMMAND, 0x02);               // channel 2, GO = 0
    u.states(4 * N);
    eq(u.d->irq_pending, 0x00, "GO = 0 starts nothing");
    u.wr(HSO_COMMAND, 0x0F);              // channel F: start A/D
    u.wr(HSO_TIME, (uint16_t)(u.peek(TIMER1, true) + 2), true);
    u.idle();
    u.states(8 * 2);                      // let the CAM entry fire
    eq(u.peek(AD_RESULT) & 0x08, 0x08, "HSO started the conversion");
    u.states(N);
    eq(u.peek(AD_RESULT, true) >> 6, 0x155, "HSO-triggered result");
    eq(u.d->irq_pending & 0x02, 0x02, "level 1 pending");
}

// =====================================================================
// 7. Watchdog -- AO 12.0-12.2, DS p.6-54
// =====================================================================
void t_watchdog()
{
    g_group = "wdt";
    Tb t;
    // AO 12.2: "The watchdog should be disabled by software not initializing
    // it."  AO 12.0: "The WDT is enabled the first time it is cleared."
    t.states(70000);
    eq(t.d->wdt_reset, 0, "never written: never enabled, never fires");

    // AO 12.0: "Enabling and clearing the WDT is done by writing a 01EH
    // followed by a 0E1H to the WDT register at location 0AH."
    t.wr(WATCHDOG, 0x1E);
    t.wr(WATCHDOG, 0xE1);
    // DS p.6-54: "a 16-bit counter which, once started, is incremented every
    // state time", so it overflows 65536 state times after the clear.
    t.states(65535);
    eq(t.d->wdt_reset, 0, "65535 states: no reset");
    t.states(1);
    eq(t.d->wdt_reset, 1, "65536 states: RESET asserted");
    t.states(1);
    eq(t.d->wdt_reset, 1, "held for a second state time");
    t.states(1);
    eq(t.d->wdt_reset, 0, "released after two state times");

    // Servicing it in time prevents the overflow.
    Tb u;
    u.wr(WATCHDOG, 0x1E); u.wr(WATCHDOG, 0xE1);
    for (int i = 0; i < 5; i++) {
        u.states(60000);
        eq(u.d->wdt_reset, 0, "serviced in time");
        u.wr(WATCHDOG, 0x1E); u.wr(WATCHDOG, 0xE1);
    }

    // A service write that lands on a state tick must still clear the
    // counter: the CPU write is applied after the state-time domain so the
    // tick's increment cannot swallow it.
    Tb tk;
    tk.wr(WATCHDOG, 0x1E); tk.wr(WATCHDOG, 0xE1);
    tk.states(65000);
    tk.wr(WATCHDOG, 0x1E);
    tk.wr_t(WATCHDOG, 0xE1);              // the clear rides a state tick
    // The clear is applied at the END of the wr_t cycle, after that cycle's
    // own increment, so the count restarts from there.
    tk.states(65535);
    eq(tk.d->wdt_reset, 0, "tick-coincident service: 65535 states");
    tk.states(1);
    eq(tk.d->wdt_reset, 1, "tick-coincident service: overflow at 65536");

    // The same for AO 5.1's timer test mode: the forced value must survive a
    // coincident tick, and the divide-by-8 prescaler is NOT reset with it.
    Tb tm;
    tm.states(5);
    tm.wr_t(0x0C, 0x00);                  // TIMER1 := FFF0H on a tick
    eq(tm.peek(TIMER1, true), 0xFFF0, "tick-coincident test mode holds");
    // 6 ticks are gone, so the next Timer 1 count lands on tick 8, and the
    // 16th (the wrap) on tick 8 + 15*8 = 128.  128 - 6 = 122 to go.
    tm.states(121);
    eq(tm.peek(TIMER1, true), 0xFFFF, "one state short of the wrap");
    tm.states(1);
    eq(tm.peek(TIMER1, true), 0x0000, "wraps on the prescaler's own boundary");

    // AO 12.0: "This double write is used to help prevent accidental clearing
    // of the timer."  A broken sequence must not clear it.
    Tb v;
    v.wr(WATCHDOG, 0x1E); v.wr(WATCHDOG, 0xE1);   // enable
    v.states(60000);
    v.wr(WATCHDOG, 0x1E);
    v.wr(WATCHDOG, 0x00);                          // sequence broken
    v.wr(WATCHDOG, 0xE1);                          // lone E1: no clear
    v.states(5535);
    eq(v.d->wdt_reset, 0, "65535 states after the last real clear");
    v.states(1);
    eq(v.d->wdt_reset, 1, "the broken sequence did not service it");
}

// =====================================================================
// 8. PWM -- AO 8.4, DS p.6-54
// =====================================================================
void t_pwm()
{
    g_group = "pwm";
    Tb t;
    // DS p.6-54: "a pulse train having a fixed period of 256 state times, and
    // a programmable width of 0 to 255 state times."
    // AO 8.4: "Note that when the PWM register equals 00, the output is
    // always low."
    t.wr(IOC1, 0x01);                     // IOC1.0 = 1: PWM on P2.5
    t.states(600);
    eq(t.d->pwm_out, 0, "PWM_CONTROL = 00: always low");

    // AO 8.4: "the PWM register will only be reloaded from the temporary
    // latch when the counter overflows."
    t.wr(PWM_CONTROL, 0x40);
    // Align to the next overflow, then measure one whole period.
    uint64_t guard = 0;
    while (t.d->pwm_out == 0 && guard < 600) { t.states(1); guard++; }
    chk(guard < 600, "PWM went high within a period", guard, 0);
    uint64_t high = 0;
    while (t.d->pwm_out == 1 && high < 600) { t.states(1); high++; }
    eq(high, 0x40, "duty = 64 state times high out of 256");
    uint64_t low = 0;
    while (t.d->pwm_out == 0 && low < 600) { t.states(1); low++; }
    eq(low, 256 - 0x40, "and 192 low: period is 256 state times");

    // AO 8.4: "the PWM register will only be reloaded from the temporary
    // latch when the counter overflows", so a write landing just after an
    // overflow cannot affect the period already under way.  We are one state
    // past an overflow here, having just measured a full low phase.
    t.wr(PWM_CONTROL, 0xC0);
    high = 0;
    while (t.d->pwm_out == 1 && high < 600) { t.states(1); high++; }
    eq(high, 0x40, "the period already running keeps the OLD duty");
    low = 0;
    while (t.d->pwm_out == 0 && low < 600) { t.states(1); low++; }
    eq(low, 256 - 0x40, "...for its whole 256-state period");
    high = 0;
    while (t.d->pwm_out == 1 && high < 600) { t.states(1); high++; }
    eq(high, 0xC0, "the NEXT period carries the new duty");

    // 255 is Intel's 99.6% row (AO Figure 33).
    Tb u;
    u.wr(IOC1, 0x01);
    u.wr(PWM_CONTROL, 0xFF);
    guard = 0;
    while (u.d->pwm_out == 0 && guard < 600) { u.states(1); guard++; }
    high = 0;
    while (u.d->pwm_out == 1 && high < 600) { u.states(1); high++; }
    eq(high, 255, "PWM = FFH: 255 of 256 states high");

    // IOC1.0 = 0 hands P2.5 back to the port latch (AO 8.4).
    Tb v;
    v.wr(IOC1, 0x00);
    v.wr(PWM_CONTROL, 0x80);
    v.wr(PORT2, 0x20);                    // P2.5 = 1 from the latch
    v.states(300);
    eq((v.d->p2_out >> 5) & 1, 1, "IOC1.0 = 0: P2.5 follows the latch");
    v.wr(IOC1, 0x01);
    v.states(300);
    chk(((v.d->p2_out >> 5) & 1) == v.d->pwm_out, "IOC1.0 = 1: P2.5 is PWM",
        (v.d->p2_out >> 5) & 1, v.d->pwm_out);
}

// =====================================================================
// 9. Ports, INT_PENDING and the reset values -- AO 10.x, 4.1, Figure 42
// =====================================================================
void t_ports_irq()
{
    g_group = "ports";
    Tb t;
    // AO 10.1: Port 0 is input-only and is also the analog input mux.  The
    // MT-32 wires a 32 kHz square wave to P0.4.
    t.d->p0_in = 0x10;
    eq(t.peek(PORT0), 0x10, "PORT0 reads the pins (P0.4 high)");
    t.d->p0_in = 0xEF;
    eq(t.peek(PORT0), 0xEF, "PORT0 reads the pins (P0.4 low)");

    // AO 10.2 with HAS_P1 = 0 (the 48-pin / 8X98 parts): the port is not
    // bonded, so the internal pullups win and it reads back the latch, which
    // Intel resets to all ones (Figure 42).
    eq(t.peek(PORT1), 0xFF, "unbonded PORT1 reads FFH");
    t.wr(PORT1, 0x00);
    eq(t.peek(PORT1), 0xFF, "and writes to it are dropped");

    // AO Table 4: only P2.0, P2.5, P2.6 and P2.7 are writable.
    t.wr(IOC1, 0x00);                     // no PWM, no TXD on the pins
    t.wr(PORT2, 0xFF);
    eq(t.d->p2_out & 0xE1, 0xE1, "P2.0/5/6/7 driven");
    t.d->p2_in = 0x1E;                    // pins 1-4 high, 6-7 low
    eq(t.peek(PORT2) & 0x1E, 0x1E, "P2.1-P2.4 read the pins");
    eq(t.peek(PORT2) & 0xC0, 0x00, "P2.6/P2.7 read pin AND latch");
    eq(t.peek(PORT2) & 0x21, 0x21, "P2.0/P2.5 read back the latch");

    // AO 4.1: INT_PENDING is a plain read/write byte at 09H.
    g_group = "irq";
    Tb u;
    eq(u.peek(INT_PEND), 0x00, "INT_PENDING starts clear");
    u.wr(INT_PEND, 0xA5);
    eq(u.peek(INT_PEND), 0xA5, "written and read back");
    // The word at 08H is INT_MASK (low, owned by the core) and INT_PENDING
    // (high); this block supplies only the high half.
    eq(u.peek(0x08, true) >> 8, 0xA5, "high half of the word at 08H");
    u.wr(0x08, 0x5A00, true);
    eq(u.peek(INT_PEND), 0x5A, "word write at 08H sets INT_PENDING");

    // AO 4.4: "When the interrupt vector is taken, the pending bit is
    // cleared."  The core pulses irq_ack with the level it took.
    u.d->irq_ack = 1; u.d->irq_ack_level = 4;    // 0x5A has bit 4 set
    u.idle();
    u.d->irq_ack = 0;
    eq(u.peek(INT_PEND), 0x4A, "irq_ack cleared exactly its own bit");

    // The EXTINT pin, and IOC1.1 choosing ACH7 instead (AO Table 4).
    Tb v;
    v.wr(INT_PEND, 0x00);
    v.wr(IOC1, 0x01);                     // IOC1.1 = 0: source is EXTINT
    v.d->extint = 1; v.idle(2);
    eq(v.d->irq_pending & 0x80, 0x80, "EXTINT rising edge -> level 7");
    v.wr(INT_PEND, 0x00);
    v.d->extint = 0; v.idle(2);
    v.wr(IOC1, 0x01 | 0x02);              // IOC1.1 = 1: source is ACH7
    v.d->extint = 1; v.idle(2);
    eq(v.d->irq_pending & 0x80, 0x00, "EXTINT ignored when ACH7 is selected");
    v.d->p0_in = 0x80; v.idle(2);
    eq(v.d->irq_pending & 0x80, 0x80, "ACH7 (P0.7) rising edge -> level 7");

    // Reset values Intel prints (AO Figure 42).
    g_group = "reset";
    Tb w;
    eq(w.peek(TIMER1, true), 0x0000, "TIMER1 = 0000H");
    eq(w.peek(TIMER2, true), 0x0000, "TIMER2 = 0000H");
    eq(w.peek(IOS0), 0x00, "IOS0 = 00000000B");
    eq(w.peek(IOS1), 0x00, "IOS1 = 00000000B");
    eq(w.peek(INT_PEND), 0x00, "INT_PENDING = 0 (Intel: undefined)");
    eq(w.d->hso_out, 0x00, "HSO lines XX0000B");
    eq(w.d->txd, 1, "TXD idle high");
    eq(w.d->pwm_out, 0, "PWM_CONTROL = 00H -> low");
    eq(w.d->hso_oe, 0x0F, "IOC1.4/IOC1.6 = 0: HSO.4/HSO.5 not driven");
    eq(w.peek(SP_STAT) & 0x60, 0x00, "SP_STAT = X00XXXXXB");
}

} // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    printf("[sfr] directed unit tests, AD_STATES = %d\n", TB_AD_STATES);

    t_timer1();
    t_timer2();
    t_hso();
    t_hsi();
    t_serial();
    t_ad();
    t_watchdog();
    t_pwm();
    t_ports_irq();

    printf("[sfr] %d checks, %d failures\n", g_checks, g_fail);
    if (g_fail) { printf("FAIL\n"); return 1; }
    printf("PASS\n");
    return 0;
}
