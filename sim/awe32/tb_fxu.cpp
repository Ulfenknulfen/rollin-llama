// tb_fxu.cpp: emu8k_fxu.sv against the end of emufx_frame (reverb, chorus, EQ, level), bit-exact.
// The C model plays the song (driver awe_drv); each frame its voice sums and effect set-up go to the HDL.
#include "Vemu8k_fxu.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include "awe_drv.h"
#include "awe_bank.h"
#include "emu8k_fx.h"
extern int32_t emufx_sums[4];
extern void emufx_fxstate(uint32_t *o);
static Vemu8k_fxu *d; static uint64_t cyc;
static int16_t *rom; static int16_t ram[0x40000];
static void tick() { d->clk = 0; d->eval(); d->clk = 1; d->eval(); cyc++; }
static void w16(void *, int port, int cmd, uint16_t v) { emufx_write(port, cmd, 0, v); }
static void w32(void *, int port, int cmd, uint32_t v) { emufx_write(port, cmd, 0, v & 0xffff); emufx_write(port, cmd, 1, v >> 16); }
static long frames, bad, maxc; static uint32_t last[8] = { 99, 99, 99, 99, 99, 99, 99, 99 };
static void frame() {
    if (getenv("FXCYCLE") && frames % 22050 == 0) {          // walk all presets: reverb, EQ, chorus
        int k = frames / 22050;
        emufx_fxcfg(FX_REVERB, k % 8); emufx_fxcfg(FX_EQ_BASS, (k * 5) % 12); emufx_fxcfg(FX_EQ_TREBLE, (k * 7) % 12);
        emufx_fxcfg(FX_CHO_FB, (k * 37) & 0xFF); emufx_fxcfg(FX_CHO_DEPTH, (k * 53) & 0xFF); emufx_fxcfg(FX_CHO_DELAY, (k * 997) & 0x1FFF);
        emufx_fxcfg(FX_CHO_RIGHT, (k * 40503) & 0x1FFFFF); emufx_fxcfg(FX_CHO_LFO, k * 1234);
    }
    int16_t l, r; emufx_frame(&l, &r);
    uint32_t st[8]; emufx_fxstate(st);
    for (int k = 0; k < 8; k++) if (st[k] != last[k]) { if (getenv("CFGLOG")) fprintf(stderr, "f%ld cfg %d = %u\n", frames, k, st[k]); d->cfg_v = 1; d->cfg_what = k; d->cfg_val = st[k]; tick(); d->cfg_v = 0; last[k] = st[k]; }
    d->in_l = emufx_sums[0]; d->in_r = emufx_sums[1]; d->in_rev = emufx_sums[2]; d->in_cho = emufx_sums[3];
    d->go = 1; tick(); d->go = 0;
    uint64_t c0 = cyc; while (!d->done) tick();
    if (cyc - c0 > (uint64_t)maxc) maxc = cyc - c0;
    if ((int16_t)d->out_l != l || (int16_t)d->out_r != r) {
        if (bad < 20) fprintf(stderr, "frame %ld: hdl %d %d  c %d %d  (preset %u)\n", frames, (int16_t)d->out_l, (int16_t)d->out_r, l, r, st[0]);
        bad++;
    }
    frames++;
}
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    FILE *f = fopen(argv[1], "rb"); rom = (int16_t *)malloc(1 << 20); if (fread(rom, 1, 1 << 20, f) != (1 << 20)) {} fclose(f);
    if (rom[3] == 0x314d && rom[4] == 0x474d) { { int16_t last = rom[0x7ffff]; memmove(rom, rom + 1, (1 << 20) - 2); rom[0x7ffff] = last; }   /* as tools/awe/awe_images.py stores it */ }
    f = fopen(argv[2], "rb"); fseek(f, 0, SEEK_END); long bl = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *bank = (uint8_t *)malloc(bl); if (fread(bank, 1, bl, f) != (size_t)bl) {} fclose(f);
    const awe_bank_hdr *h = (const awe_bank_hdr *)bank;
    if (h->ram_words) memcpy(ram, bank + h->off_ram, h->ram_words * 2);
    emufx_init(rom, 1 << 19, ram, 0x40000);
    d = new Vemu8k_fxu; d->rst = 1; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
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
    printf("%ld frames, %ld differ; frame max %ld clocks\n", frames, bad, maxc);
    return bad ? 1 : 0;
}
