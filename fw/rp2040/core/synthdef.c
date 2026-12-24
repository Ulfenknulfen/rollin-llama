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
//
// FB01 (Yamaha, F0 43 75 00 10 <param> <data> F7 for the system, 18 / 19 in
// the 10's place for instruments 1 and 2): the setup (one of the ROM's four
// configurations), master detune and level, and of the first two instruments
// what fb_par lists. Setting a configuration resets every instrument, a
// voice bank or a voice the instrument's bend range (it belongs to the
// voice), so they go out in the table's order and take what is behind them
// along. The FB-01 has no reset message; back to original is the
// configuration again and then the user's values.
//
// MU50 (Yamaha XG parameter change, F0 43 10 4C a2 a1 a0 data F7): master
// tune 00 00 00 (four nibbles, as GS), master volume 00 00 04, transpose
// 00 00 06 (0x28..0x58), reverb type 02 01 00 and chorus type 02 01 20 (two
// bytes, type and variation; stored as an index into mu_rev / mu_cho), their
// returns 02 01 0C and 02 01 2C, and the parts' reverb and chorus sends as
// CC 91 / CC 93 on all 16 channels. A type comes before its return. XG
// System On counts as a reset as GS Reset and GM System On do. [9] is the
// mode the MU50 starts in: TG300B is what a GS Reset switches it to, XG
// (original) what XG System On does; it goes first, at the start and when it
// changes, never behind the music's own reset.
// =============================================================================
#include "synthdef.h"
#include "awe_ctl.h"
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

// MU50: [0] tune, [1] volume, [2] transpose, [3] reverb type, [4] reverb
// return, [5] chorus type, [6] chorus return, [7] reverb send (CC 91),
// [8] chorus send (CC 93), [9] mode (0 XG, 1 TG300B, 2 C/M, 3 DOC, 4 PERFORM)
static const uint8_t mu_lo[SYNTHDEF_MU_N] = { 0, 0, 0x28, 0, 0, 0, 0, 0, 0, 0 };
static const uint8_t mu_hi[SYNTHDEF_MU_N] = { 127, 127, 0x58, 8, 127, 8, 127, 127, 127, 4 };
// AWE32 (awe_ctl_param): bank GS / GM, master volume, reverb type, chorus type, bass, treble, reverb send, chorus send
static const uint8_t aw_hi[SYNTHDEF_AW_N] = { 1, 127, 7, 7, 11, 11, 127, 127 };
static int mu_start;               // synthdef_apply: the mode goes too
static int mu_keys;                // a mode the panel keys set (+ 1)
int synthdef_take_mu_keys(void) { int k = mu_keys; mu_keys = 0; return k; }
static const uint8_t mu_rev[9][2] = { {0x00,0}, {0x01,0}, {0x01,1}, {0x02,0}, {0x02,1}, {0x02,2}, {0x03,0}, {0x03,1}, {0x04,0} };   // off, Hall 1, 2, Room 1-3, Stage 1, 2, Plate
static const uint8_t mu_cho[9][2] = { {0x00,0}, {0x41,0}, {0x41,1}, {0x41,2}, {0x42,0}, {0x42,1}, {0x42,2}, {0x43,0}, {0x43,1} };   // off, Chorus 1-3, Celeste 1-3, Flanger 1, 2

// FB01: the message's group byte, its parameter, the highest value here
static const struct { uint8_t grp, par, hi; } fb_par[SYNTHDEF_FB_N] = {
    { 0x10, 0x22, 3 },   { 0x10, 0x23, 127 }, { 0x10, 0x24, 127 },   // [0] setup, [1] master detune, [2] master level
    { 0x18, 0x01, 15 },  { 0x18, 0x04, 6 },   { 0x18, 0x05, 47 },    // instrument 1: [3] channel, [4] voice bank, [5] voice,
    { 0x18, 0x07, 4 },   { 0x18, 0x06, 127 }, { 0x18, 0x08, 127 },   // [6] octave, [7] detune, [8] level,
    { 0x18, 0x09, 2 },   { 0x18, 0x0B, 127 }, { 0x18, 0x0C, 12 },    // [9] pan, [10] portamento, [11] bend range,
    { 0x18, 0x0D, 1 },                                               // [12] mono
    { 0x19, 0x01, 15 },  { 0x19, 0x04, 6 },   { 0x19, 0x05, 47 },    // instrument 2: [13] channel, [14] voice bank, [15] voice,
    { 0x19, 0x07, 4 },   { 0x19, 0x06, 127 }, { 0x19, 0x08, 127 },   // [16] octave, [17] detune, [18] level,
    { 0x19, 0x09, 2 },                                               // [19] pan
};
#define FB_I2 13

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
    case PSEL_KIND_FB01:    *n = SYNTHDEF_FB_N; return SYNTHDEF_FB_OFS;
    case PSEL_KIND_MU50:    *n = SYNTHDEF_MU_N; return SYNTHDEF_MU_OFS;
    case PSEL_KIND_AWE32:   *n = SYNTHDEF_AW_N; return SYNTHDEF_AW_OFS;
    default:                *n = 0; return -1;
    }
}
// the output stage's switch comes after a synth's own parameters and is
// stored behind all the blocks (records before v5 end there)
static int has_stage(int kind) { return kind >= 0 && kind < SYNTHDEF_STAGE_N; }
// then the LED's five: four stored behind the stages (records before v6 end
// there), the fifth and sixth, idle time and brightness, one per kind each
// behind those (records before v7 end there)
static int has_led(int kind) { return (kind >= 0 && kind <= PSEL_KIND_BB_BTS) || kind == PSEL_KIND_OPL3 || kind == PSEL_KIND_FB01 || kind == PSEL_KIND_MU50 || kind == PSEL_KIND_AWE32; }
static int led_idx(int kind) { return kind == PSEL_KIND_OPL3 ? 6 : kind; }
static int led_at(int kind, int k)           // index into v of the LED's parameter k, 0..5
{
    if (kind == PSEL_KIND_FB01) return SYNTHDEF_FB_OFS + SYNTHDEF_FB_N + k;   // all six behind its own
    if (kind == PSEL_KIND_MU50) return SYNTHDEF_MU_OFS + SYNTHDEF_MU_N + k;   // the same
    if (kind == PSEL_KIND_AWE32) return SYNTHDEF_AW_OFS + SYNTHDEF_AW_N + k;
    return k < SYNTHDEF_LED_ST ? SYNTHDEF_LED_OFS + SYNTHDEF_LED_ST * led_idx(kind) + k
         : (k == SYNTHDEF_LED_ST ? SYNTHDEF_IDLE_OFS : SYNTHDEF_BRIGHT_OFS) + led_idx(kind);
}
static int led_par(int kind) { int n; block(kind, &n); return n + has_stage(kind); }   // the first of them
static int count(int kind) { return led_par(kind) + (has_led(kind) ? SYNTHDEF_LED_N : 0); }
static int slot(int kind, int par)           // index into v, -1 = no such parameter
{
    int n, o = block(kind, &n);
    if (!v || par < 0 || par >= count(kind)) return -1;
    if (par >= led_par(kind)) return led_at(kind, par - led_par(kind));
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
        int led = par >= led_par(kind), st = !led && has_stage(kind) && par == led_par(kind) - 1;
        int idle = par >= led_par(kind) + SYNTHDEF_LED_ST;
        int lo = idle ? 1 : st || led ? 0 : is_mt(kind) ? mt_lo[par] : is_gs(kind) ? gs_lo[par] : kind == PSEL_KIND_MU50 ? mu_lo[par] : 0;
        int hi = idle ? 10 : led ? (par == led_par(kind) ? 2 : 127) : st ? 1 : is_mt(kind) ? mt_hi[par] : is_gs(kind) ? gs_hi[par]
           : kind == PSEL_KIND_MU50 ? mu_hi[par]
           : kind == PSEL_KIND_AWE32 ? aw_hi[par]
           : kind == PSEL_KIND_FB01 ? fb_par[par].hi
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
    const uint8_t *p = v + led_at(kind, 0), t = v[led_at(kind, SYNTHDEF_LED_ST)], b = v[led_at(kind, SYNTHDEF_LED_ST + 1)];
    if (p[0] != SYNTHDEF_UNSET) *blink = p[0];
    if (t != SYNTHDEF_UNSET) *idle_ms = t * 1000;
    if (b != SYNTHDEF_UNSET) *tenths = b;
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

// FB01: one parameter as its message
static void fb_send(int src, int i, uint8_t val)
{
    if (i == 0) val = (uint8_t)(0x10 + val);                          // configurations 17..20 of the ROM
    else if (fb_par[i].par == 0x06 || fb_par[i].par == 0x23) val = (val - 64) & 0x7F;   // the detunes: stored as 0..127, centre 64
    else if (fb_par[i].par == 0x09) val = val == 2 ? 0x7F : (uint8_t)(val * 0x40);      // pan: left, centre, right
    uint8_t m[8] = { 0xF0, 0x43, 0x75, 0x00, fb_par[i].grp, fb_par[i].par, val, 0xF7 };
    midi_merge_inject(src, m, sizeof m);
}

// The set ones of a stretch of parameters. A single one takes along what it
// resets: the setup everything, a voice bank or voice its instrument's rest.
static void fb_emit(int src, int only)
{
    const uint8_t *p = v + SYNTHDEF_FB_OFS;
    int a = only < 0 ? 0 : only, b = only;
    if (only <= 0) b = SYNTHDEF_FB_N - 1;
    else if (fb_par[only].par == 0x04 || fb_par[only].par == 0x05) b = only < FB_I2 ? FB_I2 - 1 : SYNTHDEF_FB_N - 1;
    for (int i = a; i <= b; i++)
        if (p[i] != SYNTHDEF_UNSET) fb_send(src, i, p[i]);
}

// Back to original, par < 0 = everything: the two masters have a value, the
// rest comes from the setup and the voice.
static void fb_original(int src, int par)
{
    const uint8_t *p = v + SYNTHDEF_FB_OFS;
    if (par == 1 || par < 0) fb_send(src, 1, 64);
    if (par == 2 || par < 0) fb_send(src, 2, 127);
    if (par == 1 || par == 2) return;
    if (p[0] == SYNTHDEF_UNSET) fb_send(src, 0, 0);
    fb_emit(src, -1);
}

// MU50: an XG parameter change
static void xg(int src, uint8_t a2, uint8_t a1, uint8_t a0, const uint8_t *d, int nd)
{
    uint8_t m[16];
    int k = 0;
    m[k++] = 0xF0; m[k++] = 0x43; m[k++] = 0x10; m[k++] = 0x4C; m[k++] = a2; m[k++] = a1; m[k++] = a0;
    for (int i = 0; i < nd; i++) m[k++] = d[i];
    m[k++] = 0xF7;
    midi_merge_inject(src, m, (uint16_t)k);
}
static void mu_send(int src, int i, uint8_t x)
{
    switch (i) {
    case 0: { int raw = 1024 + ((int)x - 64) * 10;          // 0.1 cent units, centre 0x400
              uint8_t d[4] = { (uint8_t)(raw >> 12 & 15), (uint8_t)(raw >> 8 & 15), (uint8_t)(raw >> 4 & 15), (uint8_t)(raw & 15) };
              xg(src, 0x00, 0x00, 0x00, d, 4); break; }
    case 1: xg(src, 0x00, 0x00, 0x04, &x, 1); break;
    case 2: xg(src, 0x00, 0x00, 0x06, &x, 1); break;
    case 3: xg(src, 0x02, 0x01, 0x00, mu_rev[x], 2); break;
    case 4: xg(src, 0x02, 0x01, 0x0C, &x, 1); break;
    case 5: xg(src, 0x02, 0x01, 0x20, mu_cho[x], 2); break;
    case 6: xg(src, 0x02, 0x01, 0x2C, &x, 1); break;
    case 9: if (x == 1) { static const uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7 }; midi_merge_inject(src, m, sizeof m); }
            else if (x == 0) { static const uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7 }; midi_merge_inject(src, m, sizeof m); }
            else mu_keys = x + 1;          // C/M, DOC, PERFORM: the panel (main.c)
            break;
    default:
        for (int c = 0; c < 16; c++) {
            uint8_t m[3] = { (uint8_t)(0xB0 | c), (uint8_t)(i == 7 ? 91 : 93), x };
            midi_merge_inject(src, m, 3);
        }
    }
}
static void mu_emit(int src, int only)
{
    const uint8_t *p = v + SYNTHDEF_MU_OFS;
    if (p[9] != SYNTHDEF_UNSET && ((only < 0 && mu_start) || only == 9)) mu_send(src, 9, p[9]);   // first: it resets the rest
    for (int i = 0; i < 9; i++)
        if (p[i] != SYNTHDEF_UNSET && (only < 0 || only == i)) mu_send(src, i, p[i]);
}
// back to original, par < 0 = everything: what XG System On leaves (0 cent,
// volume 127, no transpose, Hall 1 and Chorus 1 at return 64, sends 40 and 0)
static void mu_original(int src, int par)
{
    static const uint8_t def[SYNTHDEF_MU_N] = { 64, 127, 0x40, 1, 64, 1, 64, 40, 0, 0 };
    const uint8_t *p = v + SYNTHDEF_MU_OFS;
    if (par == 9) { mu_send(src, 9, 0); mu_keys = 1; mu_emit(src, -1); return; }   // XG again (from C/M by the keys), the user's values behind it
    if (par < 0) { mu_send(src, 9, 0); mu_keys = 1; }    // everything: XG first
    for (int i = 0; i < 9; i++)
        if (par < 0 ? p[i] == SYNTHDEF_UNSET : par == i) mu_send(src, i, def[i]);
    if (par == 3 || par == 5) mu_emit(src, par + 1);   // a type takes its return along: the user's again
}

static void emit(int src, int kind, int only)   // only >= 0: that parameter alone
{
    int n, o = block(kind, &n);
    if (v && kind == PSEL_KIND_FB01) { fb_emit(src, only); return; }
    if (v && kind == PSEL_KIND_MU50) { mu_emit(src, only); return; }
    if (v && kind == PSEL_KIND_AWE32) {                // straight to the driver here, no MIDI; original = nothing
        for (int i = 0; i < SYNTHDEF_AW_N; i++) if ((only < 0 || only == i) && v[o + i] != SYNTHDEF_UNSET) awe_ctl_param(i, v[o + i]);
        return;
    }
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

void synthdef_apply(int src) { if (running < 0) return; mu_start = 1; emit(src, running, -1); mu_start = 0; }


// ---- resets ------------------------------------------------------------------------
static int is_reset(int kind, const uint8_t *s, uint16_t n)
{
    if (is_mt(kind))                                   // any DT1 to 7F xx xx: the MT-32's reset
        return n >= 10 && s[1] == 0x41 && s[3] == 0x16 && s[4] == 0x12 && s[5] == 0x7F;
    if (n == 11 && s[1] == 0x41 && s[3] == 0x42 && s[4] == 0x12 && s[5] == 0x40 && s[6] == 0x00 && s[7] == 0x7F)
        return 1;                                      // GS Reset
    if (n == 9 && s[1] == 0x43 && (s[2] & 0xF0) == 0x10 && s[3] == 0x4C && s[4] == 0x00 && s[5] == 0x00 && s[6] == 0x7E && s[7] == 0x00)
        return 1;                                      // XG System On
    return n == 6 && s[1] == 0x7E && s[3] == 0x09 && (s[4] == 0x01 || s[4] == 0x03);   // GM / GM2 System On
}

void synthdef_post(int src, const uint8_t *syx, uint16_t len)
{
    if (!(is_mt(running) || is_gs(running) || running == PSEL_KIND_MU50 || running == PSEL_KIND_AWE32)) return;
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
        if (par >= led_par(kind)) { led_req = 1; return; }
        if (kind == PSEL_KIND_FB01) { if (set) emit(MIDI_SRC_USB, kind, par); else fb_original(MIDI_SRC_USB, par); return; }
        if (kind == PSEL_KIND_OPL3) { emit(MIDI_SRC_USB, kind, par); return; }   // the filter, either way
        if (kind == PSEL_KIND_AWE32) {     // back to original: the driver's own; a new bank re-initialises: the rest again
            awe_ctl_param(par, set ? val : -1);
            if (par == 0) emit(MIDI_SRC_USB, kind, -1);
            return;
        }
        if (kind == PSEL_KIND_MU50) {      // a type takes its return along: the user's again behind it
            if (set && par == 9) { emit(MIDI_SRC_USB, kind, 9); emit(MIDI_SRC_USB, kind, -1); }   // the mode resets: the rest again
            else if (set) { emit(MIDI_SRC_USB, kind, par); if (par == 3 || par == 5) emit(MIDI_SRC_USB, kind, par + 1); }
            else mu_original(MIDI_SRC_USB, par);
            return;
        }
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
        if (kind == running && kind == PSEL_KIND_FB01) fb_original(MIDI_SRC_USB, -1);
        if (kind == running && kind == PSEL_KIND_MU50) mu_original(MIDI_SRC_USB, -1);
        if (kind == running && kind == PSEL_KIND_AWE32) for (int i = 0; i < SYNTHDEF_AW_N; i++) awe_ctl_param(i, -1);
        gs2k_hall(kind);
        if (kind == running && has_stage(kind)) synthdef_stage_push(kind);   // the output stage off now (original)
        if (kind == running && kind == PSEL_KIND_OPL3) emit(MIDI_SRC_USB, kind, 1);   // the filter on now (original)
    } else if (s[4] == 0x0B && len == 6) {
        if (synthdef_dirty()) { memcpy(saved, live, RL_SYNTH_BYTES); save_req = 1; }
    }
}

int synthdef_take_save(void) { int k = save_req; save_req = 0; return k; }
