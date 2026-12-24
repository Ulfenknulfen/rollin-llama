// SPDX-License-Identifier: GPL-2.0-or-later
// awe_ctl.c: see awe_ctl.h.
#include "awe_ctl.h"
#include "awe_drv.h"
#include "awe_bank.h"
#include "awe_fxdec.h"
#include "bulk_push.h"
#include "rl_hal.h"
#include <string.h>

// ---- register writes: collected, then one link frame per MIDI event --------
#define QN 256                                  // writes per frame
static uint8_t q[QN * 4];
static int qn;
static uint32_t fx_sent[AWE_FX_N];
static uint32_t n_writes, n_frames;

static void flush(void)
{
    if (qn) { bulk_write(AWE_REG_HW, q, (uint32_t)qn * 4); qn = 0; n_frames++; }
    uint32_t st[AWE_FX_N];
    awe_fxdec_state(st);
    for (int k = 0; k < AWE_FX_N; k++)
        if (st[k] != fx_sent[k]) {
            uint8_t b[4] = { (uint8_t)st[k], (uint8_t)(st[k] >> 8), (uint8_t)(st[k] >> 16), (uint8_t)(st[k] >> 24) };
            bulk_write(AWE_FX_HW + 2u * (uint32_t)k, b, 4);
            fx_sent[k] = st[k];
        }
}

static void put(int port, int hi, int cmd, uint16_t v)
{
    awe_fxdec_write(port, cmd, hi, v);
    uint16_t h = (uint16_t)((port << 9) | (hi << 8) | (cmd & 0xFF));
    uint8_t *p = q + qn * 4;
    p[0] = (uint8_t)h; p[1] = (uint8_t)(h >> 8); p[2] = (uint8_t)v; p[3] = (uint8_t)(v >> 8);
    n_writes++;
    if (++qn == QN) flush();
}
static void w16(void *ctx, int port, int cmd, uint16_t v) { (void)ctx; put(port, 0, cmd, v); }
static void w32(void *ctx, int port, int cmd, uint32_t v) { (void)ctx; put(port, 0, cmd, (uint16_t)v); put(port, 1, cmd, (uint16_t)(v >> 16)); }
static const awe_hw hw = { w16, w32, 0 };

// ---- MIDI state ------
static uint8_t run_st, d0, have, in_sx;
static uint8_t sx[256]; static int sx_n;

// ---- the bank -----------------------------------------------------------------
static int bank_ok(const uint8_t *b, uint32_t room)
{
    const awe_bank_hdr *h = (const awe_bank_hdr *)b;
    return room >= sizeof *h && h->magic == AWE_BANK_MAGIC && h->ver == AWE_BANK_VER &&
           h->off_zones + (uint32_t)h->n_zones * sizeof(awe_zone) <= room &&
           h->off_presets + (uint32_t)h->n_presets * sizeof(awe_preset) <= room;
}

static const uint8_t *tab_at; static uint32_t tab_len; static int tab_gs;
static uint8_t eq_b = 5, eq_t = 9;

int awe_ctl_init(const uint8_t *tab, uint32_t bytes, int gs)
{
    if (!tab || !bank_ok(tab, bytes)) return -1;
    tab_at = tab; tab_len = bytes; tab_gs = gs; eq_b = 5; eq_t = 9;
    const awe_bank_hdr *h = (const awe_bank_hdr *)tab;
    uint32_t gm_len = (h->off_zones + (uint32_t)h->n_zones * sizeof(awe_zone) + 4095u) & ~4095u;
    const uint8_t *b = tab;
    if (gs && gm_len < bytes && bank_ok(tab + gm_len, bytes - gm_len)) b = tab + gm_len;
    qn = 0; n_writes = n_frames = 0;
    awe_fxdec_init();
    awe_fxdec_state(fx_sent);                   // the card starts with this set-up
    if (awe_init(&hw, b) != 0) return -1;
    flush();
    run_st = 0; have = 0; in_sx = 0;
    return 0;
}

// ---- MIDI ------------------------------------------------------------------------

void awe_ctl_byte(uint8_t b)
{
    if (b >= 0xF8) return;                      // real time: no effect on running status
    if (b & 0x80) {
        if (in_sx && b == 0xF7) {
            if (sx_n + 2 <= (int)sizeof sx) { uint8_t m[sizeof sx]; m[0] = 0xF0; memcpy(m + 1, sx, (size_t)sx_n); m[sx_n + 1] = 0xF7; awe_sysex(m, sx_n + 2); flush(); }
        }
        in_sx = 0;
        if (b == 0xF0) { in_sx = 1; sx_n = 0; run_st = 0; return; }
        run_st = b < 0xF0 ? b : 0;              // system common clears running status
        have = 0;
        return;
    }
    if (in_sx) { if (sx_n < (int)sizeof sx - 2) sx[sx_n] = b; sx_n++; return; }
    if (!run_st) return;
    uint8_t t = run_st & 0xF0;
    if (t == 0xC0 || t == 0xD0) { awe_midi(run_st, b, 0); flush(); return; }
    if (!have) { d0 = b; have = 1; return; }
    have = 0;
    awe_midi(run_st, d0, b);
    flush();
}

void awe_ctl_tick(void)
{
    static uint32_t last;
    uint32_t now = hal_millis();
    int n = 0;
    while ((int32_t)(now - last) > 0 && n < 8) { last++; awe_tick(); n++; }
    if ((int32_t)(now - last) > 0) last = now;  // a long stall: catch up at once
    if (n) flush();
}

void awe_ctl_all_off(void) { awe_reset(); flush(); }

void awe_ctl_param(int par, int v)
{
    static const uint8_t def[AWE_PAR_N] = { 0, 127, 4, 2, 5, 9, 40, 0 };
    if (par < 0 || par >= AWE_PAR_N || !tab_at) return;
    if (v < 0) v = def[par];
    switch (par) {
    case 0: if ((v != 1) != tab_gs) awe_ctl_init(tab_at, tab_len, v != 1); return;   // flushes
    case 1: awe_set_master_volume(v); break;
    case 2: awe_set_effects(v, -1); break;
    case 3: awe_set_effects(-1, v); break;
    case 4: eq_b = (uint8_t)v; awe_set_eq(eq_b, eq_t); break;
    case 5: eq_t = (uint8_t)v; awe_set_eq(eq_b, eq_t); break;
    default: for (int c = 0; c < 16; c++) awe_midi((uint8_t)(0xB0 | c), par == 6 ? 91 : 93, (uint8_t)v); break;
    }
    flush();
}

uint32_t awe_ctl_stat(int id)
{
    return id == 0 ? n_writes : id == 1 ? n_frames : id == 2 ? (uint32_t)awe_active_voices() : 0;
}
