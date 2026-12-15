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
// Different from the original, so that nothing clicks or hangs:
//   - A voice that sounded before is faded out in 2 ms (release rate 15)
//     before a new note reprograms it. The chip looks at the key bit once per
//     frame: an off and an on in the same 21 us left the old envelope running,
//     and a new timbre on a voice still ringing was an audible step.
//   - A key stays on for 1 ms at least, so a zero-length drum note sounds.
//   - A note struck again on its channel ends the first one, as on other GM
//     synths; a player that then sends one note off left the other hanging.
//   - CC 121 lifts the pedal, and CC 120..127 also shorten releases that
//     would ring for seconds (CC 120: silence).
//   - A released voice leaves the mix (its output bits off) once its release
//     is over: the chip's silence is 0 / -1 at the voice's pitch, not 0, so
//     the last notes stayed as a faint tone.
// opl3_ctl_tick() runs what is due; the main loop calls it every pass.
// Register writes go out through a shadow copy, so unchanged registers are
// not sent again; the chip's state is the same.
// =============================================================================
#include "opl3_ctl.h"
#include "opl3_bank.h"
#include "bulk_push.h"
#include "rl_hal.h"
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
    uint8_t key;                         // the MIDI key (a drum's note is the mapped one)
    uint8_t pending, offpend;            // a key on / key off still to be written
    uint32_t t;                          // pending: when it is due; else when the key went on (us)
    uint8_t ringing, muted;              // released, its release running / out of the mix
    uint32_t quiet;                      // ringing: when the release is over
} voice_t;

#define FADE_US     2000u                // release rate 15: about -70 dB
#define MIN_ON_US   1000u
#define STOP_RR     8                    // CC 121..127: release rate at least this
// How long a release takes at most (96 dB, at the slowest key scaling), us:
// 27.8 s at rate 1, half of it per step. A carrier with rate 0 would ring for
// ever: cut after that time too.
#define RING_US(rr) (27800000u >> ((rr) > 1 ? (rr) - 1 : 0))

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

// the voice a key holds down: not one only the pedal still holds
static int findvoice(int c, uint8_t key)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].keyon && !vo[i].sustained && vo[i].channel == c && vo[i].key == key) return i;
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

static uint32_t now_us(void) { return (uint32_t)hal_time_us(); }

// a released voice: when it will be silent, by the release rates on the chip
static void ring(int v)
{
    voice_t *x = &vo[v];
    if (x->muted) return;
    uint8_t rr = shadow[x->car >> 8][(OPL_SR + x->car) & 0xFF] & 0x0F;
    uint8_t rm = shadow[x->mod >> 8][(OPL_SR + x->mod) & 0xFF] & 0x0F;
    if ((shadow[x->num >> 8][(OPL_FEEDBACK + x->num) & 0xFF] & 1) && rm < rr) rr = rm;   // additive
    x->ringing = 1;
    x->quiet = now_us() + RING_US(rr);
}

// release rate at least rr, on every operator of the voice that is heard
static void fastrelease(int v, uint8_t rr)
{
    const uint8_t *t = T(vo[v].timbre);
    if ((t[7] & 0x0F) < rr) w(OPL_SR + vo[v].car, (uint8_t)((t[7] & 0xF0) | rr));
    if ((t[10] & 1) && (t[6] & 0x0F) < rr) w(OPL_SR + vo[v].mod, (uint8_t)((t[6] & 0xF0) | rr));
    ring(v);
}

static void chip_keyoff(int v)
{
    w(OPL_BLOCK + vo[v].num, b0(vo[v].freqpitched, 0));
    vo[v].offpend = 0;
    ring(v);
}

// the voice's note onto the chip
static void start(int v)
{
    voice_t *x = &vo[v];
    const uint8_t *t = T(x->timbre);
    uint32_t modvol, carvol;
    x->freqpitched = calcblock(applypitch(x->freq, ch[x->channel].pitch));
    levels(v, &modvol, &carvol);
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
    w(OPL_FNUM + x->num, (uint8_t)(x->freqpitched & 0xFF));
    w(OPL_FEEDBACK + x->num, t[10] & ch[x->channel].pan);
    w(OPL_BLOCK + x->num, b0(x->freqpitched, 1));
    x->pending = x->ringing = x->muted = 0;
    x->t = now_us();
}

static void release(int v)
{
    voice_t *x = &vo[v];
    x->keyon = 0; x->sustained = 0;
    x->time = opl_time;
    if (x->pending || now_us() - x->t < MIN_ON_US) x->offpend = 1;
    else chip_keyoff(v);
}

static void keyon(int c, uint8_t key, uint8_t note, int timbre, uint8_t velocity)
{
    const uint8_t *t = T(timbre);
    uint32_t octave = note / 12;
    uint32_t freq = OPL3_FREQ[note % 12];
    if (octave < 5) freq >>= (5 - octave);
    else if (octave > 5) freq <<= (octave - 5);
    // the original shifts down for either side of octave 4
    if (t[12] < 4) freq >>= (4 - t[12]);
    else if (t[12] > 4) freq >>= (t[12] - 4);
    for (int i = 0; i < OPL3_VOICES; i++)          // the same key again: the old note ends
        if (vo[i].keyon && vo[i].channel == c && vo[i].key == key) release(i);

    int v = allocvoice(timbre);
    voice_t *x = &vo[v];
    int used = x->time != 0;
    if (used && !x->pending) {                     // it may still sound: fade it, then the note
        chip_keyoff(v);
        fastrelease(v, 15);
        x->pending = 1;
        x->t = now_us() + FADE_US;
    }
    x->timbre = (uint8_t)timbre; x->channel = (uint8_t)c; x->velocity = velocity;
    x->freq = freq; x->note = note; x->key = key;
    x->time = opl_time++;
    x->keyon = 1; x->sustained = 0; x->offpend = 0;
    st_notes++;
    if (!used) start(v);
}

static void keyoff(int c, uint8_t key, int sustained)
{
    int v = findvoice(c, key);
    if (v < 0) return;
    if (sustained) vo[v].sustained = 1;
    else release(v);
}

// every note of the channel ends now, ringing ones too
static void keyoffall(int c, uint8_t rr)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].time && vo[i].channel == c) {
            if (vo[i].keyon) vo[i].time = opl_time;
            vo[i].keyon = vo[i].sustained = 0;
            if (vo[i].pending) { vo[i].pending = vo[i].offpend = 0; continue; }   // not started: faded already
            chip_keyoff(i);
            fastrelease(i, rr);
        }
}

void opl3_ctl_tick(void)
{
    uint32_t now = now_us();
    for (int i = 0; i < OPL3_VOICES; i++) {
        if (vo[i].pending) { if ((int32_t)(now - vo[i].t) >= 0) start(i); }
        else if (vo[i].offpend && now - vo[i].t >= MIN_ON_US) chip_keyoff(i);
        else if (vo[i].ringing && (int32_t)(now - vo[i].quiet) >= 0) {
            w(OPL_FEEDBACK + vo[i].num, T(vo[i].timbre)[10] & 0x0F);
            vo[i].ringing = 0; vo[i].muted = 1;
        }
    }
}

static void updatevolpan(int c)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].time && !vo[i].pending && vo[i].channel == c) {      // a pending one takes them at its start
            uint32_t modvol, carvol;
            levels(i, &modvol, &carvol);
            w(OPL_TL + vo[i].mod, (uint8_t)modvol);
            w(OPL_TL + vo[i].car, (uint8_t)carvol);
            if (!vo[i].muted) w(OPL_FEEDBACK + vo[i].num, T(vo[i].timbre)[10] & ch[c].pan);
        }
}

static void updatesustain(int c, uint8_t val)
{
    if (val >= 64) { ch[c].sustained = 1; return; }
    ch[c].sustained = 0;
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].channel == c && vo[i].sustained) release(i);
}

static void updatepitch(int c)
{
    for (int i = 0; i < OPL3_VOICES; i++)
        if (vo[i].time && !vo[i].pending && vo[i].channel == c) {
            uint32_t fp = calcblock(applypitch(vo[i].freq, ch[c].pitch));
            vo[i].freqpitched = fp;
            w(OPL_BLOCK + vo[i].num, b0(fp, vo[i].keyon || vo[i].offpend));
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
    case 120: keyoffall(c, 15); break;
    case 121: ch[c].sustained = 0; keyoffall(c, STOP_RR); break;
    default: if (type > 121) keyoffall(c, STOP_RR); break;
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
    for (int c = 0; c < 16; c++) keyoffall(c, STOP_RR);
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
                    keyon(c, p1, OPL3_DRUMS[p1 - OPL3_DRUM_FIRST][1], OPL3_DRUMS[p1 - OPL3_DRUM_FIRST][0], p2);
            } else
                keyon(c, p1, p1, ch[c].timbre, p2);
            break;
        }
        /* velocity 0: a note off */
        /* fall through */
    case 0x80:
        if (c == 9) {
            if (p1 >= OPL3_DRUM_FIRST && p1 <= OPL3_DRUM_LAST)
                keyoff(c, p1, 0);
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
