// tb_awm.cpp: hdl/mu50/swp00_awm.sv against the reference model's AWM2 buses,
// driven by a MAME write log (ref/mu50, RL_SWPLOG).
//   tb_awm <waves 4 MB> <swp.log> [samples]
#include "Vswp00_awm.h"
#include "Vswp00_awm___024root.h"
#include "verilated.h"
#include "swp00_model.h"
#include <vector>
#include <cstring>
#include <cstdlib>
static std::vector<u8> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<u8> d; u8 b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vswp00_awm *dut; static std::vector<u8> rom; static uint64_t cyc; static int lat;
static void tick() {
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    // byte memory: ack 1..4 clocks after the request (varying, as a cache would)
    dut->rd_ack = 0;
    if (dut->rd_req) { if (lat == 0) lat = 1 + (cyc % 4); else if (--lat == 0) { dut->rd_ack = 1; dut->rd_byte = rom[dut->rd_byte_addr & 0x3fffff]; } }
    else lat = 0;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    rom = slurp(argv[1]); auto log = slurp(argv[2]);
    size_t nw = log.size() / 7, li = 0;
    long total = argc > 3 ? atol(argv[3]) : 0;
    if (!total) { const u8 *q = &log[(nw - 1) * 7]; total = q[0] | q[1] << 8 | q[2] << 16 | (long)q[3] << 24; }
    auto *ref = new swp00_device(rom.data(), (u32)rom.size());
    dut = new Vswp00_awm; dut->rst = 1; dut->go = 0; dut->wr_v = 0; for (int i = 0; i < 4; i++) tick(); dut->rst = 0; tick();
    long bad = 0; uint64_t busy_max = 0, busy_sum = 0;
    for (long n = 0; n < total; n++) {
        while (li < nw) { const u8 *q = &log[li * 7]; u32 at = q[0] | q[1] << 8 | q[2] << 16 | (u32)q[3] << 24; if (at > (u32)n) break;
            u16 a = q[4] | q[5] << 8; ref->write(a, q[6]);
            dut->wr_v = 1; dut->wr_addr = a; dut->wr_data = q[6]; tick(); dut->wr_v = 0; li++; }
        s32 l, r; ref->sample(l, r);
        dut->go = 1; dut->sample_counter = (u32)n; tick(); dut->go = 0;
        uint64_t c0 = cyc; while (!dut->done) tick(); uint64_t dc = cyc - c0; if (dc > busy_max) busy_max = dc; busy_sum += dc;
        s32 got[7] = { (s32)dut->o_dry_l, (s32)dut->o_dry_r, (s32)dut->o_rev, (s32)dut->o_cho_l, (s32)dut->o_cho_r, (s32)dut->o_var_l, (s32)dut->o_var_r };
        // done pulses as the last product lands: the sums are complete one clock later
        tick(); got[0] = dut->o_dry_l; got[1] = dut->o_dry_r; got[2] = dut->o_rev; got[3] = dut->o_cho_l; got[4] = dut->o_cho_r; got[5] = dut->o_var_l; got[6] = dut->o_var_r;
        if (memcmp(got, ref->rl_bus, sizeof got)) {
            if (bad == 0) { auto *rp = dut->rootp;
                for (int c = 0; c < 32; c++) { if (!ref->rl_dbg_active(c)) continue;
                    fprintf(stderr, "ch %d ref: %s\n", c, ref->rl_dbg(c).c_str());
                    fprintf(stderr, "ch %d hdl: pos %d dec %d fmt %02x pitch %04x addr %06x loop %04x env %d mode %d k %04x b %d l %d done %d\n", c,
                        (int)rp->swp00_awm__DOT__s_pos[c], (int)rp->swp00_awm__DOT__s_pos_dec[c], rp->swp00_awm__DOT__s_format[c], rp->swp00_awm__DOT__s_pitch[c],
                        rp->swp00_awm__DOT__s_address[c], rp->swp00_awm__DOT__s_loop[c], (int)(int16_t)rp->swp00_awm__DOT__e_level[c], rp->swp00_awm__DOT__e_mode[c],
                        rp->swp00_awm__DOT__f_k[c], (int)rp->swp00_awm__DOT__f_b[c], (int)rp->swp00_awm__DOT__f_l[c], rp->swp00_awm__DOT__s_done[c]); } }
            if (bad < 5) { fprintf(stderr, "sample %ld:", n); for (int k = 0; k < 7; k++) fprintf(stderr, " %d/%d", got[k], ref->rl_bus[k]); fprintf(stderr, "\n"); }
            bad++;
        }
        if ((n & 0x3ffff) == 0 && n) fprintf(stderr, "%ld samples, %ld differ\n", n, bad);
    }
    printf("%ld samples, %zu writes, %ld differ%s; frame %.0f clocks average, %llu max\n", total, li, bad, bad ? "" : " (bit-exact)",
           busy_sum / (double)total, (unsigned long long)busy_max);
    return bad != 0;
}
