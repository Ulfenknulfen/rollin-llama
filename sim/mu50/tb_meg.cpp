// tb_meg.cpp: hdl/mu50/swp00_meg.sv against the reference model: the model's
// AWM2 buses go in, the module's output must equal the model's, sample by
// sample. The delay memory answers like the PSRAM would: one access at a
// time, PS_CLKS clocks each, reads in order.
//   tb_meg <waves 4 MB> <swp.log> [samples]
#include "Vswp00_meg.h"
#include "verilated.h"
#include "swp00_model.h"
#include <vector>
#include <deque>
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vswp00_meg *dut; static uint64_t cyc;
static std::vector<int32_t> mem[3] = { std::vector<int32_t>(0x20000), std::vector<int32_t>(0x8000), std::vector<int32_t>(0x20000) };
static const uint32_t mask[3] = { 0x1ffff, 0x7fff, 0x1ffff };
static int busy_left; static std::deque<std::pair<uint64_t, int32_t>> rq;   // read results: (ready at cycle, data)
static const int PS_CLKS = 14;
static uint64_t accesses;
static void tick() {
    // memory side, sampled before the edge
    dut->m_ready = (busy_left == 0);
    bool take = dut->m_valid && dut->m_ready;
    unsigned we = dut->m_we, bf = dut->m_buf, ad = dut->m_addr; int32_t wd = dut->m_wdata;
    bool rtake = dut->r_valid && dut->r_ready;
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    if (rtake) rq.pop_front();
    if (take) {
        accesses++;
        busy_left = PS_CLKS;
        if (we) mem[bf][ad & mask[bf]] = wd; else rq.push_back({cyc + PS_CLKS, mem[bf][ad & mask[bf]]});
    }
    if (busy_left) busy_left--;
    dut->r_valid = !rq.empty() && rq.front().first <= cyc;
    if (dut->r_valid) dut->r_data = rq.front().second;
    dut->eval();
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    auto rom = slurp(argv[1]); auto log = slurp(argv[2]);
    size_t nw = log.size() / 7, li = 0;
    long total = argc > 3 ? atol(argv[3]) : 0;
    if (!total) { const u8 *q = &log[(nw - 1) * 7]; total = q[0] | q[1] << 8 | q[2] << 16 | (long)q[3] << 24; }
    auto *ref = new swp00_device(rom.data(), (u32)rom.size());
    dut = new Vswp00_meg; dut->rst = 1; dut->go = 0; dut->wr_v = 0; dut->r_valid = 0;
    for (int i = 0; i < 4; i++) tick(); dut->rst = 0; tick();
    long bad = 0; uint64_t fmax = 0, fsum = 0;
    for (long n = 0; n < total; n++) {
        while (li < nw) { const u8 *q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > (u32)n) break;
            u16 a = q[4] | q[5] << 8; ref->write(a, q[6]);
            if (a == 4 || (a >= 0x180 && a <= 0x37f)) { dut->wr_v = 1; dut->wr_addr = a; dut->wr_data = q[6]; tick(); dut->wr_v = 0; }
            li++; }
        s32 l, r; ref->sample(l, r);
        dut->i_dry_l = ref->rl_bus[0]; dut->i_dry_r = ref->rl_bus[1]; dut->i_rev = ref->rl_bus[2]; dut->i_cho_l = ref->rl_bus[3];
        dut->i_cho_r = ref->rl_bus[4]; dut->i_var_l = ref->rl_bus[5]; dut->i_var_r = ref->rl_bus[6];
        dut->go = 1; tick(); dut->go = 0;
        while (!dut->done) tick();
        uint64_t fc = dut->frame_clks; fsum += fc; if (fc > fmax) fmax = fc;
        int32_t gl = ((int32_t)dut->out_l << 14) >> 14, gr = ((int32_t)dut->out_r << 14) >> 14;
        if (gl != l || gr != r) { if (bad < 5) fprintf(stderr, "sample %ld: %d %d vs %d %d\n", n, gl, gr, l, r); bad++; }
        if ((n & 0x3ffff) == 0 && n) fprintf(stderr, "%ld samples, %ld differ\n", n, bad);
    }
    printf("%ld samples, %ld differ%s; frame %.0f clocks average, %llu max; %.1f memory accesses per sample\n", total, bad, bad ? "" : " (bit-exact)",
           fsum / (double)total, (unsigned long long)fmax, accesses / (double)total);
    return bad != 0;
}
