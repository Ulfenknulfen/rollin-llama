// tb_voice: hdl/awe32/emu8k_voice.sv against emu8k_fx.c, frame by frame.
// The driver (awe_drv.c) plays a MIDI text file; its register writes go to
// both, the HDL's between frames. Compares the four voice sums every frame.
//   Vtb_voice_top awe32.raw bank.aweb midi.txt seconds
#include "Vtb_voice_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <deque>
#include "awe_drv.h"   // the .c files are compiled as C++ here
#include "awe_bank.h"
#include "emu8k_fx.h"
extern int32_t emufx_sums[4];
static Vtb_voice_top *d; static uint64_t cyc;
static std::vector<uint16_t> mem(0x180000 / 2);   // PSRAM image: ROM at 0, RAM at 0x100000
static int16_t *rom; static int16_t ram[0x40000];
struct W { int port, hi, cmd; uint16_t v; };
static std::deque<W> q;
static int ps_lat = 16;                            // PSRAM: clocks from burst request to the first word, then a word every 2
static void tick() {
    d->clk = 0; d->eval();
    static int bs = 0, bn = 0, bt = 0; static uint32_t ba;
    d->b_gnt = 0; d->b_valid = 0;
    if (bs == 0 && d->b_req) { bs = 1; bt = ps_lat; ba = d->b_addr; d->b_gnt = 1; bn = 0; }
    else if (bs == 1 && --bt <= 0) {
        uint32_t a = ba + bn * 4; d->b_word = a < 0x180000 ? (mem[a >> 1] | (uint32_t)mem[(a >> 1) + 1] << 16) : 0;
        d->b_valid = 1; bn++; bt = 2; if (bn == 4) bs = 0; }
    d->clk = 1; d->eval(); cyc++;
}
static void w16(void *, int port, int cmd, uint16_t v) { emufx_write(port, cmd, 0, v); q.push_back({port, 0, cmd, v}); }
static void w32(void *, int port, int cmd, uint32_t v) {
    emufx_write(port, cmd, 0, v & 0xffff); emufx_write(port, cmd, 1, v >> 16);
    q.push_back({port, 0, cmd, (uint16_t)(v & 0xffff)}); q.push_back({port, 1, cmd, (uint16_t)(v >> 16)}); }
static long frames, bad, maxc, maxi, over; static uint64_t last_end;
static void frame() {
    while (!q.empty()) { W w = q.front(); q.pop_front();
        if (getenv("VDBG") && frames >= atoi(getenv("VDBG")) && frames < atoi(getenv("VDBG")) + 3 && (w.cmd & 31) == 1) fprintf(stderr, "  wr f%ld port %d hi %d reg %d v %04x\n", frames, w.port, w.hi, w.cmd >> 5, w.v);
        d->wr_v = 1; d->wr_port = w.port; d->wr_hi = w.hi; d->wr_cmd = w.cmd; d->wr_data = w.v;
        d->clk = 0; d->eval(); while (!d->wr_rdy) { tick(); d->clk = 0; d->eval(); } tick(); d->wr_v = 0; }
    while (!d->wr_rdy) tick();
    int16_t l, r; emufx_frame(&l, &r);
    d->go = 1; tick(); d->go = 0;
    uint64_t c0 = cyc;
    while (!d->done) tick();
    if (cyc - c0 > (uint64_t)maxc) maxc = cyc - c0;
    if (frames && cyc - last_end > (uint64_t)maxi) maxi = cyc - last_end;
    if (frames && cyc - last_end > 1463) over++;
    last_end = cyc;
    int32_t got[4] = { (int32_t)d->mix_l, (int32_t)d->mix_r, (int32_t)d->rev, (int32_t)d->cho };
    if (memcmp(got, emufx_sums, sizeof got)) {
        if (bad < 20) fprintf(stderr, "frame %ld: hdl %d %d %d %d  c %d %d %d %d\n", frames, got[0], got[1], got[2], got[3],
                              emufx_sums[0], emufx_sums[1], emufx_sums[2], emufx_sums[3]);
        bad++;
    }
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
    memcpy(&mem[0], rom, 1 << 20); memcpy(&mem[0x80000], ram, sizeof ram);
    emufx_init(rom, 1 << 19, ram, 0x40000);
    d = new Vtb_voice_top; d->rst = 1; for (int i = 0; i < 4; i++) tick(); d->rst = 0; tick();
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
    printf("%ld frames, %ld differ; frame max %ld clocks, with its writes %ld (%ld over 1463); cache %u hits %u misses\n", frames, bad, maxc, maxi, over, d->hits, d->misses);
    return bad ? 1 : 0;
}
