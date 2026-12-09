// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_sc55mk1.cpp — board-level directed sim of the sc55mk1 acceptance core.
// Verilates sc55mk1_core (the EXACT module the bitstream uses: client mux, autorun
// FSM, replayer, hash, page-mapped BRAM memory) against a C++ flag-protocol
// memory model preloaded with the descrambled wave ROM and the midi-pack,
// standing in for rl_psram_bridge + rl_psram_ctrl and the bootloader.
//
//   ./tb_sc55mk1 <romdir> <ref_data_dir> [piece]
//
// Runs one piece; `make -j5 run` runs pieces 0-4. Expected hash/frames:
//   0 chord 0x302df827ccc57da7/1066522   1 multi 0x842a98413cde5d82/1066522
//   2 bend  0x0046f26ed37c5210/1098522   3 filt  0xf53da78fc8504770/1082522
//   4 poly  0x404e1cfda420bece/1066522   5 suite 0x870dc90abd2c88d1/7138494
// Pieces 0-3 are the hashes of the recorded golden traces. Pieces 4 and 5
// are regression baselines from this RTL; piece 5 is tools/rl_suite.py. The
// core sizes slot 5 (EV_CNT 17482, EXP_FRAMES 7138494) for a longer pack.
// Records past the end of the suite pack read as step 0xFFFFFFFF and never
// fire.
#include "Vsc55mk1_core.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <cstdlib>
#include <string>
#include <vector>
#include <libgen.h>
#include <unistd.h>

static const uint64_t EXP_HASH[6] = {
    0x302df827ccc57da7ull, 0x842a98413cde5d82ull, 0x0046f26ed37c5210ull,
    0xf53da78fc8504770ull, 0x404e1cfda420beceull, 0x870dc90abd2c88d1ull };
static const uint32_t EXP_FRAMES[6] = {
    1066522, 1066522, 1098522, 1082522, 1066522, 7138494 };
static const char* PIECES[6] = {"chord","multi","bend","filt","poly","suite"};

static void unscramble(const uint8_t* src, uint8_t* dst, int len) {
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
static std::vector<uint8_t> slurp(const std::string& p) {
    FILE* f = fopen(p.c_str(), "rb");
    if (!f) { perror(p.c_str()); exit(1); }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> d((size_t)n);
    if (fread(d.data(), 1, d.size(), f) != d.size()) { perror(p.c_str()); exit(1); }
    fclose(f);
    return d;
}

int main(int argc, char** argv) {
    // $readmemh resolves rom1.hex/rom2_*.hex against the CWD; a wrong CWD
    // loads ZERO ROMs silently and the CPU executes garbage (burned once:
    // deterministic wrong hash, 5x-fast frames). Anchor CWD to the exe's
    // parent dir (obj_m7/..) where the Makefile stages the hex files.
    {
        char exe[4096];
        strncpy(exe, argv[0], sizeof exe - 1); exe[sizeof exe - 1] = 0;
        std::string d = dirname(exe);
        if (chdir((d + "/..").c_str()) != 0) { perror("chdir"); return 1; }
    }
    Verilated::commandArgs(argc, argv);
    std::string romdir = (argc > 1) ? argv[1] : "../../roms/sc55-mk1";
    std::string refdir = (argc > 2) ? argv[2] : "../synth/ref_data";
    int psel = (argc > 3) ? atoi(argv[3]) : 0;   // the piece to run (flash select)

    // ---- memory model: 4M x 16, little-endian byte packing ----
    std::vector<uint16_t> sdram(4u << 20, 0xFFFF);
    auto load_bytes = [&](const std::vector<uint8_t>& b, uint32_t word_base) {
        for (size_t i = 0; i < b.size(); i++) {
            uint32_t w = word_base + (uint32_t)(i >> 1);
            if (i & 1) sdram[w] = (uint16_t)((sdram[w] & 0x00FF) | (b[i] << 8));
            else       sdram[w] = (uint16_t)((sdram[w] & 0xFF00) | b[i]);
        }
    };
    for (int r = 1; r <= 3; r++) {
        char nm[32]; snprintf(nm, sizeof nm, "sc55mk1_waverom%d.bin", r);
        auto raw = slurp(romdir + "/" + nm);
        std::vector<uint8_t> w(0x100000);
        unscramble(raw.data(), w.data(), (int)raw.size());
        load_bytes(w, (uint32_t)(r - 1) * 0x80000);
    }
    // the selected piece's pack, at its slot base (sc55mk1_core MIDI_BASE)
    {
        int p = psel & 7;
        if (p > 5) { fprintf(stderr, "piece %d: no such piece\n", p); return 1; }
        auto mb = slurp(refdir + "/" + PIECES[p] + "/midi.bin");
        uint32_t base = 0x200000u + ((p == 5) ? 0x14000u : (uint32_t)p * 0x4000);
        load_bytes(mb, base);
    }
    // H8 firmware rom2: no longer BRAM-resident — cached from PSRAM halfword
    // 0x180000, right after the waves (sc55mk1_core ROM2_BASE_W)
    load_bytes(slurp(romdir + "/sc55mk1_rom2.bin"), 0x180000);
    printf("running piece %d (%s) from power-on\n", psel, PIECES[psel & 7]);

    Vsc55mk1_core* dut = new Vsc55mk1_core;
    dut->sel = (uint8_t)psel;                    // piece select: the core's register input (rl_bulk_rx 0xFFFF06 on the card)
    dut->rst = 1; dut->boot_done = 0;
    dut->bl_hi_req = 0; dut->bl_hi_addr = 0; dut->bl_hi_wdata = 0;
    dut->br_rdata = 0; dut->br_wflag = 0; dut->br_rflag = 0;
    dut->wvb_gnt = 0; dut->wvb_rvalid = 0; dut->wvb_rdata = 0;
    dut->res_sel = 0;
    for (int i = 0; i < 8; i++) { dut->clk ^= 1; dut->eval(); }
    dut->rst = 0;
    // rom1 boot fill, as the bulk link does it on the card: one halfword per
    // write into the hw 0x70xxxx window, low byte first in the BRAM
    {
        auto rom1 = slurp(romdir + "/sc55mk1_rom1.bin");
        if (rom1.size() != 0x8000) { fprintf(stderr, "rom1: want 32 KiB\n"); return 1; }
        for (uint32_t i = 0; i < 0x4000; i++) {
            dut->bl_hi_addr  = 0x700000u | i;
            dut->bl_hi_wdata = (uint16_t)(rom1[2*i] | (rom1[2*i+1] << 8));
            dut->bl_hi_req   = 1;
            do { dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); }
            while (!dut->bl_hi_ack);
            dut->bl_hi_req = 0;
            dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval();
        }
    }
    dut->boot_done = 1;

    // burst (wave/rom2-refill) port service state
    int      bfsm = 0; int blat = 0; uint32_t baddr = 0;
    // flag-protocol service state
    int      fsm = 0;          // 0 idle, 1 read-wait, 2 read-flag, 3 write-wait, 4 write-flag
    int      lat = 0;
    uint32_t addr = 0;

    uint64_t cyc = 0;
    const uint64_t CAP = 60000000000ull;
    int done_reported = -1;
    bool demo = (psel & 8) != 0;
    // crystal-locked audio consumer model: a 48 kHz grid (exactly clk/768
    // at 36.864 MHz) popping 2 frames per 3 periods = exactly 32 kHz, the
    // card's drain rate, with the 1536-frame high-water driving aud_hold.
    uint32_t aud_if = 0; int aud_acc = 0; int aud_ph = 0;
    int loops_seen = 0;
    uint32_t prev_frames = 0;
    uint64_t f100k_cyc = 0, f600k_cyc = 0;

    while (cyc < CAP) {
        dut->clk = 0; dut->eval();
        dut->clk = 1; dut->eval();
        cyc++;

        // ---- audio consumer model (see decl above) ----
        if (dut->aud_tick && dut->aud_n != 0) aud_if++;
        aud_acc += 1;
        if (aud_acc >= 768) {
            aud_acc -= 768;
            if (aud_ph == 0) aud_ph = 1;
            else if (aud_if > 0) { aud_if--; aud_ph = (aud_ph == 1) ? 2 : 0; }
        }
        dut->aud_hold = (aud_if >= 1536);

        // ---- wave port: gnt, then one rvalid ~8 cycles later. Every fetch
        // is a single word (wave misses and each of the 16 reads of a rom2
        // line refill); wvb_rword carries the whole 32-bit word ----
        switch (bfsm) {
            case 0:
                dut->wvb_gnt = 0; dut->wvb_rvalid = 0;
                if (dut->wvb_req) {
                    baddr = dut->wvb_addr;
                    dut->wvb_gnt = 1; blat = 8; bfsm = 1;
                }
                break;
            case 1:
                dut->wvb_gnt = 0;
                if (--blat == 0) {
                    uint32_t ev = baddr & 0x3FFFFEu;
                    dut->wvb_rdata = sdram[baddr & 0x3FFFFF];
                    dut->wvb_rword = ((uint32_t)sdram[ev + 1] << 16) | sdram[ev];
                    dut->wvb_rvalid = 1; bfsm = 2;
                }
                break;
            case 2:
                dut->wvb_rvalid = 0; bfsm = 0;
                break;
        }

        // ---- memory flag protocol (bridge-like latency ~6 cycles) ----
        switch (fsm) {
            case 0:
                dut->br_rflag = 0; dut->br_wflag = 0;
                if (dut->br_rreq) { addr = dut->br_addr; lat = 6; fsm = 1; }
                else if (dut->br_wreq) { addr = dut->br_addr; lat = 6; fsm = 3; }
                break;
            case 1:
                if (--lat == 0) {
                    dut->br_rdata = sdram[addr & 0x3FFFFF];
                    dut->br_rflag = 1; fsm = 2;
                }
                break;
            case 2:
                if (!dut->br_rreq) { dut->br_rflag = 0; fsm = 0; }
                break;
            case 3:
                if (--lat == 0) {
                    sdram[addr & 0x3FFFFF] = dut->br_wdata;
                    dut->br_wflag = 1; fsm = 4;
                }
                break;
            case 4:
                if (!dut->br_wreq) { dut->br_wflag = 0; fsm = 0; }
                break;
        }

        if ((cyc % 100000000) == 0)
            printf("... %llu Mcyc: piece=%d state=%d frames=%u injected=%u\n",
                   (unsigned long long)(cyc / 1000000), (int)dut->piece,
                   (int)dut->arstate, dut->cur_frames, dut->injected);

        if (demo) {
            uint32_t f = dut->cur_frames;
            // in-song tick-rate window: frames 300K..900K (ovs active; boot-era
            // ticks are cheap and legitimately faster under the cycle pacer)
            static uint64_t w0_cyc = 0; static uint32_t w0_tick = 0;
            if (w0_cyc == 0 && f >= 300000) { w0_cyc = cyc; w0_tick = dut->tick_ctr; }
            if (f600k_cyc == 0 && w0_cyc && f >= 900000) {
                f600k_cyc = 1;
                double tps = (double)(dut->tick_ctr - w0_tick)
                             * 36.864e6 / (double)(cyc - w0_cyc);
                printf("engine: %.0f ticks/s in-song (target ~31500-32000)\n", tps);
                prev_frames = (uint32_t)tps;   // stash for the verdict
            }
            static uint32_t hi_frames = 0;
            if (f + 200000 < hi_frames) {            // frames collapsed: loop restart
                loops_seen++;
                printf("loop restart #%d observed at %llu Mcyc\n",
                       loops_seen, (unsigned long long)(cyc/1000000));
                hi_frames = 0;
            }
            if (f > hi_frames) hi_frames = f;
            if (loops_seen >= 1 && f >= 50000) {
                double tps = (double)prev_frames;
                bool ok = tps > 31600.0 && tps <= 32400.0;   // paced at exactly 32000
                printf("in-song rate: %.0f ticks/s (%.0f%% of 32000) %s\n",
                       tps, 100.0*tps/32000.0, ok ? "OK" : "*** BAD ***");
                printf("%s\n", ok ? "*** SC55MK1-DEMO-PASS: paced + looping ***"
                                   : "*** SC55MK1-DEMO-FAIL ***");
                delete dut;
                return ok ? 0 : 1;
            }
        }
        if ((int)dut->arstate == 5) break;
    }

    dut->res_sel = psel & 7; dut->eval();
    uint64_t h = dut->res_hash;
    uint32_t f = dut->res_frames;
    bool all_ok = ((dut->done_mask >> psel) & 1) &&
                  (h == EXP_HASH[psel]) && (f == EXP_FRAMES[psel]);
    printf("piece %d %s: frames=%u hash=0x%016llx  %s\n",
           psel, PIECES[psel & 7], f, (unsigned long long)h,
           all_ok ? "MATCH" : "*** MISMATCH ***");
    (void)done_reported;
    printf("tick cost: busy=%llu ticks=%u -> %.1f clk/tick avg\n",
           (unsigned long long)dut->busy_ctr, dut->tick_ctr,
           dut->tick_ctr ? (double)dut->busy_ctr / dut->tick_ctr : 0.0);
    printf("%s\n", all_ok ? "*** SC55MK1-SIM-PASS: board core is bit-exact ***"
                          : "*** SC55MK1-SIM-FAIL ***");
    delete dut;
    return all_ok ? 0 : 1;
}
