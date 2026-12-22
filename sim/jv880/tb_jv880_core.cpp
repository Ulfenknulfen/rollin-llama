// SPDX-License-Identifier: GPL-2.0-or-later
// tb_jv880_core.cpp: jv880_core (the module the bitstream uses) against a C++
// flag-protocol memory model standing in for the PSRAM bridge, in LIVE mode
// as the card runs it: rom1 and the NVRAM pushed through the boot windows,
// waves and rom2 preloaded, MIDI on the ext port once the firmware listens,
// the DAC-rate consumer holding the engine (aud_hold), then the battery
// read-out of both NVRAM halves.
//   tb_core <romdir> <nvram|-> <seconds> <out.s16> [keys]
// keys: "ms p|r|e n" from the start of live play (as tb_jv880's)
#include "Vjv880_core.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <cstdlib>
#include <string>
#include <vector>
static void unscramble(const uint8_t *src, uint8_t *dst, int len) {
    static const int aa[] = {2,0,3,4,1,9,13,10,18,17,6,15,11,16,8,5,12,7,14,19};
    static const int dd[] = {2,0,4,5,7,6,3,1};
    for (int i = 0; i < len; i++) {
        int address = i & ~0xfffff;
        for (int j = 0; j < 20; j++) if (i & (1 << j)) address |= 1 << aa[j];
        uint8_t s = src[address], d = 0;
        for (int j = 0; j < 8; j++) if (s & (1 << dd[j])) d |= 1 << j;
        dst[i] = d;
    }
}
static std::vector<uint8_t> slurp(const std::string &p) {
    FILE *f = fopen(p.c_str(), "rb"); if (!f) { perror(p.c_str()); exit(1); }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> d((size_t)n); if (fread(d.data(), 1, d.size(), f) != d.size()) exit(1); fclose(f); return d;
}
static Vjv880_core *dut; static uint64_t cyc;
static std::vector<uint16_t> mem(4u << 20, 0xFFFF);
static int bfsm, blat, fsm, lat; static uint32_t baddr, maddr;
static std::vector<uint8_t> pk; static int pk_ok, pk_bad; static uint8_t dmp[32768]; static int dmp_half;
static void service() {
    switch (bfsm) {
    case 0: dut->wvb_gnt = 0; dut->wvb_rvalid = 0; if (dut->wvb_req) { baddr = dut->wvb_addr; dut->wvb_gnt = 1; blat = 8; bfsm = 1; } break;
    case 1: dut->wvb_gnt = 0; if (--blat == 0) { uint32_t ev = baddr & 0x3FFFFEu; dut->wvb_rdata = mem[baddr & 0x3FFFFF];
            dut->wvb_rword = ((uint32_t)mem[ev + 1] << 16) | mem[ev]; dut->wvb_rvalid = 1; bfsm = 2; } break;
    case 2: dut->wvb_rvalid = 0; bfsm = 0; break;
    }
    switch (fsm) {
    case 0: dut->br_rflag = 0; dut->br_wflag = 0; if (dut->br_rreq) { maddr = dut->br_addr; lat = 6; fsm = 1; } else if (dut->br_wreq) { maddr = dut->br_addr; lat = 6; fsm = 3; } break;
    case 1: if (--lat == 0) { dut->br_rdata = mem[maddr & 0x3FFFFF]; dut->br_rflag = 1; fsm = 2; } break;
    case 2: if (!dut->br_rreq) { dut->br_rflag = 0; fsm = 0; } break;
    case 3: if (--lat == 0) { mem[maddr & 0x3FFFFF] = dut->br_wdata; dut->br_wflag = 1; fsm = 4; } break;
    case 4: if (!dut->br_wreq) { dut->br_wflag = 0; fsm = 0; } break;
    }
    // the aux consumer: take a dump byte every 10 clocks (rl_uart's pace)
    dut->dmp_ready = 0;
    if (dut->dmp_valid && (cyc % 10) == 0) {
        dut->dmp_ready = 1; pk.push_back(dut->dmp_byte);
        if (pk.size() == 69) {
            uint16_t c = 0xFFFF;
            for (int i = 0; i < 67; i++) { c ^= pk[i] << 8; for (int k = 0; k < 8; k++) c = (c & 0x8000) ? (c << 1) ^ 0x1021 : c << 1; }
            if (pk[0] == 0xAA && c == (pk[67] | pk[68] << 8)) { memcpy(dmp + dmp_half * 16384 + pk[2] * 64, &pk[3], 64); pk_ok++; } else pk_bad++;
            pk.clear();
        }
    }
}
static void tick() { dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++; service(); }
static void push(uint32_t a, uint16_t d) {
    dut->bl_hi_addr = a; dut->bl_hi_wdata = d; dut->bl_hi_req = 1;
    do tick(); while (!dut->bl_hi_ack);
    dut->bl_hi_req = 0; tick();
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::string rd = argv[1];
    double secs = atof(argv[3]);
    auto load = [&](const std::vector<uint8_t> &b, uint32_t w0) { for (size_t i = 0; i < b.size(); i++) { uint32_t w = w0 + (uint32_t)(i >> 1);
        if (i & 1) mem[w] = (mem[w] & 0x00FF) | (b[i] << 8); else mem[w] = (mem[w] & 0xFF00) | b[i]; } };
    for (int r = 0; r < 2; r++) { auto raw = slurp(rd + (r ? "/jv880_waverom2.bin" : "/jv880_waverom1.bin")); std::vector<uint8_t> w(0x200000); unscramble(raw.data(), w.data(), 0x200000); load(w, r * 0x100000); }
    load(slurp(rd + "/jv880_rom2.bin"), 0x200000);
    std::vector<uint8_t> nv(32768, 0); if (strcmp(argv[2], "-")) nv = slurp(argv[2]);
    std::vector<std::pair<double, std::pair<char, int>>> kv;
    if (argc > 5) { FILE *f = fopen(argv[5], "r"); double t; char c; int n; while (f && fscanf(f, "%lf %c %d", &t, &c, &n) == 3) kv.push_back({t, {c, n}}); if (f) fclose(f); }
    dut = new Vjv880_core;
    dut->sel = 0x18;                 // LIVE + paced (rl_bulk_rx's reset value is LIVE)
    dut->rst = 1; dut->boot_done = 0; dut->aud_hold = 0; dut->ext_midi_wr = 0; dut->res_sel = 0;
    for (int i = 0; i < 8; i++) tick();
    dut->rst = 0;
    auto rom1 = slurp(rd + "/jv880_rom1.bin");
    for (uint32_t i = 0; i < 0x4000; i++) push(0x700000u | i, rom1[2 * i] | rom1[2 * i + 1] << 8);
    for (uint32_t i = 0; i < 0x4000; i++) push(0x710000u | i, nv[2 * i] | nv[2 * i + 1] << 8);
    dut->boot_done = 1;
    FILE *out = fopen(argv[4], "wb");
    uint32_t aud_if = 0; int aud_acc = 0, aud_ph = 0; uint64_t frames = 0, live0 = 0, nz = 0; size_t ki = 0;
    // notes once the firmware listens: parts 1-4 and the rhythm, then the program change
    const int notes[][4] = { {0, 0x90, 60, 100}, {300, 0x80, 60, 0}, {400, 0x91, 64, 100}, {700, 0x81, 64, 0}, {800, 0x99, 36, 110}, {1000, 0x99, 38, 110}, {1300, 0xC0, 16, -1}, {1400, 0x90, 67, 100}, {1900, 0x80, 67, 0} };
    size_t ni = 0; uint64_t ready_cyc = 0;
    const uint64_t end = (uint64_t)(secs * 40.96e6);
    while (cyc < end) {
        tick();
        if (dut->aud_tick && !dut->turbo) {
            int16_t f[2] = { (int16_t)(dut->aud_l0 >> 15), (int16_t)(dut->aud_r0 >> 15) };   // frame 0 of the pair, as the top
            fwrite(f, 2, 2, out); frames++; if (dut->aud_l0 || dut->aud_r0) nz++; aud_if++;
        }
        aud_acc++; if (aud_acc >= 1280) { aud_acc -= 1280; if (aud_if) aud_if--; }   // 32 kHz drain at 40.96 MHz
        dut->aud_hold = aud_if >= 1536;
        if (!ready_cyc && dut->fw_ready) { ready_cyc = cyc; printf("fw ready (serial RX on) at %.2f s, frames %llu\n", cyc / 40.96e6, (unsigned long long)frames); }
        dut->ext_midi_wr = 0;
        if (ready_cyc && ni < sizeof notes / sizeof notes[0] && cyc >= ready_cyc + (uint64_t)((500 + notes[ni][0]) * 40960.0)) {
            static int bi = 0; const int *n = notes[ni]; int len = n[3] < 0 ? 2 : 3;
            if ((cyc % 120) == 0) { dut->ext_midi_wr = 1; dut->ext_midi_byte = n[1 + bi]; if (++bi == len) { bi = 0; ni++; } }
        }
        if (ki < kv.size() && cyc >= (uint64_t)(kv[ki].first * 40960.0) + 1000) {
            char c = kv[ki].second.first; int n = kv[ki].second.second; static uint16_t btn = 0;
            if (c == 'p') btn |= 1 << n; else if (c == 'r') btn &= ~(1 << n);
            ki++;
            if (c == 'e') push(0x715001, n); else push(0x715000, btn);
        }
        if ((cyc % 40960000) == 0) printf("%.0f s: frames %llu, nonzero %llu, turbo %d, ready %d\n", cyc / 40.96e6, (unsigned long long)frames, (unsigned long long)nz, dut->turbo, dut->fw_ready);
    }
    fclose(out);
    printf("audio: %llu frames in %.2f s (%.0f/s), %llu nonzero\n", (unsigned long long)frames, secs, frames / secs, (unsigned long long)nz);
    // the battery read-out: both halves
    for (dmp_half = 0; dmp_half < 2; dmp_half++) { push(0x714000u | dmp_half, 0); for (int i = 0; i < 2000000 && pk_ok < 256 * (dmp_half + 1); i++) tick(); }
    printf("read-out: %d good packets, %d bad\n", pk_ok, pk_bad);
    FILE *f = fopen("nv_out.bin", "wb"); fwrite(dmp, 1, 32768, f); fclose(f);
    int same = !memcmp(dmp, nv.data(), 32768);
    printf("NVRAM read back %s the pushed image\n", same ? "equals" : "differs from");
    return 0;
}
