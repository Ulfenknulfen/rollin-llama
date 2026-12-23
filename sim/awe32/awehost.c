// SPDX-License-Identifier: GPL-2.0-or-later
// awehost: MIDI text -> awe_drv.c -> the 86Box EMU8000 model -> 44.1 kHz s16 stereo.
// The reference render of the AWE32 persona: the driver as the RP2040 runs it,
// the chip as 86Box models it (snd_emu8k.c, built here with stubs).
//   awehost awe32.raw bank.aweb midi.txt seconds out.s16 [reglog]
// midi.txt: lines "ms b0 b1 ..." (hex bytes; F0 .. F7 on one line).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include "86box/86box.h"
#include "86box/sound.h"
#include "86box/timer.h"
#include "86box/snd_emu8k.h"
#include "awe_drv.h"
#include "awe_bank.h"

int wavetable_pos_global;
static const char *rom_path;
FILE *rom_fopen(const char *fn, const char *mode) { (void)fn; return fopen(rom_path, mode); }
void fatal(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap); exit(1); }
void pclog_ex(const char *fmt, va_list ap) { (void)fmt; (void)ap; }
void pclog(const char *fmt, ...) { (void)fmt; }

void emu8k_init(emu8k_t *emu8k, uint16_t emu_addr, int onboard_ram);
void emu8k_outw(uint16_t addr, uint16_t val, void *priv);
void emu8k_update(emu8k_t *emu8k);

static emu8k_t E; static int clk; static FILE *rlog; static long nreg;
static const uint16_t PORT[4] = { 0x620, 0xA20, 0xA22, 0xE20 };
#ifdef FX
#include "emu8k_fx.h"
static int16_t *ROMW; static int16_t RAMBUF[0x40000];
static void w16(void *c, int port, int cmd, uint16_t v) {
    (void)c; emufx_write(port, cmd, 0, v); nreg++;
    if (rlog) fprintf(rlog, "%d %d %03x %04x\n", clk, port, cmd, v);
}
static void w32(void *c, int port, int cmd, uint32_t v) {
    (void)c; emufx_write(port, cmd, 0, v & 0xffff); emufx_write(port, cmd, 1, v >> 16); nreg += 2;
    if (rlog) fprintf(rlog, "%d %d %03x %08x\n", clk, port, cmd | 0x800, v);
}
#else
static void w16(void *c, int port, int cmd, uint16_t v) {
    (void)c; emu8k_outw(0xE22, cmd, &E); emu8k_outw(PORT[port], v, &E); nreg++;
    if (rlog) fprintf(rlog, "%d %d %03x %04x\n", clk, port, cmd, v);
}
static void w32(void *c, int port, int cmd, uint32_t v) {
    (void)c; emu8k_outw(0xE22, cmd, &E); emu8k_outw(PORT[port], v & 0xffff, &E); emu8k_outw(PORT[port] + 2, v >> 16, &E); nreg += 2;
    if (rlog) fprintf(rlog, "%d %d %03x %08x\n", clk, port, cmd | 0x800, v);
}
#endif

static FILE *out; static long written;
static void render(long n) {           /* n samples at 44.1 kHz */
#ifdef FX
    for (long i = 0; i < n; i++) { int16_t s[2]; emufx_frame(&s[0], &s[1]); fwrite(s, 2, 2, out); if (getenv("DBG1") && written + i >= 8840 && written + i < 8870) { extern void emufx_dbg_v0(void); emufx_dbg_v0(); } if (getenv("FXDBG") && ((written + i) % 2205) == 0) { extern void emufx_debug(void); emufx_debug(); } }
    written += n; return;
#endif
    while (n > 0) {
        int k = n > 512 ? 512 : (int)n; if (getenv("DBG") && k > 64) k = 64;
        if (getenv("DBG1") && written >= 8840 && written < 8870) { extern void dbg_v0(emu8k_t*, long); k = 1; }
        clk = E.pos + k; emu8k_update(&E);
        for (int i = 0; i < E.pos * 2; i++) {
            int v = E.buffer[i]; if (v > 32767) v = 32767; if (v < -32768) v = -32768;
            int16_t s = (int16_t)v; fwrite(&s, 2, 1, out);
        }
        if (getenv("DBG1") && written >= 8840 && written < 8870) { extern void dbg_v0(emu8k_t*, long); dbg_v0(&E, written); }
        { extern void dbg_voices(emu8k_t*); static int once; if (getenv("DBG") && written < 1500) dbg_voices(&E); (void)once; }
        written += E.pos;
        E.pos = 0; clk = 0; memset(E.buffer, 0, sizeof E.buffer);
        memset(E.chorus_in_buffer, 0, sizeof E.chorus_in_buffer); memset(E.reverb_in_buffer, 0, sizeof E.reverb_in_buffer);
        n -= k;
    }
}

int main(int argc, char **argv) {
    if (argc < 6) { fprintf(stderr, "usage: awehost awe32.raw bank.aweb midi.txt seconds out.s16 [reglog]\n"); return 2; }
    rom_path = argv[1];
    FILE *f = fopen(argv[2], "rb"); fseek(f, 0, SEEK_END); long bl = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *bank = malloc(bl); fread(bank, 1, bl, f); fclose(f);
    const awe_bank_hdr *h = (const void *)bank;
    if (argc > 6) rlog = fopen(argv[6], "w");
#ifdef FX
    { FILE *r = fopen(rom_path, "rb"); ROMW = malloc(1 << 20); size_t n = fread(ROMW, 1, 1 << 20, r); fclose(r); (void)n;
      /* an AWE-DUMP image starts one word early (86Box shifts it the same way) */
      if (ROMW[3] == 0x314d && ROMW[4] == 0x474d) { memmove(ROMW, ROMW + 1, (1 << 20) - 2); ROMW[0x7ffff] = 0; }
      if (h->ram_words) memcpy(RAMBUF, bank + h->off_ram, h->ram_words * 2);
      emufx_init(ROMW, 1 << 19, RAMBUF, 0x40000); }
#else
    E.clock = &clk;
    emu8k_init(&E, 0x620, 512);
    if (h->ram_words) memcpy(E.ram, bank + h->off_ram, h->ram_words * 2);
#endif
    awe_hw hw = { w16, w32, 0 };
#ifndef FX
    { extern int dbgf; extern void *dbgv; dbgf = getenv("DBGF") != 0; dbgv = &E.voice[0]; }
#endif
    if (awe_init(&hw, bank)) { fprintf(stderr, "not an AWEB bank\n"); return 1; }
    fprintf(stderr, "init: %ld register writes\n", nreg);
    out = fopen(argv[5], "wb");
    double secs = atof(argv[4]); long total = (long)(secs * 44100);
    FILE *m = fopen(argv[3], "r"); char line[8192]; long t_ms_done = 0; uint32_t ms_now = 0;
    long events = 0;
    while (fgets(line, sizeof line, m)) {
        double ms; char *p = line; if (sscanf(p, "%lf", &ms) != 1) continue;
        while (*p && *p != ' ') p++;
        uint8_t b[4096]; int n = 0; unsigned x;
        while (sscanf(p, " %x", &x) == 1 && n < 4096) { b[n++] = x; while (*p == ' ') p++; while (*p && *p != ' ' && *p != '\n') p++; }
        long at = (long)(ms * 44.1);
        if (at > total) break;
        while ((long)(ms_now + 1) * 441 / 10 <= at) { render((long)(ms_now + 1) * 441 / 10 - written); ms_now++; awe_tick(); }
        if (at > written) render(at - written);
        if (b[0] == 0xF0) awe_sysex(b, n);
        else { for (int i = 0; i < n; ) { uint8_t st = b[i]; int len = ((st & 0xe0) == 0xc0) ? 2 : 3; awe_midi(st, i + 1 < n ? b[i+1] : 0, i + 2 < n && len == 3 ? b[i+2] : 0); i += len; } }
        events++;
    }
    while (written < total) { long nx = (long)(ms_now + 1) * 441 / 10; if (nx > total) nx = total; render(nx - written); ms_now++; awe_tick(); }
    fclose(out);
    fprintf(stderr, "%ld events, %ld samples, %ld register writes\n", events, written, nreg);
    (void)t_ms_done;
    return 0;
}
