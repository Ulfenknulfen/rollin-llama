// SPDX-License-Identifier: GPL-2.0-or-later
// tb_jv880.cpp: synth_top_jv880 against a C++ model of the JV-880's memories,
// to compare with Nuked-SC55 -jv880 (sim/jv880/README.md).
//   tb_jv880 <romdir> <frames> <out.raw> [nvram in|-] [midi log|-] [nvram out|-] [keys]
// romdir: jv880_rom1.bin, jv880_rom2.bin, jv880_waverom1.bin, jv880_waverom2.bin
// out.raw: the PCM's sample words as Nuked posts them (int32 l, r per frame)
// midi log: "cycle hex" per byte, as Nuked's NK_MIDILOG writes it: each byte
// goes in when the CPU's cycle count reaches its cycle (CPU held meanwhile)
#include "Vsynth_top_jv880.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
static std::vector<uint8_t> rom1(0x8000), rom2(0x40000), w1(0x200000), w2(0x200000), sram(0x8000), nvram(0x8000), cardram(0x8000);
static bool load(const std::string &p, std::vector<uint8_t> &v, size_t n) {
    FILE *f = fopen(p.c_str(), "rb"); if (!f) { fprintf(stderr, "no %s\n", p.c_str()); return false; }
    size_t r = fread(v.data(), 1, n, f); fclose(f); return r == n;
}
static void unscramble(const uint8_t *src, uint8_t *dst, int len) {   // Nuked-SC55 mcu.cpp
    static const int aa[] = { 2, 0, 3, 4, 1, 9, 13, 10, 18, 17, 6, 15, 11, 16, 8, 5, 12, 7, 14, 19 };
    static const int dd[] = { 2, 0, 4, 5, 7, 6, 3, 1 };
    for (int i = 0; i < len; i++) {
        int address = i & ~0xfffff;
        for (int j = 0; j < 20; j++) if (i & (1 << j)) address |= 1 << aa[j];
        uint8_t s = src[address], d = 0;
        for (int j = 0; j < 8; j++) if (s & (1 << dd[j])) d |= 1 << j;
        dst[i] = d;
    }
}
static uint8_t rd(uint32_t a) {
    uint32_t pg = (a >> 16) & 0xf, o = a & 0xffff;
    switch (pg) {
    case 0: if (o < 0x8000) return rom1[o]; return sram[o & 0x7fff];   // 8000-DFFF (the CPU decodes the rest)
    case 1: case 2: case 3: case 4: return rom2[(a & 0x3ffff)];
    case 10: case 11: return sram[o & 0x7fff];
    case 12: case 13: return nvram[o & 0x7fff];
    case 14: case 15: return cardram[o & 0x7fff];
    default: return 0xff;
    }
}
static void wr(uint32_t a, uint8_t v) {
    uint32_t pg = (a >> 16) & 0xf, o = a & 0xffff;
    if (pg == 0 && o >= 0x8000 && o < 0xe000) sram[o & 0x7fff] = v;
    else if (pg == 10) sram[o & 0x7fff] = v;
    else if (pg == 12) nvram[o & 0x7fff] = v;
    else if (pg == 14) cardram[o & 0x7fff] = v;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::string d = argv[1];
    long frames = atol(argv[2]);
    std::vector<uint8_t> t(0x200000);
    if (!load(d + "/jv880_rom1.bin", rom1, 0x8000) || !load(d + "/jv880_rom2.bin", rom2, 0x40000)) return 1;
    if (!load(d + "/jv880_waverom1.bin", t, 0x200000)) return 1; unscramble(t.data(), w1.data(), 0x200000);
    if (!load(d + "/jv880_waverom2.bin", t, 0x200000)) return 1; unscramble(t.data(), w2.data(), 0x200000);
    if (argc > 4 && strcmp(argv[4], "-")) load(argv[4], nvram, 0x8000);
    std::vector<std::pair<unsigned long long, int>> ml;
    // keys: "ms p|r|e n" (press / release key n, encoder detent in direction n), by output frame as the Nuked driver
    std::vector<std::pair<long, std::pair<char, int>>> kv;
    if (argc > 7) { FILE *f = fopen(argv[7], "r"); double t; char c; int n; while (f && fscanf(f, "%lf %c %d", &t, &c, &n) == 3) kv.push_back({(long)(t * 64), {c, n}}); if (f) fclose(f); }
    size_t ki = 0; uint32_t btn = 0;
    if (argc > 5 && strcmp(argv[5], "-")) { FILE *f = fopen(argv[5], "r"); unsigned long long c; unsigned x; while (f && fscanf(f, "%llu %x", &c, &x) == 2) ml.push_back({c, (int)x}); if (f) fclose(f); }
    FILE *out = fopen(argv[3], "wb");
    auto *m = new Vsynth_top_jv880;
    m->rst_n = 0; m->clk = 0; m->eval();
    for (int i = 0; i < 8; i++) { m->clk = 1; m->eval(); m->clk = 0; m->eval(); }
    m->rst_n = 1;
    long nfr = 0; size_t mi = 0; int mem_pend = 0, wv_pend = 0; uint8_t mem_q = 0, wv_q = 0; unsigned long long clocks = 0;
    while (nfr < frames) {
        // inputs for this edge
        bool due = mi < ml.size() && m->dbg_cycles >= ml[mi].first;
        m->uart_wr = due; m->uart_wdata = due ? ml[mi].second : 0;
        m->pace_stall = due || (mi + 1 < ml.size() && due && m->dbg_cycles >= ml[mi + 1].first);
        m->enc_pulse = 0;
        while (ki < kv.size() && nfr >= kv[ki].first) {
            char c = kv[ki].second.first; int n = kv[ki].second.second;
            if (c == 'p') btn |= 1u << n; else if (c == 'r') btn &= ~(1u << n);
            else { m->enc_pulse = 1; m->enc_dir = n; ki++; break; }
            ki++;
        }
        m->btn = btn; m->overlap = getenv("JV_OVERLAP") ? 1 : 0;
        m->mem_ack = mem_pend; m->mem_rdata = mem_q;
        m->wv_ack = wv_pend; m->wv_data = wv_q;
        m->clk = 1; m->eval();
        if (due) mi++;
        // memory requests seen at this edge: answer at the next
        mem_pend = 0; wv_pend = 0;
        if (m->mem_req && !m->mem_ack) {
            if (m->mem_we) wr(m->mem_addr, m->mem_wdata); else mem_q = rd(m->mem_addr);
            mem_pend = 1;
        }
        if (m->wv_req && !m->wv_ack) {
            uint32_t a = m->wv_a, bank = a >> 21, o = a & 0x1fffff;
            wv_q = bank == 0 ? w1[o] : bank == 1 ? w2[o] : 0;
            wv_pend = 1;
        }
        if (m->samp_tick) {
            int32_t f[2] = { (int32_t)m->samp_l0, (int32_t)m->samp_r0 };
            fwrite(f, 4, 2, out); nfr++;
            if (m->samp_n == 2 && nfr < frames) { int32_t g[2] = { (int32_t)m->samp_l1, (int32_t)m->samp_r1 }; fwrite(g, 4, 2, out); nfr++; }
        }
        m->clk = 0; m->eval(); clocks++;
        if ((clocks & 0xffffff) == 0) fprintf(stderr, "clk %lluM frames %ld cyc %llu pc %02x:%04x\n", clocks >> 20, nfr, (unsigned long long)m->dbg_cycles, m->dbg_cp, m->dbg_pc);
    }
    fclose(out);
    if (argc > 6 && strcmp(argv[6], "-")) { FILE *f = fopen(argv[6], "wb"); fwrite(nvram.data(), 1, 0x8000, f); fclose(f); }
    printf("frames %ld, clocks %llu, cpu cycles %llu, midi %zu of %zu, drops %d\n", nfr, clocks, (unsigned long long)m->dbg_cycles, mi, ml.size(), m->midi_drop);
    return 0;
}
