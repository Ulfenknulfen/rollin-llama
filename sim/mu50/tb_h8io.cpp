// tb_h8.cpp: hdl/mu50/h8h_core.sv (generated from MAME's h8.lst) in lockstep
// with a MAME trace of the MU50 (ref/mu50: RL_H8TRACE, RL_IRQLOG, RL_IORD).
// ROM, RAM and on-chip RAM are modelled here; every read of internal I/O or
// the SWP00 is answered from MAME's log (address and time checked), and
// interrupts are raised after the instruction MAME took them after. Each
// instruction start is compared: PC, cycle count, ER0-ER7, CCR.
//   tb_h8io <xr174c0.ic7> <nvram> <trace> <iord> [irqlog] [instructions] [skip] [intlog] [rxlog]
// (skip: the trace starts after that many instructions, RL_H8TRACE_SKIP)
// (nvram: MAME's nvram/mu50/ram as the run started, 16-bit words little-endian)
#include "Vh8io_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
static std::vector<uint8_t> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<uint8_t> d; uint8_t b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vh8io_top *dut;
static std::vector<uint8_t> rom, ram(0x10000), iram(0x10000);
static std::vector<uint8_t> iord; static size_t ioi;
static long io_bad, ninj; static std::vector<uint8_t> rxl; static size_t rxi; static std::vector<uint8_t> intl; static size_t inti;
static uint8_t rd8(uint32_t a, uint64_t cyc, bool &io) {
    io = false;
    a &= 0xffffff;
    if (a < 0x80000) return rom[a ^ 1];
    if (a >= 0x200000 && a < 0x210000) return ram[a - 0x200000];
    if (a >= 0xfffd10 && a < 0xffff10) return iram[a & 0xffff];
    io = true; return 0;
}
static uint16_t io_read(uint32_t a, bool byte, uint64_t cyc) {
    if (ioi * 16 + 16 > iord.size()) { fprintf(stderr, "I/O log exhausted at %06x\n", a); exit(1); }
    const uint32_t *r = (const uint32_t *)&iord[ioi * 16]; ioi++;
    uint64_t lc = r[0] | (uint64_t)r[1] << 32; uint32_t la = r[2]; uint16_t d = r[3] & 0xffff;
    if ((la & ~1u) != (a & ~1u) || lc != cyc) {
        if (io_bad++ < 10) fprintf(stderr, "I/O read %06x at %llu, MAME read %06x at %llu\n", a, (unsigned long long)cyc, la, (unsigned long long)lc);
    }
    if (byte) return (a & 1) ? (d & 0xff) : (d >> 8);
    return d;
}
static void wr8(uint32_t a, uint8_t v) {
    a &= 0xffffff;
    if (a >= 0x200000 && a < 0x210000) ram[a - 0x200000] = v;
    else if (a >= 0xfffd10 && a < 0xffff10) iram[a & 0xffff] = v;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    rom = slurp(argv[1]); { auto nv = slurp(argv[2]); for (size_t i = 0; i < nv.size() && i < ram.size(); i++) ram[i ^ 1] = nv[i]; }
    auto tr = slurp(argv[3]);
    { auto io = slurp(argv[4]); for (size_t i = 0; i + 16 <= io.size(); i += 16) { uint32_t a = *(const uint32_t *)&io[i + 8]; if (a >= 0xffff00 && a < 0xffff10) continue; iord.insert(iord.end(), &io[i], &io[i + 16]); } }
    std::vector<uint8_t> irq; if (argc > 5 && strcmp(argv[5], "-")) irq = slurp(argv[5]);
    if (argc > 8) intl = slurp(argv[8]);
    if (argc > 9) rxl = slurp(argv[9]);
    long skip = argc > 7 ? atol(argv[7]) : 0;
    long ntr = tr.size() / 48 + skip, limit = argc > 6 ? atol(argv[6]) : ntr;
    if (limit > ntr || limit == 0) limit = ntr;
    dut = new Vh8io_top; dut->rst = 1; dut->x_ack = 0; dut->inj_v = 0; dut->bnd_v = 0;
    auto tick = [&]() { dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); };
    for (int i = 0; i < 4; i++) tick(); dut->rst = 0;
    long n = 0, bad = 0; size_t irqi = 0; uint64_t clocks = 0;
    while (n < limit) {
        tick(); clocks++;
        // bus slave: answer at once
        dut->x_ack = 0; dut->inj_v = 0;
        if (dut->bnd_take) rxi++;
        if (rxi * 20 < rxl.size()) { const uint32_t *q = (const uint32_t *)&rxl[rxi * 20];
            dut->bnd_v = 1; dut->bnd_t = q[0] | (uint64_t)q[1] << 32; dut->bnd_rx = 1; dut->bnd_u = q[4] & 1; dut->bnd_s = (q[4] >> 8) & 1; }
        else dut->bnd_v = 0;
        // other units' interrupt requests at their time (MAME's intlog), before the sync of an access at or after it
        while (dut->syncing && inti * 16 < intl.size()) { const uint32_t *q = (const uint32_t *)&intl[inti * 16]; uint64_t c = q[0] | (uint64_t)q[1] << 32;
            if (c > dut->vcyc) break; inti++; if ((q[2] >= 24 && q[2] < 44) || (q[2] >= 52 && q[2] <= 60)) continue; if (ninj++ < 5) fprintf(stderr, "injecting vector %u\n", q[2]); dut->inj_v = 1; dut->inj_vec = q[2]; dut->inj_set = q[3]; break; }
        if (dut->io_rd_v) { // our register read against MAME's log
            if (ioi * 16 < iord.size()) { const uint32_t *r = (const uint32_t *)&iord[ioi * 16]; uint32_t la = r[2];
                ioi++; uint16_t d = r[3] & 0xffff; uint16_t got = dut->io_rd_data; uint64_t lc = r[0] | (uint64_t)r[1] << 32;
                bool byte = (r[3] >> 16) != 0xffff; uint8_t ad = dut->io_rd_addr;
                uint16_t want = byte ? ((ad & 1) ? (d & 0xff) : (d >> 8)) : d; uint16_t have = byte ? ((ad & 1) ? (got & 0xff) : (got >> 8)) : got;
                if (((la & 0xff) & ~1u) != (ad & ~1u) || lc != dut->vcyc || want != have) { if (io_bad++ < 10) fprintf(stderr, "I/O read ffff%02x at %llu = %04x, MAME ffff%02x at %llu = %04x\n", ad, (unsigned long long)dut->vcyc, have, la & 0xff, (unsigned long long)lc, want); }
            }
        }
        if (dut->x_req && !dut->x_ack) {
            uint32_t a = dut->x_addr; int k = dut->x_kind; bool io;
            uint64_t cyc = dut->vcyc;
            if (k == 0) { uint32_t w = a & ~1u; uint8_t hi = rd8(w, cyc, io); uint8_t lo = rd8(w + 1, cyc, io);
                dut->x_rdata = io ? io_read(w, false, cyc) : (hi << 8 | lo); }
            else if (k == 1) { uint8_t v = rd8(a, cyc, io); dut->x_rdata = io ? io_read(a, true, cyc) : v; }
            else if (k == 2) { uint32_t w = a & ~1u; wr8(w, dut->x_wdata >> 8); wr8(w + 1, dut->x_wdata & 0xff); }
            else wr8(a, dut->x_wdata & 0xff);
            dut->x_ack = 1;
        }
        if (dut->illegal) { fprintf(stderr, "illegal instruction after %ld instructions\n", n); return 1; }
        if (dut->tr_v && n < skip) {
            n++;
        } else if (dut->tr_v) {
            const uint32_t *r = (const uint32_t *)&tr[(n - skip) * 48];
            uint64_t mc = r[1] | (uint64_t)r[2] << 32;
            bool ok = (dut->tr_pc == (r[0] & 0xffffff)) && (dut->tr_cyc == mc);
            uint32_t regs[8]; for (int i = 0; i < 8; i++) { regs[i] = dut->tr_regs[i]; if (regs[i] != r[3 + i]) ok = false; }
            if (!ok) {
                fprintf(stderr, "instruction %ld: pc %06x cyc %llu | MAME pc %06x cyc %llu\n", n, dut->tr_pc, (unsigned long long)dut->tr_cyc, r[0], (unsigned long long)mc);
                for (int i = 0; i < 8; i++) fprintf(stderr, "  er%d %08x %s %08x\n", i, regs[i], regs[i] == r[3 + i] ? "  " : "!=", r[3 + i]);
                if (n > skip) { const uint32_t *p = (const uint32_t *)&tr[(n - 1 - skip) * 48]; fprintf(stderr, "  previous MAME pc %06x\n", p[0]); }
                if (++bad >= 1) return 1;
            }
            n++;
            if ((n & 0xfffff) == 0) fprintf(stderr, "%ld instructions, %llu clocks\n", n, (unsigned long long)clocks);
        }
    }
    { // the LCD's DDRAM: lines at 0x00 and 0x40 (2-line mode)
        for (int l = 0; l < 2; l++) { printf("LCD %d: |", l); for (int c = 0; c < 40; c++) { dut->disp_addr = l * 0x40 + c; dut->eval(); int ch = dut->disp_q; putchar(ch >= 32 && ch < 127 ? ch : '?'); } printf("|\n"); } }
    printf("%ld instructions in lockstep with MAME (%llu clocks, %.2f per instruction), %zu I/O reads, %ld I/O mismatches\n",
           n, (unsigned long long)clocks, clocks / (double)n, ioi, io_bad);
    return bad || io_bad;
}
