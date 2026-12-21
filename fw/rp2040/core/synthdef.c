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
#include "bulk_push.h"
#include <string.h>

static uint8_t *saved;             // the settings record's RL_SYNTH_BYTES, 0xFF = original
static uint8_t live[RL_SYNTH_BYTES];   // what the synths get; saved only on command 0B
static uint8_t *v;                 // = live once initialised
static int running = -1;
static int save_req, led_req;

static const uint8_t mt_addr[SYNTHDEF_MT_N] = { 0x00, 0x01, 0x02, 0x03, 0x16 };
static const uint8_t mt_lo[SYNTHDEF_MT_N]   = { 0, 0, 0, 0, 0 };
static const uint8_t mt_hi[SYNTHDEF_MT_N]   = { 127, 3, 7, 7, 100 };

// GS: [0] tune, [1] volume, [2] key shift, [3] pan, [4..9] 40 01 30..35,
// [10..17] 40 01 38..3F, [18] reverb send (CC 91), [19] chorus send (CC 93)
static const uint8_t gs_lo[SYNTHDEF_GS_N] = { 0, 0, 0x28, 1, 0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0, 0 };
static const uint8_t gs_hi[SYNTHDEF_GS_N] = { 127, 127, 0x58, 127, 7,7,7,127,127,127, 7,7,127,127,127,127,127,127, 127, 127 };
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
    case PSEL_KIND_OPL3:    *n = 2; return 2 * SYNTHDEF_MT_N + 3 * SYNTHDEF_GS_N + 1;
    default:                *n = 0; return -1;
    }
}
// the output stage's switch comes after a synth's own parameters and is
// stored behind all the blocks (records before v5 end there)
static int has_stage(int kind) { return kind >= 0 && kind < SYNTHDEF_STAGE_N; }
// then the LED's five: four stored behind the stages (records before v6 end
// there), the fifth and sixth, idle time and brightness, one per kind each
// behind those (records before v7 end there)
static int has_led(int kind) { return (kind >= 0 && kind <= PSEL_KIND_BB_BTS) || kind == PSEL_KIND_OPL3; }
static int led_idx(int kind) { return kind == PSEL_KIND_OPL3 ? 6 : kind; }
static int led_ofs(int kind) { return SYNTHDEF_LED_OFS + SYNTHDEF_LED_ST * led_idx(kind); }
static int led_par(int kind) { int n; block(kind, &n); return n + has_stage(kind); }   // the first of them
static int count(int kind) { return led_par(kind) + (has_led(kind) ? SYNTHDEF_LED_N : 0); }
static int slot(int kind, int par)           // index into v, -1 = no such parameter
{
    int n, o = block(kind, &n);
    if (!v || par < 0 || par >= count(kind)) return -1;
    if (par == led_par(kind) + SYNTHDEF_LED_ST) return SYNTHDEF_IDLE_OFS + led_idx(kind);
    if (par == led_par(kind) + SYNTHDEF_LED_ST + 1) return SYNTHDEF_BRIGHT_OFS + led_idx(kind);
    if (par >= led_par(kind)) return led_ofs(kind) + par - led_par(kind);
    return par == n ? SYNTHDEF_STAGE_OFS + kind : o + par;
}
static int is_mt(int kind) { return kind == PSEL_KIND_MT32 || kind == PSEL_KIND_CM32L; }
static int is_gs(int kind) { return kind == PSEL_KIND_SC55MK1 || kind == PSEL_KIND_MK2 || kind == PSEL_KIND_GS2K; }

void synthdef_init(uint8_t *store)
{
    saved = store;
    memcpy(live, store, RL_SYNTH_BYTES);
    v = live;
    running = -1; save_req = led_req = 0;
}

int synthdef_dirty(void) { return v && memcmp(live, saved, RL_SYNTH_BYTES) != 0; }

int synthdef_count(int kind) { return v ? count(kind) : 0; }

int synthdef_get(int kind, int par)
{
    int s = slot(kind, par);
    return s < 0 || v[s] == SYNTHDEF_UNSET ? -1 : v[s];
}

int synthdef_set(int kind, int par, int value)
{
    int s = slot(kind, par);
    if (s < 0) return 0;
    uint8_t w = SYNTHDEF_UNSET;
    if (value >= 0) {
        int led = s >= SYNTHDEF_LED_OFS, st = s >= SYNTHDEF_STAGE_OFS && !led;
        int idle = s >= SYNTHDEF_IDLE_OFS;
        int lo = idle ? 1 : st || led ? 0 : is_mt(kind) ? mt_lo[par] : is_gs(kind) ? gs_lo[par] : 0;
        int hi = idle ? 10 : led ? (par == led_par(kind) ? 2 : 127) : st ? 1 : is_mt(kind) ? mt_hi[par] : is_gs(kind) ? gs_hi[par]
           : kind == PSEL_KIND_OPL3 && par == 0 ? PSEL_BANK_MAX : 1;   // the OPL3's start bank; the switches: 0 / 1
        w = (uint8_t)(value < lo ? lo : value > hi ? hi : value);
    }
    if (v[s] == w) return 0;
    v[s] = w;
    return 1;
}

void synthdef_running(int kind) { running = kind; }

// ---- the LED -----------------------------------------------------------------------
int synthdef_led(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths)
{
    if (!v || !has_led(kind)) return 0;
    const uint8_t *p = v + led_ofs(kind), t = v[SYNTHDEF_IDLE_OFS + led_idx(kind)];
    if (p[0] != SYNTHDEF_UNSET) *blink = p[0];
    if (t != SYNTHDEF_UNSET) *idle_ms = t * 1000;
    if (v[SYNTHDEF_BRIGHT_OFS + led_idx(kind)] != SYNTHDEF_UNSET) *tenths = v[SYNTHDEF_BRIGHT_OFS + led_idx(kind)];
    if (p[1] > 127 || p[2] > 127 || p[3] > 127) return 0;
    memcpy(rgb, p + 1, 3);
    return 1;
}

int synthdef_take_led(void) { int k = led_req; led_req = 0; return k; }

// ---- the vintage output stage ------------------------------------------------------
static uint8_t tap;                          // capture tap after the stage, live only

static int stage_on(int kind) { return has_stage(kind) && v && v[SYNTHDEF_STAGE_OFS + kind] == 1; }

// With the stage on, the capture stream and USB audio tap after it too, so they
// carry what the DAC plays; with it off they stay on the bit-exact frames.
void synthdef_stage_push(int kind)
{
    int on = stage_on(kind);
    bulk_write_halfword(RL_AN_HW, (uint16_t)(on | (on | tap) << 1));
}

int synthdef_stage_post(void) { return has_stage(running) && (stage_on(running) || tap); }

void synthdef_stage_set(uint8_t mode)
{
    tap = (mode & RL_AN_TAP) != 0;
    for (int k = 0; v && k < SYNTHDEF_STAGE_N; k++)
        v[SYNTHDEF_STAGE_OFS + k] = (mode & (is_mt(k) ? RL_AN_MT : RL_AN_SC)) != 0;
    synthdef_stage_push(running);
}

uint8_t synthdef_stage_get(void)
{
    uint8_t m = tap ? RL_AN_TAP : 0;
    for (int k = 0; k < SYNTHDEF_STAGE_N; k++)
        if (stage_on(k)) m |= is_mt(k) ? RL_AN_MT : RL_AN_SC;
    return m;
}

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

static void emit(int src, int kind, int only)   // only >= 0: that parameter alone
{
    int n, o = block(kind, &n);
    if (kind == PSEL_KIND_OPL3 && v && (only < 0 || only == 1)) {   // the SB16 filter: bank 1 register 0xFF
        bulk_write_halfword(0x800000u + 0x1FF, v[o + 1] != 0);   // original = on
        return;
    }
    if (!v || o < 0 || !(is_mt(kind) || is_gs(kind))) return;   // the start modes send nothing
    const uint8_t *p = v + o;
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

// The GS2K's reverb back to original, now: a reset leaves a hall that is none
// of the GS types, and only our own type 8 asks for it. The user's other
// reverb values go after it; with a type of the user's nothing is to do here.
static void gs2k_hall(int kind)
{
    static const uint8_t hall = 8;
    int n, o = block(PSEL_KIND_GS2K, &n);
    if (kind != PSEL_KIND_GS2K || kind != running || v[o + 4] != SYNTHDEF_UNSET) return;
    dt1(MIDI_SRC_USB, 0x42, 0x40, 0x01, 0x30, &hall, 1);
    for (int i = 5; i <= 9; i++) emit(MIDI_SRC_USB, kind, i);
}

// ---- the card-manager commands -------------------------------------------------------
void synthdef_cmd(const uint8_t *s, uint16_t len)
{
    int kind = len >= 7 ? s[5] : -1;
    if (s[4] == 0x08 && len == 10) {
        int par = s[6], set = s[7], val = s[8];
        if (!synthdef_set(kind, par, set ? val : -1) || kind != running) return;
        // the LED: every change shows at once. A colour comes as red, green,
        // blue, but only the parts that changed count as changed: waiting
        // for the blue missed every pick between red and yellow
        if (slot(kind, par) >= SYNTHDEF_LED_OFS) { led_req = 1; return; }
        if (kind == PSEL_KIND_OPL3) { emit(MIDI_SRC_USB, kind, par); return; }   // the filter, either way
        if (slot(kind, par) >= SYNTHDEF_STAGE_OFS) { synthdef_stage_push(kind); return; }   // so is the output stage
        if (!(is_mt(kind) || is_gs(kind))) return;
        // the new value now; a GS reverb or chorus macro resets its block's
        // other parameters, so after one the whole set goes again
        if (set) emit(MIDI_SRC_USB, kind, (!is_mt(kind) && (par == 4 || par == 10)) ? -1 : par);
        // back to original: the web flasher sends the original value itself
        // while it tries things out, but for the GS2K's reverb it has none
        else if (par >= 4 && par <= 9) gs2k_hall(kind);
    } else if (s[4] == 0x09 && len == 7) {
        uint8_t r[9 + 2 * (SYNTHDEF_GS_N + 1 + SYNTHDEF_LED_N)];
        int n = synthdef_count(kind), k = 0;
        r[k++] = 0xF0; r[k++] = 0x7D; r[k++] = 'R'; r[k++] = 'L'; r[k++] = 0x09; r[k++] = (uint8_t)(kind & 0x7F);
        r[k++] = (uint8_t)synthdef_dirty(); r[k++] = (uint8_t)n;
        for (int i = 0; i < n; i++) { int x = synthdef_get(kind, i); r[k++] = x >= 0; r[k++] = (uint8_t)(x >= 0 ? x : 0); }
        r[k++] = 0xF7;
        hal_midi_reply(r, (unsigned)k);
    } else if (s[4] == 0x0A && len == 7) {
        for (int i = 0, n = synthdef_count(kind); i < n; i++) v[slot(kind, i)] = SYNTHDEF_UNSET;
        if (kind == running) led_req = 1;
        gs2k_hall(kind);
        if (kind == running && has_stage(kind)) synthdef_stage_push(kind);   // the output stage off now (original)
        if (kind == running && kind == PSEL_KIND_OPL3) emit(MIDI_SRC_USB, kind, 1);   // the filter on now (original)
    } else if (s[4] == 0x0B && len == 6) {
        if (synthdef_dirty()) { memcpy(saved, live, RL_SYNTH_BYTES); save_req = 1; }
    }
}

int synthdef_take_save(void) { int k = save_req; save_req = 0; return k; }
