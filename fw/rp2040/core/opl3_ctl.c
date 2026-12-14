// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// opl3_ctl.c: see opl3_ctl.h. A General MIDI driver for one OPL3 that plays
// MIDI the way the Windows 9x Sound Blaster 16 FM driver does.
//
// It is a C port of the "Windows OPL" synth (opl3windows/driver/synthlib/
// opl3midi.cpp) of https://github.com/nukeykt/WinOPL3Driver, which
// reproduces that driver:
//   Copyright (C) 2015-2016 Alexey Khokholov (Nuke.YKT)
//   GNU General Public License, version 2 or (at your option) any later version.
// Its timbres, drum map and pitch table are opl3_bank.h (tools/opl3_mkbank.py).
//
// What it does, as the original:
//   - 18 two-operator voices in OPL3 mode, one per note (no layering). A new
//     note takes a voice never used, else the oldest released one, else the
//     oldest playing the same timbre, else the oldest.
//   - Pitch: a semitone table at block 1 shifted by the octave, pitch bend
//     as a linear factor over a fixed two semitones (no RPN). The table is
//     computed so the notes sound at a real card's pitch (opl3_mkbank.py).
//   - Level: the carrier's level plus a 32-step table of channel volume
//     (CC 7) and of velocity; the modulator too for an additive timbre. No
//     expression (CC 11).
//   - Pan (CC 10, and CC 8): left below 48, right above 80, else both.
//   - Sustain (CC 64); CC 120..127 release every note of the channel.
//   - Channel 10: GM percussion notes 35..87 through the drum map.
// Added here: the MIDI byte parser (running status, real time, SysEx), and
// GM / GM2 / GS / XG reset SysEx resetting the channels as the Windows
// driver's reset does (a player on Windows resets the device itself).
// Register writes go out through a shadow copy, so unchanged registers are
// not sent again; the chip's state is the same.
// =============================================================================
#include "opl3_ctl.h"
#include "opl3_bank.h"
#include "bulk_push.h"
#include <string.h>

// ---- registers -------------------------------------------------------------------
static uint8_t shadow[2][256];
static uint8_t known[2][256 / 8];
static uint32_t n_writes;

// reg: [8] bank, [7:0] register (the original's 0x1xx numbering)
static void w(uint32_t reg, uint8_t val)
{
    int bank = (reg >> 8) & 1; uint8_t r = (uint8_t)reg;
    uint8_t bit = (uint8_t)(1u << (r & 7));
    if ((known[bank][r >> 3] & bit) && shadow[bank][r] == val) return;
    shadow[bank][r] = val;
    known[bank][r >> 3] |= bit;
    bulk_write_halfword(OPL3_REG_HW | ((uint32_t)bank << 8) | r, val);
    n_writes++;
}

#define OPL_LSI      0x00
#define OPL_TIMER    0x04
#define OPL_4OP      0x104
#define OPL_NEW      0x105
#define OPL_NTS      0x08
#define OPL_MULT     0x20
#define OPL_TL       0x40
#define OPL_AD       0x60
#define OPL_SR       0x80
#define OPL_WAVE     0xE0
#define OPL_FNUM     0xA0
#define OPL_BLOCK    0xB0
#define OPL_RHYTHM   0xBD
#define OPL_FEEDBACK 0xC0

static const uint8_t volume_map[32] = {
    80, 63, 40, 36, 32, 28, 23, 21,
    19, 17, 15, 14, 13, 12, 11, 10,
     9,  8,  7,  6,  5,  5,  4,  4,
     3,  3,  2,  2,  1,  1,  0,  0
};
static const uint8_t voice_map[9] = { 0, 1, 2, 8, 9, 10, 16, 17, 18 };

// ---- state -----------------------------------------------------------------------
typedef struct {
    uint8_t timbre;                      // OPL3_BANK index
    int32_t pitch;                       // -32768..32767
    uint32_t volume;                     // attenuation from CC 7
    uint8_t pan;                         // mask over 0xC0: 0xDF left, 0xEF right, 0xFF both
    uint8_t sustained;
} chan_t;

typedef struct {
    uint32_t num, mod, car;              // register offsets, 0x100 for bank 1
    uint32_t freq, freqpitched, time;
    uint8_t note, velocity, keyon, sustained;
    uint8_t timbre, channel;
} voice_t;

static chan_t  ch[16];
static voice_t vo[OPL3_VOICES];
static uint32_t opl_time;
static uint32_t st_notes, st_stolen;

static const uint8_t *T(int i) { return OPL3_BANK[i]; }

// ---- the original's voice logic ----------------------------------------------------
static uint32_t calcblock(uint32_t freq)
{
    uint32_t block = 1;
    while (freq > 0x3FF) { block++; freq /= 2; }
    if (block > 7) block = 7;
    return (block << 10) | freq;
}

static uint32_t applypitch(uint32_t freq, int32_t pitch)
{
    int32_t diff;
    if (pitch > 0) {
        diff = (pitch * OPL3_UPPITCH) >> 8;
        freq += ((uint32_t)diff * freq) >> 15;
    } else if (pitch < 0) {
        diff = (-pitch * OPL3_DOWNPITCH) >> 8;
        freq -= ((uint32_t)diff * freq) >> 15;
    }
    return freq;
}

// B0: block and F-number high bits (the original writes freqpitched >> 8;
// masked here so a note past the top cannot reach the key bit)
static uint8_t b0(uint32_t fp, int key) { return (uint8_t)(((fp >> 8) & 0x1F) | (key ? 0x20 : 0)); }

static int allocvoice(int timbre)
{
    uint32_t time = UINT32_MAX;
    int id = -1;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].time == 0) return i;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (!vo[i].keyon && vo[i].time < time) { id = i; time = vo[i].time; }
    if (id >= 0) return id;
    st_stolen++;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].timbre == timbre && vo[i].time < time) { id = i; time = vo[i].time; }
    if (id >= 0) return id;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].time < time) { id = i; time = vo[i].time; }
    return id;
}

static int findvoice(int c, uint8_t note)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].keyon && vo[i].channel == c && vo[i].note == note) return i;
    return -1;
}

static void levels(int v, uint32_t *mod, uint32_t *car)
{
    const uint8_t *t = T(vo[v].timbre);
    const chan_t *x = &ch[vo[v].channel];
    uint32_t cv = (t[3] & 0x3F) + x->volume + volume_map[vo[v].velocity >> 2];
    uint32_t mv = t[2] & 0x3F;
    if (t[10] & 1) mv += x->volume + volume_map[vo[v].velocity >> 2];
    if (cv > 0x3F) cv = 0x3F;
    if (mv > 0x3F) mv = 0x3F;
    *car = cv | (t[3] & 0xC0);
    *mod = mv | (t[2] & 0xC0);
}

static void keyon(int c, uint8_t note, int timbre, uint8_t velocity)
{
    const uint8_t *t = T(timbre);
    uint32_t octave = note / 12;
    uint32_t freq = OPL3_FREQ[note % 12];
    if (octave < 5) freq >>= (5 - octave);
    else if (octave > 5) freq <<= (octave - 5);
    // the original shifts down for either side of octave 4
    if (t[12] < 4) freq >>= (4 - t[12]);
    else if (t[12] > 4) freq >>= (t[12] - 4);
    uint32_t fp = calcblock(applypitch(freq, ch[c].pitch));

    int v = allocvoice(timbre);
    voice_t *x = &vo[v];
    x->timbre = (uint8_t)timbre; x->channel = (uint8_t)c; x->velocity = velocity;
    uint32_t modvol, carvol;
    levels(v, &modvol, &carvol);
    uint8_t fb = t[10] & ch[c].pan;

    w(OPL_BLOCK + x->num, 0x00);
    w(OPL_MULT + x->mod, t[0]);
    w(OPL_TL + x->mod, (uint8_t)modvol);
    w(OPL_AD + x->mod, t[4]);
    w(OPL_SR + x->mod, t[6]);
    w(OPL_WAVE + x->mod, t[8]);
    w(OPL_MULT + x->car, t[1]);
    w(OPL_TL + x->car, (uint8_t)carvol);
    w(OPL_AD + x->car, t[5]);
    w(OPL_SR + x->car, t[7]);
    w(OPL_WAVE + x->car, t[9]);
    w(OPL_FNUM + x->num, (uint8_t)(fp & 0xFF));
    w(OPL_FEEDBACK + x->num, fb);
    w(OPL_BLOCK + x->num, b0(fp, 1));

    x->freq = freq; x->freqpitched = fp; x->note = note;
    x->time = opl_time++;
    x->keyon = 1; x->sustained = 0;
    st_notes++;
}

static void keyoff(int c, uint8_t note, int sustained)
{
    int v = findvoice(c, note);
    if (v < 0) return;
    if (sustained) { vo[v].sustained = 1; return; }
    w(OPL_BLOCK + vo[v].num, b0(vo[v].freqpitched, 0));
    vo[v].keyon = 0;
    vo[v].time = opl_time;
}

static void keyoffall(int c)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].channel == c) keyoff(c, vo[i].note, 0);
}

static void updatevolpan(int c)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].channel == c) {
            uint32_t modvol, carvol;
            levels(i, &modvol, &carvol);
            w(OPL_TL + vo[i].mod, (uint8_t)modvol);
            w(OPL_TL + vo[i].car, (uint8_t)carvol);
            w(OPL_FEEDBACK + vo[i].num, T(vo[i].timbre)[10] & ch[c].pan);
        }
}

static void updatesustain(int c, uint8_t val)
{
    if (val >= 64) { ch[c].sustained = 1; return; }
    ch[c].sustained = 0;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].channel == c && vo[i].sustained) keyoff(c, vo[i].note, 0);
}

static void updatepitch(int c)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].channel == c) {
            uint32_t fp = calcblock(applypitch(vo[i].freq, ch[c].pitch));
            vo[i].freqpitched = fp;
            w(OPL_BLOCK + vo[i].num, b0(fp, vo[i].keyon));
            w(OPL_FNUM + vo[i].num, (uint8_t)(fp & 0xFF));
        }
}

static void control(int c, uint8_t type, uint8_t data)
{
    switch (type) {
    case 7:  ch[c].volume = volume_map[data >> 2]; updatevolpan(c); break;
    case 8:
    case 10: ch[c].pan = data < 48 ? 0xDF : data > 80 ? 0xEF : 0xFF; updatevolpan(c); break;
    case 64: updatesustain(c, data); break;
    default: if (type >= 120) keyoffall(c); break;
    }
}

static void chan_defaults(void)
{
    for (int i = 0; i < 16; i++) {
        ch[i].timbre = 0; ch[i].pitch = 0; ch[i].volume = 0;
        ch[i].pan = 0xFF; ch[i].sustained = 0;
    }
}

void opl3_ctl_all_off(void)
{
    for (int c = 0; c < 16; c++) keyoffall(c);
}

// the original's midi_reset: every note off, the channels back to power-on
static void reset_all(void)
{
    opl3_ctl_all_off();
    chan_defaults();
}

// GM System On, GM2 On, GS Reset, XG System On
static void sysex(const uint8_t *s, int n)
{
    static const uint8_t gm1[] = { 0x7E, 0x7F, 0x09, 0x01 }, gm2[] = { 0x7E, 0x7F, 0x09, 0x03 };
    static const uint8_t gs[]  = { 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41 };
    static const uint8_t xg[]  = { 0x4C, 0x00, 0x00, 0x7E, 0x00 };
    if ((n == 4 && (!memcmp(s, gm1, 4) || !memcmp(s, gm2, 4)))
        || (n == 9 && !memcmp(s, gs, 9))
        || (n == 7 && s[0] == 0x43 && (s[1] & 0xF0) == 0x10 && !memcmp(s + 2, xg, 5)))
        reset_all();
}

static void event(uint8_t st, uint8_t p1, uint8_t p2)
{
    int c = st & 0x0F;
    switch (st & 0xF0) {
    case 0x90:
        if (p2 > 0) {
            if (c == 9) {
                if (p1 >= OPL3_DRUM_FIRST && p1 <= OPL3_DRUM_LAST)
                    keyon(c, OPL3_DRUMS[p1 - OPL3_DRUM_FIRST][1], OPL3_DRUMS[p1 - OPL3_DRUM_FIRST][0], p2);
            } else
                keyon(c, p1, ch[c].timbre, p2);
            break;
        }
        /* velocity 0: a note off */
        /* fall through */
    case 0x80:
        if (c == 9) {
            if (p1 >= OPL3_DRUM_FIRST && p1 <= OPL3_DRUM_LAST)
                keyoff(c, OPL3_DRUMS[p1 - OPL3_DRUM_FIRST][1], 0);
        } else
            keyoff(c, p1, ch[c].sustained);
        break;
    case 0xB0: control(c, p1, p2); break;
    case 0xC0: if (c != 9) ch[c].timbre = p1; break;
    case 0xE0:
        // the original: (p2 << 9 | p1 << 2) + 0x7FFF in 16 bits, i.e. -32765..32763,
        // centre -1 (its wrap at 0, full down, would turn the bend up: not kept)
        ch[c].pitch = (int32_t)((p2 << 9) | (p1 << 2)) - 0x8001;
        if (ch[c].pitch < -32768) ch[c].pitch = -32768;
        updatepitch(c);
        break;
    default: break;                                    // 0xA0, 0xD0: ignored, as the original
    }
}

// ---- the byte parser -------------------------------------------------------------
static uint8_t run_st, d0, have;
static uint8_t sx[12]; static int sx_n; static int in_sx;

void opl3_ctl_byte(uint8_t b)
{
    if (b >= 0xF8) return;                             // real time: no effect on running status
    if (b & 0x80) {
        if (in_sx && b == 0xF7) sysex(sx, sx_n);
        in_sx = 0;
        if (b == 0xF0) { in_sx = 1; sx_n = 0; run_st = 0; return; }
        run_st = b < 0xF0 ? b : 0;                     // system common clears running status
        have = 0;
        return;
    }
    if (in_sx) { if (sx_n < (int)sizeof sx) sx[sx_n] = b; sx_n++; return; }
    if (!run_st) return;
    uint8_t t = run_st & 0xF0;
    if (t == 0xC0 || t == 0xD0) { event(run_st, b, 0); return; }
    if (!have) { d0 = b; have = 1; return; }
    have = 0;
    event(run_st, d0, b);
}

void opl3_ctl_init(void)
{
    memset(known, 0, sizeof known);
    memset(vo, 0, sizeof vo);
    n_writes = 0; st_notes = st_stolen = 0;
    run_st = 0; have = 0; in_sx = 0;
    w(OPL_LSI, 0x00);
    w(OPL_TIMER, 0x60);
    w(OPL_NTS, 0x00);
    w(OPL_NEW, 0x01);
    w(OPL_4OP, 0x00);
    w(OPL_RHYTHM, 0xC0);
    for (uint32_t i = 0; i <= 0x15; i++) { w(OPL_TL + i, 0x3F); w(OPL_TL + 0x100 + i, 0x3F); }
    for (uint32_t i = 0; i < 9; i++)     { w(OPL_BLOCK + i, 0x00); w(OPL_BLOCK + 0x100 + i, 0x00); }
    for (int i = 0; i < OPL3_VOICES; i++) {
        vo[i].num = (uint32_t)(i % 9);
        vo[i].mod = voice_map[i % 9];
        vo[i].car = voice_map[i % 9] + 3u;
        if (i >= 9) { vo[i].num += 0x100; vo[i].mod += 0x100; vo[i].car += 0x100; }
    }
    chan_defaults();
    opl_time = 1;
}

uint32_t opl3_ctl_stat(int id)
{
    switch (id) {
    case 0: return st_notes;
    case 1: return st_stolen;
    case 2: return n_writes;
    case 3: { uint32_t n = 0; for (int v = 0; v < OPL3_VOICES; v++) n += vo[v].keyon; return n; }
    default: return 0;
    }
}
