// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// opm_tb.cpp: hdl/fb01/ikaopm against Nuked-OPM (LGPL-2.1, not in this
// repository: `make nuked` clones it), sample by sample, with random register
// traffic. +151 checks the YM2151 build of both, default the YM2164.
#include "VIKAOPM.h"
#include "verilated.h"
#include <vector>
#include <random>
#include <cstdio>
#include <cstring>
#include <cstdlib>
extern "C" {
#include "opm.h"
}
static VIKAOPM *d;
static int ph = 0;
static void clk() {                       // phiM enable every 4th clock
    d->i_phiM_PCEN_n = (ph++ & 3) != 0;
    d->i_EMUCLK = 0; d->eval(); d->i_EMUCLK = 1; d->eval();
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    int nsk = getenv("REFSKIP") ? atoi(getenv("REFSKIP")) : 1, woff = getenv("WOFF") ? atoi(getenv("WOFF")) : 10, skew = getenv("SKEW") ? atoi(getenv("SKEW")) : 24, lfo = !getenv("NOLFO"), seeds = getenv("SEEDS") ? atoi(getenv("SEEDS")) : 20, opp = OPP_BUILD, bad = 0;
    for (int seed = 1; seed <= seeds; seed++) {
        d = new VIKAOPM; ph = 0;
        d->i_CS_n = d->i_WR_n = d->i_RD_n = 1; d->i_A0 = 1; d->i_D = 0; d->i_IC_n = 0;
        for (int i = 0; i < 8 * 200; i++) clk();
        d->i_IC_n = 1;
        static opm_t n; OPM_Reset(&n, opp ? opm_flags_ym2164 : opm_flags_none);
        // where the two models' cycle 0 and envelope counters sit after reset is
        // not defined by either: SKEW HDL phi1 cycles line them up
        for (int i = 0; i < 8 * skew; i++) clk();
        std::mt19937 r(seed);
        std::vector<int> hl, hr, nl, nr, ht, nt;
        std::vector<std::pair<int,int>> w;
        auto W = [&](int a, int v) { w.push_back({a, v}); };
        for (int s = 0; s < 32; s++) { W(0x60 + s, 0x7f); W(0xe0 + s, 0xff); }
        for (int c = 0; c < 8; c++) if (opp) W(c, r() % 6);
        if (getenv("CAT")) { for (int s = 0; s < 32; s++) { W(0x40 + s, r() & 0x7f); W(0x60 + s, 8 + (r() & 31)); W(0x80 + s, r() | 0x10); W(0xa0 + s, r() & 0x9f); W(0xc0 + s, r() & 0xcf); W(0xe0 + s, r()); }
            for (int c = 0; c < 8; c++) { W(0x20 + c, 0xc0 | r()); W(0x28 + c, r()); W(0x30 + c, r()); W(0x38 + c, 0); } }
        if (getenv("T")) {
            int t = atoi(getenv("T"));
            w.clear();
            for (int s = 0; s < 32; s++) { W(0x60 + s, 0x7f); W(0xe0 + s, 0xff); }
            int al = t >= 3 && t < 10 ? 4 : 7;
            W(0x20, 0xc0 | al | (t >= 4 && t < 10 ? 0x28 : 0)); W(0x28, 0x4a); W(0x30, 0);
            for (int o = 0; o < 4; o++) { W(0x40 + 8 * o, 1); W(0x80 + 8 * o, t >= 2 && t < 10 ? 0x0c : 0x1f); W(0xa0 + 8 * o, t >= 2 && t < 10 ? 0x08 : 0); W(0xc0 + 8 * o, 0); W(0xe0 + 8 * o, 0x2f); }
            if (t >= 10 && t < 20) W(0x60 + 8 * (t - 10), 0x18); else W(0x60, 0x10); if (t >= 1 && t < 10) for (int o = 1; o < 4; o++) W(0x60 + 8 * o, 0x18);
            if (t == 20) { for (int o = 0; o < 4; o++) { W(0xa0 + 8 * o, 0); W(0x80 + 8 * o, 0x0c); } }
            if (t == 21) { for (int o = 0; o < 4; o++) { W(0xa0 + 8 * o, 0x0a); W(0x80 + 8 * o, 0x1f); } }
            if (t >= 30 && t < 100) { // 30..37 algorithm, sustained; 40..47 feedback; 50..57 LFO; 60.. DT1/DT2/MUL
                int k = t % 10;
                for (int o = 0; o < 4; o++) { W(0x60 + 8 * o, 0x10 + 3 * o); W(0x80 + 8 * o, 0x1f); W(0xa0 + 8 * o, 0); W(0x40 + 8 * o, 1 + o); }
                W(0x20, 0xc0 | (t < 40 ? k : 4) | (t / 10 == 4 ? k << 3 : 0));
                if (t / 10 == 5) { W(0x18, 0xe0); W(0x19, k >= 4 ? 0xff : 0x80); W(0x19, k < 4 ? 0x7f : 0); W(0x1b, k & 3); W(0x38, 0x73); for (int o = 0; o < 4; o++) W(0xa0 + 8 * o, 0x80); }
                if (t / 10 == 6) for (int o = 0; o < 4; o++) { W(0x40 + 8 * o, (k << 4) | (o + k)); W(0xc0 + 8 * o, ((o + k) & 3) << 6); }
                if (t / 10 == 7) { W(0x28, 0x10 * k + 14); W(0x30, 0x9c); }
                if (t == 80) { W(0x20, 0); W(0x28 + 7, 0x4a); W(0x27, 0xc7); for (int o = 0; o < 4; o++) { W(0x67 + 8 * o, 8); W(0x87 + 8 * o, 0x1f); W(0xa7 + 8 * o, 0); W(0xe7 + 8 * o, 0x0f); } W(0x0f, 0x9c); W(0x08, 0x7f); }
            }
            if (t >= 300) { int c = (t - 300) % 10; w.clear(); for (int s = 0; s < 32; s++) W(0x60 + s, 0x7f);
                W(0x20 + c, 0xc4); W(0x28 + c, 0x4a); for (int o = 0; o < 4; o++) { W(0x60 + c + 8 * o, 0x10); W(0x40 + c + 8 * o, 1 + o); W(0x80 + c + 8 * o, 0x1f); W(0xe0 + c + 8 * o, 0x0f); }
                W(0x08, 0x78 + c);
                for (int k = 0; k < 6 && t >= 310; k++) { W(c, k); W(0x60 + c, 0x80 | (r() & 0x3f)); W(0x68 + c, 0x80 | (r() & 0x3f)); for (int q = 0; q < 150; q++) W(0x1a, 0); W(0x60 + c, r() & 0x3f); } }
            else if (t >= 100) { int dr = t % 100; for (int o = 0; o < 4; o++) { W(0xa0 + 8 * o, t < 200 ? dr : 0); W(0x80 + 8 * o, t < 200 ? 0x1f : dr); W(0xe0 + 8 * o, 0x8f); } }
            if (t < 300) W(0x08, 0x78);
        }
        int si = 0;
        const int SAMPLES = 6000;
        // REFSKIP: samples the reference runs first, to line the envelope counters up
        for (int i = 0; i < 32 * nsk; i++) OPM_Clock(&n, NULL, NULL, NULL, NULL);
        for (int smp = 0; smp < SAMPLES; smp++) {
            // one register write per 4 samples, at a fixed place in the sample
            int a = -1, v = 0;
            if (smp % 4 == 0) {
                if (si < (int)w.size()) { a = w[si].first; v = w[si].second; si++; }
                else if (!getenv("T")) {
                    int k = r() % 20; static const int cat = getenv("CAT") ? atoi(getenv("CAT")) : -1; if (cat >= 0 && k != cat && k > 3) k = (r() & 1) || cat < 4 ? 0 : cat; int ch = r() & 7, sl = r() & 31;
                    v = r() & 255;
                    if (k < 4)       { a = 0x08; v &= 0x7f; }
                    else if (k < 6)  { a = 0x20 + ch; v |= 0xc0; }
                    else if (k < 8)  a = 0x28 + ch;
                    else if (k == 8) a = 0x30 + ch;
                    else if (k == 9) a = 0x38 + ch;
                    else if (k == 10) a = 0x40 + sl;
                    else if (k < 14) { a = 0x60 + sl; v = (v & 0x3f) | (opp && (r() & 1) ? 0x80 : 0); }
                    else if (k == 14) { a = 0x80 + sl; v |= 0x10; }
                    else if (k == 15) a = 0xa0 + sl;
                    else if (k == 16) a = 0xc0 + sl;
                    else if (k == 17) a = 0xe0 + sl;
                    else if (k == 18) { static const int g[] = {0x18, 0x19, 0x1b, 0x12, 0x14, 0x10}; a = g[lfo ? r() % 6 : 3 + r() % 3]; if (a == 0x14) v = (v & 0x3a) | 2; if (a == 0x1b) v &= 1; if (a == 0x18) v |= 0x80; }
                    else { if (opp) a = ch; else a = 0x28 + ch; }
                }
            }
            if (a >= 0 && getenv("W") && smp > atoi(getenv("W")) - 60 && smp <= atoi(getenv("W"))) printf("  %d: %02x=%02x\n", smp, a, v);
            for (int c = 0; c < 32; c++) {
                // WOFF: the write reaches the HDL's registers that many cycles
                // later, at the same place in its own 32-cycle round
                int hc = c - woff;
                if (a >= 0 && (hc == 2 || hc == 12)) { d->i_CS_n = d->i_WR_n = 0; d->i_A0 = hc == 12; d->i_D = hc == 12 ? v : a; }
                if (a >= 0 && (c == 2 || c == 12)) OPM_Write(&n, c == 12, c == 12 ? v : a);
                for (int i = 0; i < 8; i++) { if (i == 6) { d->i_CS_n = d->i_WR_n = 1; } clk(); }
                int32_t o[2]; uint8_t s1, s2, so; OPM_Clock(&n, o, &s1, &s2, &so);
                if (c == 31) { nl.push_back(o[0]); nr.push_back(o[1]); }
            }
            d->i_A0 = 1; d->i_CS_n = 1;
            hl.push_back((int16_t)d->o_EMU_L); hr.push_back((int16_t)d->o_EMU_R);
            ht.push_back(d->o_D & 3); nt.push_back(OPM_Read(&n, 1) & 3);
        }
        int best = -1, bestlag = 0;
        for (int lag = -4; lag <= 4; lag++) {
            int m = 0;
            for (int i = 10; i < SAMPLES - 10; i++) m += hl[i] == nl[i + lag] && hr[i] == nr[i + lag];
            if (m > best) { best = m; bestlag = lag; }
        }
        if (getenv("LR")) for (int ch = 0; ch < 2; ch++) for (int lag = -3; lag <= 3; lag++) {
            int m = 0; auto &h = ch ? hr : hl; auto &q = ch ? nr : nl;
            for (int i = 10; i < SAMPLES - 10; i++) m += h[i] == q[i + lag];
            if (m > 4000) printf("  %c lag %d: %d\n", ch ? 'R' : 'L', lag, m);
        }
        int nz = 0, tm = 0; double e = 0, p = 0;
        for (int i = 10; i < SAMPLES - 10; i++) { nz += nl[i + bestlag] != 0; double x = hl[i] - nl[i + bestlag]; e += x * x; p += (double)nl[i] * nl[i]; tm += (ht[i] & 2) == (nt[i] & 2); }
        printf("seed %2d: %d of %d samples identical (lag %d), %d non-zero, err/signal %.2e, timer B flag equal in %d\n", seed, best, SAMPLES - 20, bestlag, nz, p ? e / p : 0, tm);
        if (best != SAMPLES - 20) { bad++; if (getenv("V")) for (int i = 10, k = 0; i < SAMPLES - 10 && k < 24; i++) if (hl[i] != nl[i + bestlag]) { printf("   @%d hdl %d nuked %d\n", i, hl[i], nl[i + bestlag]); k++; } }
        delete d;
    }
    printf("%s\n", bad ? "OPM-DIFF" : "OPM-PASS");
    return bad != 0;
}
