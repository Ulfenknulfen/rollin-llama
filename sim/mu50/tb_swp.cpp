// tb_swp.cpp: hdl/mu50/swp00.sv (channels, wave cache, effects, the write
// queues and timing) against the reference model, from a MAME write log. The
// writes go over the CPU bus before the tick of their sample; ticks run at
// most LEAD samples ahead of the output (as the DAC paces the card). One
// PSRAM serves the wave-cache line fills and the effects memory, one access
// at a time.
//   tb_swp <waves 4 MB> <swp.log> [samples]
#include "Vswp00.h"
#include "verilated.h"
#include "swp00_model.h"
#include <vector>
#include <deque>
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vswp00 *dut; static uint64_t cyc; static std::vector<u8> rom;
static std::vector<int32_t> mem[3] = { std::vector<int32_t>(0x20000), std::vector<int32_t>(0x8000), std::vector<int32_t>(0x20000) };
static const uint32_t mask[3] = { 0x1ffff, 0x7fff, 0x1ffff };
static const int PS_CLKS = 14, BURST_CLKS = 22;
static int busy; static std::deque<std::pair<uint64_t, int32_t>> rq;
static int bph, bw; static uint32_t baddr; static uint64_t bt;
static std::deque<std::pair<int, int32_t>> outs;
static uint64_t psram_busy_clks;
static void tick() {
    bool mtake = false, btake = false;
    dut->m_ready = 0; dut->b_gnt = 0;
    if (busy == 0 && bph == 0) {
        if (dut->m_valid) { dut->m_ready = 1; mtake = true; }
        else if (dut->b_req) { dut->b_gnt = 1; btake = true; }
    }
    unsigned we = dut->m_we, bf = dut->m_buf, ad = dut->m_addr; int32_t wd = dut->m_wdata; uint32_t ba = dut->b_addr;
    bool rtake = dut->r_valid && dut->r_ready;
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    if (dut->o_v) outs.push_back({((int32_t)dut->o_l << 14) >> 14, ((int32_t)dut->o_r << 14) >> 14});
    if (rtake) rq.pop_front();
    if (mtake) { busy = PS_CLKS; if (we) mem[bf][ad & mask[bf]] = wd; else rq.push_back({cyc + PS_CLKS, mem[bf][ad & mask[bf]]}); }
    if (btake) { bph = 1; baddr = ba; bw = 0; bt = cyc + BURST_CLKS - 6; busy = BURST_CLKS; }
    if (busy) { busy--; psram_busy_clks++; }
    dut->b_valid = 0;
    if (bph == 1 && cyc >= bt) { uint32_t a = (baddr + 4 * bw) & 0x3fffff; dut->b_valid = 1; dut->b_word = rom[a] | rom[a+1] << 8 | rom[a+2] << 16 | (uint32_t)rom[a+3] << 24; bt = cyc + 2; if (++bw == 4) bph = 0; }
    dut->r_valid = !rq.empty() && rq.front().first <= cyc;
    if (dut->r_valid) dut->r_data = rq.front().second;
    dut->tick = 0;
    dut->eval();
}
static void cpu_write(u16 a, u8 d) { dut->cpu_req = 1; dut->cpu_we = 1; dut->cpu_addr = a; dut->cpu_wdata = d; do tick(); while (!dut->cpu_ack); dut->cpu_req = 0; tick(); }
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    rom = slurp(argv[1]); auto log = slurp(argv[2]);
    size_t nw = log.size() / 7, li = 0;
    long total = argc > 3 ? atol(argv[3]) : 0;
    if (!total) { const u8 *q = &log[(nw - 1) * 7]; total = q[0] | q[1] << 8 | q[2] << 16 | (long)q[3] << 24; }
    auto *ref = new swp00_device(rom.data(), (u32)rom.size());
    std::vector<std::pair<int32_t, int32_t>> want;
    dut = new Vswp00; dut->rst = 1; dut->cpu_req = 0; dut->tick = 0; dut->r_valid = 0;
    for (int i = 0; i < 4; i++) tick(); dut->rst = 0; tick();
    const int LEAD = 8; long got = 0, bad = 0;
    for (long n = 0; n < total; n++) {
        while (li < nw) { const u8 *q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > (u32)n) break;
            u16 a = q[4] | q[5] << 8; ref->write(a, q[6]); cpu_write(a, q[6]); li++; }
        s32 l, r; ref->sample(l, r); want.push_back({l, r});
        while ((long)(uint16_t)(dut->tick_cnt - dut->meg_cnt) >= LEAD) tick();
        dut->tick = 1; tick();
        while (!outs.empty()) { auto o = outs.front(); outs.pop_front();
            if (o != want[got]) { if (bad < 5) fprintf(stderr, "sample %ld: %d %d vs %d %d\n", got, o.first, o.second, want[got].first, want[got].second); bad++; }
            got++; }
        if ((n & 0x3ffff) == 0 && n) fprintf(stderr, "%ld samples, %ld differ, %.0f clocks per sample, PSRAM busy %.0f%%\n", n, bad, cyc / (double)n, 100.0 * psram_busy_clks / cyc);
    }
    while (got < total) { tick(); while (!outs.empty()) { auto o = outs.front(); outs.pop_front(); if (o != want[got]) bad++; got++; } }
    printf("%ld samples, %ld differ%s; %.0f clocks per sample (simulation runs unpaced), PSRAM busy %.0f%%; cache %u/%u\n", total, bad, bad ? "" : " (bit-exact)",
           cyc / (double)total, 100.0 * psram_busy_clks / cyc, dut->wc_hits, dut->wc_misses);
    return bad != 0;
}
