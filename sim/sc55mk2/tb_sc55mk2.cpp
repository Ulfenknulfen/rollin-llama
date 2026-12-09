// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// tb_sc55mk2.cpp — board-level directed sim of the sc55mk2 acceptance core.
// Verilates sc55mk2_core (the EXACT module the bitstream will use: client mux,
// autorun FSM, sm-cycle-keyed replayer, hash, page-mapped BRAM memory) against
// a C++ flag-protocol memory model preloaded with the descrambled mk2 wave
// ROMs, rom2 and the multi midi pack (midi_mk2.mem), standing in for
// rl_psram_bridge + rl_psram_ctrl and the bootloader.
//
//   ./tb_sc55mk2 [romdir] [select]
//
// select bit 3 runs demo mode; the low bits are ignored, the core has one
// piece. Expected result (rotl64-xor-add fold, see audio_hash.sv), the same
// as tb_rl_top_sc55mk2: multi 0xce5da07745dbc3b2/827604.
#include "Vsc55mk2_core.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <cstdlib>
#include <string>
#include <vector>
#include <libgen.h>
#include <unistd.h>

static const uint64_t EXP_HASH   = 0xce5da07745dbc3b2ull;
static const uint32_t EXP_FRAMES = 827604;
static const uint32_t MIDI_BASE  = 0x200000u;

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
// one hex byte per line ($readmemh format)
static std::vector<uint8_t> slurp_hex(const std::string& p) {
    FILE* f = fopen(p.c_str(), "r");
    if (!f) { perror(p.c_str()); exit(1); }
    std::vector<uint8_t> d;
    unsigned v;
    while (fscanf(f, "%x", &v) == 1) d.push_back((uint8_t)v);
    fclose(f);
    return d;
}

int main(int argc, char** argv) {
    // $readmemh resolves rom1.hex/rom_sm.mem against the CWD (see tb_sc55mk1)
    {
        char exe[4096];
        strncpy(exe, argv[0], sizeof exe - 1); exe[sizeof exe - 1] = 0;
        std::string d = dirname(exe);
        if (chdir((d + "/..").c_str()) != 0) { perror("chdir"); return 1; }
    }
    Verilated::commandArgs(argc, argv);
    // First-word read latency, cycles. The default 8 is a fast-memory figure;
    // the card is far slower (about 195 clk per wave miss on mk1, against the
    // model's ~11), and a cache
    // change that trades miss COUNT for lower per-miss cost can look like a win
    // here and lose on hardware. RL_RDLAT lets the same core be scored at both.
    int rd_lat = 8;
    if (const char *e = getenv("RL_RDLAT")) { rd_lat = atoi(e); if (rd_lat < 1) rd_lat = 1; }
    fprintf(stderr, "read latency: %d cycles\n", rd_lat);
    std::string romdir   = (argc > 1) ? argv[1] : "../../roms/sc55-mk2";
    int psel = (argc > 2) ? atoi(argv[2]) : 0;

    // ---- memory model: 4M x 16, little-endian byte packing (mk2 map) ----
    std::vector<uint16_t> sdram(4u << 20, 0xFFFF);
    auto load_bytes = [&](const std::vector<uint8_t>& b, uint32_t word_base) {
        for (size_t i = 0; i < b.size(); i++) {
            uint32_t w = word_base + (uint32_t)(i >> 1);
            if (i & 1) sdram[w] = (uint16_t)((sdram[w] & 0x00FF) | (b[i] << 8));
            else       sdram[w] = (uint16_t)((sdram[w] & 0xFF00) | b[i]);
        }
    };
    {
        auto raw = slurp(romdir + "/sc55mk2_waverom1.bin");            // 2MB scrambled
        std::vector<uint8_t> w(0x200000);
        unscramble(raw.data(), w.data(), (int)raw.size());
        load_bytes(w, 0x000000);
        raw = slurp(romdir + "/sc55mk2_waverom2.bin");                 // 1MB scrambled
        std::vector<uint8_t> w2(0x100000);
        unscramble(raw.data(), w2.data(), (int)raw.size());
        load_bytes(w2, 0x100000);
    }
    load_bytes(slurp(romdir + "/sc55mk2_rom2.bin"), 0x180000);
    load_bytes(slurp_hex("midi_mk2.mem"), MIDI_BASE);
    printf("running multi from power-on\n");

    Vsc55mk2_core* dut = new Vsc55mk2_core;
    dut->sel = (uint8_t)psel;                    // piece select: the core's register input (rl_bulk_rx 0xFFFF06 on the card)
    dut->rst = 1; dut->boot_done = 0;
    dut->bl_hi_req = 0; dut->bl_hi_addr = 0; dut->bl_hi_wdata = 0;
    dut->br_rdata = 0; dut->br_wflag = 0; dut->br_rflag = 0;
    dut->wvb_gnt = 0; dut->wvb_rvalid = 0; dut->wvb_rdata = 0; dut->wvb_rword = 0;
    dut->res_sel = 0; dut->ext_midi_wr = 0; dut->ext_midi_byte = 0;
    for (int i = 0; i < 8; i++) { dut->clk ^= 1; dut->eval(); }
    dut->rst = 0;

    // The CPU ROMs are not in the bitstream: push rom1 to the 0x70xxxx
    // window and the SM ROM to 0x71xxxx over the bootloader port, as the
    // card's bootloader does (rom1.hex and rom_sm.mem from `make data`).
    auto bl_write = [&](uint32_t a, uint16_t d) {
        dut->bl_hi_req = 1; dut->bl_hi_addr = a; dut->bl_hi_wdata = d;
        for (int i = 0; i < 64 && !dut->bl_hi_ack; i++) {
            dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval();
        }
        if (!dut->bl_hi_ack) { fprintf(stderr, "bl_hi stuck at %06x\n", a); exit(1); }
        dut->bl_hi_req = 0;
        dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval();
    };
    {
        auto r1 = slurp_hex("rom1.hex");
        if (r1.size() != 32768) { fprintf(stderr, "rom1.hex: %zu bytes\n", r1.size()); return 1; }
        for (uint32_t h = 0; h < 16384; h++)
            bl_write(0x700000u + h, (uint16_t)(r1[2*h] | (r1[2*h+1] << 8)));
        FILE* f = fopen("rom_sm.mem", "r");
        if (!f) { perror("rom_sm.mem"); return 1; }
        unsigned w; uint32_t k = 0;
        while (k < 1024 && fscanf(f, "%x", &w) == 1) {
            bl_write(0x710000u + 2*k,     (uint16_t)(w & 0xFFFF));
            bl_write(0x710000u + 2*k + 1, (uint16_t)(w >> 16));
            k++;
        }
        fclose(f);
        if (k != 1024) { fprintf(stderr, "rom_sm.mem: %u words\n", k); return 1; }
    }
    dut->boot_done = 1;

    int      bfsm = 0; int blat = 0; uint32_t baddr = 0;
    unsigned bleft = 0, bbeat = 0;
    int      fsm = 0;
    int      lat = 0;
    uint32_t addr = 0;

    uint64_t cyc = 0;
    const uint64_t CAP = 60000000000ull;
    bool demo = (psel & 8) != 0;
    // crystal-locked audio consumer model: mk2 DAC drains 33,103.448 Hz
    // stereo frames; fractional accumulator pop (33103448 per clk against a
    // 35.108571e6 * 1000 threshold), 1536-frame high-water drives aud_hold.
    uint32_t aud_if = 0; uint64_t aud_acc = 0; int loops_seen = 0;
    uint32_t prev_frames = 0;
    uint64_t f600k_cyc = 0;

    while (cyc < CAP) {
        dut->clk = 0; dut->eval();
        dut->clk = 1; dut->eval();
        cyc++;

        // ---- audio consumer model: counts engine ticks (frame PAIRS, like
        // the mk1 tb); the 33,103.448 Hz DAC drains one pair per period ----
        if (dut->aud_tick && dut->aud_n != 0) aud_if++;
        aud_acc += 33103448ull;
        if (aud_acc >= 35108571429ull) {
            aud_acc -= 35108571429ull;
            if (aud_if > 0) aud_if--;
        }
        dut->aud_hold = (aud_if >= 1536);

        // ---- read client (gnt then rvalid per beat; the core now always
        //      asks for len=1, but the multi-beat path is kept so the model
        //      still matches the bridge if a burst client ever returns) ----
        switch (bfsm) {
            case 0:
                dut->wvb_gnt = 0; dut->wvb_rvalid = 0;
                if (dut->wvb_req) {
                    baddr = dut->wvb_addr; bleft = 1; bbeat = 0;
                    dut->wvb_gnt = 1; blat = rd_lat; bfsm = 1;
                }
                break;
            case 1:
                dut->wvb_gnt = 0;
                if (--blat == 0) {
                    uint32_t a = (baddr + bbeat) & 0x3FFFFF;
                    dut->wvb_rdata = sdram[a];
                    // the device is x32: a single read returns the whole word
                    // containing this halfword, low half first (bridge
                    // wvb_rd_word = kf_data_out, wvb_rd_rdata = kf_data_sel)
                    dut->wvb_rword = (uint32_t)sdram[a & ~1u]
                                   | ((uint32_t)sdram[a | 1u] << 16);
                    dut->wvb_rvalid = 1; bbeat++; bfsm = 2;
                }
                break;
            case 2:
                dut->wvb_rvalid = 0;
                if (bbeat >= bleft) { bfsm = 0; }
                else { blat = 1; bfsm = 1; }
                break;
        }

        // ---- memory flag protocol (~6 cycle latency) ----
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
            // in-song tick-rate window (mk2: ~33,103 engine ticks/s paced)
            static uint64_t w0_cyc = 0; static uint32_t w0_tick = 0;
            if (w0_cyc == 0 && f >= 300000) { w0_cyc = cyc; w0_tick = dut->tick_ctr; }
            if (f600k_cyc == 0 && w0_cyc && f >= 700000) {
                f600k_cyc = 1;
                double tps = (double)(dut->tick_ctr - w0_tick)
                             * 35.108571e6 / (double)(cyc - w0_cyc);
                printf("engine: %.0f ticks/s in-song (target ~33103)\n", tps);
                prev_frames = (uint32_t)tps;
            }
            static uint32_t hi_frames = 0;
            if (f + 200000 < hi_frames) {
                loops_seen++;
                printf("loop restart #%d observed at %llu Mcyc\n",
                       loops_seen, (unsigned long long)(cyc/1000000));
                hi_frames = 0;
            }
            if (f > hi_frames) hi_frames = f;
            if (loops_seen >= 1 && f >= 50000) {
                double tps = (double)prev_frames;
                bool ok = tps > 32700.0 && tps <= 33500.0;
                printf("in-song rate: %.0f ticks/s (%.0f%% of 33103) %s\n",
                       tps, 100.0*tps/33103.0, ok ? "OK" : "*** BAD ***");
                printf("%s\n", ok ? "*** SC55MK2-DEMO-PASS: paced + looping ***"
                                   : "*** SC55MK2-DEMO-FAIL ***");
                delete dut;
                return ok ? 0 : 1;
            }
        }
        if ((int)dut->arstate == 5) break;
    }

    dut->res_sel = 0; dut->eval();
    uint64_t h = dut->res_hash;
    uint32_t f = dut->res_frames;
    bool all_ok = (dut->done_mask & 1) && (h == EXP_HASH) && (f == EXP_FRAMES);
    printf("multi: frames=%u hash=0x%016llx  %s\n",
           f, (unsigned long long)h,
           all_ok ? "MATCH" : "*** MISMATCH ***");
    printf("tick cost: busy=%llu ticks=%u -> %.1f clk/tick avg | wv miss=%u hit=%u | r2 miss=%u\n",
           (unsigned long long)dut->busy_ctr, dut->tick_ctr,
           dut->tick_ctr ? (double)dut->busy_ctr / dut->tick_ctr : 0.0,
           dut->wv_miss_ctr, dut->wv_hit_ctr, dut->r2_miss_ctr);
    printf("%s\n", all_ok ? "*** SC55MK2-SIM-PASS: board core is bit-exact ***"
                          : "*** SC55MK2-SIM-FAIL ***");
    delete dut;
    return all_ok ? 0 : 1;
}
