// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_synthdef.c: host test of core/synthdef.c, the synths' user
// defaults: the DT1 and CC messages per persona (addresses, Roland
// checksums, runs of 40 01 3x in one DT1, the GS master tune nibbles), the
// reset detection and the card-manager commands 08..0B.
#include "../../fw/rp2040/core/synthdef.h"
#include "../../fw/rp2040/core/persona_select.h"
#include <stdio.h>
#include <string.h>

// stubs
static uint8_t out[4096]; static int out_n, units;
void midi_merge_inject(int src, const uint8_t *b, uint16_t n) { (void)src; memcpy(out + out_n, b, n); out_n += n; units++; }
static uint8_t reply[96]; static unsigned reply_n;
static int hw_writes; static uint32_t hw_addr; static uint16_t hw_val;
void bulk_write_halfword(uint32_t a, uint16_t v) { hw_writes++; hw_addr = a; hw_val = v; }
static int aw_calls, aw_par[8]; void awe_ctl_param(int par, int v) { aw_calls++; if (par >= 0 && par < 8) aw_par[par] = v; }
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
    CHECK(synthdef_count(PSEL_KIND_MT32) == 12 && synthdef_count(PSEL_KIND_MK2) == 27 && synthdef_count(PSEL_KIND_GS2K) == 26 && synthdef_count(PSEL_KIND_OPL3) == 8
          && synthdef_count(PSEL_KIND_BB_BTS) == 7 && synthdef_count(6) == 0, "counts");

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
    synthdef_set(PSEL_KIND_OPL3, 0, 9);
    synthdef_set(PSEL_KIND_BB_BTS, 0, 1);
    CHECK(synthdef_get(PSEL_KIND_OPL3, 0) == PSEL_BANK_MAX && synthdef_get(PSEL_KIND_BB_BTS, 0) == 1, "start modes clamp");
    CHECK(synthdef_get(PSEL_KIND_MK2, 19) == 30, "the start modes leave the GS2K block alone");
    synthdef_running(PSEL_KIND_OPL3); clear(); synthdef_apply(0);
    { uint8_t r[] = { 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7 }; synthdef_post(0, r, sizeof r); CHECK(units == 0, "OPL3: nothing sent"); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 0, 0, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(synthdef_get(PSEL_KIND_OPL3, 0) == -1 && units == 0, "OPL3 start mode back to original: nothing sent");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_OPL3, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(units == 0, "0A on the OPL3: no MIDI");
    // the OPL3's SB16 filter: a write to bank 1 register 0xFF, at the start and live
    hw_writes = 0;
    synthdef_running(PSEL_KIND_OPL3); synthdef_apply(0);
    CHECK(hw_writes == 1 && hw_addr == 0x8001FF && hw_val == 1, "OPL3 start: filter written on (original)");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 1, 1, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(hw_writes == 2 && hw_val == 0 && synthdef_get(PSEL_KIND_OPL3, 1) == 0, "filter off: written at once");
    synthdef_apply(0);
    CHECK(hw_writes == 3 && hw_val == 0, "OPL3 start with the filter set: off");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 1, 0, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(hw_writes == 4 && hw_val == 1, "filter back to original: on at once");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 1, 1, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_OPL3, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(hw_val == 1 && synthdef_get(PSEL_KIND_OPL3, 1) == -1, "0A: filter on at once");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 0, 1, 1, 0xF7 }; int w = hw_writes; synthdef_cmd(c, sizeof c);
      CHECK(hw_writes == w, "the start mode writes nothing"); synthdef_set(PSEL_KIND_OPL3, 0, -1); }
    synthdef_running(PSEL_KIND_MT32); { int w = hw_writes;
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_OPL3, 1, 1, 1, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(hw_writes == w, "filter set while another persona runs: stored only"); synthdef_set(PSEL_KIND_OPL3, 1, -1); }

    // commands: 08 set while running -> that value now; 08 unset -> the reset value now; 09 query; 0A
    synthdef_running(PSEL_KIND_SC55MK1); clear();
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 7, 1, 64, 0xF7 }; synthdef_cmd(c, sizeof c); }
    CHECK(units == 1 && synthdef_get(PSEL_KIND_SC55MK1, 7) == 64 && synthdef_dirty(), "08 set: one DT1, unsaved");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 4, 1, 2, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(units == 2 && out[7] == 0x30 && out[8] == 2 && out[11 + 7] == 0x33 && out[11 + 8] == 64, "08 reverb macro: the macro, then the level again (%d units)", units);
    // back to original: stored, nothing sent (the flasher sends the original value)
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 4, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(synthdef_get(PSEL_KIND_SC55MK1, 4) == -1 && units == 0, "08 unset: original, nothing sent");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_SC55MK1, 7, 0, 0, 0xF7 }; synthdef_cmd(c, sizeof c); }
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 7, 1, 10, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    CHECK(units == 0 && synthdef_get(PSEL_KIND_GS2K, 7) == 10, "08 for a persona not running: stored only");
    { uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x09, PSEL_KIND_MK2, 0xF7 }; synthdef_cmd(q, sizeof q); }
    CHECK(reply_n == 9 + 54 && reply[4] == 0x09 && reply[5] == PSEL_KIND_MK2 && reply[6] == 1 && reply[7] == 27 && reply[62] == 0xF7, "09 reply frame, unsaved (%u)", reply_n);
    CHECK(reply[8] == 1 && reply[9] == 74 && reply[10] == 0 && reply[8 + 2 * 19] == 1 && reply[9 + 2 * 19] == 30, "09 reply values");
    { uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x09, PSEL_KIND_OPL3, 0xF7 }; synthdef_cmd(q, sizeof q); }
    CHECK(reply_n == 9 + 16 && reply[7] == 8, "09 for the OPL3: start mode and filter");
    synthdef_running(PSEL_KIND_MK2);
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_MK2, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
    int any = 0; for (int i = 0; i < 25; i++) any |= synthdef_get(PSEL_KIND_MK2, i) >= 0;
    CHECK(!any && units == 0, "0A: all original, nothing sent");
    CHECK(synthdef_get(PSEL_KIND_MT32, 1) == 1, "0A leaves the other personas alone");

    // save: RAM into the record only on 0B, and only when something changed
    CHECK(store[0] == 9 && synthdef_dirty(), "edits stay in RAM: the record still holds the old value");
    { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0B, 0xF7 }; synthdef_cmd(c, sizeof c);
      CHECK(synthdef_take_save() == 1 && !synthdef_dirty() && store[0] == 0xFF, "0B: saved, record = RAM");
      CHECK(synthdef_take_save() == 0, "save taken once");
      synthdef_cmd(c, sizeof c);
      CHECK(synthdef_take_save() == 0, "0B with nothing unsaved: no write"); }

    // the vintage output stage: a switch per synth, a register write at the
    // boot (synthdef_stage_push) and live, never MIDI, its own byte per synth
    {
        static const int kinds[4] = { PSEL_KIND_MT32, PSEL_KIND_CM32L, PSEL_KIND_SC55MK1, PSEL_KIND_MK2 };
        static const int par[4] = { 5, 5, 20, 20 };
        memset(store, SYNTHDEF_UNSET, sizeof store);
        synthdef_init(store);
        for (int a = 0; a < 4; a++) {
            synthdef_running(kinds[a]); clear(); hw_writes = 0;
            uint8_t on[]  = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)kinds[a], (uint8_t)par[a], 1, 9, 0xF7 };
            synthdef_cmd(on, sizeof on);
            CHECK(hw_writes == 1 && hw_addr == RL_AN_HW && hw_val == 3 && units == 0 && synthdef_dirty(), "stage %d on: one register write, no MIDI", a);
            int n = 0; for (int i = 0; i < 4; i++) n += synthdef_get(kinds[i], par[i]) == 1;
            CHECK(n == 1, "stage %d on: the other synths' stay off (%d on)", a, n);
            for (int b = 0; b < 4; b++) { synthdef_stage_push(kinds[b]); CHECK(hw_val == (a == b ? 3 : 0), "boot of %d with %d on: %d", b, a, hw_val); }
            synthdef_apply(0); CHECK(units == 0, "the stage is not a MIDI default");
            uint8_t off[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)kinds[a], (uint8_t)par[a], 0, 0, 0xF7 };
            hw_val = 9; synthdef_cmd(off, sizeof off);
            CHECK(hw_val == 0 && !synthdef_dirty(), "stage %d back to original: off at once", a);
        }
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_MT32, 5, 1, 1, 0xF7 }; hw_writes = 0; synthdef_cmd(c, sizeof c);
          CHECK(hw_writes == 0 && synthdef_get(PSEL_KIND_MT32, 5) == 1, "stage of a synth not running: stored only"); }
        synthdef_running(PSEL_KIND_MT32); hw_val = 9;
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_MT32, 0xF7 }; synthdef_cmd(c, sizeof c);
          CHECK(hw_val == 0 && synthdef_get(PSEL_KIND_MT32, 5) == -1, "0A: the stage off at once"); }
        CHECK(synthdef_set(PSEL_KIND_GS2K, 26, 1) == 0 && synthdef_set(PSEL_KIND_BB_BTS, 7, 1) == 0
              && synthdef_set(PSEL_KIND_OPL3, 8, 1) == 0 && synthdef_set(6, 0, 1) == 0 && !synthdef_dirty(), "no stage on the others");
        // SysEx 05 / 06: per family, the tap live only
        synthdef_stage_set(RL_AN_SC | RL_AN_TAP);
        CHECK(hw_val == 2 && synthdef_stage_get() == 6, "05: SC-55 + tap with the MT-32 running: tap alone");
        CHECK(synthdef_get(PSEL_KIND_SC55MK1, 20) == 1 && synthdef_get(PSEL_KIND_MK2, 20) == 1 && synthdef_get(PSEL_KIND_CM32L, 5) == 0, "05: both SC-55s");
        synthdef_stage_push(PSEL_KIND_MK2); CHECK(hw_val == 3, "mk2 boot: on + tap");
        synthdef_running(PSEL_KIND_MK2); CHECK(synthdef_stage_post(), "capture: filtered with the stage on");
        synthdef_running(PSEL_KIND_GS2K); CHECK(!synthdef_stage_post(), "capture: the GS2K has no stage");
        synthdef_stage_push(PSEL_KIND_GS2K); CHECK(hw_val == 2, "GS2K: no stage");
        synthdef_stage_set(0);
    }

    // the GS2K's reverb back to original: the hall of the reset (type 8), then
    // the user's other values; not while the type is the user's
    {
        memset(store, SYNTHDEF_UNSET, sizeof store);
        synthdef_init(store); synthdef_running(PSEL_KIND_GS2K);
        synthdef_set(PSEL_KIND_GS2K, 4, 1); synthdef_set(PSEL_KIND_GS2K, 8, 90);
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 7, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
        CHECK(units == 0, "GS2K hall: not with a type of the user's");
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 4, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
        CHECK(units == 2, "GS2K hall: type 8, then the time (%d)", units);
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_GS2K, 18, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
        CHECK(units == 0, "GS2K hall: not for the sends");
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_GS2K, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
        CHECK(units == 1, "GS2K hall: 0A, type 8 alone (%d)", units);
        synthdef_running(PSEL_KIND_MK2);
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_MK2, 4, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); }
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_GS2K, 0xF7 }; synthdef_cmd(c, sizeof c); }
        CHECK(units == 0, "GS2K hall: not for another persona");
    }

    // the LED: the last six parameters of every kind, each its own bytes, no MIDI
    {
        static const int kinds[8] = { 0, 1, 2, 3, 4, 5, 7, 8 };
        memset(store, SYNTHDEF_UNSET, sizeof store);
        synthdef_init(store); clear(); hw_writes = 0;
        for (int a = 0; a < 8; a++) {
            int k = kinds[a], p = synthdef_count(k) - 6, bl = 7, id = 7, tn = 7; uint8_t rgb[3] = { 0 };
            synthdef_running(k);
            CHECK(synthdef_led(k, &bl, rgb, &id, &tn) == 0 && bl == 7 && id == 7 && tn == 7, "LED %d: original", k);
            for (int i = 1; i < 4; i++) {
                uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)k, (uint8_t)(p + i), 1, (uint8_t)(10 * a + i), 0xF7 };
                synthdef_cmd(c, sizeof c);
                CHECK(synthdef_take_led() && synthdef_led(k, &bl, rgb, &id, &tn) == (i == 3), "LED %d: every part live, the colour once whole", k);
                synthdef_cmd(c, sizeof c); CHECK(!synthdef_take_led(), "LED %d: the same part again, nothing", k);
            }
            synthdef_set(k, p, 9);
            { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)k, (uint8_t)(p + 4), 1, (uint8_t)(a + 2), 0xF7 };
              synthdef_cmd(c, sizeof c); CHECK(synthdef_take_led(), "LED %d: the idle time live", k); }
            { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)k, (uint8_t)(p + 5), 1, (uint8_t)(a + 1), 0xF7 };
              synthdef_cmd(c, sizeof c); CHECK(synthdef_take_led(), "LED %d: the brightness live", k); }
            CHECK(synthdef_set(k, p + 4, 0) && synthdef_get(k, p + 4) == 1 && synthdef_set(k, p + 4, 99) && synthdef_get(k, p + 4) == 10, "LED %d: idle 1..10", k);
            synthdef_set(k, p + 4, a + 2);
            synthdef_set(k, p, 0);
            CHECK(synthdef_set(k, p, 3) && synthdef_get(k, p) == 2 && !synthdef_set(k, p, 2), "LED %d: off is 2, the top", k);
            synthdef_set(k, p, 9);
        }
        for (int a = 0; a < 8; a++) {
            int bl = 7, id = 0, tn = 0; uint8_t rgb[3];
            CHECK(synthdef_led(kinds[a], &bl, rgb, &id, &tn) == 1 && bl == 2 && rgb[0] == 10 * a + 1 && rgb[2] == 10 * a + 3
                  && id == 1000 * (a + 2) && tn == a + 1, "LED %d: kept apart", kinds[a]);
        }
        for (int i = 0; i < SYNTHDEF_LED_OFS; i++) { uint8_t s0[] = { 0xF0, 0x7D, 'R', 'L', 0x0B, 0xF7 }; if (!i) synthdef_cmd(s0, 6); CHECK(store[i] == SYNTHDEF_UNSET, "LED: byte %d untouched", i); }
        synthdef_apply(0);
        CHECK(units == 0 && synthdef_led(6, 0, 0, 0, 0) == 0, "LED: no MIDI, none for kind 6");
        synthdef_take_led();
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, PSEL_KIND_MT32, 6, 1, 0, 0xF7 }; synthdef_cmd(c, sizeof c); CHECK(!synthdef_take_led(), "LED of a persona not running"); }
        synthdef_running(PSEL_KIND_OPL3);
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, PSEL_KIND_OPL3, 0xF7 }; int bl = 7, id = 7, tn = 7; uint8_t rgb[3]; synthdef_cmd(c, sizeof c);
          CHECK(synthdef_take_led() && !synthdef_led(PSEL_KIND_OPL3, &bl, rgb, &id, &tn) && bl == 7 && id == 7 && tn == 7, "0A: the LED original"); }
    }

    // the FB01: Yamaha messages in an order that keeps every value, back to
    // original by its configuration and then the user's values again
    {
        #define CMD(...) do { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', __VA_ARGS__, 0xF7 }; clear(); synthdef_cmd(c, sizeof c); } while (0)
        #define SENT(...) do { static const uint8_t w0[] = { __VA_ARGS__ }, *volatile wp = w0; const uint8_t *w = wp; int ok = units * 3 == sizeof w0; \
            for (int i = 0; ok && i < units; i++) { const uint8_t *m = out + 8 * i; ok = m[0] == 0xF0 && m[1] == 0x43 && m[2] == 0x75 && m[3] == 0 && m[7] == 0xF7 && !memcmp(m + 4, w + 3 * i, 3); } \
            CHECK(ok, "FB01: %d messages, wrong ones", units); } while (0)
        const int F = PSEL_KIND_FB01;
        memset(store, SYNTHDEF_UNSET, sizeof store);
        synthdef_init(store); synthdef_running(F);
        CHECK(synthdef_count(F) == 26, "FB01: 20 and the LED's 6");
        clear(); synthdef_apply(0); CHECK(units == 0, "FB01: nothing set, nothing sent");
        CMD(0x08, F, 11, 1, 99);  SENT(0x18, 0x0C, 12);
        CMD(0x08, F, 1, 1, 0);    SENT(0x10, 0x23, 0x40);
        CMD(0x08, F, 7, 1, 63);   SENT(0x18, 0x06, 0x7F);
        CMD(0x08, F, 9, 1, 2);    SENT(0x18, 0x09, 0x7F);
        CMD(0x08, F, 19, 1, 0);   SENT(0x19, 0x09, 0x00);
        CMD(0x08, F, 5, 1, 7);    SENT(0x18, 0x05, 7,  0x18, 0x06, 0x7F,  0x18, 0x09, 0x7F,  0x18, 0x0C, 12);
        CMD(0x08, F, 14, 1, 9);   SENT(0x19, 0x04, 6,  0x19, 0x09, 0);
        CMD(0x08, F, 0, 1, 2);    SENT(0x10, 0x22, 0x12,  0x10, 0x23, 0x40,  0x18, 0x05, 7,  0x18, 0x06, 0x7F,  0x18, 0x09, 0x7F,  0x18, 0x0C, 12,  0x19, 0x04, 6,  0x19, 0x09, 0);
        CMD(0x08, F, 1, 0, 0);    SENT(0x10, 0x23, 0x00);
        CMD(0x08, F, 11, 0, 0);   SENT(0x10, 0x22, 0x12,  0x18, 0x05, 7,  0x18, 0x06, 0x7F,  0x18, 0x09, 0x7F,  0x19, 0x04, 6,  0x19, 0x09, 0);
        CMD(0x08, F, 0, 0, 0);    SENT(0x10, 0x22, 0x10,  0x18, 0x05, 7,  0x18, 0x06, 0x7F,  0x18, 0x09, 0x7F,  0x19, 0x04, 6,  0x19, 0x09, 0);
        CMD(0x08, F, 20, 1, 2);   CHECK(units == 0 && synthdef_take_led(), "FB01: the LED is no MIDI");
        CMD(0x0A, F);             SENT(0x10, 0x23, 0,  0x10, 0x24, 0x7F,  0x10, 0x22, 0x10);
        synthdef_running(PSEL_KIND_MT32);
        CMD(0x08, F, 5, 1, 7);    CHECK(units == 0 && synthdef_get(F, 5) == 7, "FB01 not running: stored only");
        CMD(0x0A, F);             CHECK(units == 0, "FB01 not running: nothing sent");
    }

    {   // the MU50: XG parameter changes, the sends as CCs, XG System On as a reset
        const int M = PSEL_KIND_MU50;
        CHECK(synthdef_count(M) == 16, "MU50: 10 + the LED's 6");
        synthdef_running(M);
        clear(); synthdef_apply(0); CHECK(units == 0, "MU50 all original: nothing");
        synthdef_set(M, 0, 74); synthdef_set(M, 1, 100); synthdef_set(M, 3, 3); synthdef_set(M, 4, 90); synthdef_set(M, 7, 20);
        synthdef_set(M, 5, 99); CHECK(synthdef_get(M, 5) == 8, "chorus type clamps to 8");
        clear(); synthdef_apply(0);
        { uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x00, 0x00, 0x04, 0x06, 0x04, 0xF7 }; CHECK(has(m, sizeof m), "XG master tune +10 cents"); }
        { uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x04, 100, 0xF7 }; CHECK(has(m, sizeof m), "XG master volume"); }
        { uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x02, 0x00, 0xF7 }; CHECK(has(m, sizeof m), "XG reverb Room 1"); }
        { uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x0C, 90, 0xF7 }; CHECK(has(m, sizeof m), "XG reverb return"); }
        { uint8_t m[] = { 0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x20, 0x43, 0x01, 0xF7 }; CHECK(has(m, sizeof m), "XG chorus Flanger 2"); }
        { uint8_t m[] = { 0xBF, 91, 20 }; CHECK(has(m, sizeof m), "reverb send on channel 16"); }
        CHECK(units == 5 + 16, "MU50 units %d", units);
        { uint8_t r[] = { 0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 5 + 16, "XG System On -> apply"); }
        { uint8_t r[] = { 0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 5 + 16, "GM System On -> apply"); }
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)M, 3, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c);
          uint8_t a[] = { 0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x01, 0x00, 0xF7 }, b[] = { 0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x0C, 90, 0xF7 };
          CHECK(units == 2 && has(a, sizeof a) && has(b, sizeof b), "reverb type to original: Hall 1, then the user's return (%d)", units); }
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x0A, (uint8_t)M, 0xF7 }; clear(); synthdef_cmd(c, sizeof c);
          CHECK(units == 1 + 7 + 32 && synthdef_get(M, 0) == -1 && out[1] == 0x43 && out[6] == 0x7E, "0A: XG System On, then every XG default (%d)", units); }
        // the mode: first at the start, never behind the music's own reset
        synthdef_set(M, 9, 1); synthdef_set(M, 1, 100);
        clear(); synthdef_apply(0); CHECK(units == 2 && out[1] == 0x41 && out[7] == 0x7F, "start in TG300B: GS Reset first, then the volume (%d)", units);
        { uint8_t r[] = { 0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7 }; clear(); synthdef_post(0, r, sizeof r); CHECK(units == 1, "XG System On from the music: the volume, not the mode (%d)", units); }
        { uint8_t c[] = { 0xF0, 0x7D, 'R', 'L', 0x08, (uint8_t)M, 9, 0, 0, 0xF7 }; clear(); synthdef_cmd(c, sizeof c);
          CHECK(units == 2 && out[1] == 0x43 && out[6] == 0x7E, "mode to original: XG System On, the volume again (%d)", units); }
        synthdef_running(PSEL_KIND_MT32);
    }

    printf("unit_synthdef: %s\n", fails ? "FAIL" : "ALL PASS");
    return fails != 0;
}
