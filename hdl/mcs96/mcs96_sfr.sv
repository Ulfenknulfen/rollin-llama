// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mcs96_sfr.sv -- Intel MCS-96 (first-generation 8x9x) on-chip peripheral block.
//
// Everything at register-file addresses 0x02-0x17 that the CPU core routes out
// through its `sfr_*` port, plus INT_PENDING, which the core's priority
// encoder consumes.
//
// Provenance rule: written from Intel material only --
//
//   AO  Intel 8X9X User's Manual, "MCS-96 8X9X Architectural Overview",
//       sim/mcs96/isa/ref/8x9x_users_manual.pdf.  Cited by manual page.
//   DS  Intel 270014-004, "809X-90, 839X-90" datasheet,
//       sim/mcs96/isa/ref/809x_270014.pdf.  Cited by manual page (6-5x).
//   HB  Intel 1991 16-Bit Embedded Controller Handbook,
//       sim/mcs96/isa/ref/1991_16bit_handbook.pdf -- the same 8X9X overview
//       in a cleaner typesetting, for re-reading the figures whose OCR the
//       8x9x PDF mangles (the HSI mode field, the reset-status table).
//
// The MAME-derived oracle referees only Timer 1, INT_PENDING and interrupt
// dispatch here; every other
// feature is pinned by hand-computed directed tests in sim/mcs96/sfr/.
//
// ---------------------------------------------------------------------------
// SFR map (AO Figure 5, p.1-6, corroborated by every register description)
//
//   addr  read                         write
//   02    AD_RESULT (lo)               AD_COMMAND
//   03    AD_RESULT (hi)               HSI_MODE
//   04    HSI_TIME (lo)   word-read    HSO_TIME (lo)   word-write only
//   05    HSI_TIME (hi)    only        HSO_TIME (hi)
//   06    HSI_STATUS                   HSO_COMMAND
//   07    SBUF (RX)                    SBUF (TX)
//   08    INT_MASK -- owned by the CORE.  This block supplies
//         only the HIGH half of a WORD access at 08H, which is INT_PENDING.
//   09    INT_PENDING                  INT_PENDING
//   0A    TIMER1 (lo)     word-read    WATCHDOG
//   0B    TIMER1 (hi)      only        --
//   0C    TIMER2 (lo)     word-read    (test mode: sets both timers, AO 5.1)
//   0D    TIMER2 (hi)      only        --
//   0E    IOPORT0                      BAUD_RATE (two sequential byte writes)
//   0F    IOPORT1                      IOPORT1
//   10    IOPORT2                      IOPORT2
//   11    SP_STAT                      SP_CON
//   12-14 --                           --
//   15    IOS0                         IOC0
//   16    IOS1                         IOC1
//   17    --                           PWM_CONTROL
//
// Port protocol.  `sfr_rd` / `sfr_wr` are one-cycle strobes; `sfr_addr`,
// `sfr_size` and `sfr_wdata` are valid in that cycle, and `sfr_rdata` is
// combinational from `sfr_addr` in the SAME cycle (mcs96_core's access engine
// samples it in state AC_SFR).  Read side effects -- IOS1 clearing bits 0-5,
// SP_STAT clearing TI/RI, HSI_TIME unloading the FIFO -- land on the clock
// edge that ends that cycle.
//
// Ordering inside the one sequential process, and why:
//   1  per-cycle defaults
//   2  CPU writes, then CPU read side effects
//   3  state-time domain: timers, watchdog, PWM, A/D, HSI sampling, baud
//   4  HSI FIFO
//   5  HSO CAM countdowns and firing, then holding register -> CAM
//   6  serial bit engine
//   7  Timer 2 resets, external-interrupt pins, A/D start
//   8  INT_PENDING
// A hardware flag SET therefore always beats a same-cycle software read-clear
// (steps 3-7 run after step 2), which is the conservative direction: no
// status bit or interrupt is ever lost to a coincident read.
// ---------------------------------------------------------------------------

module mcs96_sfr #(
    // A/D conversion time, in state times.
    //   168  809X-90 / 839X-90 -- DS p.6-54: "It has a fixed conversion time
    //        of 168 state times, (42 microseconds with a 12 MHz clock)".
    //        This is the OLD MT-32 board's C8095-90.
    //    88  8X9XBH / 8X9XJF / 8X98 -- AO p.1-36: "Each conversion on the
    //        8X9X requires 88 state-times (22 us at 12 MHz)".  This is the
    //        new MT-32 / CM-32L board's P8098.
    parameter int AD_STATES = 168,

    // Oscillator periods per state time.  AO p.1-5 / DS p.6-52: the crystal
    // frequency is divided by 3, and "3 oscillator periods are referred to as
    // one state time".  The baud-rate generator is the only block Intel
    // specifies in XTAL1 cycles rather than state times, so it is the only
    // user of this parameter.
    parameter int OSC_PER_STATE = 3,

    // Port 1 exists only on the 68-pin parts.  AO p.1-43: "Port 1, Port 2.6
    // and Port 2.7 are not available on the 8X98."  The MT-32's C8095-90 is
    // a 48-pin package and the CM-32L's P8098 is the 8-bit-bus part, so
    // neither bonds Port 1 -- hence the default.
    parameter bit HAS_P1 = 1'b0,

    // Port 0 pins that exist: 8 on the 8X9X, 4 (P0.4-P0.7) on the 8X98
    // (AO p.1-43, "The 8X98 devices only have 4 Port 0 pins").
    parameter logic [7:0] P0_MASK = 8'hFF,

    // Harness-only byte-level serial injector (see the ser_rx_* ports).
    parameter bit SER_TESTIF = 1'b1
)(
    input  logic        clk,
    input  logic        rst_n,

    // ---- CPU SFR port -----------------------------------------------------
    input  logic [7:0]  sfr_addr,
    input  logic        sfr_rd,
    input  logic        sfr_wr,
    input  logic        sfr_size,      // 0 = byte, 1 = word
    input  logic [15:0] sfr_wdata,
    output logic [15:0] sfr_rdata,

    // ---- timebase ---------------------------------------------------------
    // One pulse per Intel state time.  A harness may derive it from the
    // core's charged st_cycles, so lockstep against MAME (whose timers are
    // sampled at instruction boundaries too) stays exact; mcs96_pacer makes it
    // free-running at XTAL1/3.  Nothing here cares which, because every
    // peripheral in this file is specified in state times.
    input  logic        st_tick,

    // ---- interrupt controller (INT_PENDING, SFR 09H) ----------------------
    output logic [7:0]  irq_pending,
    input  logic        irq_ack,
    input  logic [2:0]  irq_ack_level,
    // Harness-only: OR these bits into INT_PENDING for one cycle.  Tie 0 in
    // the board model.  Exists for the same reason the core's force_* ports
    // do -- to set up a state the stimulus cannot otherwise reach.

    // ---- pins -------------------------------------------------------------
    input  logic [7:0]  p0_in,         // PORT0 / ACH0-7 digital levels
    input  logic [79:0] ach,           // 8 x 10-bit samples, ch n = ach[10n +: 10]
    input  logic        extint,        // EXTINT pin (P2.2)
    input  logic        t2_clk,        // T2CLK pin (P2.3)
    input  logic        t2_rst,        // T2RST pin (P2.4)
    input  logic [3:0]  hsi_in,        // HSI.0 - HSI.3
    output logic [5:0]  hso_out,       // HSO.0 - HSO.5 levels
    output logic [5:0]  hso_oe,        // HSO.4/.5 gated by IOC1.4/IOC1.6
    output logic        pwm_out,
    input  logic [7:0]  p1_in,
    output logic [7:0]  p1_out,
    /* verilator lint_off UNUSEDSIGNAL */
    // P2.0 and P2.5 are output-only pins (AO 10.3), so the block never reads
    // p2_in[0] / p2_in[5].
    input  logic [7:0]  p2_in,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [7:0]  p2_out,
    input  logic        rxd,
    output logic        txd,
    output logic        wdt_reset,     // watchdog overflow -> chip reset

    // ---- byte-level serial test interface (tb_sfr's harness ports) --------
    // ser_rx_stb serialises ser_rx_byte onto the receiver's input AT THE
    // CURRENT BAUD RATE, so RI timing is measured against the real divider
    // rather than against a shortcut. ser_tx_stb pulses when a frame
    // finishes on TXD, with the byte on ser_tx_byte. dbg_irq_set lets the
    // bench force pending-interrupt bits.
    input  logic        ser_rx_stb,
    input  logic [7:0]  ser_rx_byte,
    output logic        ser_tx_stb,
    output logic [7:0]  ser_tx_byte,
    input  logic [7:0]  dbg_irq_set,

    // ---- test-only observability for conditions the 8X9X has no SFR bit for
    output logic        ser_rx_overrun, // SBUF(rx) overwritten while RI was set
    output logic        hsi_overflow,   // 9th event with FIFO + holding full
    output logic        ser_mode_unimpl // a transfer attempted in mode 0/2/3
);

    // =====================================================================
    // State
    // =====================================================================
    logic [15:0] timer1, timer2;
    logic [2:0]  t1_pre;              // AO 5.1: Timer 1 counts every 8 states
    logic        t2_src_q;

    logic [15:0] wdt;
    logic        wdt_en, wdt_seq;
    logic [1:0]  wdt_low;             // RESET held low 2 state times (DS 6-54)

    logic [7:0]  pwm_cnt, pwm_reg, pwm_latch;
    logic        pwm_hi;

    logic [2:0]  ad_chan;
    logic [15:0] ad_result;
    logic        ad_busy;
    logic [8:0]  ad_cnt;
    logic [9:0]  ad_sample;

    /* verilator lint_off UNUSEDSIGNAL */
    // sp_con[4] (TB8) and sp_con[2] (PEN) belong to modes 2/3 and to parity,
    // neither of which this block implements (see ser_mode_unimpl); they are
    // stored so that a read-modify-write of SP_CON by firmware behaves, and
    // deliberately have no effect.  sp_stat[4:0] are Intel's indeterminate
    // bits.  ad_result's middle bits are constants of the format.
    logic [4:0]  sp_con;              // TB8 REN PEN M2 M1
    logic [7:0]  sp_stat;             // [7] RB8/RPE  [6] RI  [5] TI
    /* verilator lint_on UNUSEDSIGNAL */

    logic [7:0]  ioc0, ioc1;
    logic [5:0]  ios1_flags;          // IOS1[5:0]; [7:6] are live status
    logic [7:0]  p1_reg;
    /* verilator lint_off UNUSEDSIGNAL */
    // p2_reg[4:1] can never be non-zero: AO Table 4 makes P2.1-P2.4 inputs
    // and the write mask (0xE1) drops them.  Kept full width so the register
    // reads back as Intel's 8-bit IOPORT2.
    logic [7:0]  p2_reg;
    /* verilator lint_on UNUSEDSIGNAL */

    logic [7:0]  hsi_mode;
    logic [3:0]  hsi_q;
    logic [2:0]  hsi_div [0:3];       // the four divide-by-8 counters
    // DS Figure 6 (p.6-52): a 7 x 20-bit FIFO plus a holding register --
    // "an 8-level FIFO" in total (DS p.6-53).
    logic [19:0] hsi_fifo [0:6];
    logic [2:0]  hsi_cnt;
    logic [19:0] hsi_hold;
    logic        hsi_hold_v;
    logic        hsi_fifo6_q;

    logic [6:0]  hso_command;
    logic [7:0]  cam_v;
    logic [6:0]  cam_cmd  [0:7];
    logic [15:0] cam_time [0:7];
    logic [16:0] cam_cnt  [0:7];      // counts down on the referenced timer
    logic [6:0]  hold_cmd;
    logic [15:0] hold_time;
    logic        hold_v;
    logic [5:0]  hso_pin;             // IOS0[5:0]

    logic [15:0] baud_reg;
    logic        baud_ph;             // 0 = next BAUD_RATE write is the LSB
    logic [7:0]  sbuf_rx;
    logic [21:0] tx_acc, rx_acc, inj_acc;
    logic [21:0] baud_t2cnt;
    logic        baud_t2q;
    logic [4:0]  tx_half, rx_half, inj_half;
    logic        tx_act, rx_act, inj_act;
    logic [7:0]  tx_sr, inj_sr;
    logic [6:0]  rx_sr;
    logic [7:0]  tx_pend;
    logic        tx_pend_v;
    logic        rxd_q;
    logic        inj_line;

    logic [7:0]  pending;
    logic        extint_q, ach7_q;

    assign irq_pending = pending;
    assign wdt_reset   = (wdt_low != 2'd0);
    assign hso_out     = hso_pin;
    assign hso_oe      = { ioc1[6], ioc1[4], 4'b1111 };   // AO 7.0
    assign pwm_out     = pwm_hi;
    assign p1_out      = p1_reg;

    // =====================================================================
    // Combinational views
    // =====================================================================
    wire        rxd_i = (SER_TESTIF && inj_act) ? inj_line : rxd;

    wire [3:0]  hsi_ev_hold = hsi_hold[19:16];
    wire [7:0]  hsi_status  = { hsi_q[3], hsi_ev_hold[3], hsi_q[2], hsi_ev_hold[2],
                                hsi_q[1], hsi_ev_hold[1], hsi_q[0], hsi_ev_hold[0] };

    // AO Figure 40 / 11.3: IOS0[5:0] are the HSO pin states, bit 7 is "the
    // holding register is full", bit 6 is "the CAM or the holding register is
    // full".  AO 7.2 states bit 6 negatively -- "If IOS0.6 equals 0, the
    // holding register is empty AND at least one CAM register is empty" --
    // which is exactly this OR.
    wire [7:0]  ios0 = { hold_v, hold_v | (&cam_v), hso_pin };

    // AO Figure 41 / 6.4: IOS1[7] = the holding register has data, IOS1[6] =
    // the FIFO PROPER holds at least six entries.  Neither is cleared by a
    // read; bits 5-0 are (AO 11.4).
    wire [7:0]  ios1 = { hsi_hold_v, (hsi_cnt >= 3'd6), ios1_flags };

    // AO Table 4 (p.1-42): P2.0 = TXD under IOC1.5, P2.5 = PWM under IOC1.0,
    // P2.1-P2.4 are inputs, P2.6/P2.7 quasi-bidirectional.
    assign p2_out = { p2_reg[7:6],
                      ioc1[0] ? pwm_out : p2_reg[5],
                      4'b0000,
                      ioc1[5] ? txd : p2_reg[0] };

    wire [7:0]  p1_pin  = HAS_P1 ? p1_in : 8'hFF;
    wire [7:0]  port1_r = p1_pin & p1_reg;
    // P2.0 / P2.5 are output-only (AO 10.3: "there are no input buffers
    // connected to them"), so they read back the latch; P2.1-P2.4 read the
    // pin; P2.6 / P2.7 are quasi-bidirectional and read the pin ANDed with
    // the latch, exactly like Port 1.
    wire [7:0]  port2_r = { p2_in[7:6] & p2_reg[7:6], p2_reg[5],
                            p2_in[4:1], p2_reg[0] };

    // ---- baud-rate generator constants (AO 9.3, p.1-41) ------------------
    //   XTAL1, modes 1-3: bit = 64 * (B+1) XTAL1 cycles
    //   XTAL1, mode 0   : bit =  4 * (B+1) XTAL1 cycles
    //   T2CLK, modes 1-3: bit = 16 * B T2CLK cycles = 32 * B transitions
    //   T2CLK, mode 0   : bit =      B T2CLK cycles =  2 * B transitions
    // B = BAUD_RATE[14:0]; BAUD_RATE[15] = 1 selects XTAL1.
    //
    // The divider is specified in XTAL1 cycles, so it runs on an accumulator
    // that gains OSC_PER_STATE per state tick.  For the MT-32's 8005H that is
    // exact: 64*6 = 384 XTAL1 cycles = 128 state times per bit -> 31250 baud
    // from a 12 MHz crystal.  half_* is HALF a bit time, so the receiver can
    // sample mid-bit and TI/RI can land "in the middle of the bit time".
    wire        baud_xtal = baud_reg[15];
    wire [21:0] baud_b1   = {7'd0, baud_reg[14:0]} + 22'd1;
    wire        mode0     = (sp_con[1:0] == 2'b00);
    wire [21:0] half_osc  = mode0 ? (baud_b1 << 1) : (baud_b1 << 5);
    wire [21:0] half_t2   = mode0 ? {7'd0, baud_reg[14:0]}
                                  : ({7'd0, baud_reg[14:0]} << 4);

    // ---- HSI trigger evaluation (AO 6.1, HB Figure 25) -------------------
    //   00 = every eighth positive transition   01 = each positive transition
    //   10 = each negative transition           11 = every transition
    // The four lines are individually enabled by IOC0.0/.2/.4/.6.
    logic [3:0] hsi_rise, hsi_fall, hsi_trig;
    always_comb begin
        hsi_rise = hsi_in & ~hsi_q;
        hsi_fall = ~hsi_in & hsi_q;
        for (int i = 0; i < 4; i++) begin
            case (hsi_mode[2*i +: 2])
                2'b00:   hsi_trig[i] = ioc0[2*i] && hsi_rise[i] && (hsi_div[i] == 3'd7);
                2'b01:   hsi_trig[i] = ioc0[2*i] && hsi_rise[i];
                2'b10:   hsi_trig[i] = ioc0[2*i] && hsi_fall[i];
                default: hsi_trig[i] = ioc0[2*i] && (hsi_rise[i] || hsi_fall[i]);
            endcase
        end
    end

    // ---- Timer 2 source / reset selects ---------------------------------
    // DS p.6-52: Timer 2 "is incremented on both positive and negative edges
    // of the selected input line".  IOC0.7 selects the source; AO Figure 38
    // labels it "TIMER 2 CLOCK SOURCE HSI.1 / T2CLK", and the manual's
    // convention throughout (AO 8.4 for IOC1.0: "IOC1.0 equal to 1 selects
    // the PWM function") is that the FIRST-named option is the 1 state.
    wire t2_src     = ioc0[7] ? hsi_in[1] : t2_clk;
    // AO 5.2: cleared by reset, by setting IOC0.1, by HSO channel 0EH, or by
    // pulling T2RST or HSI.0 high.  IOC0.3 enables the external reset and
    // IOC0.5 picks the pin.
    wire t2_ext_src = ioc0[5] ? hsi_in[0] : t2_rst;
    wire t2_ext_rst = ioc0[3] && t2_ext_src;

    // ---- SFR read mux ----------------------------------------------------
    function automatic logic [7:0] rd8(input logic [7:0] a);
        case (a)
            8'h02: rd8 = ad_result[7:0];
            8'h03: rd8 = ad_result[15:8];
            8'h04: rd8 = hsi_hold[7:0];
            8'h05: rd8 = hsi_hold[15:8];
            8'h06: rd8 = hsi_status;
            8'h07: rd8 = sbuf_rx;
            8'h08: rd8 = 8'h00;                       // INT_MASK: in the core
            8'h09: rd8 = pending;
            8'h0A: rd8 = timer1[7:0];
            8'h0B: rd8 = timer1[15:8];
            8'h0C: rd8 = timer2[7:0];
            8'h0D: rd8 = timer2[15:8];
            8'h0E: rd8 = p0_in & P0_MASK;
            8'h0F: rd8 = port1_r;
            8'h10: rd8 = port2_r;
            // AO 9.2: "reads of SP_STAT will return indeterminate data in the
            // lower 5 bits"; only RB8/RPE, RI and TI exist.
            8'h11: rd8 = { sp_stat[7:5], 5'b00000 };
            8'h15: rd8 = ios0;
            8'h16: rd8 = ios1;
            default: rd8 = 8'h00;
        endcase
    endfunction

    always_comb begin
        if (sfr_size) sfr_rdata = { rd8(sfr_addr + 8'd1), rd8(sfr_addr) };
        else          sfr_rdata = { 8'h00, rd8(sfr_addr) };
    end

    // Does this access cover byte address `want`?
    function automatic logic hits(input logic [7:0] want);
        hits = (sfr_addr == want) || (sfr_size && ((sfr_addr + 8'd1) == want));
    endfunction

    // =====================================================================
    // The one sequential process
    // =====================================================================
    always_ff @(posedge clk or negedge rst_n) begin : main
        // Per-cycle combinational temporaries.  Declared here so each has
        // exactly one driver and no latch can be inferred.
        logic [7:0]  irq_set, nxt_pend, wa, wd;
        logic        t1_inc, t2_inc, ad_go, t2_reset, wr_go, placed;
        logic        wdt_clr, t12_set;
        logic        tx_bclk, rx_bclk, inj_bclk, t2_bclk;
        logic [2:0]  ad_go_ch;
        logic [5:0]  fc;
        logic [15:0] delta;

        if (!rst_n) begin
            // AO Figure 42 (p.1-47) "Register Reset Status".  Bits Intel
            // prints as X are chosen 0 here; recorded as the
            // choices.
            timer1 <= 16'h0000; timer2 <= 16'h0000; t1_pre <= 3'd0;
            t2_src_q <= 1'b0;
            wdt <= 16'h0000; wdt_en <= 1'b0; wdt_seq <= 1'b0; wdt_low <= 2'd0;
            pwm_cnt <= 8'h00; pwm_reg <= 8'h00; pwm_latch <= 8'h00;
            pwm_hi <= 1'b0;
            ad_chan <= 3'd0; ad_result <= 16'h0000; ad_busy <= 1'b0;
            ad_cnt <= 9'd0; ad_sample <= 10'd0;
            ioc0 <= 8'h00;
            ioc1 <= 8'h01;              // AO Figure 42: IOC1 = X0X0XXX1B
            ios1_flags <= 6'h00;
            p1_reg <= 8'hFF;            // AO Figure 42: IOPORT1 = 11111111B
            p2_reg <= 8'hC1;            // Port 2 = XX0XXXX1B, P2.5 low
            hsi_mode <= 8'h00; hsi_q <= 4'h0; hsi_cnt <= 3'd0;
            hsi_hold <= 20'h0; hsi_hold_v <= 1'b0; hsi_fifo6_q <= 1'b0;
            for (int i = 0; i < 4; i++) hsi_div[i] <= 3'd0;
            for (int i = 0; i < 7; i++) hsi_fifo[i] <= 20'h0;
            hso_command <= 7'h00; cam_v <= 8'h00;
            for (int i = 0; i < 8; i++) begin
                cam_cmd[i] <= 7'h00; cam_time[i] <= 16'h0000;
                cam_cnt[i] <= 17'd0;
            end
            hold_cmd <= 7'h00; hold_time <= 16'h0000; hold_v <= 1'b0;
            hso_pin <= 6'b000000;       // AO Figure 43: HSO lines XX0000B
            baud_reg <= 16'h0000; baud_ph <= 1'b0;
            sp_con <= 5'h00; sp_stat <= 8'h00; sbuf_rx <= 8'h00;
            tx_acc <= 22'd0; rx_acc <= 22'd0; inj_acc <= 22'd0;
            baud_t2cnt <= 22'd0; baud_t2q <= 1'b0;
            tx_half <= 5'd0; rx_half <= 5'd0; inj_half <= 5'd0;
            tx_act <= 1'b0; rx_act <= 1'b0; inj_act <= 1'b0;
            tx_sr <= 8'h00; rx_sr <= 7'h00; inj_sr <= 8'h00;
            tx_pend <= 8'h00; tx_pend_v <= 1'b0;
            rxd_q <= 1'b1; txd <= 1'b1; inj_line <= 1'b1;
            pending <= 8'h00; extint_q <= 1'b0; ach7_q <= 1'b0;
            ser_tx_stb <= 1'b0; ser_tx_byte <= 8'h00;
            ser_rx_overrun <= 1'b0; hsi_overflow <= 1'b0;
            ser_mode_unimpl <= 1'b0;
        end else begin
            // ---------------- 1. defaults ------------------------------
            irq_set  = 8'h00;
            ad_go    = 1'b0;
            ad_go_ch = 3'd0;
            t2_reset = 1'b0;
            wdt_clr  = 1'b0;
            t12_set  = 1'b0;
            placed   = 1'b0;
            fc       = 6'h00;
            delta    = 16'h0000;
            t1_inc   = st_tick && (t1_pre == 3'd7);
            t2_inc   = st_tick && (t2_src != t2_src_q);
            ser_tx_stb     <= 1'b0;
            ser_rx_overrun <= 1'b0;
            hsi_overflow   <= 1'b0;

            // ---------------- 2. CPU register access -------------------
            for (int h = 0; h < 2; h++) begin
                wr_go = sfr_wr && ((h == 0) || sfr_size);
                wa    = sfr_addr + ((h == 0) ? 8'd0 : 8'd1);
                wd    = (h == 0) ? sfr_wdata[7:0] : sfr_wdata[15:8];
                if (wr_go) begin
                    case (wa)
                        8'h02: begin                 // AD_COMMAND, AO Fig 30
                            ad_chan <= wd[2:0];
                            if (wd[3]) begin
                                ad_go    = 1'b1;
                                ad_go_ch = wd[2:0];
                            end
                        end
                        8'h03: hsi_mode <= wd;
                        8'h04: hold_time[7:0]  <= wd;
                        8'h05: hold_time[15:8] <= wd;
                        8'h06: hso_command <= wd[6:0];
                        8'h07: begin                 // SBUF (tx), AO 9.2
                            if (sp_con[1:0] == 2'b01) begin
                                if (tx_act) begin
                                    tx_pend   <= wd;
                                    tx_pend_v <= 1'b1;
                                end else begin
                                    tx_act  <= 1'b1;
                                    tx_half <= 5'd0;
                                    tx_acc  <= 22'd0;
                                    tx_sr   <= wd;
                                    txd     <= 1'b0;          // start bit
                                end
                            end else begin
                                ser_mode_unimpl <= 1'b1;
                            end
                        end
                        8'h0A: begin                 // WATCHDOG, AO 12.0
                            if (wd == 8'h1E) begin
                                wdt_seq <= 1'b1;
                            end else if ((wd == 8'hE1) && wdt_seq) begin
                                wdt_clr = 1'b1;      // applied in section 7
                                wdt_seq <= 1'b0;
                            end else begin
                                wdt_seq <= 1'b0;
                            end
                        end
                        8'h0C: t12_set = 1'b1;       // applied in section 7
                        8'h0E: begin                 // BAUD_RATE, AO 9.3
                            if (baud_ph) baud_reg[15:8] <= wd;
                            else         baud_reg[7:0]  <= wd;
                            baud_ph <= ~baud_ph;
                        end
                        8'h0F: if (HAS_P1) p1_reg <= wd;
                        8'h10: p2_reg <= wd & 8'hE1;  // AO Table 4
                        8'h11: begin                  // SP_CON, AO Figure 37
                            sp_con <= wd[4:0];
                            if ((wd[1:0] != 2'b01) && wd[3])
                                ser_mode_unimpl <= 1'b1;
                            if (wd[1:0] != sp_con[1:0]) begin
                                // AO 9.2: "changing modes will reset the
                                // Serial Port and abort any transmission or
                                // reception in progress on the channel."
                                tx_act    <= 1'b0;
                                rx_act    <= 1'b0;
                                tx_pend_v <= 1'b0;
                                txd       <= 1'b1;
                            end
                        end
                        8'h15: begin                  // IOC0, AO Figure 38
                            ioc0 <= wd;
                            if (wd[1]) t2_reset = 1'b1;
                        end
                        8'h16: ioc1 <= wd;            // IOC1, AO Figure 39
                        8'h17: pwm_latch <= wd;       // PWM_CONTROL, AO 8.4
                        default: ;                    // 08/09: section 8
                    endcase
                end
            end
            // HSO_TIME is word-write only (AO Figure 6, p.1-8).  The TIME
            // write loads the holding register with the time AND the command
            // tag last written to HSO_COMMAND (AO 7.1).
            if (sfr_wr && sfr_size && (sfr_addr == 8'h04)) begin
                hold_cmd  <= hso_command;
                hold_time <= sfr_wdata;
                hold_v    <= 1'b1;
            end

            if (sfr_rd) begin
                // AO 11.4: "Whenever the processor reads this register all of
                // the time-related flags (bits 5 through 0) are cleared."
                if (hits(8'h16)) ios1_flags <= 6'b000000;
                // AO 9.2: "both TI and RI are cleared whenever SP_STAT (not
                // SP_CON) is accessed."
                if (hits(8'h11)) sp_stat[6:5] <= 2'b00;
                // AO 6.4: "Reading the Time register unloads one level of the
                // FIFO."  HSI_TIME is word-read only, so only a word access
                // at 04H unloads.
                if (sfr_size && (sfr_addr == 8'h04)) begin
                    if (hsi_cnt != 3'd0) begin
                        hsi_hold   <= hsi_fifo[0];
                        hsi_hold_v <= 1'b1;
                        for (int i = 0; i < 6; i++) hsi_fifo[i] <= hsi_fifo[i+1];
                        hsi_cnt    <= hsi_cnt - 3'd1;
                        if (!ioc1[7]) irq_set[2] = 1'b1;
                    end else begin
                        hsi_hold_v <= 1'b0;
                    end
                end
            end

            // ---------------- 3. state-time domain ---------------------
            tx_bclk  = 1'b0;
            rx_bclk  = 1'b0;
            inj_bclk = 1'b0;
            t2_bclk  = 1'b0;
            if (st_tick) begin
                // Timer 1: AO 5.1, "clocked once every eight state times"
                t1_pre <= t1_pre + 3'd1;
                if (t1_inc) begin
                    timer1 <= timer1 + 16'd1;
                    if (timer1 == 16'hFFFF) begin
                        ios1_flags[5] <= 1'b1;            // AO 5.3
                        if (ioc1[2]) irq_set[0] = 1'b1;   // IOC1.2
                    end
                end

                // Timer 2: both edges of the selected pin
                t2_src_q <= t2_src;
                if (t2_inc) begin
                    timer2 <= timer2 + 16'd1;
                    if (timer2 == 16'hFFFF) begin
                        ios1_flags[4] <= 1'b1;
                        if (ioc1[3]) irq_set[0] = 1'b1;   // IOC1.3
                    end
                end

                // Watchdog: DS p.6-54, "a 16-bit counter which, once started,
                // is incremented every state time".
                if (wdt_low != 2'd0) wdt_low <= wdt_low - 2'd1;
                if (wdt_en) begin
                    wdt <= wdt + 16'd1;
                    if (wdt == 16'hFFFF) wdt_low <= 2'd2;
                end

                // PWM: AO 8.4.  The counter runs every state time; the output
                // goes high at 0 and low at the compare value, and the value
                // is reloaded from the temporary latch only at the overflow.
                pwm_cnt <= pwm_cnt + 8'd1;
                if (pwm_cnt == 8'hFF) begin
                    pwm_reg <= pwm_latch;
                    pwm_hi  <= (pwm_latch != 8'h00);   // "00 -> always low"
                end else if ((pwm_cnt + 8'd1) == pwm_reg) begin
                    pwm_hi  <= 1'b0;
                end

                // A/D
                if (ad_busy) begin
                    ad_cnt <= ad_cnt - 9'd1;
                    if (ad_cnt == 9'd1) begin
                        ad_busy <= 1'b0;
                        // AO Figure 31: [15:6] result, [3] status, [2:0] channel
                        ad_result <= { ad_sample, 2'b00, 1'b0, ad_chan };
                        irq_set[1] = 1'b1;
                    end
                end

                // HSI pin sampling.  AO 6.1: "High and low levels each need to
                // be held for at least 1 state time", so one sample a state.
                hsi_q <= hsi_in;
                for (int i = 0; i < 4; i++)
                    if (hsi_rise[i]) hsi_div[i] <= hsi_div[i] + 3'd1;

                // ---- baud dividers ---------------------------------------
                // The transmitter, the receiver and the harness injector each
                // carry their own phase accumulator off the SAME divisor, so
                // every frame is an exact whole number of half-bit periods
                // from its own trigger.
                // Each accumulator runs only while its engine is active, so
                // the cycle that STARTS a frame -- which zeroes the phase in
                // section 2 or 6, both of which run after this one -- cannot
                // have its reset overwritten by an advance.  That is what
                // makes a frame an exact whole number of half-bit periods
                // from its trigger even when the trigger lands on a state
                // tick.
                if (baud_xtal) begin
                    if (tx_act) begin
                        if ((tx_acc + 22'(OSC_PER_STATE)) >= half_osc) begin
                            tx_acc <= tx_acc + 22'(OSC_PER_STATE) - half_osc;
                            tx_bclk = 1'b1;
                        end else tx_acc <= tx_acc + 22'(OSC_PER_STATE);
                    end
                    if (rx_act) begin
                        if ((rx_acc + 22'(OSC_PER_STATE)) >= half_osc) begin
                            rx_acc <= rx_acc + 22'(OSC_PER_STATE) - half_osc;
                            rx_bclk = 1'b1;
                        end else rx_acc <= rx_acc + 22'(OSC_PER_STATE);
                    end
                    if (inj_act) begin
                        if ((inj_acc + 22'(OSC_PER_STATE)) >= half_osc) begin
                            inj_acc <= inj_acc + 22'(OSC_PER_STATE) - half_osc;
                            inj_bclk = 1'b1;
                        end else inj_acc <= inj_acc + 22'(OSC_PER_STATE);
                    end
                end else begin
                    // T2CLK source: one shared transition counter.  MT-32
                    // uses the XTAL1 source, so this path is directed-test
                    // only.
                    baud_t2q <= t2_clk;
                    if (t2_clk != baud_t2q) begin
                        if ((baud_t2cnt + 22'd1) >= half_t2) begin
                            baud_t2cnt <= 22'd0;
                            t2_bclk = 1'b1;
                        end else baud_t2cnt <= baud_t2cnt + 22'd1;
                    end
                    tx_bclk  = t2_bclk;
                    rx_bclk  = t2_bclk;
                    inj_bclk = t2_bclk;
                end
            end

            // ---------------- 4. HSI FIFO ------------------------------
            // One transition detected this state tick makes one 20-bit entry:
            // Timer 1 plus the four "which pins moved" bits (DS p.6-52).
            if (st_tick && (|hsi_trig)) begin
                if (!hsi_hold_v) begin
                    hsi_hold   <= { hsi_trig, timer1 };
                    hsi_hold_v <= 1'b1;
                    if (!ioc1[7]) irq_set[2] = 1'b1;     // AO 6.3
                end else if (hsi_cnt != 3'd7) begin
                    hsi_fifo[hsi_cnt] <= { hsi_trig, timer1 };
                    hsi_cnt <= hsi_cnt + 3'd1;
                    // AO 6.3 with IOC1.7 = 1: interrupt when the FIFO PROPER
                    // (holding register excluded) first holds six entries.
                    if (ioc1[7] && ((hsi_cnt + 3'd1) >= 3'd6) && !hsi_fifo6_q)
                        irq_set[2] = 1'b1;
                end else begin
                    // AO 6.2: "If the FIFO and holding register are full, any
                    // additional events will cause an overflow condition."
                    // The 8X9X has no status bit for it.
                    hsi_overflow <= 1'b1;
                end
            end
            hsi_fifo6_q <= (hsi_cnt >= 3'd6);

            // AO 6.3: HSI.0 raises its own interrupt "even if it is not
            // enabled to the HSI FIFO", on a 0-to-1 transition.
            if (st_tick && hsi_rise[0]) irq_set[4] = 1'b1;

            // ---------------- 5. HSO CAM -------------------------------
            for (int i = 0; i < 8; i++) begin
                if (cam_v[i] && ((cam_cmd[i][6] && t2_inc) ||
                                 (!cam_cmd[i][6] && t1_inc))) begin
                    if (cam_cnt[i] == 17'd1) begin
                        cam_v[i] <= 1'b0;
                        fc = cam_cmd[i][5:0];
                        // AO Figure 29 (p.1-35) / DS Figure 7: channel =
                        // fc[3:0], bit 4 = interrupt, bit 5 = set/clear
                        // (ignored for channels 8-F), bit 6 = Timer 2/Timer 1.
                        case (fc[3:0])
                            4'h0, 4'h1, 4'h2, 4'h3, 4'h4, 4'h5:
                                hso_pin[fc[2:0]] <= fc[5];
                            4'h6: begin hso_pin[0] <= fc[5]; hso_pin[1] <= fc[5]; end
                            4'h7: begin hso_pin[2] <= fc[5]; hso_pin[3] <= fc[5]; end
                            4'h8, 4'h9, 4'hA, 4'hB: ios1_flags[{1'b0, fc[1:0]}] <= 1'b1;
                            4'hE: t2_reset = 1'b1;
                            4'hF: begin ad_go = 1'b1; ad_go_ch = ad_chan; end
                            default: ;                // C, D: no action defined
                        endcase
                        // AO 7.0: commands that work the six output pins raise
                        // the HSO execution interrupt (level 3); every other
                        // command raises the software-timer interrupt (level
                        // 5).  Channel bit 3 separates the two groups exactly.
                        if (fc[4]) begin
                            if (fc[3]) irq_set[5] = 1'b1;
                            else       irq_set[3] = 1'b1;
                        end
                    end else begin
                        cam_cnt[i] <= cam_cnt[i] - 17'd1;
                    end
                end
            end

            // Holding register -> the lowest free CAM slot.  AO 7.1: "The
            // command does not actually enter the CAM file until an empty CAM
            // register becomes available."  The countdown is loaded as
            // (time - timer_now) with 0 promoted to 65536, which restates
            // AO 7.1's warning -- "the minimum time that should be loaded to
            // Timer 1 is Timer 1 + 2 ... smaller values may cause the Timer
            // match to occur 65,536 counts later than expected" -- as
            // behaviour rather than as advice.
            if (hold_v) begin
                delta = hold_time - (hold_cmd[6] ? timer2 : timer1);
                for (int i = 0; i < 8; i++) begin
                    if (!placed && !cam_v[i]) begin
                        placed = 1'b1;
                        cam_v[i]    <= 1'b1;
                        cam_cmd[i]  <= hold_cmd;
                        cam_time[i] <= hold_time;
                        cam_cnt[i]  <= (delta == 16'h0000) ? 17'h10000
                                                           : {1'b0, delta};
                        hold_v      <= 1'b0;
                    end
                end
            end

            // ---------------- 6. serial bit engine ---------------------
            // A mode-1 frame is 10 bits (AO Figure 35): start, 8 data LSB
            // first, stop.  Counting HALF-bit periods from the frame's start
            // edge, data bit k spans halves 2k+2 .. 2k+3, so bit 7's middle
            // is half 17 -- where AO 9.2 puts TI ("after the last data bit is
            // sent, also in the middle of the bit time") and RI ("after the
            // last data bit is sampled approximately in the middle of the bit
            // time").  The frame ends at half 20.
            if (tx_bclk && tx_act) begin
                tx_half <= tx_half + 5'd1;
                case (tx_half + 5'd1)
                    5'd2:  txd <= tx_sr[0];
                    5'd4:  txd <= tx_sr[1];
                    5'd6:  txd <= tx_sr[2];
                    5'd8:  txd <= tx_sr[3];
                    5'd10: txd <= tx_sr[4];
                    5'd12: txd <= tx_sr[5];
                    5'd14: txd <= tx_sr[6];
                    5'd16: txd <= tx_sr[7];
                    5'd17: begin sp_stat[5] <= 1'b1; irq_set[6] = 1'b1; end
                    5'd18: txd <= 1'b1;                  // stop bit
                    5'd20: begin
                        tx_act      <= 1'b0;
                        ser_tx_stb  <= 1'b1;
                        ser_tx_byte <= tx_sr;
                        if (tx_pend_v) begin
                            // AO 9.2: "New data placed in SBUF (tx) is held
                            // and will not be transmitted until the end of
                            // the stop bit has been sent."
                            tx_act    <= 1'b1;
                            tx_half   <= 5'd0;
                            tx_sr     <= tx_pend;
                            txd       <= 1'b0;
                            tx_pend_v <= 1'b0;
                        end
                    end
                    default: ;
                endcase
            end

            if (rx_bclk && rx_act) begin
                rx_half <= rx_half + 5'd1;
                case (rx_half + 5'd1)
                    5'd3:  rx_sr[0] <= rxd_i;
                    5'd5:  rx_sr[1] <= rxd_i;
                    5'd7:  rx_sr[2] <= rxd_i;
                    5'd9:  rx_sr[3] <= rxd_i;
                    5'd11: rx_sr[4] <= rxd_i;
                    5'd13: rx_sr[5] <= rxd_i;
                    5'd15: rx_sr[6] <= rxd_i;
                    5'd17: begin
                        sbuf_rx  <= { rxd_i, rx_sr[6:0] };
                        // The 8X9X has no overrun status bit (AO Figure 37
                        // defines only RB8/RPE, RI and TI), so a byte that
                        // arrives while RI is still set simply overwrites
                        // SBUF(rx).
                        if (sp_stat[6]) ser_rx_overrun <= 1'b1;
                        sp_stat[6] <= 1'b1;
                        irq_set[6] = 1'b1;
                    end
                    5'd19: rx_act <= 1'b0;    // mid stop bit: re-arm
                    default: ;
                endcase
            end

            if (SER_TESTIF && inj_bclk && inj_act) begin
                inj_half <= inj_half + 5'd1;
                case (inj_half + 5'd1)
                    5'd2:  inj_line <= inj_sr[0];
                    5'd4:  inj_line <= inj_sr[1];
                    5'd6:  inj_line <= inj_sr[2];
                    5'd8:  inj_line <= inj_sr[3];
                    5'd10: inj_line <= inj_sr[4];
                    5'd12: inj_line <= inj_sr[5];
                    5'd14: inj_line <= inj_sr[6];
                    5'd16: inj_line <= inj_sr[7];
                    5'd18: inj_line <= 1'b1;
                    5'd20: inj_act  <= 1'b0;
                    default: ;
                endcase
            end

            // AO 9.2: "A falling edge on RXD will begin a reception if REN is
            // set to 1."  The edge is looked for every cycle, not only on a
            // baud tick, and it phases the receiver's divider.
            rxd_q <= rxd_i;
            if (!rx_act && sp_con[3] && (sp_con[1:0] == 2'b01) &&
                rxd_q && !rxd_i) begin
                rx_act  <= 1'b1;
                rx_half <= 5'd0;
                rx_acc  <= 22'd0;
            end

            if (SER_TESTIF && ser_rx_stb && !inj_act) begin
                inj_act  <= 1'b1;
                inj_half <= 5'd0;
                inj_acc  <= 22'd0;
                inj_sr   <= ser_rx_byte;
                inj_line <= 1'b0;             // start bit
            end

            // ---------------- 7. resets, pins, A/D start ---------------
            // A CPU write that FORCES a counter has to be applied after the
            // state-time domain, or a write landing on the same cycle as a
            // tick would be overwritten by that tick's increment.  Both of
            // these are "set this register", not "add to it", so the write
            // wins by construction.
            if (wdt_clr) begin
                wdt    <= 16'h0000;
                wdt_en <= 1'b1;     // AO 12.0: "enabled the first time it is
            end                     //  cleared"; only a reset turns it off
            if (t12_set) begin
                // AO 5.1: "The only other way to change its value is by
                // writing to 000CH but this is a test mode which sets both
                // timers to 0FFFXH".  The choice of X is recorded here,
                // and that the divide-by-8 prescaler is NOT reset with it.
                timer1 <= 16'hFFF0;
                timer2 <= 16'hFFF0;
            end

            if (t2_reset) begin
                timer2 <= 16'h0000;
                // A Timer-2 reset moves every Timer-2 deadline: the stored
                // time is an absolute Timer 2 value, so the countdown has to
                // be reloaded against the new base of zero.
                for (int i = 0; i < 8; i++)
                    if (cam_v[i] && cam_cmd[i][6])
                        cam_cnt[i] <= (cam_time[i] == 16'h0000)
                                    ? 17'h10000 : {1'b0, cam_time[i]};
            end else if (t2_ext_rst) begin
                timer2 <= 16'h0000;
            end

            extint_q <= extint;
            ach7_q   <= p0_in[7];
            // AO Table 4 / Figure 39: IOC1.1 selects the external-interrupt
            // source -- 1 = ACH7 (P0.7), 0 = EXTINT (P2.2).  DS p.6-54: "A
            // 0-to-1 transition from any of the sources sets a corresponding
            // bit in the Interrupt Pending register."
            if (ioc1[1]) begin
                if (p0_in[7] && !ach7_q) irq_set[7] = 1'b1;
            end else begin
                if (extint && !extint_q) irq_set[7] = 1'b1;
            end

            if (ad_go) begin
                // AO 8.2: "if a new conversion is started while one is already
                // in progress, the conversion in progress is cancelled and the
                // new one is started.  When a conversion is started, the
                // result register is cleared."  AO p.1-43: the input is
                // sampled "for 4 state times at the beginning of the
                // conversion", so the value is latched here and presented
                // only when the conversion completes.
                for (int i = 0; i < 8; i++)
                    if (ad_go_ch == 3'(i)) ad_sample <= ach[i*10 +: 10];
                ad_chan   <= ad_go_ch;
                ad_result <= { 12'h000, 1'b1, ad_go_ch };   // status = busy
                ad_busy   <= 1'b1;
                ad_cnt    <= 9'(AD_STATES);
            end

            // ---------------- 8. INT_PENDING ---------------------------
            nxt_pend = pending;
            if (sfr_wr && hits(8'h09))
                nxt_pend = (sfr_addr == 8'h09) ? sfr_wdata[7:0]
                                               : sfr_wdata[15:8];
            // AO 4.4: entry clears the acknowledged bit.  The ack is applied
            // BEFORE this cycle's sources so a source that re-triggers at the
            // same instant is not swallowed.
            if (irq_ack) nxt_pend[irq_ack_level] = 1'b0;
            pending <= nxt_pend | irq_set | dbg_irq_set;
        end
    end

endmodule
