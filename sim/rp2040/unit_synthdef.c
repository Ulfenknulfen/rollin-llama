// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_synthdef.c: host test of core/synthdef.c, the synths' user
// defaults: the DT1 and CC messages per persona (addresses, Roland
// checksums, runs of 40 01 3x in one DT1, the GS master tune nibbles), the
// reset detection, the card-manager commands 08..0B and the live return
// to the reset values.
#include "../../fw/rp2040/core/synthdef.h"
#include "../../fw/rp2040/core/persona_select.h"
#include <stdio.h>
#include <string.h>

// stubs
static uint8_t out[4096]; static int out_n, units;
void midi_merge_inject(int src, const uint8_t *b, uint16_t n) { (void)src; memcpy(out + out_n, b, n); out_n += n; units++; }
static uint8_t reply[64]; static unsigned reply_n;
static int fx_resets;
void synth_ctl_fx_reset(void) { fx_resets++; }
void hal_midi_reply(const uint8_t *m, unsigned n) { reply_n = n; memcpy(reply, m, n); }

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)
static void clear(void) { out_n = units = 0; }

// every unit in out: a valid Roland DT1 (checksum) or a 3-byte CC
static int all_valid(void)
{
    for (int i = 0; i < out_n; ) {
        if (out[i] == 0xF0) {
            int j = i; while (out[j] != 0xF7) j++;
            int sum = 0; for (int k = i + 5; k < j - 1; k++) sum += out[k];
            if (out[i + 1] != 0x41 || out[i + 4] != 0x12 || ((sum + out[j - 1]) & 127) != 0) return 0;
            i = j + 1;
        } else if ((out[i] & 0xF0) == 0xB0) i += 3;
        else return 0;
    }
    return 1;
}
static int has(const uint8_t *m, int n) { for (int i = 0; i + n <= out_n; i++) if (!memcmp(out + i, m, n)) return 1; return 0; }

int main(void)
{
    static uint8_t store[RL_SYNTH_BYTES];
    memset(store, SYNTHDEF_UNSET, sizeof store);
    store[0] = 9;                                      // a saved MT-32 master tune
    synthdef_init(store);
    CHECK(synthdef_get(PSEL_KIND_MT32, 0) == 9 && !synthdef_dirty(), "init: the saved values, nothing unsaved");
    synthdef_set(PSEL_KIND_MT32, 0, -1);
    CHECK(synthdef_count(PSEL_KIND_MT32) == 5 && synthdef_count(PSEL_KIND_GS2K) == 20 && synthdef_count(PSEL_KIND_OPL3) == 1
          && synthdef_count(PSEL_KIND_BB_BTS) == 1 && synthdef_count(PSEL_KIND_BB_BEEP) == 0, "counts");

    // nothing set: nothing sent
    synthdef_running(PSEL_KIND_SC55MK1); clear(); synthdef_apply(0);
    CHECK(out_n == 0, "all original: %d bytes sent", out_n);

    // MT-32: reverb mode 1 (hall), level clamps to 7, volume 80
    synthdef_set(PSEL_KIND_MT32, 1, 1);
    synthdef_set(PSEL_KIND_MT32, 3, 99);
    synthdef_set(PSEL_KIND_MT32, 4, 80);
    CHECK(synthdef_get(PSEL_KIND_MT32, 3) == 7, "MT reverb level clamps to 7");
    CHECK(synthdef_get(PSEL_KIND_CM32L, 1) == -1, "CM-32L is its own block");
    synthdef_running(PSEL_KIND_MT32); clear(); synthdef_apply(0);
    CHECK(units == 3 && all_valid(), "MT: 3 DT1, valid (%d units)", units);
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x01, 0x01, 0x6E, 0xF7 }; CHECK(has(m, sizeof m), "MT reverb mode DT1"); }
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x16, 80 }; CHECK(has(m, sizeof m), "MT master volume DT1"); }
    // an MT-32 reset in the stream: applied again; a GS reset is not the MT-32's
    { uint8_t r[] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x7F, 0x00, 0x00, 0x01, 0x00, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 3, "MT reset -> apply"); }
    { uint8_t r[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 0, "GS reset on the MT-32: nothing"); }

    // GS (SC-55 mk2): tune +10 cents, reverb macro 3 + level 90 + time 50 (one run),
    // chorus level 100 (alone), chorus send 30 on all channels
    int k = PSEL_KIND_MK2;
    synthdef_set(k, 0, 74);
    synthdef_set(k, 4, 3); synthdef_set(k, 5, 4); synthdef_set(k, 6, 0); synthdef_set(k, 7, 90); synthdef_set(k, 8, 50);
    synthdef_set(k, 12, 100);
    synthdef_set(k, 19, 30);
    synthdef_set(k, 2, 0);
    CHECK(synthdef_get(k, 2) == 0x28, "key shift clamps to 0x28");
    synthdef_running(k); clear(); synthdef_apply(0);
    CHECK(all_valid(), "GS: every unit valid");
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x00, 0x00, 0x04, 0x06, 0x04 }; CHECK(has(m, sizeof m), "GS master tune +10 cents = 0x0464"); }
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x30, 3, 4, 0, 90, 50 }; CHECK(has(m, sizeof m), "reverb run 30..34 in one DT1"); }
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x3A, 100 }; CHECK(has(m, sizeof m), "chorus level DT1"); }
    { uint8_t m[] = { 0xBF, 93, 30 }; CHECK(has(m, sizeof m), "chorus send on channel 16"); }
    CHECK(units == 1 + 1 + 1 + 1 + 16, "GS units %d", units);
    { uint8_t r[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 20, "GS reset -> apply"); }
    { uint8_t r[] = { 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 20, "GM System On -> apply"); }
    { uint8_t r[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x33, 0x40, 0x0C, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 0, "an ordinary DT1: nothing"); }
    // the start modes: 0 / 1, no MIDI, no restart
    synthdef_set(PSEL_KIND_OPL3, 0, 5);
    synthdef_set(PSEL_KIND_BB_BTS, 0, 1);
    CHECK(synthdef_get(PSEL_KIND_OPL3, 0) == 1 && synthdef_get(PSEL_KIND_BB_BTS, 0) == 1, "start modes clamp to 1");
    CHECK(synthdef_get(PSEL_KIND_MK2, 19) == 30, "the start modes leave the GS2K block alone");
    synthdef_running(PSEL_KIND_OPL3); clear(); synthdef_apply(0);
    { uint8_t r[] = { 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7 }; synthdef_post(0, r, sizeof r); CHECK(units == 0, "OPL3: nothing sent"); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 0, 0, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(synthdef_get(PSEL_KIND_OPL3, 0) == -1 && units == 0, "OPL3 start mode back to original: nothing sent");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_OPL3, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(units == 0, "0A on the OPL3: nothing sent");

    // commands: 08 set while running -> that value now; 08 unset -> the reset value now; 09 query; 0A
    synthdef_running(PSEL_KIND_SC55MK1); clear();
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 7, 1, 64, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(units == 1 && synthdef_get(PSEL_KIND_SC55MK1, 7) == 64 && synthdef_dirty(), "08 set: one DT1, unsaved");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 4, 1, 2, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(units == 2 && out[7] == 0x30 && out[8] == 2 && out[11 + 7] == 0x33 && out[11 + 8] == 64, "08 reverb macro: the macro, then the level again (%d units)", units);
    // macro back to original: the reset macro 4, then the user's level 64 again
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 4, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(all_valid() && units == 2 && out[7] == 0x30 && out[8] == 4 && out[11 + 7] == 0x33 && out[11 + 8] == 64, "08 unset macro: macro 4 then the level (%d units)", units);
    // level back to original: the macro (reset one) restores it, no level sent
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 7, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(synthdef_get(PSEL_KIND_SC55MK1, 7) == -1 && units == 1 && out[7] == 0x30 && out[8] == 4 && out[9] != 64, "08 unset level: the reset macro alone");
    // an independent one: chorus send back to 0 on all channels
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 19, 1, 50, 0xF7 }; synthdef_cmd(c, sizeof c); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 19, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    { uint8_t m[] = { 0xB5, 93, 0 }; CHECK(units == 16 && has(m, 3), "08 unset chorus send: CC 93 = 0 on all channels"); }
    // MT-32: reverb mode back to original: room (0)
    synthdef_running(PSEL_KIND_MT32);
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_MT32, 1, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x10, 0x00, 0x01, 0x00 }; CHECK(units == 1 && has(m, sizeof m), "MT unset reverb mode: room"); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_MT32, 1, 1, 1, 0xF7 }; synthdef_cmd(c, sizeof c); }
    // GS2K: an effect back to original goes through synth_ctl's fx reset, then the user's effects
    synthdef_set(PSEL_KIND_GS2K, 12, 99); synthdef_set(PSEL_KIND_GS2K, 8, 50);
    synthdef_running(PSEL_KIND_GS2K); fx_resets = 0;
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 8, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x3A, 99 }; CHECK(fx_resets == 1 && has(m, sizeof m) && all_valid(), "GS2K unset reverb time: fx reset, the user's chorus level again"); }
    synthdef_set(PSEL_KIND_GS2K, 12, -1);
    synthdef_running(PSEL_KIND_SC55MK1);
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 7, 1, 10, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(units == 0 && synthdef_get(PSEL_KIND_GS2K, 7) == 10, "08 for a persona not running: stored only");
    { uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x09, PSEL_KIND_MK2, 0xF7 }; synthdef_cmd(q, sizeof q); }
    CHECK(reply_n == 9 + 40 && reply[4] == 0x09 && reply[5] == PSEL_KIND_MK2 && reply[6] == 1 && reply[7] == 20 && reply[48] == 0xF7, "09 reply frame, unsaved (%u)", reply_n);
    CHECK(reply[8] == 1 && reply[9] == 74 && reply[10] == 0 && reply[8 + 2 * 19] == 1 && reply[9 + 2 * 19] == 30, "09 reply values");
    { uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x09, PSEL_KIND_OPL3, 0xF7 }; synthdef_cmd(q, sizeof q); }
    CHECK(reply_n == 9 + 2 && reply[7] == 1, "09 for the OPL3: its start mode");
    synthdef_running(PSEL_KIND_MK2);
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_MK2, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    int any = 0; for (int i = 0; i < 20; i++) any |= synthdef_get(PSEL_KIND_MK2, i) >= 0;
    // the reset state: tune, volume, shift, pan, both macros, both sends on 16 channels
    { uint8_t m[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00 }; CHECK(!any && all_valid() && has(m, sizeof m) && units == 4 + 2 + 32, "0A: all original, the reset values sent (%d units)", units); }
    CHECK(synthdef_get(PSEL_KIND_MT32, 1) == 1, "0A leaves the other personas alone");

    // save: RAM into the record only on 0B, and only when something changed
    CHECK(store[0] == 9 && synthdef_dirty(), "edits stay in RAM: the record still holds the old value");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0B, 0xF7 }; synthdef_cmd(c, sizeof c);
      CHECK(synthdef_take_save() == 1 && !synthdef_dirty() && store[0] == 0xFF, "0B: saved, record = RAM");
      CHECK(synthdef_take_save() == 0, "save taken once");
      synthdef_cmd(c, sizeof c);
      CHECK(synthdef_take_save() == 0, "0B with nothing unsaved: no write"); }

    printf("unit_synthdef: %s\n", fails ? "FAIL" : "ALL PASS");
    return fails != 0;
}
