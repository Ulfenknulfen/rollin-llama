// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// unit_midi_merge.c — host unit test for the 3-source MIDI merger.
// Pure logic, no RTL: hal_uart_send captured into a buffer.
//   cc -o unit_mm unit_midi_merge.c ../../fw/rp2040/core/midi_merge.c && ./unit_mm
// =============================================================================
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../../fw/rp2040/core/midi_merge.h"

static uint8_t out[4096];
static int outn;
void hal_uart_send(uint8_t b) { out[outn++] = b; }
uint64_t hal_time_us(void) { static uint64_t t; return t += 1000; }  // unused: pace stays 0
static int activity;
void hal_midi_activity(void) { activity++; }

static int failures;
static void expect(const char *name, const uint8_t *want, int n)
{
    if (outn != n || memcmp(out, want, n) != 0) {
        printf("FAIL %s\n  got (%d):", name, outn);
        for (int i = 0; i < outn; i++) printf(" %02x", out[i]);
        printf("\n  want (%d):", n);
        for (int i = 0; i < n; i++) printf(" %02x", want[i]);
        printf("\n");
        failures++;
    } else {
        printf("pass %s\n", name);
    }
    outn = 0;
    midi_merge_init();
}
static void drain(void) { while (midi_merge_poll()) ; }
static void test_post(int src, const uint8_t *syx, uint16_t len)
{
    (void)syx; (void)len;
    const uint8_t cc[] = {0xB0, 91, 10};
    midi_merge_inject(src, cc, sizeof cc);
}

// filter for test 8: consume the RL subspace (F0 7D 'R' 'L' ...), record len
static int filtered_len;
static int test_filter(const uint8_t *syx, uint16_t len)
{
    if (len >= 4 && syx[1] == 0x7D && syx[2] == 'R' && syx[3] == 'L') {
        filtered_len = len;
        return 1;
    }
    return 0;
}

int main(void)
{
    midi_merge_init();

    // 1. byte-interleaved note-ons from two sources -> atomic messages
    {
        const uint8_t a[] = {0x90, 60, 100}, b[] = {0x91, 62, 101};
        for (int i = 0; i < 3; i++) {
            midi_merge_byte(MIDI_SRC_USB, a[i]);
            midi_merge_byte(MIDI_SRC_JACK, b[i]);
        }
        drain();
        const uint8_t want[] = {0x90, 60, 100, 0x91, 62, 101};
        expect("interleave-atomicity", want, sizeof want);
    }

    // 2. running status on a source -> explicit status re-added per message
    {
        const uint8_t a[] = {0x90, 60, 100, 64, 101, 67, 102};   // 1 status, 3 notes
        for (unsigned i = 0; i < sizeof a; i++) midi_merge_byte(MIDI_SRC_JACK, a[i]);
        drain();
        const uint8_t want[] = {0x90, 60, 100, 0x90, 64, 101, 0x90, 67, 102};
        expect("running-status-canonical", want, sizeof want);
    }

    // 3. realtime byte bypasses mid-assembly
    {
        midi_merge_byte(MIDI_SRC_JACK, 0x90);
        midi_merge_byte(MIDI_SRC_JACK, 60);
        midi_merge_byte(MIDI_SRC_WT, 0xF8);      // clock lands immediately
        midi_merge_byte(MIDI_SRC_JACK, 100);
        drain();
        const uint8_t want[] = {0xF8, 0x90, 60, 100};
        expect("realtime-bypass", want, sizeof want);
    }

    // 4. sysex atomic; short message from another source emits first
    {
        const uint8_t syx[] = {0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7};
        for (unsigned i = 0; i < 5; i++) midi_merge_byte(MIDI_SRC_USB, syx[i]);
        const uint8_t note[] = {0x92, 64, 99};
        for (unsigned i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_WT, note[i]);
        drain();                                  // note ready, sysex not yet
        for (unsigned i = 5; i < sizeof syx; i++) midi_merge_byte(MIDI_SRC_USB, syx[i]);
        drain();
        uint8_t want[3 + sizeof syx];
        memcpy(want, note, 3);
        memcpy(want + 3, syx, sizeof syx);
        expect("sysex-atomic-no-starve", want, sizeof want);
    }

    // 5. oversize sysex dropped whole, counted; next message clean
    {
        midi_merge_byte(MIDI_SRC_USB, 0xF0);
        for (int i = 0; i < MIDI_SYX_MAX + 40; i++) midi_merge_byte(MIDI_SRC_USB, 0x01);
        midi_merge_byte(MIDI_SRC_USB, 0xF7);
        const uint8_t note[] = {0x93, 65, 98};
        for (unsigned i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_USB, note[i]);
        uint32_t d = midi_merge_dropped(MIDI_SRC_USB);
        drain();
        if (d != 1) { printf("FAIL oversize-drop count=%u\n", d); failures++; outn = 0; midi_merge_init(); }
        else expect("oversize-sysex-drop", note, 3);
    }

    // 6. round-robin fairness with both queues loaded
    {
        const uint8_t a1[] = {0x90, 1, 1}, a2[] = {0x90, 2, 2};
        const uint8_t b1[] = {0x91, 3, 3}, b2[] = {0x91, 4, 4};
        for (int i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_USB, a1[i]);
        for (int i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_USB, a2[i]);
        for (int i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_JACK, b1[i]);
        for (int i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_JACK, b2[i]);
        drain();
        const uint8_t want[] = {0x90,1,1, 0x91,3,3, 0x90,2,2, 0x91,4,4};
        expect("round-robin", want, sizeof want);
    }

    // 7. program change (2-byte) + running status across it stays correct
    {
        const uint8_t a[] = {0xC0, 19, 0x90, 60, 100, 62, 101};
        for (unsigned i = 0; i < sizeof a; i++) midi_merge_byte(MIDI_SRC_WT, a[i]);
        drain();
        const uint8_t want[] = {0xC0, 19, 0x90, 60, 100, 0x90, 62, 101};
        expect("progchange-then-running", want, sizeof want);
    }

    // 8. sysex filter: consumed units never reach the wire, others untouched
    {
        midi_merge_set_sysex_filter(test_filter);
        const uint8_t rl[] = {0xF0, 0x7D, 'R', 'L', 0x01, 's', 'c', '5', '5', 0xF7};
        for (unsigned i = 0; i < sizeof rl; i++) midi_merge_byte(MIDI_SRC_JACK, rl[i]);
        const uint8_t gs[] = {0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7};
        for (unsigned i = 0; i < sizeof gs; i++) midi_merge_byte(MIDI_SRC_JACK, gs[i]);
        const uint8_t note[] = {0x90, 60, 100};
        for (unsigned i = 0; i < 3; i++) midi_merge_byte(MIDI_SRC_USB, note[i]);
        drain();
        if (filtered_len != sizeof rl) { printf("FAIL filter-saw-unit len=%d\n", filtered_len); failures++; }
        uint8_t want[sizeof note + sizeof gs];
        memcpy(want, note, sizeof note);          // note queued before gs completed
        memcpy(want + sizeof note, gs, sizeof gs);
        expect("sysex-filter-consumes", want, sizeof want);
    }

    // 9. host housekeeping SysEx (empty F0 F7, MIDI-CI Discovery) is swallowed:
    //    never on the wire, never an activity pulse; a real universal SysEx
    //    (GM System On, 7E .. 09 01) still passes
    {
        activity = 0;
        const uint8_t empty[] = {0xF0, 0xF7};
        const uint8_t ci[] = {0xF0, 0x7E, 0x7F, 0x0D, 0x70, 0x02, 0x49, 0x24, 0x25, 0x72,
                              0x7F, 0x7F, 0x7F, 0x7F, 0x11, 0x00, 0x00, 0x01, 0x00, 0x01,
                              0x00, 0x02, 0x00, 0x00, 0x00, 0x1C, 0x00, 0x00, 0x01, 0x00,
                              0x00, 0xF7};
        const uint8_t gm[] = {0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7};
        for (unsigned i = 0; i < sizeof empty; i++) midi_merge_byte(MIDI_SRC_USB, empty[i]);
        for (unsigned i = 0; i < sizeof ci; i++) midi_merge_byte(MIDI_SRC_USB, ci[i]);
        for (unsigned i = 0; i < sizeof gm; i++) midi_merge_byte(MIDI_SRC_USB, gm[i]);
        drain();
        if (activity != 1) { printf("FAIL housekeeping-activity pulses=%d\n", activity); failures++; }
        if (midi_merge_syx_ignored() != 2) { printf("FAIL housekeeping-count=%u\n", (unsigned)midi_merge_syx_ignored()); failures++; }
        expect("housekeeping-sysex-swallowed", gm, sizeof gm);
    }

    // post tap: a unit injected from it lands right behind the SysEx it saw,
    // ahead of what the same source sends next
    {
        midi_merge_init(); outn = 0;
        midi_merge_set_sysex_post(test_post);
        const uint8_t gm[] = {0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7};
        for (unsigned i = 0; i < sizeof gm; i++) midi_merge_byte(MIDI_SRC_JACK, gm[i]);
        midi_merge_byte(MIDI_SRC_JACK, 0x90); midi_merge_byte(MIDI_SRC_JACK, 60); midi_merge_byte(MIDI_SRC_JACK, 100);
        drain();
        const uint8_t want[] = {0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7, 0xB0, 91, 10, 0x90, 60, 100};
        expect("post-tap-inject-order", want, sizeof want);
        midi_merge_set_sysex_post(0);
    }

    // a burst far larger than the queue (a player's stop: a note off for every
    // key), fed as the pump does, only while there is room, and drained at the
    // FPGA's pace: nothing is lost. Without the check most of it was.
    {
        midi_merge_init(); outn = 0;
        midi_merge_set_pace_us(325);
        const int N = 600;
        int sent = 0, units = 0;
        while (units < N || sent < N * 3) {
            while (sent < N * 3 && midi_merge_room(MIDI_SRC_USB)) {
                const uint8_t m[3] = {(uint8_t)(0x80 | (sent / 3 / 128)), (uint8_t)(sent / 3 % 128), 0};
                midi_merge_byte(MIDI_SRC_USB, m[sent % 3]);
                sent++;
            }
            units += midi_merge_poll();
            if (outn >= 3) { if (out[0] != (0x80 | ((units - 1) / 128)) || out[1] != (units - 1) % 128) { printf("FAIL burst order at %d\n", units); failures++; break; } outn = 0; }
        }
        if (midi_merge_dropped(MIDI_SRC_USB)) { printf("FAIL burst: %u lost\n", (unsigned)midi_merge_dropped(MIDI_SRC_USB)); failures++; }
        midi_merge_init(); outn = 0;
        for (int i = 0; i < N; i++) { midi_merge_byte(MIDI_SRC_USB, 0x80); midi_merge_byte(MIDI_SRC_USB, (uint8_t)(i % 128)); midi_merge_byte(MIDI_SRC_USB, 0); }
        printf("burst of %d note offs: 0 lost with the room check, %u without\n", N, (unsigned)midi_merge_dropped(MIDI_SRC_USB));
        midi_merge_init(); midi_merge_set_pace_us(0); outn = 0;
    }

    if (failures) { printf("*** MIDI-MERGE-UNIT FAIL (%d) ***\n", failures); return 1; }
    printf("*** MIDI-MERGE-UNIT PASS ***\n");
    return 0;
}
