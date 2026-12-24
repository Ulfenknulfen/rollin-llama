// tb_card: hdl/awe32/awe32_card.sv (voices, wave cache, effects, write queue, push
// windows) against emu8k_fx.c, sample by sample. The driver's writes go in as
// boot-link window writes; the sample RAM is pushed through the link, the ROM
// preloaded into the modelled PSRAM. One frame is let through at a time.
//   Vawe32_card awe32.raw bank.aweb midi.txt seconds
#include "Vawe32_card.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <deque>
#include "awe_drv.h"
#include "awe_bank.h"
#include "emu8k_fx.h"
#include "awe_fxdec.h"
extern void emufx_fxstate(uint32_t *o);
static Vawe32_card *d; static uint64_t cyc;
static std::vector<uint16_t> mem(0x0C0000);          // halfwords
static int16_t *rom; static int16_t ram[0x40000];
static std::deque<int16_t> exp_l, exp_r;
static long outs, bad;
static int ps_lat = 16;
static void tick() {
    d->clk = 0; d->eval();
    // bridge, CPU port: a write lands two clocks after the request
    static int ws = 0;
    if (ws == 0 && d->br_wreq) ws = 1; else if (ws == 1) ws = 2;
    else if (ws == 2) { mem[d->br_addr % mem.size()] = d->br_wdata; d->br_wflag = 1; ws = 3; }
    else if (ws == 3 && !d->br_wreq) { d->br_wflag = 0; ws = 0; }
    // bridge, burst port: 4 words
    static int bs = 0, bn = 0, bt = 0; static uint32_t ba;
    d->gsb_gnt = 0; d->gsb_rvalid = 0;
    if (bs == 0 && d->gsb_req) { bs = 1; bt = ps_lat; ba = d->gsb_addr; d->gsb_gnt = 1; bn = 0; }
    else if (bs == 1 && --bt <= 0) {
        uint32_t a = ba + bn * 2; d->gsb_word = a + 1 < mem.size() ? (mem[a] | (uint32_t)mem[a + 1] << 16) : 0;
        d->gsb_rvalid = 1; bn++; bt = 2; if (bn == 4) bs = 0; }
    d->clk = 1; d->eval(); cyc++;
    if (d->aud_v) {
        if (exp_l.empty()) { fprintf(stderr, "extra output at %ld\n", outs); bad++; }
        else {
            int16_t l = exp_l.front(), r = exp_r.front(); exp_l.pop_front(); exp_r.pop_front();
            if ((int16_t)d->aud_l != l || (int16_t)d->aud_r != r) {
                if (bad < 20) fprintf(stderr, "frame %ld: card %d %d  c %d %d\n", outs, (int16_t)d->aud_l, (int16_t)d->aud_r, l, r);
                bad++;
            }
        }
        outs++;
    }
}
static void push(uint32_t a, uint16_t v) {                 // one halfword over the boot link
    d->bl_hi_req = 1; d->bl_hi_addr = a; d->bl_hi_wdata = v;
    do tick(); while (!d->bl_hi_ack);
    d->bl_hi_req = 0; tick();
}
static void w16(void *, int port, int cmd, uint16_t v) {
    emufx_write(port, cmd, 0, v); awe_fxdec_write(port, cmd, 0, v);
    push(0x700000, (port << 9) | cmd); push(0x700001, v);
}
static void w32(void *, int port, int cmd, uint32_t v) {
    emufx_write(port, cmd, 0, v & 0xffff); emufx_write(port, cmd, 1, v >> 16);
    awe_fxdec_write(port, cmd, 0, v & 0xffff); awe_fxdec_write(port, cmd, 1, v >> 16);
    push(0x700000, (port << 9) | cmd); push(0x700001, v & 0xffff);
    push(0x700000, (port << 9) | 0x100 | cmd); push(0x700001, v >> 16);
}
static long frames; static uint32_t lastfx[8] = { 99, 99, 99, 99, 99, 99, 99, 99 };
static uint64_t maxf;
static void frame() {
    uint32_t st[8]; awe_fxdec_state(st);   // what the firmware sends (fw core/awe_fxdec.c)
    for (int k = 0; k < 8; k++) if (st[k] != lastfx[k]) { push(0x710000 + 2 * k, st[k] & 0xffff); push(0x710001 + 2 * k, st[k] >> 16); lastfx[k] = st[k]; }
    int16_t l, r; emufx_frame(&l, &r); exp_l.push_back(l); exp_r.push_back(r);
    d->aud_hold = 0;
    uint64_t c0 = cyc;
    do tick(); while (!d->frame_start);
    d->aud_hold = 1;
    if (cyc - c0 > maxf) maxf = cyc - c0;
    frames++;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (getenv("PSLAT")) ps_lat = atoi(getenv("PSLAT"));
    FILE *f = fopen(argv[1], "rb"); rom = (int16_t *)malloc(1 << 20); if (fread(rom, 1, 1 << 20, f) != (1 << 20)) {} fclose(f);
    if (rom[3] == 0x314d && rom[4] == 0x474d) { { int16_t last = rom[0x7ffff]; memmove(rom, rom + 1, (1 << 20) - 2); rom[0x7ffff] = last; }   /* as tools/awe/awe_images.py stores it */ }
    f = fopen(argv[2], "rb"); fseek(f, 0, SEEK_END); long bl = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *bank = (uint8_t *)malloc(bl); if (fread(bank, 1, bl, f) != (size_t)bl) {} fclose(f);
    const awe_bank_hdr *h = (const awe_bank_hdr *)bank;
    if (h->ram_words) memcpy(ram, bank + h->off_ram, h->ram_words * 2);
    memcpy(&mem[0], rom, 1 << 20);
    emufx_init(rom, 1 << 19, ram, 0x40000);
    d = new Vawe32_card; d->aud_hold = 1; d->rst = 1; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
    for (uint32_t i = 0; i < h->ram_words; i++) push(0x080000 + i, ram[i]);   // the bank's samples over the link
    d->boot_done = 1; tick(); tick();
    awe_fxdec_init();
    awe_hw hw = { w16, w32, 0 };
    awe_init(&hw, bank);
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
    for (int i = 0; i < 4000; i++) tick();                 // the last frame through the effects
    printf("%ld frames, %ld out, %ld differ, %zu missing; card max frame %u clocks, queue max %u, drops %u, writes %u, cache %u/%u\n",
           frames, outs, bad, exp_l.size(), (unsigned)d->frame_clks, (unsigned)d->wq_max, (unsigned)d->wq_drops, (unsigned)d->reg_writes, d->wc_hits, d->wc_misses);
    return (bad || exp_l.size()) ? 1 : 0;
}
