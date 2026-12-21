// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// z80_tb.cpp: fb_cpu.sv against superzazu/z80 (MIT, `make refs` clones it).
// Random programs: every register loaded, 24 random instructions (all of the
// unprefixed, CB, documented ED, DD, FD, DDCB and FDCB pages, without jumps to
// random places), then all registers and flags stored to memory. The ordered
// list of memory writes and port accesses has to be the same. With interrupts
// on, INT is pulsed while the program runs and the IM 1 handler counts it.
#include "Vfb_cpu.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <string>
#include <vector>
extern "C" {
#include "z80.h"
}
struct Ev { char k; int a, d; bool operator==(const Ev &o) const { return k == o.k && a == o.a && d == o.d; } };
static uint8_t m0[65536], m1[65536];
static std::vector<Ev> e0, e1;
static uint8_t inval(int p) { return (uint8_t)((p & 255) * 37 + 11); }
static uint8_t rb(void *, uint16_t a) { return m1[a]; }
// A write that changes nothing is left out on both sides: the reference
// writes (HL) back after BIT n,(HL), which the Z80 does not. The stack always counts.
static bool counts(const uint8_t *m, int a, int v) { return m[a] != v || a >= 0x5fc0; }
static void wb(void *, uint16_t a, uint8_t v) { if (counts(m1, a, v)) e1.push_back({'w', a, v}); m1[a] = v; }
static uint8_t pin(z80 *, uint8_t p) { e1.push_back({'i', p, 0}); return inval(p); }
static void pout(z80 *, uint8_t p, uint8_t v) { e1.push_back({'o', p, v}); }
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    long n = argc > 1 ? atol(argv[1]) : 20000; int len = argc > 2 ? atoi(argv[2]) : 24;
    Vfb_cpu *d = new Vfb_cpu; std::mt19937 r(1);
    std::map<std::string, int> bad; long fails = 0, ints = 0;
    for (long t = 0; t < n; t++) {
        std::vector<uint8_t> p; std::string names;
        auto b = [&](std::initializer_list<int> l) { for (int x : l) p.push_back((uint8_t)x); };
        auto R = [&]() { return (int)(r() & 255); };
        auto data = [&]() { return 0x4100 + (int)(r() % 0x600); };
        auto ld16 = [&](int op, int v) { b({op, v & 255, v >> 8}); };
        for (int i = 0; i < 65536; i++) m0[i] = 0;
        for (int i = 0x4000; i < 0x6000; i++) m0[i] = R();
        b({0x31, 0xf0, 0x5f, 0x21, R(), R(), 0xe5, 0xf1}); ld16(0x01, data()); ld16(0x11, data()); ld16(0x21, data());
        b({0xd9, 0x08, 0x21, R(), R(), 0xe5, 0xf1, 0x08}); ld16(0x01, data()); ld16(0x11, data()); ld16(0x21, data()); b({0xd9});
        b({0xdd}); ld16(0x21, data()); b({0xfd}); ld16(0x21, data());
        bool irq = t & 1; b({0xed, 0x56}); if (irq) b({0xfb});
        // the handler at 0038: count in memory, on again
        { const uint8_t h[] = {0xf5, 0x3a, 0x00, 0x60, 0x3c, 0x32, 0x00, 0x60, 0xf1, 0xfb, 0xc9}; memcpy(m0 + 0x38, h, sizeof h); }
        for (int k = 0; k < len; k++) {
            int pg = r() % 7, op = R(); char nm[24];
            static const int pf[7] = {0, 0xcb, 0xed, 0xdd, 0xfd, 0xddcb, 0xfdcb};
            static const int ed[] = {0x40,0x41,0x42,0x43,0x44,0x48,0x49,0x4a,0x4b,0x50,0x51,0x52,0x53,0x58,0x59,0x5a,0x5b,0x60,0x61,0x62,0x67,0x68,0x69,0x6a,0x6f,0x72,0x73,0x78,0x79,0x7a,0xa0,0xa1,0xa2,0xa3,0xa8,0xa9,0xaa,0xab,0xb0,0xb1,0xb2,0xb3,0xb8,0xb9,0xba,0xbb};
            static const int dd[] = {0x09,0x19,0x21,0x22,0x23,0x29,0x2b,0x34,0x35,0x36,0x39,0x46,0x4e,0x56,0x5e,0x66,0x6e,0x70,0x71,0x72,0x73,0x74,0x75,0x77,0x7e,0x86,0x8e,0x96,0x9e,0xa6,0xae,0xb6,0xbe,0xe3,0xe5};
            if (pg == 0) for (;; op = R()) {           // no jumps, stack changes, HALT, EI/DI, prefixes
                if (op == 0xcb || op == 0xdd || op == 0xed || op == 0xfd || op == 0x76 || op == 0xf3 || op == 0xfb) continue;
                if (op == 0x31 || op == 0xf9 || op == 0x33 || op == 0x3b || op == 0xe9) continue;
                if (op == 0x10 || op == 0x18 || (op & 0xe7) == 0x20) break;                 // relative: +0
                if (op >= 0xc0 && ((op & 7) == 0 || (op & 7) == 2 || (op & 7) == 4 || (op & 7) == 7 || op == 0xc3 || op == 0xc9 || op == 0xcd)) continue;
                break;
            }
            if (pg == 2) op = ed[r() % (sizeof ed / sizeof *ed)];
            // INI .. OTDR leave undefined flags for the handler to push
            if (irq && pg == 2 && op >= 0xa0) op &= ~2;
            // CPIR / CPDR write nothing: the reference could not tell in which round INT came
            if (irq && pg == 2 && (op == 0xb1 || op == 0xb9)) op ^= 0x10;
            if (pg == 3 || pg == 4) op = dd[r() % (sizeof dd / sizeof *dd)];
            if (pg >= 5) op = (op & 0xf8) | 6;
            // pointers back into the data area first, so nothing overwrites the program
            ld16(0x01, 0x4100 | (R() & 0x3f)); ld16(0x11, data()); ld16(0x21, data());
            if (pg == 2 && op >= 0xb0) ld16(0x01, (op & 2) ? 0x0342 : 1 + (r() % 9));       // block sizes
            b({0xdd}); ld16(0x21, data()); b({0xfd}); ld16(0x21, data());
            snprintf(nm, sizeof nm, "%x:%02x", pf[pg], op); names = names + nm + " ";
            int w = data();
            if (pg == 0) {
                b({op});
                if (op == 0x10 || op == 0x18 || (op & 0xe7) == 0x20) b({0});
                else if ((op & 0xcf) == 0x01 || op == 0x22 || op == 0x2a || op == 0x32 || op == 0x3a) b({w & 255, w >> 8});
                else if ((op & 0xc7) == 0x06 || (op & 0xc7) == 0xc6 || op == 0xd3 || op == 0xdb) b({R()});
            } else if (pg == 1) b({0xcb, op});
            else if (pg == 2) { b({0xed, op}); if ((op & 0xc7) == 0x43) b({w & 255, w >> 8}); }
            else if (pg <= 4) { b({pf[pg], op});
                if (op == 0x21 || op == 0x22) b({w & 255, w >> 8}); else if (op == 0x36) b({R(), R()});
                else if (op >= 0x34 && op != 0x39 && op < 0xe0) b({R()}); }
            else b({pf[pg] >> 8, 0xcb, R(), op});
            // INI .. OTDR define Z and N only: jr z,+4 / or 1 / jr +1 / xor a keeps Z
            if (pg == 2 && op >= 0xa0 && (op & 2)) b({0x28, 0x04, 0xf6, 0x01, 0x18, 0x01, 0xaf});
            // state out: AF, BC, DE, HL, IX, IY and the other set; flags without the two undocumented bits
            b({0x08, 0x08, 0xf5, 0xc5, 0xc1, 0xd5, 0xd1, 0xe5, 0xe1, 0xdd, 0xe5, 0xdd, 0xe1, 0xfd, 0xe5, 0xfd, 0xe1, 0xf1});
        }
        b({0xf3, 0xd9, 0x08, 0xf5, 0xc5, 0xd5, 0xe5}); int end = 0x100 + (int)p.size(); b({0x18, 0xfe});
        m0[0] = 0xc3; m0[1] = 0; m0[2] = 1; memcpy(m0 + 0x100, p.data(), p.size()); memcpy(m1, m0, sizeof m0); e0.clear(); e1.clear();
        // HDL first; it says before which instruction each interrupt was taken
        d->rst = 1; d->int_n = 1; d->cen = 1; d->di = 0;
        std::vector<long> at; long fcount = 0, k; bool iq = false, aq = false; int next = 400 + r() % 600, hold = 0;
        for (k = 0; k < 200000; k++) {
            if (k == 4) d->rst = 0;
            d->clk = 0; d->eval();
            d->di = !d->rd_n && !d->mreq_n ? m0[d->a] : !d->iorq_n && !d->rd_n ? inval(d->a) : 0xff;
            d->clk = 1; d->eval();
            if (d->rst) continue;
            if (d->wr && !d->mreq_n) { if (counts(m0, d->a, d->dout)) e0.push_back({'w', d->a, d->dout}); m0[d->a] = d->dout; }
            if (d->wr && !d->iorq_n) e0.push_back({'o', d->a & 255, d->dout});
            bool in = !d->iorq_n && !d->rd_n; if (in && !iq) e0.push_back({'i', d->a & 255, 0}); iq = in;
            bool ack = !d->iorq_n && d->rd_n && d->wr_n; if (ack && !aq) { at.push_back(e0.size()); d->int_n = 1; next = k + 300 + r() % 900; hold = 0; } aq = ack;
            if (irq && k >= next && !hold) { d->int_n = 0; hold = 1; }
            if (d->fetch && d->a == end) break;
        }
        fcount = k;
        // the reference takes them at the same return address
        std::vector<int> ret; for (long x : at) ret.push_back(x + 1 < (long)e0.size() ? e0[x].d << 8 | e0[x + 1].d : -1);
        z80 z; z80_init(&z); z.read_byte = rb; z.write_byte = wb; z.port_in = pin; z.port_out = pout; z.a = 0; z.sp = 0xffff;
        size_t q = 0; long g = 0;
        while (z.pc != end && g++ < 20000) {
            if (q < ret.size() && z.pc == ret[q] && z.iff1 && (long)e1.size() == at[q]) { z.int_pending = 0; e1.push_back({'w', (uint16_t)(z.sp - 1), z.pc >> 8}); e1.push_back({'w', (uint16_t)(z.sp - 2), z.pc & 255}); m1[(uint16_t)(z.sp - 1)] = z.pc >> 8; m1[(uint16_t)(z.sp - 2)] = z.pc & 255; z.sp -= 2; z.pc = 0x38; z.iff1 = z.iff2 = 0; q++; ints++; }
            z80_step(&z);
        }
        // the reference writes the two bytes of a word low first, the Z80 pushes
        // high first: order such pairs. The pushed F counts without bits 3 and 5
        // (undocumented), on any stack level.
        for (auto *e : {&e0, &e1}) for (size_t i = 0; i + 1 < e->size(); i++) {
            Ev &x = (*e)[i], &y = (*e)[i + 1];
            if (x.k == 'w' && y.k == 'w' && (x.a ^ y.a) == 1) { if (x.a > y.a) std::swap(x, y); i++; }
        }
        for (auto *e : {&e0, &e1}) for (Ev &x : *e) if (x.k == 'w' && x.a >= 0x5fe0 && x.a < 0x6000 && !(x.a & 1)) x.d &= 0xd7;
        bool ok = fcount < 200000 && q == ret.size() && e0 == e1;
        if (!ok) {
            fails++; bad[len == 1 ? names : "program"]++;
            if (fails <= 12) { size_t j = 0; while (j < e0.size() && j < e1.size() && e0[j] == e1[j]) j++;
                printf("#%ld %s irq %d: event %zu of %zu/%zu", t, len == 1 ? names.c_str() : "", irq, j, e0.size(), e1.size());
                if (j < e0.size()) printf("  hdl %c %04x %02x", e0[j].k, e0[j].a, e0[j].d); if (j < e1.size()) printf("  ref %c %04x %02x", e1[j].k, e1[j].a, e1[j].d);
                printf(" ints %zu/%zu\n", q, ret.size()); }
        }
    }
    for (auto &x : bad) printf("  %s: %d x\n", x.first.c_str(), x.second);
    printf("%ld programs of %d instructions, %ld interrupts, %ld differ: %s\n", n, len, ints, fails, fails ? "Z80-DIFF" : "Z80-PASS");
    return fails != 0;
}
