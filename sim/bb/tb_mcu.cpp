// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_mcu.cpp: bb_mcu against simavr, one step at a time.
//
// simavr is the instruction-set reference only: its I/O callbacks are removed
// (I/O is plain memory) and its timers and interrupts never run (avr_run_one
// executes exactly one instruction). Before each instruction the registers
// the HDL's peripherals own (TIFR2, TCNT2, UCSR0A, UDR0, PIND) are copied
// from the HDL; an HDL interrupt entry is applied to simavr by hand. After
// each step pc, sp, SREG, r0..r31, the cycle count and (every 256 steps and
// at the end) all 2 KB of SRAM must match.
//
// Usage: tb_mcu <events.bin> <max_steps> [pind]
//   events.bin: {double t_seconds; uint8 byte} records (sim/bb/mkevents.py)
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include "Vtb_mcu.h"
#include "Vtb_mcu___024root.h"
#include "verilated.h"
extern "C" {
#include "sim_avr.h"
#include "sim_core.h"
#include "sim_hex.h"
}

static Vtb_mcu *top;
static uint64_t clks;
static void tick() { top->clk = 0; top->eval(); top->clk = 1; top->eval(); clks++; }

#define R (top->rootp)
#define M(x) R->tb_mcu__DOT__u__DOT__##x

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 3) { fprintf(stderr, "usage: tb_mcu events.bin max_steps [pind]\n"); return 2; }
    long max_steps = atol(argv[2]);
    int pind = argc > 3 ? strtol(argv[3], 0, 0) : 0x16;     // PD1 high, PD2 high, PD4 high

    // events
    std::vector<std::pair<double, uint8_t>> ev;
    if (FILE *f = fopen(argv[1], "rb")) {
        double t; uint8_t b;
        while (fread(&t, 8, 1, f) == 1 && fread(&b, 1, 1, f) == 1) ev.push_back({t, b});
        fclose(f);
    }

    // simavr
    avr_t *avr = avr_make_mcu_by_name("atmega328p");
    avr_init(avr); avr->frequency = 16000000; avr->log = 0;
    uint32_t sz, base; uint8_t *code = read_ihex_file("bb_fw.hex", &sz, &base);
    if (!code) { fprintf(stderr, "bb_fw.hex?\n"); return 2; }
    avr_loadcode(avr, code, sz, base); avr->pc = 0;
    for (int i = 0; i < MAX_IOs; i++) { avr->io[i].r.c = NULL; avr->io[i].w.c = NULL; }
    // the ATmega328P's documented reset values (simavr's modules set some others)
    for (int a = 0x20; a < 0x100; a++) avr->data[a] = 0;
    avr->data[0xC2] = 0x06; avr->data[0x5D] = 0xFF; avr->data[0x5E] = 0x08;

    top = new Vtb_mcu;
    top->rst = 1; top->allow = 0; top->pind_in = pind; top->rx_wr = 0;
    for (int i = 0; i < 4; i++) tick();
    top->rst = 0; top->allow = 0x7FFFFFFFu;    // free run (the wrapping compare needs < 2^31 ahead)

    long steps = 0, irqs = 0, fails = 0; size_t evi = 0;
    uint64_t cyc_ref = 0;
    while (steps < max_steps) {
        // queue MIDI bytes whose due time is near: due cycle = t * 16e6
        while (evi < ev.size() && !top->rx_full && (uint64_t)(ev[evi].first * 16e6) < top->cyc + 20000) {
            top->rx_wr = 1; top->rx_byte = ev[evi].second; top->rx_due = (uint32_t)(ev[evi].first * 16e6);
            top->allow = top->cyc;              // no step during the injection clk
            tick(); top->rx_wr = 0; top->allow = 0x7FFFFFFFu; evi++;
        }
        // peripheral-owned I/O: HDL -> simavr, BEFORE the step (pre-state)
        avr->data[0x37] = M(tifr2); avr->data[0xB2] = M(tcnt2);
        avr->data[0xC0] = (M(rxcnt) ? 0x80 : 0) | 0x20 | (M(dor0) ? 0x08 : 0) | M(u0a_lo);
        avr->data[0xC6] = M(rxbuf0);
        avr->data[0x29] = (M(ddrd) & M(portd)) | (~M(ddrd) & pind);
        uint16_t pc0 = M(pc);
        // run the HDL to its next commit
        int guard = 0;
        do { tick(); if (++guard > 100) { fprintf(stderr, "HDL hang at pc %04x\n", pc0); return 1; } } while (!top->step_v);
        steps++;
        if (top->step_irq) {
            irqs++;
            uint16_t sp = avr->data[0x5D] | (avr->data[0x5E] << 8);
            avr->data[sp] = pc0 & 0xFF; avr->data[sp - 1] = pc0 >> 8; sp -= 2;
            avr->data[0x5D] = sp & 0xFF; avr->data[0x5E] = sp >> 8;
            avr->sreg[7] = 0; avr->data[0x5F] &= 0x7F;
            avr->pc = M(pc) * 2;
            cyc_ref += 4;
            if (top->step_n != 4) { fprintf(stderr, "irq entry took %d cycles\n", top->step_n); fails++; }
        } else {
            if ((uint32_t)avr->pc != (uint32_t)pc0 * 2) { fprintf(stderr, "step %ld: pc hdl %04x ref %04x\n", steps, pc0 * 2, avr->pc); fails++; break; }
            uint64_t c0 = avr->cycle;
            avr->pc = avr_run_one(avr);
            int n = (int)(avr->cycle - c0);
            cyc_ref += n;
            if (n != top->step_n) { fprintf(stderr, "step %ld pc %04x: cycles hdl %d ref %d\n", steps, pc0 * 2, top->step_n, n); fails++; }
        }
        // compare
        uint8_t sreg = 0; for (int b = 0; b < 8; b++) sreg |= avr->sreg[b] << b;
        uint16_t sp = avr->data[0x5D] | (avr->data[0x5E] << 8);
        bool bad = (uint32_t)avr->pc != (uint32_t)M(pc) * 2 || sp != M(sp) || sreg != M(sreg);
        for (int i = 0; i < 32; i++) if (avr->data[i] != M(r)[i]) bad = true;
        if ((steps & 255) == 0 || bad)
            for (int i = 0; i < 2048; i++) if (avr->data[0x100 + i] != M(sram)[i]) { if (!bad) fprintf(stderr, "sram[%03x] hdl %02x ref %02x\n", 0x100 + i, M(sram)[i], avr->data[0x100 + i]); bad = true; break; }
        if (bad) {
            fprintf(stderr, "MISMATCH after step %ld (pc was %04x, irq %d, opcode %04x)\n", steps, pc0 * 2, top->step_irq,
                    avr->flash[pc0 * 2] | (avr->flash[pc0 * 2 + 1] << 8));
            fprintf(stderr, "  pc   hdl %04x ref %04x\n  sp   hdl %04x ref %04x\n  sreg hdl %02x ref %02x\n",
                    M(pc) * 2, avr->pc, M(sp), sp, M(sreg), sreg);
            for (int i = 0; i < 32; i++) if (avr->data[i] != M(r)[i]) fprintf(stderr, "  r%-2d  hdl %02x ref %02x\n", i, M(r)[i], avr->data[i]);
            fails++; break;
        }
        if (top->cyc != (uint32_t)cyc_ref) { fprintf(stderr, "cyc hdl %u ref %llu\n", top->cyc, (unsigned long long)cyc_ref); fails++; break; }
    }
    printf("steps %ld, interrupts %ld, cycles %u (%.3f s of chip time), %.2f clk/cycle, midi bytes %zu/%zu, %s\n",
           steps, irqs, top->cyc, top->cyc / 16e6, (double)clks / top->cyc, evi, ev.size(), fails ? "FAIL" : "PASS");
    return fails ? 1 : 0;
}
