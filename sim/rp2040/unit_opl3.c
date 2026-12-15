// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_opl3.c: host test of core/opl3_ctl.c, the OPL3 persona's GM driver
// (the Windows 9x Sound Blaster 16 FM driver, after nukeykt/WinOPL3Driver).
// The bulk link is a register file here; the checks read the chip's state
// from it: OPL3 mode, key-on bits, pitches at a real card's pitch (F-number
// and block at 48 kHz), levels, pan, voice stealing, sustain, drums, pitch
// bend, resets. When the port went in, its register writes were also
// compared with the original C++ driver's on 20,000 random MIDI messages:
// every register equal, the F-numbers scaled by 49.716 / 48 kHz.
#include "../../fw/rp2040/core/opl3_ctl.h"
#include "../../fw/rp2040/core/opl3_bank.h"
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

static uint8_t reg[2][256];
static unsigned n_bad;
void bulk_write_halfword(uint32_t hw, uint16_t d)
{
    if ((hw & ~0x1FFu) != OPL3_REG_HW || d > 0xFF) { n_bad++; return; }
    reg[(hw >> 8) & 1][hw & 0xFF] = (uint8_t)d;
}

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void send(int n, ...)
{
    va_list ap; va_start(ap, n);
    for (int i = 0; i < n; i++) opl3_ctl_byte((uint8_t)va_arg(ap, int));
    va_end(ap);
}

static int keyed(int v) { return (reg[v / 9][0xB0 + v % 9] & 0x20) != 0; }
static int n_keyed(void) { int n = 0; for (int v = 0; v < OPL3_VOICES; v++) n += keyed(v); return n; }
static double freq(int v)          // Hz at the card's 48 kHz: f = fnum x 48000 x 2^block / 2^20
{
    int b = v / 9, c = v % 9;
    int fnum = reg[b][0xA0 + c] | ((reg[b][0xB0 + c] & 3) << 8), blk = (reg[b][0xB0 + c] >> 2) & 7;
    return fnum * 48000.0 * (1 << blk) / 1048576.0;
}
static int first_keyed(void) { for (int v = 0; v < OPL3_VOICES; v++) if (keyed(v)) return v; return -1; }
static int car_slot(int v) { int c = v % 9; return c % 3 + 8 * (c / 3) + 3; }
// a real SB16 under Windows: the driver computes for 50 kHz, the chip runs at 49.716 kHz
static double sb16_hz(int note) { return 440.0 * pow(2.0, (note - 69) / 12.0) * 49716.0 / 50000.0; }

int main(void)
{
    opl3_ctl_init();
    CHECK(reg[1][0x05] == 1, "OPL3 mode bit not set");
    CHECK(reg[0][0xBD] == 0xC0, "0xBD = %02x, the driver sets deep tremolo and vibrato", reg[0][0xBD]);
    CHECK(n_keyed() == 0, "voices keyed after init");

    // A4 on program 0 at the real card's pitch
    send(3, 0x90, 69, 127);
    int v = first_keyed();
    CHECK(v >= 0, "A4 not keyed");
    if (v >= 0) {
        CHECK(fabs(freq(v) / sb16_hz(69) - 1) < 0.003, "A4 at %.2f Hz, a real card plays %.2f", freq(v), sb16_hz(69));
        // level: carrier level + volume (power-on 0) + velocity map (127 -> 0)
        int car = reg[v / 9][0x40 + car_slot(v)] & 0x3F;
        CHECK(car == (OPL3_BANK[0][3] & 0x3F), "carrier level %d, want the timbre's %d", car, OPL3_BANK[0][3] & 0x3F);
        // CC 7 = 64: + volume_map[16] = 9 steps
        send(3, 0xB0, 7, 64);
        car = reg[v / 9][0x40 + car_slot(v)] & 0x3F;
        CHECK(car == (OPL3_BANK[0][3] & 0x3F) + 9, "carrier level %d after CC 7 = 64", car);
        send(3, 0xB0, 7, 127);
        CHECK((reg[v / 9][0xC0 + v % 9] & 0x30) == 0x30, "centre pan is not both outputs");
        send(3, 0xB0, 10, 0);
        CHECK((reg[v / 9][0xC0 + v % 9] & 0x30) == 0x10, "pan 0 is not output A");
        send(3, 0xB0, 10, 127);
        CHECK((reg[v / 9][0xC0 + v % 9] & 0x30) == 0x20, "pan 127 is not output B");
        send(3, 0xB0, 10, 64);
        // pitch bend: + about two semitones up, back to the note at centre
        send(3, 0xE0, 0x7F, 0x7F);
        CHECK(fabs(freq(v) / (sb16_hz(69) * pow(2.0, 2.0 / 12)) - 1) < 0.01, "bend up: %.2f Hz", freq(v));
        send(3, 0xE0, 0x00, 0x00);
        CHECK(fabs(freq(v) / (sb16_hz(69) * pow(2.0, -2.0 / 12)) - 1) < 0.01, "bend down: %.2f Hz", freq(v));
        send(3, 0xE0, 0x00, 0x40);
        CHECK(fabs(freq(v) / sb16_hz(69) - 1) < 0.003, "bend centre: %.2f Hz", freq(v));
    }
    send(3, 0x80, 69, 0);
    CHECK(n_keyed() == 0, "note off left %d voices keyed", n_keyed());

    // pitch over the keyboard (octave 4 timbres), up to the chip's top
    {
        int bad = 0; double worst = 0;
        for (int n = 24; n <= 108; n++) {
            send(3, 0x91, n, 100);
            int u = first_keyed();
            double e = u < 0 ? 1 : fabs(freq(u) / sb16_hz(n) - 1);
            if (e > worst) worst = e;
            if (e > 0.012) { bad++; printf("  note %d: %.2f Hz, want %.2f\n", n, u < 0 ? 0 : freq(u), sb16_hz(n)); }
            send(3, 0x81, n, 0);
        }
        CHECK(bad == 0, "%d notes out of tune", bad);
        printf("pitch: worst %.2f %% against a real card, notes 24..108\n", worst * 100);
    }

    // velocity 0 is a note off (running status)
    send(3, 0x90, 60, 90); send(2, 60, 0);
    CHECK(n_keyed() == 0, "velocity-0 note on did not release");

    // sustain holds, its release lets go
    send(3, 0xB0, 64, 127);
    send(3, 0x90, 64, 90); send(3, 0x80, 64, 0);
    CHECK(n_keyed() == 1, "sustained note released");
    send(3, 0xB0, 64, 0);
    CHECK(n_keyed() == 0, "pedal release left voices keyed");

    // 30 notes: 18 voices, the rest stolen
    for (int n = 40; n < 70; n++) send(3, 0x92, n, 100);
    CHECK(n_keyed() == OPL3_VOICES, "%d voices keyed for 30 notes", n_keyed());
    CHECK(opl3_ctl_stat(1) >= 12, "only %u voices stolen", opl3_ctl_stat(1));
    send(3, 0xB2, 123, 0);
    CHECK(n_keyed() == 0, "All Notes Off left %d keyed", n_keyed());

    // drums: 36 sounds (mapped), 30 and 90 have no timbre, program changes do not apply
    send(2, 0xC9, 40);
    send(3, 0x99, 36, 100);
    CHECK(n_keyed() == 1, "kick keyed %d voices", n_keyed());
    send(3, 0x99, 30, 100); send(3, 0x99, 90, 100);
    CHECK(n_keyed() == 1, "drum notes outside 35..87 keyed something");
    send(3, 0x89, 36, 0);
    CHECK(n_keyed() == 0, "kick still keyed after its note off");

    // GM System On releases everything and resets the channels
    send(3, 0xB3, 7, 0);
    send(3, 0x90, 60, 100); send(3, 0x90, 64, 100);
    send(6, 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7);
    CHECK(n_keyed() == 0, "GM reset left %d keyed", n_keyed());
    send(3, 0x93, 60, 127);
    v = first_keyed();
    CHECK(v >= 0 && (reg[v / 9][0x40 + car_slot(v)] & 0x3F) == (OPL3_BANK[0][3] & 0x3F), "the reset did not restore volume / program");
    send(3, 0x83, 60, 0);

    // real-time bytes inside a message do not break running status
    send(5, 0x90, 60, 0xF8, 100, 0xFE);
    CHECK(n_keyed() == 1, "note with a clock byte inside not keyed");
    send(3, 0x90, 60, 0);

    CHECK(n_bad == 0, "%u writes outside the OPL3 window", n_bad);
    printf("opl3_ctl: %u notes, %u stolen, %u register writes\n", opl3_ctl_stat(0), opl3_ctl_stat(1), opl3_ctl_stat(2));
    if (fails) { printf("UNIT-OPL3-FAIL: %d\n", fails); return 1; }
    printf("UNIT-OPL3-PASS\n");
    return 0;
}
