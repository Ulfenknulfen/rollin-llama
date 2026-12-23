// tb_voice: hdl/awe32/emu8k_voice.sv against emu8k_fx.c, frame by frame.
// The driver (awe_drv.c) plays a MIDI text file; its register writes go to
// both, the HDL's between frames. Compares the four voice sums every frame.
//   Vemu8k_voice awe32.raw bank.aweb midi.txt seconds
#include "Vemu8k_voice.h"
#include "verilated.h"
#include "Vemu8k_voice___024root.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <deque>
#include "awe_drv.h"   // the .c files are compiled as C++ here
#include "awe_bank.h"
#include "emu8k_fx.h"
extern int32_t emufx_sums[4];
static Vemu8k_voice *d; static uint64_t cyc;
static std::vector<uint16_t> mem(0x180000 / 2);   // PSRAM image: ROM at 0, RAM at 0x100000
static int16_t *rom; static int16_t ram[0x40000];
struct W { int port, hi, cmd; uint16_t v; };
static std::deque<W> q;
static void tick() {
    d->clk = 0; d->eval();
    // memory: ack one clock after a request, the 32-bit word at the byte address
    static int pend = 0;
    d->rd_ack = 0;
    if (pend) { uint32_t a = pend - 1; uint32_t w = mem[(a >> 1) & ~1u] | (uint32_t)mem[((a >> 1) & ~1u) + 1] << 16;
                if (a >= 0x180000) w = 0; d->rd_word = w; d->rd_ack = 1; pend = 0; }
    else if (d->rd_req) pend = d->rd_addr + 1;
    d->clk = 1; d->eval(); cyc++;
}
static void w16(void *, int port, int cmd, uint16_t v) { emufx_write(port, cmd, 0, v); q.push_back({port, 0, cmd, v}); }
static void w32(void *, int port, int cmd, uint32_t v) {
    emufx_write(port, cmd, 0, v & 0xffff); emufx_write(port, cmd, 1, v >> 16);
    q.push_back({port, 0, cmd, (uint16_t)(v & 0xffff)}); q.push_back({port, 1, cmd, (uint16_t)(v >> 16)}); }
static long frames, bad, maxc;
static void frame() {
    while (!q.empty()) { W w = q.front(); q.pop_front();
        if (getenv("VDBG") && frames >= atoi(getenv("VDBG")) && frames < atoi(getenv("VDBG")) + 3 && (w.cmd & 31) == 1) fprintf(stderr, "  wr f%ld port %d hi %d reg %d v %04x\n", frames, w.port, w.hi, w.cmd >> 5, w.v);
        d->wr_v = 1; d->wr_port = w.port; d->wr_hi = w.hi; d->wr_cmd = w.cmd; d->wr_data = w.v; tick(); d->wr_v = 0; }
    int16_t l, r; emufx_frame(&l, &r);
    d->go = 1; tick(); d->go = 0;
    uint64_t c0 = cyc;
    while (!d->done) tick();
    if (cyc - c0 > (uint64_t)maxc) maxc = cyc - c0;
    int32_t got[4] = { (int32_t)d->mix_l, (int32_t)d->mix_r, (int32_t)d->rev, (int32_t)d->cho };
    if (getenv("VDBG") && frames >= atoi(getenv("VDBG")) && frames < atoi(getenv("VDBG")) + 3) {
        auto *R = d->rootp;
        if (0) for (int c = 0; c < 32; c++) if (R->emu8k_voice__DOT__s_vol[c]) fprintf(stderr, "hdl f%ld v%d vol %04x volt %04x on %d vst %d db %d pend %d dcysusv %04x\n", frames, c, R->emu8k_voice__DOT__s_vol[c], R->emu8k_voice__DOT__s_volt[c], R->emu8k_voice__DOT__s_on[c], R->emu8k_voice__DOT__ve_st[c], R->emu8k_voice__DOT__ve_db[c], R->emu8k_voice__DOT__s_pend[c], R->emu8k_voice__DOT__s_dcysusv[c]);
        fprintf(stderr, "  f%ld v1 me st %d amp %x db %x hld %d dly %d frc %x rmp %x sus %x\n", frames, R->emu8k_voice__DOT__me_st[1], R->emu8k_voice__DOT__me_amp[1], R->emu8k_voice__DOT__me_db[1], R->emu8k_voice__DOT__me_hld[1], R->emu8k_voice__DOT__me_dly[1], R->emu8k_voice__DOT__me_frc[1], R->emu8k_voice__DOT__me_rmp[1], R->emu8k_voice__DOT__me_sus[1]);
        extern void emufx_vdump(int, uint32_t *);
        for (int c = 0; c < 32; c++) { uint32_t o[14], h[14];
            h[0]=R->emu8k_voice__DOT__s_vol[c]; h[1]=R->emu8k_voice__DOT__s_aint[c]; h[2]=R->emu8k_voice__DOT__s_afrac[c]; h[3]=R->emu8k_voice__DOT__s_lp[c]; h[4]=R->emu8k_voice__DOT__s_bp[c];
            h[5]=R->emu8k_voice__DOT__ve_st[c]; h[6]=R->emu8k_voice__DOT__ve_db[c] & 0xFFFFFF; h[7]=R->emu8k_voice__DOT__s_volt[c]; h[8]=R->emu8k_voice__DOT__s_pitch[c]; h[9]=R->emu8k_voice__DOT__s_octc[c] & 0x3FFFF;
            h[10]=R->emu8k_voice__DOT__s_ovs[c] & 0xFFFF; h[11]=R->emu8k_voice__DOT__me_db[c] & 0xFFFFFF; h[12]=(uint32_t)(R->emu8k_voice__DOT__s_l1[c] >> 16); h[13]=R->emu8k_voice__DOT__s_pend[c];
            emufx_vdump(c, o); o[6] &= 0xFFFFFF; o[9] &= 0x3FFFF; o[10] &= 0xFFFF; o[11] &= 0xFFFFFF;
            for (int k = 0; k < 14; k++) if (o[k] != h[k]) fprintf(stderr, "  f%ld v%d field %d: hdl %x c %x\n", frames, c, k, h[k], o[k]); }
    }
    if (memcmp(got, emufx_sums, sizeof got)) {
        if (bad < 20) fprintf(stderr, "frame %ld: hdl %d %d %d %d  c %d %d %d %d\n", frames, got[0], got[1], got[2], got[3],
                              emufx_sums[0], emufx_sums[1], emufx_sums[2], emufx_sums[3]);
        bad++;
    }
    frames++;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    FILE *f = fopen(argv[1], "rb"); rom = (int16_t *)malloc(1 << 20); if (fread(rom, 1, 1 << 20, f) != (1 << 20)) {} fclose(f);
    if (rom[3] == 0x314d && rom[4] == 0x474d) { memmove(rom, rom + 1, (1 << 20) - 2); rom[0x7ffff] = 0; }
    f = fopen(argv[2], "rb"); fseek(f, 0, SEEK_END); long bl = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *bank = (uint8_t *)malloc(bl); if (fread(bank, 1, bl, f) != (size_t)bl) {} fclose(f);
    const awe_bank_hdr *h = (const awe_bank_hdr *)bank;
    if (h->ram_words) memcpy(ram, bank + h->off_ram, h->ram_words * 2);
    memcpy(&mem[0], rom, 1 << 20); memcpy(&mem[0x80000], ram, sizeof ram);
    emufx_init(rom, 1 << 19, ram, 0x40000);
    d = new Vemu8k_voice; d->rst = 1; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
    awe_hw hw = { w16, w32, 0 };
    awe_init(&hw, bank);
    if (getenv("VDBG")) { frame(); auto *R = d->rootp; for (int c = 0; c < 3; c++) fprintf(stderr, "after init+1: v%d vst %d db %d amp %d pend %d on %d atk %04x\n", c, R->emu8k_voice__DOT__ve_st[c], R->emu8k_voice__DOT__ve_db[c], R->emu8k_voice__DOT__ve_amp[c], R->emu8k_voice__DOT__s_pend[c], R->emu8k_voice__DOT__s_on[c], R->emu8k_voice__DOT__s_atkhldv[c]); }
    long total = (long)(atof(argv[4]) * 44100);
    FILE *m = fopen(argv[3], "r"); char line[8192]; uint32_t ms_now = 0;
    auto run_to = [&](long at) { while (frames < at) { if ((long)(ms_now + 1) * 441 / 10 <= frames) { ms_now++; awe_tick(); } frame(); } };
    while (fgets(line, sizeof line, m)) {
        double ms; char *p = line; if (sscanf(p, "%lf", &ms) != 1) continue;
        while (*p && *p != ' ') p++;
        uint8_t b[4096]; int n = 0; unsigned x;
        while (sscanf(p, " %x", &x) == 1 && n < 4096) { b[n++] = x; while (*p == ' ') p++; while (*p && *p != ' ' && *p != '\n') p++; }
        long at = (long)(ms * 44.1); if (at > total) break;
        run_to(at);
        if (b[0] == 0xF0) awe_sysex(b, n);
        else for (int i = 0; i < n; ) { uint8_t st = b[i]; int len = ((st & 0xe0) == 0xc0 || (st & 0xf0) == 0xd0) ? 2 : 3;
            awe_midi(st, i + 1 < n ? b[i+1] : 0, (len == 3 && i + 2 < n) ? b[i+2] : 0); i += len; }
    }
    run_to(total);
    printf("%ld frames, %ld differ; frame max %ld clocks\n", frames, bad, maxc);
    return bad ? 1 : 0;
}
