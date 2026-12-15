// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_core.cpp: bb_core free-running on a MIDI stream.
//
// Writes the 48 kHz stereo output (out.raw, s16 LE interleaved) and, per MCU,
// every step as {u8 n, u32 u} (u = the pin node value during the step) to
// steps1.bin / steps2.bin, which tools/bb_mkfir.py's model turns into the
// same output bit for bit (sim/bb/check_core.py).
//
// The DAC side is ideal: a frame pops every 1000/3 board cycles, 16 ms
// behind the frontier (the card's FIFO lead), and each byte goes in when
// play time + the core's 20 ms latency reaches its time stamp.
//
// Usage: tb_core <events.bin> <seconds> <mode 0|1>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <vector>
#include "Vbb_core.h"
#include "Vbb_core___024root.h"
#include "verilated.h"

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 4) { fprintf(stderr, "usage: tb_core events.bin seconds mode\n"); return 2; }
    double secs = atof(argv[2]);
    std::vector<std::pair<double, uint8_t>> ev;
    if (FILE *f = fopen(argv[1], "rb")) {
        double t; uint8_t b;
        while (fread(&t, 8, 1, f) == 1 && fread(&b, 1, 1, f) == 1) ev.push_back({t, b});
        fclose(f);
    }
    Vbb_core *top = new Vbb_core;
    auto *R = top->rootp;
    FILE *fo = fopen("out.raw", "wb"), *f1 = fopen("steps1.bin", "wb"), *f2 = fopen("steps2.bin", "wb");
    auto tick = [&]() { top->clk = 0; top->eval(); top->clk = 1; top->eval(); };
    top->rst = 1; top->run = 0; top->mode = atoi(argv[3]); top->fifo_room = 1; top->midi_valid = 0;
    for (int i = 0; i < 8; i++) tick();
    top->rst = 0; tick(); top->run = 1;
    size_t evi = 0; uint64_t clks = 0, frames = 0, play_f = 0;
    uint64_t end_cyc = (uint64_t)(secs * 16e6);
    uint32_t ready_at = 0;
    while (top->t_now < end_cyc) {
        // a byte goes in when its stop bit, timestamped now + 5120, lands on its time
        top->midi_valid = 0; top->play_tick = 0;
        if (top->t_now >= 256000 && (double)(top->t_now - 256000) >= play_f * (1000.0 / 3.0)) { top->play_tick = 1; play_f++; }
        double play_t = R->bb_core__DOT__play_t;
        if (evi < ev.size() && play_t + 320000 >= ev[evi].first * 16e6) {
            top->midi_valid = 1; top->midi_byte = ev[evi].second; evi++;
        }
        tick(); clks++;
        if (R->bb_core__DOT__sv1) {
            uint8_t n = R->bb_core__DOT__sn1; uint32_t u = R->bb_core__DOT__up1;
            fwrite(&n, 1, 1, f1); fwrite(&u, 4, 1, f1);
        }
        if (R->bb_core__DOT__sv2 && R->bb_core__DOT__rel2) {
            uint8_t n = R->bb_core__DOT__sn2; uint32_t u = R->bb_core__DOT__up2;
            fwrite(&n, 1, 1, f2); fwrite(&u, 4, 1, f2);
        }
        if (top->aud_tick) { int16_t s[2] = { top->aud_l, top->aud_r }; fwrite(s, 2, 2, fo); frames++; }
        if (top->fw_ready && !ready_at) ready_at = top->t_now;
    }
    fclose(fo); fclose(f1); fclose(f2);
    printf("board time %.3f s, %llu clk (%.2f clk/cycle), frames %llu, midi %u (dropped %u), ready at %.1f ms, hash %016llx\n",
           top->t_now / 16e6, (unsigned long long)clks, (double)clks / top->t_now, (unsigned long long)frames,
           top->midi_cnt, top->midi_drop, ready_at / 16e3, (unsigned long long)top->hash);
    return 0;
}
