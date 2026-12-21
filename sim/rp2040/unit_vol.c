// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_vol.c — host unit test for core/volume.c: value/clamp/push, and the
// idle auto-save decision: never on the change
// itself; after VOL_SAVE_IDLE_MS with MIDI quiet for VOL_SAVE_MIDI_QUIET_MS
// and no UAC2 stream; forced at VOL_SAVE_DEADLINE_MS; wrap-safe; nothing
// once saved.
//   cc -o unit_vol unit_vol.c ../../fw/rp2040/core/volume.c && ./unit_vol
#include <stdio.h>
#include <stdint.h>
#include "../../fw/rp2040/core/volume.h"

static uint32_t last_addr; static uint16_t last_hw; static int pushes;
void bulk_write_halfword(uint32_t a, uint16_t h) { last_addr = a; last_hw = h; pushes++; }

static int failures;
static void eq(const char *name, long got, long want)
{
    if (got != want) { printf("FAIL %s: got %ld want %ld\n", name, got, want); failures++; }
}

int main(void)
{
    // init from the settings record: no push, not dirty, clamped
    vol_init(200, 1000);
    eq("init-clamp", vol_get(), 127);
    eq("init-no-push", pushes, 0);
    eq("init-clean", vol_dirty(), 0);
    eq("init-not-due", vol_save_due(1000 + VOL_SAVE_DEADLINE_MS + 1, 0, 0), 0);
    vol_init(90, 1000);
    eq("init-value", vol_get(), 90);

    // set: value, push to RL_VOL_HW, dirty
    vol_set(64, 2000);
    eq("set-value", vol_get(), 64);
    eq("set-push", pushes, 1);
    eq("set-push-addr", last_addr, RL_VOL_HW);
    eq("set-push-hw", last_hw, 64);
    eq("set-dirty", vol_dirty(), 1);
    vol_set(255, 2000);
    eq("set-clamp", vol_get(), 127);
    eq("set-clamp-push", last_hw, 127);
    vol_push();
    eq("push-explicit", pushes, 3);

    // auto-save decision
    vol_set(50, 10000);
    eq("due-immediately", vol_save_due(10000, 0, 0), 0);
    eq("due-before-idle", vol_save_due(10000 + VOL_SAVE_IDLE_MS - 1, 0, 0), 0);
    eq("due-at-idle", vol_save_due(10000 + VOL_SAVE_IDLE_MS, 0, 0), 1);
    eq("due-still-dirty", vol_dirty(), 1);                       // caller saves, then vol_saved()
    // MIDI activity inside the quiet window defers
    uint32_t now = 10000 + VOL_SAVE_IDLE_MS;
    eq("due-midi-busy", vol_save_due(now, now - (VOL_SAVE_MIDI_QUIET_MS - 1), 0), 0);
    eq("due-midi-quiet", vol_save_due(now, now - VOL_SAVE_MIDI_QUIET_MS, 0), 1);
    // UAC2 streaming defers
    eq("due-audio-open", vol_save_due(now, 0, 1), 0);
    // ... but the hard deadline wins over both
    eq("deadline-before", vol_save_due(10000 + VOL_SAVE_DEADLINE_MS - 1, 10000 + VOL_SAVE_DEADLINE_MS - 1, 1), 0);
    eq("deadline", vol_save_due(10000 + VOL_SAVE_DEADLINE_MS, 10000 + VOL_SAVE_DEADLINE_MS, 1), 1);
    // a new change restarts the idle clock
    vol_set(51, 20000);
    eq("restart-not-due", vol_save_due(20000 + VOL_SAVE_IDLE_MS - 1, 0, 0), 0);
    eq("restart-due", vol_save_due(20000 + VOL_SAVE_IDLE_MS, 0, 0), 1);
    // saved: nothing due until the next change
    vol_saved();
    eq("saved-clean", vol_dirty(), 0);
    eq("saved-not-due", vol_save_due(20000 + VOL_SAVE_DEADLINE_MS * 2, 0, 0), 0);
    // millis wrap: change just before wrap, due just after
    vol_set(52, 0xFFFFFF00u);
    eq("wrap-not-due", vol_save_due(0xFFFFFF00u + 100, 0xFFFFFF00u + 100, 0), 0);
    eq("wrap-due", vol_save_due((uint32_t)(0xFFFFFF00u + VOL_SAVE_IDLE_MS), 0xFFFFFF00u, 0), 1);
    vol_saved();

    // vintage output stage mode: init from the flag (no push, clean), set =
    // mask + push to RL_AN_HW + dirty (the volume's auto-save carries it)
    // per family: the card gets the RUNNING persona's bit (+ the tap bit)
    {
        int p0 = pushes;
        an_init(1);                                 // MT-32 family on
        eq("an-init-value", an_get(), 1);
        eq("an-init-no-push", pushes, p0);
        eq("an-init-clean", vol_dirty(), 0);
        an_persona("mt32");
        an_push();      eq("an-mt32-on", last_hw, 3); eq("an-push-addr", last_addr, RL_AN_HW);
        an_persona("cm32l");
        an_push();      eq("an-cm32l-on", last_hw, 3);
        an_persona("sc55mk1");
        an_push();      eq("an-mk1-off", last_hw, 0);
        eq("an-post-off", an_post(), 0);
        an_persona("gs2k");   eq("an-post-gs2k", an_post(), 0);   // no stage, whatever the register holds
        an_persona("mt32");   eq("an-post-on", an_post(), 1);
        an_persona("sc55mk1");
        an_set(RL_AN_SC | RL_AN_TAP, 30000);        // SC-55 on + tap, MT-32 off
        eq("an-set-value", an_get(), 6);
        eq("an-set-dirty", vol_dirty(), 1);
        eq("an-set-hw-mk1", last_hw, 3);           // on + tap for the running SC-55
        eq("an-set-due", vol_save_due(30000 + VOL_SAVE_IDLE_MS, 0, 0), 1);
        an_persona("sc55mk2");
        an_push();      eq("an-mk2-on-tap", last_hw, 3);
        an_persona("mt32");
        an_push();      eq("an-mt32-off-tap", last_hw, 2);
        eq("an-post-tap", an_post(), 1);
        an_set(0xFF, 30000);
        eq("an-set-mask", an_get(), 7);
        eq("an-push-count", pushes, p0 + 7);
        vol_saved();
    }

    printf("unit_vol: %s\n", failures ? "FAIL" : "ALL PASS");
    return failures ? 1 : 0;
}
