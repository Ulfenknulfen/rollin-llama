// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// synthdef.c: see synthdef.h.
//
// MT-32 / CM-32L: system area 10 00 xx (Roland DT1, model 16): master tune
// (00, 0..127 = 432.1..457.6 Hz), reverb mode (01, 0 room, 1 hall, 2 plate,
// 3 tap delay), reverb time (02, 0..7), reverb level (03, 0..7), master
// volume (16, 0..100).
//
// GS (Roland DT1, model 42): master tune 40 00 00 (four nibbles; stored
// as 0..127 = -64..+63 cents), master volume 40 00 04, master key shift
// 40 00 05 (0x28..0x58 = -24..+24), master pan 40 00 06 (1..127), reverb
// 40 01 30..35 (macro, character, pre-LPF, level, time, delay feedback),
// chorus 40 01 38..3F (macro, pre-LPF, level, feedback, delay, rate,
// depth, send to reverb), and the parts' reverb and chorus sends as CC 91
// and CC 93 on all 16 channels (what the GS part parameters 40 1x 22 / 21
// set too). A macro resets its block's other parameters, so the macros
// go first: the table is in address order and runs of set parameters in
// 40 01 3x go out as one DT1.
// =============================================================================
#include "synthdef.h"
#include "persona_select.h"
#include "midi_merge.h"
#include "rl_hal.h"
#include "synth_ctl.h"
#include <string.h>

static uint8_t *saved;             // the settings record's RL_SYNTH_BYTES, 0xFF = original
static uint8_t live[RL_SYNTH_BYTES];   // what the synths get; saved only on command 0B
static uint8_t *v;                 // = live once initialised
static int running = -1;
static int save_req;

static const uint8_t mt_addr[SYNTHDEF_MT_N] = { 0x00, 0x01, 0x02, 0x03, 0x16 };
static const uint8_t mt_lo[SYNTHDEF_MT_N]   = { 0, 0, 0, 0, 0 };
static const uint8_t mt_hi[SYNTHDEF_MT_N]   = { 127, 3, 7, 7, 100 };
// the power-up state (Munt, confirmed on hardware): room, time 5, level 3,
// volume 100; master tune 64, which is how the reset leaves it sounding
// (440 Hz: the ROM writes 0x4A but a bug in its reset never applies it)
static const uint8_t mt_def[SYNTHDEF_MT_N]  = { 64, 0, 5, 3, 100 };

// GS: [0] tune, [1] volume, [2] key shift, [3] pan, [4..9] 40 01 30..35,
// [10..17] 40 01 38..3F, [18] reverb send (CC 91), [19] chorus send (CC 93)
static const uint8_t gs_lo[SYNTHDEF_GS_N] = { 0, 0, 0x28, 1, 0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0, 0 };
static const uint8_t gs_hi[SYNTHDEF_GS_N] = { 127, 127, 0x58, 127, 7,7,7,127,127,127, 7,7,127,127,127,127,127,127, 127, 127 };
// the GS Reset state: 0 cent, 127, no shift, centre; reverb macro 4 (Hall 2:
// character 4, pre-LPF 0, level 64, time 64, feedback 0); chorus macro 2
// (Chorus 3: pre-LPF 0, level 64, feedback 8, delay 80, rate 3, depth 19,
// to reverb 0); part sends reverb 40, chorus 0
static const uint8_t gs_def[SYNTHDEF_GS_N] = { 64, 127, 0x40, 0x40, 4,4,0,64,64,0, 2,0,64,8,80,3,19,0, 40, 0 };
static uint8_t gs_addr(int i) { return (uint8_t)(i < 10 ? 0x30 + (i - 4) : 0x38 + (i - 10)); }   // 40 01 xx, i in 4..17

static int block(int kind, int *n)
{
    switch (kind) {
    case PSEL_KIND_MT32:    *n = SYNTHDEF_MT_N; return 0;
    case PSEL_KIND_CM32L:   *n = SYNTHDEF_MT_N; return SYNTHDEF_MT_N;
    case PSEL_KIND_SC55MK1: *n = SYNTHDEF_GS_N; return 2 * SYNTHDEF_MT_N;
    case PSEL_KIND_MK2:     *n = SYNTHDEF_GS_N; return 2 * SYNTHDEF_MT_N + SYNTHDEF_GS_N;
    case PSEL_KIND_GS2K:    *n = SYNTHDEF_GS_N; return 2 * SYNTHDEF_MT_N + 2 * SYNTHDEF_GS_N;
    case PSEL_KIND_BB_BTS:  *n = 1; return 2 * SYNTHDEF_MT_N + 3 * SYNTHDEF_GS_N;
    case PSEL_KIND_OPL3:    *n = 1; return 2 * SYNTHDEF_MT_N + 3 * SYNTHDEF_GS_N + 1;
    default:                *n = 0; return -1;
    }
}
static int is_mt(int kind) { return kind == PSEL_KIND_MT32 || kind == PSEL_KIND_CM32L; }
static int is_gs(int kind) { return kind == PSEL_KIND_SC55MK1 || kind == PSEL_KIND_MK2 || kind == PSEL_KIND_GS2K; }

void synthdef_init(uint8_t *store)
{
    saved = store;
    memcpy(live, store, RL_SYNTH_BYTES);
    v = live;
    running = -1; save_req = 0;
}

int synthdef_dirty(void) { return v && memcmp(live, saved, RL_SYNTH_BYTES) != 0; }

int synthdef_count(int kind) { int n; block(kind, &n); return v ? n : 0; }

int synthdef_get(int kind, int par)
{
    int n, o = block(kind, &n);
    if (!v || o < 0 || par < 0 || par >= n || v[o + par] == SYNTHDEF_UNSET) return -1;
    return v[o + par];
}

int synthdef_set(int kind, int par, int value)
{
    int n, o = block(kind, &n);
    if (!v || o < 0 || par < 0 || par >= n) return 0;
    uint8_t w = SYNTHDEF_UNSET;
    if (value >= 0) {
        int lo = is_mt(kind) ? mt_lo[par] : is_gs(kind) ? gs_lo[par] : 0;
        int hi = is_mt(kind) ? mt_hi[par] : is_gs(kind) ? gs_hi[par] : 1;   // the start modes: 0 / 1
        w = (uint8_t)(value < lo ? lo : value > hi ? hi : value);
    }
    if (v[o + par] == w) return 0;
    v[o + par] = w;
    return 1;
}

void synthdef_running(int kind) { running = kind; }

// ---- the messages ------------------------------------------------------------------
// a Roland DT1: F0 41 10 <model> 12 a2 a1 a0 data... sum F7
static void dt1(int src, uint8_t model, uint8_t a2, uint8_t a1, uint8_t a0, const uint8_t *d, int nd)
{
    uint8_t m[32];
    int k = 0, sum = a2 + a1 + a0;
    m[k++] = 0xF0; m[k++] = 0x41; m[k++] = 0x10; m[k++] = model; m[k++] = 0x12;
    m[k++] = a2; m[k++] = a1; m[k++] = a0;
    for (int i = 0; i < nd; i++) { m[k++] = d[i]; sum += d[i]; }
    m[k++] = (uint8_t)((128 - (sum & 127)) & 127);
    m[k++] = 0xF7;
    midi_merge_inject(src, m, (uint16_t)k);
}

static void emit_vals(int src, int kind, const uint8_t *p, int only);
static void emit(int src, int kind, int only)   // only >= 0: that parameter alone
{
    int n, o = block(kind, &n);
    if (!v || o < 0 || !(is_mt(kind) || is_gs(kind))) return;   // the start modes send nothing
    emit_vals(src, kind, v + o, only);
}
static void emit_vals(int src, int kind, const uint8_t *p, int only)
{
    int n;
    block(kind, &n);
    if (is_mt(kind)) {
        for (int i = 0; i < n; i++)
            if (p[i] != SYNTHDEF_UNSET && (only < 0 || only == i))
                dt1(src, 0x16, 0x10, 0x00, mt_addr[i], &p[i], 1);
        return;
    }
    if (p[0] != SYNTHDEF_UNSET && (only < 0 || only == 0)) {
        int raw = 1024 + ((int)p[0] - 64) * 10;          // 0.1 cent units, centre 0x400
        uint8_t d[4] = { (uint8_t)(raw >> 12 & 15), (uint8_t)(raw >> 8 & 15), (uint8_t)(raw >> 4 & 15), (uint8_t)(raw & 15) };
        dt1(src, 0x42, 0x40, 0x00, 0x00, d, 4);
    }
    for (int i = 1; i <= 3; i++)
        if (p[i] != SYNTHDEF_UNSET && (only < 0 || only == i))
            dt1(src, 0x42, 0x40, 0x00, (uint8_t)(0x03 + i), &p[i], 1);
    for (int i = 4; i <= 17; ) {                        // runs of set parameters, one DT1 each
        if (p[i] == SYNTHDEF_UNSET || (only >= 0 && only != i)) { i++; continue; }
        int j = i;
        if (only < 0)
            while (j + 1 <= 17 && p[j + 1] != SYNTHDEF_UNSET && gs_addr(j + 1) == gs_addr(j) + 1) j++;
        dt1(src, 0x42, 0x40, 0x01, gs_addr(i), &p[i], j - i + 1);
        i = j + 1;
    }
    for (int i = 18; i <= 19; i++)
        if (p[i] != SYNTHDEF_UNSET && (only < 0 || only == i))
            for (int c = 0; c < 16; c++) {
                uint8_t m[3] = { (uint8_t)(0xB0 | c), (uint8_t)(i == 18 ? 91 : 93), p[i] };
                midi_merge_inject(src, m, 3);
            }
}

void synthdef_apply(int src) { if (running >= 0) emit(src, running, -1); }

// Back to original while the persona runs: what the synth holds after a
// reset, live, without a restart. The MT-32 and the SC-55s get the reset
// value; a GS reverb / chorus parameter takes its whole block (the macro,
// the user's or the reset one, then the user's other values), as a reset
// would leave it. The GS2K's reverb resets to an MU2000 state no GS macro
// gives, so its effects go back through synth_ctl, then the user's values.
static void restore(int kind, int only)   // only >= 0: that parameter, else all
{
    int n, o = block(kind, &n);
    if (!(is_mt(kind) || is_gs(kind))) return;
    int gs2k = kind == PSEL_KIND_GS2K;
    int ob = only >= 4 && only <= 9 ? 4 : only >= 10 && only <= 17 ? 10 : -1;   // its effect block
    if (gs2k && (only < 0 || ob >= 0)) synth_ctl_fx_reset();
    const uint8_t *def = is_mt(kind) ? mt_def : gs_def;
    uint8_t e[SYNTHDEF_GS_N];
    for (int i = 0; i < n; i++) {
        uint8_t u = v[o + i];
        int blk = is_mt(kind) ? -1 : (i >= 4 && i <= 9) ? 4 : (i >= 10 && i <= 17) ? 10 : -1;
        e[i] = SYNTHDEF_UNSET;
        if (blk < 0) {                                 // independent: the user's or the reset value
            if (only < 0 || i == only) e[i] = u != SYNTHDEF_UNSET ? u : def[i];
        } else if (only < 0 || blk == ob || (gs2k && ob >= 0)) {   // the block (GS2K: both, its fx reset took both): its macro, then the user's values
            e[i] = (i == blk && !gs2k && u == SYNTHDEF_UNSET) ? def[i] : u;
        }
    }
    emit_vals(MIDI_SRC_USB, kind, e, -1);
}

// ---- resets ------------------------------------------------------------------------
static int is_reset(int kind, const uint8_t *s, uint16_t n)
{
    if (is_mt(kind))                                   // any DT1 to 7F xx xx: the MT-32's reset
        return n >= 10 && s[1] == 0x41 && s[3] == 0x16 && s[4] == 0x12 && s[5] == 0x7F;
    if (n == 11 && s[1] == 0x41 && s[3] == 0x42 && s[4] == 0x12 && s[5] == 0x40 && s[6] == 0x00 && s[7] == 0x7F)
        return 1;                                      // GS Reset
    return n == 6 && s[1] == 0x7E && s[3] == 0x09 && (s[4] == 0x01 || s[4] == 0x03);   // GM / GM2 System On
}

void synthdef_post(int src, const uint8_t *syx, uint16_t len)
{
    if (!(is_mt(running) || is_gs(running))) return;
    if (is_reset(running, syx, len)) emit(src, running, -1);
}

// ---- the card-manager commands -------------------------------------------------------
void synthdef_cmd(const uint8_t *s, uint16_t len)
{
    int kind = len >= 7 ? s[5] : -1;
    if (s[4] == 0x08 && len == 10) {
        int par = s[6], set = s[7], val = s[8];
        if (!synthdef_set(kind, par, set ? val : -1) || kind != running || !(is_mt(kind) || is_gs(kind))) return;
        // the new value now; a GS reverb or chorus macro resets its block's
        // other parameters, so after one the whole set goes again
        if (set) emit(MIDI_SRC_USB, kind, (!is_mt(kind) && (par == 4 || par == 10)) ? -1 : par);
        else restore(kind, par);                       // the original: the reset value, live
    } else if (s[4] == 0x09 && len == 7) {
        uint8_t r[9 + 2 * SYNTHDEF_GS_N];
        int n = synthdef_count(kind), k = 0;
        r[k++] = 0xF0; r[k++] = 0x7D; r[k++] = 'R'; r[k++] = 'L'; r[k++] = 0x09; r[k++] = (uint8_t)(kind & 0x7F);
        r[k++] = (uint8_t)synthdef_dirty(); r[k++] = (uint8_t)n;
        for (int i = 0; i < n; i++) { int x = synthdef_get(kind, i); r[k++] = x >= 0; r[k++] = (uint8_t)(x >= 0 ? x : 0); }
        r[k++] = 0xF7;
        hal_midi_reply(r, (unsigned)k);
    } else if (s[4] == 0x0A && len == 7) {
        int n, o = block(kind, &n);
        if (!v || o < 0) return;
        for (int i = 0; i < n; i++) v[o + i] = SYNTHDEF_UNSET;
        if (kind == running) restore(kind, -1);        // the reset values, live
    } else if (s[4] == 0x0B && len == 6) {
        if (synthdef_dirty()) { memcpy(saved, live, RL_SYNTH_BYTES); save_req = 1; }
    }
}

int synthdef_take_save(void) { int k = save_req; save_req = 0; return k; }
