// tb_awm.cpp: hdl/mu50/swp00_awm.sv against the reference model's AWM2 buses,
// driven by a MAME write log (ref/mu50, RL_SWPLOG).
//   tb_awm <waves 4 MB> <swp.log> [samples]
#include "Vawm_top.h"
#include "Vawm_top___024root.h"
#include "verilated.h"
#include "swp00_model.h"
#include <vector>
#include <cstring>
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vawm_top *dut; static std::vector<u8> rom; static uint64_t cyc; static int lat, bphase, bw; static uint32_t baddr; static const int BLAT = 16;
static void tick() {
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    // burst memory: a line BLAT clocks after the request, a word every 2 clocks
    dut->b_gnt = 0; dut->b_valid = 0;
    if (bphase == 0 && dut->b_req) { bphase = 1; lat = BLAT; baddr = dut->b_addr; }
    else if (bphase == 1) { if (--lat == 0) { dut->b_gnt = 1; bphase = 2; bw = 0; lat = 2; } }
    else if (bphase == 2) { if (--lat == 0) { uint32_t a = (baddr + 4 * bw) & 0x3fffff; dut->b_valid = 1; dut->b_word = rom[a] | rom[a+1] << 8 | rom[a+2] << 16 | (uint32_t)rom[a+3] << 24; lat = 2; if (++bw == 4) bphase = 0; } }
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    rom = slurp(argv[1]); auto log = slurp(argv[2]);
    size_t nw = log.size() / 7, li = 0;
    long total = argc > 3 ? atol(argv[3]) : 0;
    if (!total) { const u8 *q = &log[(nw - 1) * 7]; total = q[0] | q[1] << 8 | q[2] << 16 | (long)q[3] << 24; }
    auto *ref = new swp00_device(rom.data(), (u32)rom.size());
    dut = new Vawm_top; dut->rst = 1; dut->go = 0; dut->wr_v = 0; for (int i = 0; i < 4; i++) tick(); dut->rst = 0; tick(); while (dut->busy) tick();
    long bad = 0, over1k = 0, over = 0; uint64_t busy_max = 0, busy_sum = 0;
    for (long n = 0; n < total; n++) {
        while (li < nw) { const u8 *q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > (u32)n) break;
            u16 a = q[4] | q[5] << 8; ref->write(a, q[6]);
            dut->wr_v = 1; dut->wr_addr = a; dut->wr_data = q[6]; tick(); dut->wr_v = 0; tick(); while (dut->busy) tick(); li++; }
        s32 l, r; ref->sample(l, r);
        dut->go = 1; dut->sample_counter = (u32)n; tick(); dut->go = 0;
        uint64_t c0 = cyc; while (!dut->done) tick(); uint64_t dc = cyc - c0; if (dc > busy_max) busy_max = dc; busy_sum += dc; if (dc > 1000) over1k++; if (dc > 1463) { over++; if (over < 60) fprintf(stderr, "frame %ld: %llu clocks\n", n, (unsigned long long)dc); }
        s32 got[7] = { (s32)dut->o_dry_l, (s32)dut->o_dry_r, (s32)dut->o_rev, (s32)dut->o_cho_l, (s32)dut->o_cho_r, (s32)dut->o_var_l, (s32)dut->o_var_r };
        // done pulses as the last product lands: the sums are complete one clock later
        tick(); got[0] = dut->o_dry_l; got[1] = dut->o_dry_r; got[2] = dut->o_rev; got[3] = dut->o_cho_l; got[4] = dut->o_cho_r; got[5] = dut->o_var_l; got[6] = dut->o_var_r;
        if (memcmp(got, ref->rl_bus, sizeof got)) {
            if (bad == 0) { auto *rp = dut->rootp;
                for (int c = 0; c < 32; c++) { if (!ref->rl_dbg_active(c)) continue;
                    fprintf(stderr, "ch %d ref: %s\n", c, ref->rl_dbg(c).c_str());
                    fprintf(stderr, "ch %d hdl: pos %d dec %d fmt %02x pitch %04x addr %06x loop %04x env %d mode %d k %04x b %d l %d done %d\n", c,
                        (int)rp->awm_top__DOT__u_awm__DOT__s_pos[c], (int)rp->awm_top__DOT__u_awm__DOT__s_pos_dec[c], rp->awm_top__DOT__u_awm__DOT__s_format[c], rp->awm_top__DOT__u_awm__DOT__s_pitch[c],
                        rp->awm_top__DOT__u_awm__DOT__s_address[c], rp->awm_top__DOT__u_awm__DOT__s_loop[c], (int)(int16_t)rp->awm_top__DOT__u_awm__DOT__e_level[c], rp->awm_top__DOT__u_awm__DOT__e_mode[c],
                        rp->awm_top__DOT__u_awm__DOT__f_k[c], (int)rp->awm_top__DOT__u_awm__DOT__f_b[c], (int)rp->awm_top__DOT__u_awm__DOT__f_l[c], rp->awm_top__DOT__u_awm__DOT__s_done[c]); } }
            if (bad < 5) { fprintf(stderr, "sample %ld:", n); for (int k = 0; k < 7; k++) fprintf(stderr, " %d/%d", got[k], ref->rl_bus[k]); fprintf(stderr, "\n"); }
            bad++;
        }
        if ((n & 0x3ffff) == 0 && n) fprintf(stderr, "%ld samples, %ld differ\n", n, bad);
    }
    printf("%ld samples, %zu writes, %ld differ%s; frame %.0f clocks average, %llu max; cache %u hits %u misses\n", total, li, bad, bad ? "" : " (bit-exact)",
           busy_sum / (double)total, (unsigned long long)busy_max, dut->hits, dut->misses);
    printf("frames over 1000 clocks: %ld, over 1463: %ld\n", over1k, over);
    return bad != 0;
}
