// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_opl3dmx.c: host test of core/opl3_dmx.c, the OPL3 persona's DMXOPL
// driver, on the flash block tools/opl3_mkdmx.py writes (build/opl3-dmxopl.bin,
// or the path given). The block check: a damaged block is refused. The bulk link is a register file here; the checks read the chip's state
// from it: OPL3 mode, key-on bits, pitches (from F-number and block at
// 48 kHz), levels, pan, voice stealing, sustain, drums, pitch bend, resets.
#include "../../fw/rp2040/core/opl3_ctl.h"
#include "../../fw/rp2040/core/opl3_dmx.h"
#include <stdint.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t blk[8192];
static const uint8_t *OPL3_ATT;
static const uint8_t (*OPL3_BANK)[25];

static uint8_t reg[2][256];
static unsigned n_bad;

// the firmware's clock, by hand: settle() runs the main loop's tick for 10 ms
static uint64_t t_us = 1000;
uint64_t hal_time_us(void) { return t_us; }
static void settle(void) { for (int i = 0; i < 100; i++) { t_us += 100; opl3_dmx_tick(); } }
static unsigned rises[OPL3_VOICES];              // key ons the chip can see
static uint64_t off_at[OPL3_VOICES], shortest = ~0ull;   // shortest time a key was off before an on
void bulk_write_halfword(uint32_t hw, uint16_t d)
{
    if ((hw & ~0x1FFu) != OPL3_REG_HW || d > 0xFF) { n_bad++; return; }
    if ((hw & 0xF0) == 0xB0 && (hw & 0xF) < 9) {
        int v = (int)((hw >> 8) & 1) * 9 + (int)(hw & 0xF), was = reg[v / 9][0xB0 + v % 9] & 0x20;
        if (was && !(d & 0x20)) off_at[v] = t_us;
        if (!was && (d & 0x20)) { rises[v]++; if (off_at[v] && t_us - off_at[v] < shortest) shortest = t_us - off_at[v]; }
    }
    reg[(hw >> 8) & 1][hw & 0xFF] = (uint8_t)d;
}

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static int burst;                  // 1: messages back to back, no time in between
static void send(int n, ...)
{
    va_list ap; va_start(ap, n);
    for (int i = 0; i < n; i++) opl3_dmx_byte((uint8_t)va_arg(ap, int));
    va_end(ap);
    if (!burst) settle();
}

static int keyed(int v) { return (reg[v / 9][0xB0 + v % 9] & 0x20) != 0; }
static int n_keyed(void) { int n = 0; for (int v = 0; v < OPL3_VOICES; v++) n += keyed(v); return n; }
static double freq(int v)
{
    int b = v / 9, c = v % 9;
    int fnum = reg[b][0xA0 + c] | ((reg[b][0xB0 + c] & 3) << 8), blk = (reg[b][0xB0 + c] >> 2) & 7;
    return fnum * 48000.0 * (1 << blk) / 1048576.0;
}
static int first_keyed(void) { for (int v = 0; v < OPL3_VOICES; v++) if (keyed(v)) return v; return -1; }
static double note_hz(double n) { return 440.0 * pow(2.0, (n - 69) / 12.0); }

int main(int argc, char **argv)
{
    const char *path = argc > 1 ? argv[1] : "../../build/opl3-dmxopl.bin";
    FILE *f = fopen(path, "rb");
    if (!f) { printf("FAIL: %s not found\n", path); return 1; }
    size_t n = fread(blk, 1, sizeof blk, f);
    fclose(f);
    CHECK(opl3_dmx_check(blk, (uint32_t)n), "%s: block refused", path);
    blk[100] ^= 1;
    CHECK(!opl3_dmx_check(blk, (uint32_t)n), "a damaged block was taken");
    blk[100] ^= 1;
    CHECK(!opl3_dmx_check(blk, 64), "a short block was taken");
    static uint8_t blank[8192];
    memset(blank, 0xFF, sizeof blank);
    CHECK(!opl3_dmx_check(blank, sizeof blank), "erased flash was taken");
    char name[17];
    opl3_dmx_name(blk, name);
    CHECK(!strcmp(name, argc > 2 ? argv[2] : "DMXOPL"), "name %s", name);
    if (argc > 2) {                      // a set of the user's: every program and drum plays, nothing hangs
        opl3_dmx_init(blk);
        for (int p = 0; p < 128; p++) { send(2, 0xC0, p); send(3, 0x90, p, 100); send(3, 0x99, p, 100); settle(); send(3, 0x80, p, 0); send(3, 0x89, p, 0); settle(); }
        opl3_dmx_all_off();
        CHECK(opl3_dmx_stat(0) >= 128 + 47 && opl3_dmx_stat(3) == 0, "%u notes, %u still keyed", opl3_dmx_stat(0), opl3_dmx_stat(3));
        printf(fails ? "UNIT-OPL3-SET-FAIL\n" : "UNIT-OPL3-SET-PASS\n");
        return fails != 0;
    }
    OPL3_ATT = blk + OPL3_DMX_HDR + 88;
    OPL3_BANK = (const uint8_t (*)[25])(blk + OPL3_DMX_HDR + 216);
    opl3_dmx_init(blk);
    CHECK(reg[1][0x05] == 1, "OPL3 mode bit not set");
    CHECK(n_keyed() == 0, "voices keyed after init");

    // program 80 (Lead 1, square) on channel 1, A4: pitch from its record
    send(2, 0xC0, 80);
    send(3, 0x90, 69, 100);
    int v = first_keyed();
    CHECK(v >= 0, "A4 not keyed");
    if (v >= 0) {
        const uint8_t *r = OPL3_BANK[80];
        int off = (int8_t)r[3 + 10];
        double want = (r[0] & 1) ? note_hz(r[2]) : note_hz(69 + off), got = freq(v);
        CHECK(fabs(got / want - 1) < 0.002, "A4 at %.2f Hz, want %.2f", got, want);
        // the level: carrier level + 40 log10 law of velocity 100 and volume 100
        int car = reg[v / 9][0x43 + (v % 9) % 3 + 8 * ((v % 9) / 3)] & 0x3F;
        int want_car = (r[3 + 7] & 0x3F) + OPL3_ATT[100] + OPL3_ATT[100] + OPL3_ATT[127];
        if (want_car > 63) want_car = 63;
        CHECK(car == want_car, "carrier level %d, want %d", car, want_car);
        CHECK((reg[v / 9][0xC0 + v % 9] & 0x30) == 0x30, "centre pan is not both outputs");
        // pitch bend up full: + 2 semitones (8191/8192 of it)
        send(3, 0xE0, 0x7F, 0x7F);
        CHECK(fabs(freq(v) / (want * pow(2.0, 2.0 * 8191 / 8192 / 12)) - 1) < 0.002, "bend +2: %.2f Hz", freq(v));
        send(3, 0xE0, 0x00, 0x40);
        CHECK(fabs(freq(v) / want - 1) < 0.002, "bend centre: %.2f Hz", freq(v));
        // pan hard left
        send(3, 0xB0, 10, 0);
        CHECK((reg[v / 9][0xC0 + v % 9] & 0x30) == 0x10, "pan 0 is not output A");
        send(3, 0xB0, 10, 64);
    }
    send(3, 0x80, 69, 0);
    CHECK(n_keyed() == 0, "note off left %d voices keyed", n_keyed());

    // pitch across the keyboard: every key of a pitched single-voice program,
    // F-number quantization included (coarsest at the bottom, block 0), up to
    // the chip's top (F-number 1023, block 7: 5994 Hz at 48 kHz, note 114.x)
    {
        int prg = -1;
        for (int p = 0; p < 128 && prg < 0; p++) if (!(OPL3_BANK[p][0] & 5)) prg = p;
        const uint8_t *r = OPL3_BANK[prg];
        int off = (int8_t)r[3 + 10], bad = 0; double worst = 0;
        send(2, 0xC5, prg);
        for (int n = 0; n < 128; n++) {
            int note = n + off;
            while (note < 0) note += 12;
            while (note > 127) note -= 12;
            if (note > 114) continue;
            send(3, 0x95, n, 100);
            int u = first_keyed();
            double e = u < 0 ? 1 : fabs(freq(u) / note_hz(note) - 1);
            if (e > worst) worst = e;
            if (e > 0.003) { bad++; printf("  key %d (note %d): %.2f Hz, want %.2f\n", n, note, u < 0 ? 0 : freq(u), note_hz(note)); }
            send(3, 0x85, n, 0);
        }
        CHECK(bad == 0, "%d keys out of tune (worst %.4f)", bad, worst);
        printf("pitch: worst error %.3f %% up to note 114\n", worst * 100);
    }

    // note on with velocity 0 is a note off
    send(3, 0x90, 60, 90); send(2, 60, 0);         // running status
    CHECK(n_keyed() == 0, "velocity-0 note on did not release");

    // sustain pedal holds, its release lets go
    send(3, 0xB0, 64, 127);
    send(3, 0x90, 64, 90); send(3, 0x80, 64, 0);
    CHECK(n_keyed() >= 1, "sustained note released");
    send(3, 0xB0, 64, 0);
    CHECK(n_keyed() == 0, "pedal release left voices keyed");

    // polyphony: 30 notes at once on a single-voice program, never more than 18 voices
    int single = -1;
    for (int p = 0; p < 128 && single < 0; p++) if (!(OPL3_BANK[p][0] & 4)) single = p;
    send(2, 0xC1, single);
    for (int n = 40; n < 70; n++) send(3, 0x91, n, 100);
    CHECK(n_keyed() == OPL3_VOICES, "%d voices keyed for 30 notes", n_keyed());
    CHECK(opl3_dmx_stat(1) >= 12, "only %u voices stolen", opl3_dmx_stat(1));
    send(3, 0xB1, 123, 0);
    CHECK(n_keyed() == 0, "All Notes Off left %d keyed", n_keyed());

    // double-voice instruments thin before they cut: 9 doubled notes fill 18 voices,
    // a 10th note takes a second voice, not a first one
    int dbl = -1;
    for (int p = 0; p < 128 && dbl < 0; p++) if (OPL3_BANK[p][0] & 4) dbl = p;
    send(2, 0xC2, dbl);
    for (int n = 50; n < 59; n++) send(3, 0x92, n, 100);
    CHECK(n_keyed() == OPL3_VOICES, "9 doubled notes keyed %d voices", n_keyed());
    send(3, 0x92, 70, 100);
    {   // every one of the 10 keys still sounds at its own pitch (a first voice)
        const uint8_t *r = OPL3_BANK[dbl];
        int off = (int8_t)r[3 + 10], missing = 0;
        for (int n = 50; n <= 70; n += (n == 58 ? 12 : 1)) {
            double want = (r[0] & 1) ? note_hz(r[2]) : note_hz(n + off);
            int found = 0;
            for (int u = 0; u < OPL3_VOICES; u++) if (keyed(u) && fabs(freq(u) / want - 1) < 0.002) found = 1;
            if (!found) missing++;
        }
        CHECK(missing == 0 && n_keyed() == OPL3_VOICES, "%d of 10 doubled notes lost their first voice", missing);
    }
    send(3, 0xB2, 120, 0);
    CHECK(n_keyed() == 0, "All Sound Off left %d keyed", n_keyed());

    // drums: note 36 sounds, 30 and 90 have no instrument, program changes are ignored
    send(2, 0xC9, 40);
    send(3, 0x99, 36, 100);
    CHECK(n_keyed() >= 1, "kick not keyed");
    send(3, 0x99, 30, 100); send(3, 0x99, 90, 100);
    CHECK(n_keyed() == ((OPL3_BANK[128 + 36 - 35][0] & 4) ? 2 : 1), "drum notes outside 35..81 keyed something");
    send(3, 0x89, 36, 0);
    CHECK(n_keyed() == 0, "kick still keyed after its note off");

    // GM System On cuts everything and resets the channels
    send(3, 0x90, 60, 100); send(3, 0x90, 64, 100);
    send(6, 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7);
    CHECK(n_keyed() == 0, "GM reset left %d keyed", n_keyed());

    // real-time bytes inside a message do not break running status
    send(5, 0x90, 60, 0xF8, 100, 0xFE);
    CHECK(n_keyed() >= 1, "note with a clock byte inside not keyed");
    send(3, 0x90, 60, 0);

    // a stolen voice: its key is off for two frames at least, so the chip retriggers
    burst = 1;
    for (int n = 30; n < 80; n++) { send(3, 0x94, n, 100); t_us += 30; }
    settle();
    CHECK(shortest >= 1500, "a voice was keyed again %u us after its key off", (unsigned)shortest);
    CHECK(n_keyed() == OPL3_VOICES, "%d voices keyed after the burst", n_keyed());
    // a player's stop: a note off for every key of every channel, back to back
    for (int c = 0; c < 16; c++) for (int n = 0; n < 128; n++) send(3, 0x80 | c, n, 0);
    settle();
    CHECK(n_keyed() == 0, "%d voices hang after a burst of note offs", n_keyed());
    // a zero-length drum note sounds
    unsigned r0 = 0, r1 = 0;
    for (int i = 0; i < OPL3_VOICES; i++) r0 += rises[i];
    send(3, 0x99, 38, 100); send(3, 0x89, 38, 0);
    settle();
    for (int i = 0; i < OPL3_VOICES; i++) r1 += rises[i];
    CHECK(r1 > r0 && n_keyed() == 0, "zero-length note: %u key ons, %d still keyed", r1 - r0, n_keyed());
    burst = 0;
    // the same key twice, one note off: nothing hangs, with and without the pedal
    send(3, 0x95, 60, 100); send(3, 0x95, 60, 100); send(3, 0x85, 60, 0);
    CHECK(n_keyed() == 0, "a key struck twice hangs");
    send(3, 0xB5, 64, 127);
    send(3, 0x95, 60, 100); send(3, 0x85, 60, 0); send(3, 0x95, 60, 100); send(3, 0x85, 60, 0);
    send(3, 0xB5, 64, 0);
    CHECK(n_keyed() == 0, "a key struck twice under the pedal hangs");
    // CC 121 lifts the pedal
    send(3, 0xB5, 64, 127); send(3, 0xB5, 121, 0);
    send(3, 0x95, 60, 100); send(3, 0x85, 60, 0);
    CHECK(n_keyed() == 0, "the pedal is still down after CC 121");
    // All Notes Off ends a slow release too
    for (int c = 0; c < 16; c++) send(3, 0xB0 | c, 123, 0);
    for (int p = 0; p < 128; p++) {
        send(2, 0xC6, p); send(3, 0x96, 60, 100); send(3, 0x86, 60, 0); send(3, 0xB6, 123, 0);
        for (int i = 0; i < OPL3_VOICES; i++)
            if (rises[i] && (reg[i / 9][0x80 + i % 9 % 3 + 8 * (i % 9 / 3) + 3] & 15) < 8) { CHECK(0, "program %d rings on after CC 123", p); break; }
    }

    // a released voice leaves the mix once its release is over, also after a
    // volume or pan change, and a new note is back in it
    for (int c = 0; c < 16; c++) send(3, 0xB0 | c, 123, 0);
    for (int i = 0; i < 40; i++) settle();
    #define IN_MIX(i) (rises[i] && (reg[(i) / 9][0xC0 + (i) % 9] & 0x30))
    for (int i = 0; i < OPL3_VOICES; i++) CHECK(!IN_MIX(i), "voice %d still in the mix 400 ms after the stop", i);
    for (int c = 0; c < 16; c++) { send(3, 0xB0 | c, 10, 64); send(3, 0xB0 | c, 7, 100); }
    for (int i = 0; i < OPL3_VOICES; i++) CHECK(!IN_MIX(i), "voice %d back in the mix by a controller", i);
    for (int p = 0; p < 128; p++) {
        send(2, 0xC6, p); send(3, 0x96, 60, 100);
        int u = first_keyed();
        CHECK(u >= 0 && IN_MIX(u), "program %d: a new note is not in the mix", p);
        send(3, 0x86, 60, 0);
        if (p == 9) CHECK(IN_MIX(u), "a slow release was cut at once");
    }
    for (int i = 0; i < 3000; i++) settle();        // 30 s
    for (int i = 0; i < OPL3_VOICES; i++) CHECK(!IN_MIX(i), "voice %d rings without end", i);

    CHECK(n_bad == 0, "%u writes outside the OPL3 window", n_bad);
    printf("opl3_dmx: %u notes, %u stolen, %u register writes\n", opl3_dmx_stat(0), opl3_dmx_stat(1), opl3_dmx_stat(2));
    if (fails) { printf("UNIT-OPL3-FAIL: %d\n", fails); return 1; }
    printf("UNIT-OPL3-PASS\n");
    return 0;
}
