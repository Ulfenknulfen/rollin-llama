// tb_mu50.cpp: hdl/mu50/mu50_core.sv, the whole MU50, against a MAME run of
// the same input (ref/mu50 with RL_LCDDET=1): the audio (RL_RAW, 44.1 kHz
// L/R) sample for sample, and optionally the CPU trace (RL_H8TRACE).
// MIDI comes in as MAME's receive-line writes (RL_RXLOG). ROM, waves and the
// PSRAM (wave-cache fills, effects memory) are modelled here; the CPU is held
// whenever the SWP00 is LEAD samples ahead of the output (the DAC's pace).
//   tb_mu50 <xr174c0.ic7> <waves 4 MB> <nvram> <rxlog|-> <raw> [samples] [trace skip]
#include "Vmu50_core.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <deque>
static std::vector<uint8_t> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<uint8_t> d; uint8_t b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vmu50_core *dut; static uint64_t cyc;
static std::vector<uint8_t> prog, wave;
static std::vector<int32_t> mem[3] = { std::vector<int32_t>(0x20000), std::vector<int32_t>(0x8000), std::vector<int32_t>(0x20000) };
static const uint32_t mask[3] = { 0x1ffff, 0x7fff, 0x1ffff };
static const int PS_CLKS = 14, BURST_CLKS = 22, ROM_CLKS = 2;
static int busy; static std::deque<std::pair<uint64_t, int32_t>> rq;
static int bph, bw; static uint32_t baddr; static uint64_t bt; static int romw;
static std::deque<std::pair<int32_t, int32_t>> outs;
static void tick() {
    bool mtake = false, btake = false;
    dut->m_ready = 0; dut->b_gnt = 0;
    if (busy == 0 && bph == 0) {
        if (dut->m_valid) { dut->m_ready = 1; mtake = true; }
        else if (dut->b_req) { dut->b_gnt = 1; btake = true; }
    }
    unsigned we = dut->m_we, bf = dut->m_buf, ad = dut->m_addr; int32_t wd = dut->m_wdata; uint32_t ba = dut->b_addr;
    bool rtake = dut->r_valid && dut->r_ready;
    // ROM: a fixed latency (the card's cache comes later)
    dut->rom_ack = 0;
    if (dut->rom_req) { if (++romw >= ROM_CLKS) { uint32_t a = (uint32_t)dut->rom_addr << 1; dut->rom_ack = 1; dut->rom_data = prog[a + 1] << 8 | prog[a]; romw = -1000; } }
    else romw = 0;
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    if (dut->o_v) outs.push_back({((int32_t)dut->o_l << 14) >> 14, ((int32_t)dut->o_r << 14) >> 14});
    if (rtake) rq.pop_front();
    if (mtake) { busy = PS_CLKS; if (we) mem[bf][ad & mask[bf]] = wd; else rq.push_back({cyc + PS_CLKS, mem[bf][ad & mask[bf]]}); }
    if (btake) { bph = 1; baddr = ba; bw = 0; bt = cyc + BURST_CLKS - 6; busy = BURST_CLKS; }
    if (busy) busy--;
    dut->b_valid = 0;
    if (bph == 1 && cyc >= bt) { uint32_t a = (baddr + 4 * bw) & 0x3fffff; dut->b_valid = 1; dut->b_word = wave[a] | wave[a+1] << 8 | wave[a+2] << 16 | (uint32_t)wave[a+3] << 24; bt = cyc + 2; if (++bw == 4) bph = 0; }
    dut->r_valid = !rq.empty() && rq.front().first <= cyc;
    if (dut->r_valid) dut->r_data = rq.front().second;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 6) { fprintf(stderr, "tb_mu50 <xr174c0.ic7> <waves> <nvram> <rxlog|-> <raw> [samples] [trace skip]\n"); return 2; }
    prog = slurp(argv[1]); wave = slurp(argv[2]); auto nv = slurp(argv[3]);
    std::vector<uint8_t> rxl; if (strcmp(argv[4], "-")) rxl = slurp(argv[4]);
    auto raw = slurp(argv[5]); long nraw = raw.size() / 8;
    long total = argc > 6 ? atol(argv[6]) : nraw; if (total > nraw || total == 0) total = nraw;
    std::vector<uint8_t> tr; long skip = 0; if (argc > 8) { tr = slurp(argv[7]); skip = atol(argv[8]); }
    dut = new Vmu50_core;
    dut->rst = 1; dut->hold = 1; dut->bnd_v = 0; dut->key_o0 = dut->key_o1 = dut->key_o2 = 0xff; dut->r_valid = 0;
    // the battery RAM (MAME's nvram: 16-bit words little-endian)
    for (int w = 0; w < 0x8000; w++) { dut->host_addr = w; dut->host_we = 1; dut->host_wdata = (2 * w + 1 < (int)nv.size()) ? (nv[2 * w + 1] << 8 | nv[2 * w]) : 0; tick(); }
    dut->host_we = 0; for (int i = 0; i < 4; i++) tick();
    dut->rst = 0;
    const int LEAD = 16; long got = 0, bad = 0, ninst = 0; size_t rxi = 0; int64_t maxdiff = 0;
    while (got < total) {
        dut->hold = (uint16_t)(dut->tick_cnt - dut->meg_cnt) >= LEAD;
        if (dut->bnd_take) rxi++;
        if (rxi * 20 < rxl.size()) { const uint32_t *q = (const uint32_t *)&rxl[rxi * 20];
            dut->bnd_v = 1; dut->bnd_t = q[0] | (uint64_t)q[1] << 32; dut->bnd_u = q[4] & 1; dut->bnd_s = (q[4] >> 8) & 1; }
        else dut->bnd_v = 0;
        tick();
        if (dut->illegal) { fprintf(stderr, "illegal instruction after %ld\n", ninst); return 1; }
        if (dut->tr_v) {
            if (!tr.empty() && ninst >= skip && (size_t)(ninst - skip) * 48 + 48 <= tr.size()) {
                const uint32_t *r = (const uint32_t *)&tr[(ninst - skip) * 48]; uint64_t mc = r[1] | (uint64_t)r[2] << 32;
                if (dut->tr_pc != (r[0] & 0xffffff) || dut->tr_cyc != mc) { fprintf(stderr, "instruction %ld: pc %06x cyc %llu | MAME pc %06x cyc %llu\n", ninst, dut->tr_pc, (unsigned long long)dut->tr_cyc, r[0], (unsigned long long)mc); return 1; }
            }
            ninst++;
        }
        while (!outs.empty()) { auto o = outs.front(); outs.pop_front();
            const int32_t *w = (const int32_t *)&raw[got * 8];
            if (o.first != w[0] || o.second != w[1]) { if (bad < 5) fprintf(stderr, "sample %ld: %d %d, MAME %d %d\n", got, o.first, o.second, w[0], w[1]); bad++;
                int64_t d = llabs((int64_t)o.first - w[0]); if (d > maxdiff) maxdiff = d; }
            got++;
            if ((got % 44100) == 0) fprintf(stderr, "%ld samples (%ld s), %ld differ, %ld instructions, %llu clocks\n", got, got / 44100, bad, ninst, (unsigned long long)cyc);
        }
    }
    printf("%ld samples, %ld differ%s, %ld instructions, %.0f clocks per sample; cache %u/%u\n", total, bad, bad ? "" : " (bit-exact with MAME)", ninst, cyc / (double)total, dut->wc_hits, dut->wc_misses);
    printf("LCD:\n"); for (int l = 0; l < 2; l++) { printf("  |"); for (int c = 0; c < 40; c++) { dut->disp_addr = l * 0x40 + c; dut->eval(); int ch = dut->disp_data; putchar(ch >= 32 && ch < 127 ? ch : '?'); } printf("|\n"); }
    return bad != 0;
}
