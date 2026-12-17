// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// opl3_dmx.c: see opl3_dmx.h. The OPL3 persona's second General MIDI
// driver, with the DMXOPL instruments (the DMX GENMIDI format) from the
// flash block tools/opl3_mkdmx.py writes (layout there). The default driver
// is opl3_ctl.c; main.c switches between the two live.
//
// Per note: one voice, two for a double-voice instrument (the second
// detuned by the record's fine tune). The second voice takes only a free or
// released voice, never steals; a note that needs a voice steals the oldest
// released one, then the oldest second voice of another note, then the
// oldest note. So a busy passage thins the doubled instruments before it
// cuts notes.
//
// Pitch: 1/32 semitone units, the instrument's note offset (or its fixed
// note) plus the pitch bend (RPN 0 range); F-numbers for the card's 48 kHz
// frame rate (the block's SEMI and FRAC tables). Level: the instrument's
// carrier level (and the modulator's, for an additive voice) plus the GM
// law of velocity, volume and expression (the block's ATT table, 0.75 dB
// steps). Pan: the OPL3 has two outputs per channel, so a part is left
// (pan <= 42), right (>= 86) or both.
//
// Channel 10 plays the 47 GM percussion sounds (notes 35..81) and ignores
// program changes. Integer only, no allocation; the register writes go out
// through a shadow copy, so unchanged registers are not sent again.
//
// As in opl3_ctl.c, a voice that sounded before fades for 2 ms before a new
// note reprograms it, a key stays on for 1 ms at least, and the mode messages
// (CC 123..127) shorten long releases, and a voice leaves the mix once its
// release is over. opl3_dmx_tick() runs what is due.
// =============================================================================
#include "opl3_dmx.h"
#include "opl3_ctl.h"
#include "fw_check.h"
#include "bulk_push.h"
#include "rl_hal.h"
#include <string.h>

// ---- registers -------------------------------------------------------------------
static uint8_t shadow[2][256];
static uint8_t known[2][256 / 8];
static uint32_t n_writes;

static void w(int bank, uint8_t reg, uint8_t val)
{
    uint8_t bit = (uint8_t)(1u << (reg & 7));
    if ((known[bank][reg >> 3] & bit) && shadow[bank][reg] == val) return;
    shadow[bank][reg] = val;
    known[bank][reg >> 3] |= bit;
    bulk_write_halfword(OPL3_REG_HW | ((uint32_t)bank << 8) | reg, val);
    n_writes++;
}

// voice v: bank v / 9, channel c = v % 9, its modulator slot offset, carrier + 3
static inline int vbank(int v) { return v / 9; }
static inline int vch(int v)   { return v % 9; }
static inline uint8_t vmod(int v) { int c = v % 9; return (uint8_t)(c % 3 + 8 * (c / 3)); }

// ---- the flash block (tools/opl3_mkdmx.py) ----------------------------------------
#define OPL3_DRUM_FIRST  35
#define OPL3_DRUM_LAST   81
static const uint16_t *OPL3_SEMI, *OPL3_FRAC;
static const uint8_t  *OPL3_ATT;
static const uint8_t (*OPL3_BANK)[25];

int opl3_dmx_check(const uint8_t *blk, uint32_t max)
{
    const uint32_t *h = (const uint32_t *)blk;
    uint32_t n = OPL3_DMX_PAYLOAD;
    return max >= OPL3_DMX_HDR + n && h[0] == OPL3_DMX_MAGIC && h[1] == 1 && h[2] == OPL3_DMX_INSTR
        && h[3] == n && rl_crc32(0, blk + OPL3_DMX_HDR, n) == h[4];
}

// the text behind the payload, up to a comma: "DMXOPL, GENMIDI.op2 ..."
int opl3_dmx_name(const uint8_t *blk, char name[17])
{
    const uint8_t *t = blk + OPL3_DMX_HDR + OPL3_DMX_PAYLOAD;
    int n = 0;
    while (n < 16 && t[n] >= 0x20 && t[n] < 0x7F && t[n] != ',') { name[n] = (char)t[n]; n++; }
    name[n] = 0;
    return n;
}

// ---- state -----------------------------------------------------------------------
typedef struct {
    uint8_t prog, vol, expr, pan, sus;
    uint8_t rpn_msb, rpn_lsb;
    uint8_t range_semi, range_cent;      // pitch bend range (RPN 0)
    int16_t bend;                        // -8192..8191
} chan_t;

enum { V_FREE = 0, V_ON = 1, V_OFF = 2 };
typedef struct {
    uint8_t state, ch, key, vel, held, sub;
    uint8_t inst;
    uint8_t mod_lvl, car_lvl;            // instrument levels (0x40 bits 5:0), before the MIDI levels
    uint8_t mod_ksl, car_ksl;            // 0x40 bits 7:6
    uint8_t fb;                          // 0xC0 bits 3:0 (bit 0: additive)
    int16_t pitch;                       // 1/32 semitones, without the bend
    uint32_t age;
    uint8_t used;                        // sounded since the init
    uint8_t pending, offpend;            // a key on / key off still to be written
    uint32_t t;                          // pending: when it is due; else when the key went on (us)
    uint8_t ringing, muted;              // released, its release running / out of the mix
    uint32_t quiet;                      // ringing: when the release is over
} voice_t;

#define FADE_US     2000u                // release rate 15: about -70 dB
#define MIN_ON_US   1000u
#define STOP_RR     8                    // CC 123..127: release rate at least this
// How long a release takes at most (96 dB, at the slowest key scaling), us:
// 27.8 s at rate 1, half of it per step. A carrier with rate 0 would ring for
// ever: cut after that time too.
#define RING_US(rr) (27800000u >> ((rr) > 1 ? (rr) - 1 : 0))

static chan_t  ch[16];
static voice_t vo[OPL3_VOICES];
static uint32_t clock_n;                 // allocation age
static uint32_t st_notes, st_stolen;

// ---- voice programming -------------------------------------------------------------
// packed record (tools/opl3_mkbank.py): [0] flags, [1] fine tune, [2] fixed note, voices at 3 and 14
static const uint8_t *voice_rec(int inst, int sub) { return &OPL3_BANK[inst][3 + 11 * sub]; }

static uint8_t pan_bits(int c)
{
    uint8_t p = ch[c].pan;
    return p <= 42 ? 0x10 : p >= 86 ? 0x20 : 0x30;   // OPL3: 0x10 output A (left), 0x20 B (right)
}

static void set_level(int v)
{
    voice_t *x = &vo[v];
    int att = OPL3_ATT[x->vel] + OPL3_ATT[ch[x->ch].vol] + OPL3_ATT[ch[x->ch].expr];
    int car = x->car_lvl + att; if (car > 63) car = 63;
    int mod = x->mod_lvl;
    if (x->fb & 1) { mod += att; if (mod > 63) mod = 63; }    // additive: both operators sound
    int b = vbank(v); uint8_t m = vmod(v);
    w(b, (uint8_t)(0x40 + m), (uint8_t)(x->mod_ksl | mod));
    w(b, (uint8_t)(0x43 + m), (uint8_t)(x->car_ksl | car));
}

static void set_pan(int v)
{
    if (vo[v].muted) return;
    w(vbank(v), (uint8_t)(0xC0 + vch(v)), (uint8_t)(vo[v].fb | pan_bits(vo[v].ch)));
}

// key-on state and frequency; key = 0 writes the frequency with the key off
static void set_freq(int v, int key)
{
    voice_t *x = &vo[v];
    const chan_t *c = &ch[x->ch];
    int32_t range = (int32_t)c->range_semi * 32 + (int32_t)c->range_cent * 32 / 100;
    int32_t p = x->pitch + (int32_t)c->bend * range / 8192;
    if (p < 0) p = 0;
    if (p > 128 * 32 - 1) p = 128 * 32 - 1;
    int oct = p / 384, k = p % 384;
    uint32_t fx = (uint32_t)OPL3_SEMI[k / 32] * OPL3_FRAC[k % 32];   // F-number x 2^21 at octave 0, block 0
    uint32_t f; int blk = 0;
    for (;;) {                           // F = fx x 2^oct / 2^(21 + blk), rounded, into 10 bits
        int sh = 21 + blk - oct;
        f = (fx + (1u << (sh - 1))) >> sh;
        if (f <= 1023 || blk == 7) break;
        blk++;
    }
    if (f > 1023) f = 1023;
    int b = vbank(v), cc = vch(v);
    w(b, (uint8_t)(0xA0 + cc), (uint8_t)(f & 0xFF));
    w(b, (uint8_t)(0xB0 + cc), (uint8_t)((key ? 0x20 : 0) | (blk << 2) | (f >> 8)));
}

static uint32_t now_us(void) { return (uint32_t)hal_time_us(); }

// a released voice: when it will be silent, by the release rates on the chip
static void ring(int v)
{
    voice_t *x = &vo[v];
    if (x->muted) return;
    int b = vbank(v); uint8_t m = vmod(v);
    uint8_t rr = shadow[b][0x83 + m] & 0x0F, rm = shadow[b][0x80 + m] & 0x0F;
    if ((shadow[b][0xC0 + vch(v)] & 1) && rm < rr) rr = rm;      // additive
    x->ringing = 1;
    x->quiet = now_us() + RING_US(rr);
}

static void key_off(int v)
{
    int b = vbank(v), cc = vch(v);
    if (known[b][(0xB0 + cc) >> 3] & (1u << ((0xB0 + cc) & 7)))
        w(b, (uint8_t)(0xB0 + cc), (uint8_t)(shadow[b][0xB0 + cc] & ~0x20));
    else
        w(b, (uint8_t)(0xB0 + cc), 0);
    ring(v);
}

// release rate at least rr, on every operator of the voice that is heard
static void fastrelease(int v, uint8_t rr)
{
    int b = vbank(v); uint8_t car = (uint8_t)(0x83 + vmod(v)), mod = (uint8_t)(0x80 + vmod(v));
    if ((shadow[b][car] & 0x0F) < rr) w(b, car, (uint8_t)((shadow[b][car] & 0xF0) | rr));
    if ((vo[v].fb & 1) && (shadow[b][mod] & 0x0F) < rr) w(b, mod, (uint8_t)((shadow[b][mod] & 0xF0) | rr));
    ring(v);
}

// silence at once: key off, fastest release, both operators at -47 dB
static void cut(int v)
{
    int b = vbank(v); uint8_t m = vmod(v);
    key_off(v);
    w(b, (uint8_t)(0x80 + m), 0x0F);
    w(b, (uint8_t)(0x83 + m), 0x0F);
    w(b, (uint8_t)(0x40 + m), 0x3F);
    w(b, (uint8_t)(0x43 + m), 0x3F);
    vo[v].state = V_FREE;
    vo[v].pending = vo[v].offpend = 0;
    ring(v);
}

// the voice's note onto the chip
static void start(int v)
{
    voice_t *x = &vo[v];
    const uint8_t *d = voice_rec(x->inst, x->sub);
    int b = vbank(v); uint8_t m = vmod(v);
    w(b, (uint8_t)(0x20 + m), d[0]);
    w(b, (uint8_t)(0x60 + m), d[1]);
    w(b, (uint8_t)(0x80 + m), d[2]);
    w(b, (uint8_t)(0xE0 + m), d[8] & 7);
    w(b, (uint8_t)(0x23 + m), d[4]);
    w(b, (uint8_t)(0x63 + m), d[5]);
    w(b, (uint8_t)(0x83 + m), d[6]);
    w(b, (uint8_t)(0xE3 + m), (d[8] >> 4) & 7);
    x->pending = x->ringing = x->muted = 0;
    set_level(v);
    set_pan(v);
    set_freq(v, 1);
    x->t = now_us();
}

static void program(int v, int c, int key, int vel, int inst, int sub)
{
    const uint8_t *r = &OPL3_BANK[inst][0];
    const uint8_t *d = voice_rec(inst, sub);
    voice_t *x = &vo[v];
    int used = x->used;
    if (used && !x->pending) {           // it may still sound: fade it, then the note
        key_off(v);
        fastrelease(v, 15);
        x->pending = 1;
        x->t = now_us() + FADE_US;
    }
    x->used = 1; x->offpend = 0;
    x->state = V_ON; x->ch = (uint8_t)c; x->key = (uint8_t)key; x->vel = (uint8_t)vel;
    x->held = 0; x->sub = (uint8_t)sub; x->inst = (uint8_t)inst;
    x->mod_ksl = d[3] & 0xC0; x->mod_lvl = d[3] & 0x3F;
    x->car_ksl = d[7] & 0xC0; x->car_lvl = d[7] & 0x3F;
    x->fb = d[9] & 0x0F;
    int note = (r[0] & 1) ? r[2] : key + (int8_t)d[10];
    while (note < 0) note += 12;
    while (note > 127) note -= 12;
    x->pitch = (int16_t)(note * 32 + (sub ? r[1] / 2 - 64 : 0));
    x->age = ++clock_n;
    if (!used) start(v);
}

// a voice for a new note; steal = 0: only a free or released one (-1 if none)
static int alloc_voice(int steal)
{
    int best = -1;
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].state == V_FREE) return v;
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].state == V_OFF && (best < 0 || vo[v].age < vo[best].age)) best = v;
    if (best >= 0 || !steal) return best;
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].sub && (best < 0 || vo[v].age < vo[best].age)) best = v;
    if (best < 0)
        for (int v = 0; v < OPL3_VOICES; v++)
            if (best < 0 || vo[v].age < vo[best].age) best = v;
    st_stolen++;
    return best;
}

static void release(int v)
{
    if (vo[v].pending || now_us() - vo[v].t < MIN_ON_US) vo[v].offpend = 1;
    else key_off(v);
    vo[v].state = V_OFF;
    vo[v].held = 0;
    vo[v].age = ++clock_n;
}

// ---- MIDI events -----------------------------------------------------------------
static void note_off(int c, int key)
{
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].state == V_ON && vo[v].ch == c && vo[v].key == key) {
            if (ch[c].sus) vo[v].held = 1;
            else release(v);
        }
}

static void note_on(int c, int key, int vel)
{
    if (vel == 0) { note_off(c, key); return; }
    int inst;
    if (c == 9) {
        if (key < OPL3_DRUM_FIRST || key > OPL3_DRUM_LAST) return;
        inst = 128 + key - OPL3_DRUM_FIRST;
    } else
        inst = ch[c].prog;
    for (int v = 0; v < OPL3_VOICES; v++)       // the same key again: the old one ends
        if (vo[v].state == V_ON && vo[v].ch == c && vo[v].key == key) release(v);
    st_notes++;
    int v = alloc_voice(1);
    program(v, c, key, vel, inst, 0);
    if (OPL3_BANK[inst][0] & 4) {
        int v2 = alloc_voice(0);
        if (v2 >= 0) program(v2, c, key, vel, inst, 1);
    }
}

static void for_chan(int c, void (*fn)(int))
{
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].state != V_FREE && !vo[v].pending && vo[v].ch == c) fn(v);   // a pending one: at its start
}
static void refreq(int v) { set_freq(v, vo[v].state == V_ON || vo[v].offpend); }

static void sustain_off(int c)
{
    for (int v = 0; v < OPL3_VOICES; v++)
        if (vo[v].state == V_ON && vo[v].ch == c && vo[v].held) release(v);
}

static void chan_reset(int c)
{
    chan_t *x = &ch[c];
    x->prog = 0; x->vol = 100; x->expr = 127; x->pan = 64; x->sus = 0;
    x->rpn_msb = x->rpn_lsb = 127;
    x->range_semi = 2; x->range_cent = 0;
    x->bend = 0;
}

static void control(int c, int cc, int val)
{
    chan_t *x = &ch[c];
    switch (cc) {
    case 6:   if (x->rpn_msb == 0 && x->rpn_lsb == 0) { x->range_semi = (uint8_t)(val > 24 ? 24 : val); for_chan(c, refreq); } break;
    case 38:  if (x->rpn_msb == 0 && x->rpn_lsb == 0) { x->range_cent = (uint8_t)(val > 99 ? 99 : val); for_chan(c, refreq); } break;
    case 7:   x->vol = (uint8_t)val;  for_chan(c, set_level); break;
    case 11:  x->expr = (uint8_t)val; for_chan(c, set_level); break;
    case 10:  x->pan = (uint8_t)val;  for_chan(c, set_pan); break;
    case 64:  x->sus = val >= 64; if (!x->sus) sustain_off(c); break;
    case 98: case 99: x->rpn_msb = x->rpn_lsb = 127; break;   // an NRPN: data entry is not ours
    case 100: x->rpn_lsb = (uint8_t)val; break;
    case 101: x->rpn_msb = (uint8_t)val; break;
    case 120: for (int v = 0; v < OPL3_VOICES; v++) if (vo[v].state != V_FREE && vo[v].ch == c) cut(v); break;
    case 121:
        x->expr = 127; x->bend = 0; x->rpn_msb = x->rpn_lsb = 127;
        x->sus = 0; sustain_off(c);
        for_chan(c, set_level); for_chan(c, refreq);
        break;
    case 123: case 124: case 125: case 126: case 127:
        for (int v = 0; v < OPL3_VOICES; v++)
            if (vo[v].state != V_FREE && vo[v].ch == c) {       // ringing ones too
                if (vo[v].pending) { vo[v].pending = vo[v].offpend = 0; vo[v].state = V_FREE; continue; }
                if (vo[v].state == V_ON) vo[v].age = ++clock_n;
                vo[v].state = V_OFF; vo[v].held = 0; vo[v].offpend = 0;
                key_off(v);
                fastrelease(v, STOP_RR);
            }
        break;
    default: break;
    }
}

static void reset_all(void)
{
    opl3_dmx_all_off();
    for (int c = 0; c < 16; c++) chan_reset(c);
}

// GM System On, GM2 On, GS Reset, XG System On
static void sysex(const uint8_t *s, int n)
{
    static const uint8_t gm1[] = { 0x7E, 0x7F, 0x09, 0x01 }, gm2[] = { 0x7E, 0x7F, 0x09, 0x03 };
    static const uint8_t gs[]  = { 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41 };
    static const uint8_t xg[]  = { 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00 };
    if ((n == 4 && (!memcmp(s, gm1, 4) || !memcmp(s, gm2, 4)))
        || (n == 9 && !memcmp(s, gs, 9))
        || (n == 7 && (s[0] == 0x43 && (s[1] & 0xF0) == 0x10) && !memcmp(s + 2, xg + 2, 5)))
        reset_all();
}

// ---- the byte parser -------------------------------------------------------------
static uint8_t run_st, d0, have;
static uint8_t sx[12]; static int sx_n; static int in_sx;

void opl3_dmx_byte(uint8_t b)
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
    int c = run_st & 0x0F, t = run_st & 0xF0;
    if (t == 0xC0 || t == 0xD0) {                      // one data byte
        if (t == 0xC0 && c != 9) ch[c].prog = b;
        return;
    }
    if (!have) { d0 = b; have = 1; return; }
    have = 0;
    switch (t) {
    case 0x80: note_off(c, d0); break;
    case 0x90: note_on(c, d0, b); break;
    case 0xB0: control(c, d0, b); break;
    case 0xE0: ch[c].bend = (int16_t)(((b << 7) | d0) - 8192); for_chan(c, refreq); break;
    default: break;                                    // 0xA0 polyphonic pressure
    }
}

void opl3_dmx_tick(void)
{
    uint32_t now = now_us();
    for (int v = 0; v < OPL3_VOICES; v++) {
        voice_t *x = &vo[v];
        if (x->pending) { if ((int32_t)(now - x->t) >= 0) start(v); }
        else if (x->offpend && now - x->t >= MIN_ON_US) { key_off(v); x->offpend = 0; }
        else if (x->ringing && (int32_t)(now - x->quiet) >= 0) {
            w(vbank(v), (uint8_t)(0xC0 + vch(v)), (uint8_t)(shadow[vbank(v)][0xC0 + vch(v)] & 0x0F));
            x->ringing = 0; x->muted = 1;
        }
    }
}

void opl3_dmx_all_off(void)
{
    for (int v = 0; v < OPL3_VOICES; v++) cut(v);
}

void opl3_dmx_init(const uint8_t *blk)
{
    const uint8_t *p = blk + OPL3_DMX_HDR;
    OPL3_SEMI = (const uint16_t *)p;
    OPL3_FRAC = (const uint16_t *)(p + 24);
    OPL3_ATT  = p + 88;
    OPL3_BANK = (const uint8_t (*)[25])(p + 216);
    memset(known, 0, sizeof known);
    memset(vo, 0, sizeof vo);
    n_writes = 0; clock_n = 0; st_notes = st_stolen = 0;
    run_st = 0; have = 0; in_sx = 0;
    w(1, 0x05, 0x01);                                  // OPL3 mode
    w(1, 0x04, 0x00);                                  // no 4-operator channels
    w(0, 0x01, 0x20);                                  // waveform select (OPL2 compatibility bit)
    w(0, 0x08, 0x00);
    w(0, 0xBD, 0x00);                                  // no rhythm mode, shallow vibrato / tremolo
    for (int v = 0; v < OPL3_VOICES; v++) {
        w(vbank(v), (uint8_t)(0xA0 + vch(v)), 0);
        cut(v);
    }
    for (int c = 0; c < 16; c++) chan_reset(c);
}

uint32_t opl3_dmx_stat(int id)
{
    switch (id) {
    case 0: return st_notes;
    case 1: return st_stolen;
    case 2: return n_writes;
    case 3: { uint32_t n = 0; for (int v = 0; v < OPL3_VOICES; v++) n += vo[v].state == V_ON; return n; }
    default: return 0;
    }
}
