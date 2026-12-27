// SPDX-License-Identifier: GPL-2.0-or-later
// unit_midistate_merge.c: midi_state.c connected to the real midi_merge.c, as
// in main.c (the merge's tap records, the replay goes through
// midi_merge_inject). The three cases of the review of PR #20: the replay
// must not erase the state it replays, messages during a persona boot must
// still be recorded, and live music must not overtake the replay.
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../../fw/rp2040/core/midi_merge.h"
#include "../../fw/rp2040/core/midi_state.h"

static uint8_t out[8192];
static int outn;
void hal_uart_send(uint8_t b) { if (outn < (int)sizeof out) out[outn++] = b; }
static uint64_t now_us;
uint64_t hal_time_us(void) { return now_us; }
void hal_midi_activity(void) {}

static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL "); printf(__VA_ARGS__); printf("\n"); failures++; } else { printf("pass "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void send(int src, const uint8_t *b, int n) { for (int i = 0; i < n; i++) midi_merge_byte(src, b[i]); }
#define SEND(src, ...) do { const uint8_t m_[] = { __VA_ARGS__ }; send(src, m_, sizeof m_); } while (0)
// as main.c's midi_tap: midi_state keeps the music's, not the board's own
static void tapf(const uint8_t *b, uint16_t n) { if (midi_merge_tap_origin() != MIDI_TAP_BOARD) midi_state_tap(b, n); }
static void replay_out(const uint8_t *b, uint16_t n) { midi_merge_inject(MIDI_SRC_REPLAY, b, n); }
// paced like the board (325 us a byte), the clock running on
static void drain(void)
{
    for (int i = 0; i < 200000; i++) { midi_merge_poll(); now_us += 25; }
}
static void start(void)
{
    midi_merge_init();
    midi_merge_set_tap(tapf);
    midi_merge_set_pace_us(325);
    midi_state_clear();
    drain(); outn = 0;
}
// position of a message in the output, -1 if missing
static int find(const uint8_t *m, int n)
{
    for (int i = 0; i + n <= outn; i++) if (!memcmp(out + i, m, n)) return i;
    return -1;
}
#define FIND(...) ({ const uint8_t m_[] = { __VA_ARGS__ }; find(m_, sizeof m_); })
static void replay(void) { outn = 0; midi_state_replay(replay_out); drain(); }

int main(void)
{
    // 1. The replay's own messages are not recorded: a reverb macro in it
    //    does not clear 31..37 before they are sent, nor for later switches.
    start();
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x30,0x04,0x0B,0xF7);   // reverb macro
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x33,0x50,0x3C,0xF7);   // 40 01 33
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x34,0x60,0x2B,0xF7);   // 40 01 34
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x38,0x02,0x05,0xF7);   // chorus macro
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x3A,0x40,0x45,0xF7);   // 40 01 3A
    drain();
    for (int pass = 1; pass <= 2; pass++) {
        replay();
        int m30 = FIND(0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x30,0x04), m33 = FIND(0x40,0x01,0x33,0x50), m34 = FIND(0x40,0x01,0x34,0x60);
        int m38 = FIND(0x40,0x01,0x38,0x02), m3a = FIND(0x40,0x01,0x3A,0x40);
        CHECK(m30 >= 0 && m33 > m30 && m34 > m33 && m38 > m34 && m3a > m38,
              "replay %d: both macros and the values behind them, in order", pass);
    }

    // 2. During a persona boot the messages are dropped, but recorded.
    start();
    SEND(MIDI_SRC_USB, 0xC0, 5); drain();
    midi_merge_set_discard(1);
    outn = 0;
    SEND(MIDI_SRC_USB, 0xC0, 40);
    drain();
    CHECK(outn == 0, "during the boot nothing reaches the persona");
    midi_merge_set_discard(0);
    replay();
    CHECK(FIND(0xC0, 40) >= 0 && FIND(0xC0, 5) < 0, "program 40 from the boot is replayed, not 5");
    // a new song starting during the switch: its reset and setup count
    SEND(MIDI_SRC_USB, 0xC1, 7, 0xB1, 7, 90); drain();
    midi_merge_set_discard(1);
    SEND(MIDI_SRC_USB, 0xF0,0x41,0x10,0x42,0x12,0x40,0x00,0x7F,0x00,0x41,0xF7);   // GS Reset
    SEND(MIDI_SRC_JACK, 0xC2, 33);
    midi_merge_set_discard(0);
    replay();
    CHECK(FIND(0xC2, 33) >= 0 && FIND(0xC1, 7) < 0 && FIND(0xB1, 7, 90) < 0 && FIND(0xC0, 40) < 0,
          "a GS Reset during the boot forgets the old song, the new setup is kept");

    // 3. Live music does not overtake the replay.
    start();
    SEND(MIDI_SRC_USB, 0xCF, 10); drain();
    outn = 0;
    midi_state_replay(replay_out);
    SEND(MIDI_SRC_WT, 0xCF, 99);
    SEND(MIDI_SRC_JACK, 0x9F, 60, 100);
    drain();
    int r = FIND(0xCF, 10), l = FIND(0xCF, 99), n = FIND(0x9F, 60, 100);
    CHECK(r >= 0 && l > r && n > r, "the replay's program 10 before the header's 99 and the jack's note");
    replay();
    CHECK(FIND(0xCF, 99) >= 0 && FIND(0xCF, 10) < 0, "the next replay has the newer 99");
    // unpaced (the gs2k, OPL3, AWE32 drivers) the same
    midi_merge_set_pace_us(0);
    outn = 0;
    midi_state_replay(replay_out);
    SEND(MIDI_SRC_USB, 0xCF, 1);
    drain();
    CHECK(FIND(0xCF, 99) >= 0 && FIND(0xCF, 1) > FIND(0xCF, 99), "unpaced: the replay first too");

    // the full replay fits its queue, and none of it goes through the USB queue
    start();
    for (int c = 0; c < 16; c++) {
        SEND(MIDI_SRC_USB, 0xB0 | c, 0, 1, 0xB0 | c, 32, 2, 0xC0 | c, 3, 0xB0 | c, 7, 4);
        SEND(MIDI_SRC_USB, 0xB0 | c, 10, 5, 0xB0 | c, 11, 6, 0xB0 | c, 91, 7, 0xB0 | c, 93, 8);
        drain();
    }
    for (int a = 0x30; a <= 0x3F; a++) {
        uint8_t m[11] = { 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,(uint8_t)a,0x01,0,0xF7 };
        m[9] = (uint8_t)((128 - ((0x40 + 0x01 + a + 1) & 127)) & 127);
        send(MIDI_SRC_USB, m, 11); drain();
    }
    replay();
    int bytes = outn;
    CHECK(bytes == 16 * 11 + 16 * (3 * 7 + 2) && midi_merge_dropped(MIDI_SRC_USB) == 0,
          "everything set: %d bytes out (%d with the length headers), nothing dropped", bytes, bytes + 2 * (16 + 16 * 8));
    // the board's own messages (the synth defaults) are not the music's
    start();
    SEND(MIDI_SRC_USB, 0xB3, 91, 70); drain();
    { const uint8_t d[] = { 0xB3, 91, 20 }; midi_merge_inject(MIDI_SRC_USB, d, 3); midi_merge_inject(MIDI_SRC_REPLAY, d, 3); }
    drain();
    replay();
    CHECK(FIND(0xB3, 91, 70) >= 0 && FIND(0xB3, 91, 20) < 0, "the synth defaults are sent, but not replayed as the music's");
    start();
    SEND(MIDI_SRC_USB, 0xCF, 10); drain();
    midi_state_replay(replay_out);
    midi_merge_flush();
    outn = 0; drain();
    CHECK(outn == 0, "midi_merge_flush drops a waiting replay");

    printf(failures ? "UNIT MIDISTATE+MERGE: %d FAILED\n" : "UNIT MIDISTATE+MERGE: all pass\n", failures);
    return failures != 0;
}
