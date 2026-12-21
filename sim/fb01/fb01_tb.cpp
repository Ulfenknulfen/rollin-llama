// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// fb01_tb.cpp: rl_fb01.sv with a program ROM, MIDI in, 48 kHz audio out.
//   Vrl_fb01 testrom.bin                 the checks (mktestrom.py's program)
//   Vrl_fb01 <rom> <file.mid.txt|-> <out.s16> <seconds>    a real ROM: feeds the
//       bytes ("ms hex hex ..." per line) and writes what comes out
#include "Vrl_fb01.h"
#include "Vrl_fb01___024root.h"
#include "verilated.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
static Vrl_fb01 *d; static long now = 0;
static std::vector<int16_t> pl, pr; static std::vector<long> at; static std::deque<int> midi; static long midi_at = 0;
static std::string lcd() { std::string s; for (int i : {0, 64}) for (int k = 0; k < 8; k++) { int c = d->rootp->rl_fb01__DOT__ddram[i + k]; s += c >= 32 && c < 127 ? (char)c : '?'; } return s; }
static void step() {
    d->midi_valid = 0;
    if (!midi.empty() && now >= midi_at) { d->midi_valid = 1; d->midi_byte = midi.front(); midi.pop_front(); midi_at = now + 13312; }
    d->clk = 0; d->eval(); d->clk = 1; d->eval(); now++;
    if (d->aud_tick) { pl.push_back(d->aud_l); pr.push_back(d->aud_r); at.push_back(now); }
}
static void run(double ms) { long e = now + (long)(ms * 40960); while (now < e) step(); }
static double amp(const std::vector<int16_t> &x, size_t a, size_t n, double f) {   // Hann window
    double c = 0, s = 0, w = 0; for (size_t i = 0; i < n; i++) { double h = .5 - .5 * cos(2 * M_PI * i / n); c += h * x[a + i] * cos(2 * M_PI * f * i / 48000); s += h * x[a + i] * sin(2 * M_PI * f * i / 48000); w += h; }
    return 2 * sqrt(c * c + s * s) / w;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    d = new Vrl_fb01; int bad = 0; auto chk = [&](bool ok, const char *w) { printf("%s  %s\n", ok ? "ok  " : "FAIL", w); if (!ok) bad++; };
    std::vector<uint8_t> rom(32768, 0xff); { std::ifstream f(argv[1], std::ios::binary); f.read((char *)rom.data(), 32768); }
    d->rst = 1; for (int i = 0; i < 20; i++) step(); d->rst = 0;
    for (int i = 0; i < 16384; i++) { d->rom_we = 1; d->rom_wa = i; d->rom_wd = rom[2 * i] | rom[2 * i + 1] << 8; step(); } d->rom_we = 0;
    d->run = 1; long t0 = now;
    if (argc > 4) {
        while (!d->ready && now - t0 < 40960L * 5000) step();
        printf("ready after %.1f ms: %d\n", (now - t0) / 40960.0, d->ready); run(500); printf("LCD \"%s\"\n", lcd().c_str());
        std::vector<std::pair<double, std::vector<int>>> ev;
        if (strcmp(argv[2], "-")) { std::ifstream f(argv[2]); std::string l; while (std::getline(f, l)) { std::istringstream s(l); double t; s >> t; std::vector<int> v; int x; while (s >> std::hex >> x) v.push_back(x); ev.push_back({t, v}); } }
        long base = now; for (auto &e : ev) { while (now < base + (long)(e.first * 40960)) step(); for (int x : e.second) midi.push_back(x); }
        long end = base + (long)(atof(argv[4]) * 40960000); while (now < end) step();
        FILE *o = fopen(argv[3], "wb"); int peak = 0; for (size_t i = 0; i < pl.size(); i++) { int16_t f[2] = {pl[i], pr[i]}; fwrite(f, 2, 2, o); peak = std::max(peak, abs(pl[i])); } fclose(o);
        printf("LCD \"%s\"  %zu frames, peak %d, %d MIDI bytes, %d dropped\n", lcd().c_str(), pl.size(), peak, d->midi_cnt, d->midi_drop); return 0;
    }
    while (!d->ready && now - t0 < 40960L * 1000) step();
    printf("ready after %.1f ms\n", (now - t0) / 40960.0); chk(d->ready, "the firmware switches the receiver on (RAM and its mirror pass)");
    run(60); printf("LCD \"%s\"\n", lcd().c_str()); chk(lcd() == "FB-01 test ROM 1", "the LCD");
    auto word = [&](int x) { return d->rootp->rl_fb01__DOT__ram[x] | d->rootp->rl_fb01__DOT__ram[x + 1] << 8; };
    int c0 = word(3); run(819.2); int c1 = word(3); printf("timer B interrupts in 819.2 ms: %d\n", c1 - c0); chk(abs(c1 - c0 - 100) <= 1, "timer B at the YM2164's rate");
    for (int x : {0x90, 69, 100}) midi.push_back(x);
    run(20); size_t a = pl.size(); run(400); 
    double best = 0, bf = 0; for (double f = 200; f < 1200; f += .5) { double m = amp(pl, a, 16384, f); if (m > best) best = m, bf = f; }
    double want = 440 * 4.0 / 3.579545; printf("note 69: %.1f Hz, level %.0f\n", bf, best);
    chk(fabs(1200 * log2(bf / want)) < 5, "the pitch (4 MHz chip clock, 48 kHz out)"); chk(best > 1000, "the level");
    double h = 0; for (int k = 2; k < 24; k++) { double m = amp(pl, a, 16384, want * k); if (k * want < 20000) h += m * m; } printf("harmonics and noise at them: %.1f dB\n", 10 * log10(h / best / best)); chk(h < best * best * 1e-4, "a clean sine");
    bool same = true; for (size_t i = a; i < pl.size(); i++) same &= pl[i] == pr[i]; chk(same, "left = right");
    for (int k = 0; k < 7; k++) { midi.push_back(0x90); midi.push_back(48 + 5 * k); midi.push_back(90); }
    run(200); chk(d->midi_cnt == 24, "running eight voices, every byte read"); chk(d->midi_drop == 0, "no byte dropped");
    for (int n : {69, 48, 53, 58, 63, 68, 73, 78}) for (int x : {0x80, n, 0}) midi.push_back(x);
    run(900); int p = 0; for (size_t i = pl.size() - 2000; i < pl.size(); i++) p = std::max(p, abs(pl[i])); printf("after the note offs: peak %d\n", p); chk(p <= 1, "silence after the note offs");
    // frames against the DAC: from the first, one is taken every 40.96e6 / 48000 clocks
    long low = 1 << 30, hi = 0; size_t k = 0; for (long m = 0;; m++) { double t = at[0] + 1 + m * 40960000.0 / 48000; if (t > at.back()) break; while (k < at.size() && at[k] <= t) k++; low = std::min(low, (long)k - m); if (m > 100) hi = std::max(hi, (long)k - m); }
    printf("audio FIFO against the DAC: %ld .. %ld frames ahead\n", low, hi); chk(low >= 1 && hi < 64 && hi - low >= 0, "the FIFO never runs empty and does not grow");
    printf("%s\n", bad ? "FB01-FAIL" : "FB01-PASS"); return bad != 0;
}
