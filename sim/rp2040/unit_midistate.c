// unit_midistate.c: midi_state.c, what a persona switch carries over.
#include <stdio.h>
#include <string.h>
#include "../../fw/rp2040/core/midi_state.h"
static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL "); printf(__VA_ARGS__); printf("\n"); failures++; } } while (0)
static uint8_t log_[4096]; static int log_n, msgs;
static void out(const uint8_t *b, uint16_t n) { memcpy(log_ + log_n, b, n); log_n += n; msgs++; }
static void feed(const uint8_t *b, uint16_t n) { midi_state_tap(b, n); }
#define FEED(...) do { const uint8_t m[] = { __VA_ARGS__ }; feed(m, sizeof m); } while (0)
static void replay(void) { log_n = msgs = 0; midi_state_replay(out); }
int main(void)
{
    replay(); CHECK(msgs == 0, "nothing set, nothing sent");
    FEED(0xB2, 0, 8); FEED(0xB2, 32, 0); FEED(0xC2, 25); FEED(0xB2, 7, 100); FEED(0xB2, 91, 70); FEED(0xB2, 93, 20);
    FEED(0x92, 60, 100);                                                     // a note: not kept
    FEED(0xB9, 10, 30); FEED(0xC9, 16);                                      // drums: a kit
    replay();
    { const uint8_t w[] = { 0xB2,0,8, 0xB2,32,0, 0xC2,25, 0xB2,7,100, 0xB2,91,70, 0xB2,93,20, 0xC9,16, 0xB9,10,30 };
      CHECK(log_n == sizeof w && !memcmp(log_, w, sizeof w), "channel state in order: bank, program, controllers (%d bytes)", log_n); }
    FEED(0xB2, 7, 90); replay(); CHECK(log_[10] == 90, "the newest value");
    // GS effects: reverb macro 40 01 30, chorus level 40 01 3A, a two-byte write 40 01 33..34
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x30,0x04,0x0B,0xF7);
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x33,0x50,0x60,0x00,0xF7);
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x00,0x04,0x7F,0x00,0xF7);           // master volume: not an effect
    replay();
    { const uint8_t w0[] = { 0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x30,0x04,0x0B,0xF7 };
      CHECK(!memcmp(log_, w0, 11), "reverb macro, checksum as Roland's");
      CHECK(log_[18] == 0x33 && log_[19] == 0x50 && log_[29] == 0x34 && log_[30] == 0x60, "a two-byte write as two");
      CHECK(msgs == 3 + 8, "three effect bytes, then the channels (%d)", msgs); }
    // the checksum of every effect message
    for (int i = 0; i < 3; i++) { int s = 0; for (int k = 5; k < 10; k++) s += log_[11 * i + k]; CHECK((s & 127) == 0, "checksum %d", i); }
    // a macro after single values: the synth takes the macro's, so do we
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x38,0x02,0x05,0xF7);   // chorus macro after nothing of the chorus
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x01,0x30,0x05,0x0A,0xF7);   // reverb macro again
    replay();
    { int has33 = 0, has38 = 0; for (int i = 0; i + 8 < log_n; i++) if (log_[i] == 0xF0 && log_[i + 6] == 0x01) { if (log_[i + 7] == 0x33) has33 = 1; if (log_[i + 7] == 0x38) has38 = 1; }
      CHECK(!has33 && has38 && log_[8] == 0x05, "a reverb macro drops the reverb values kept before it, keeps the chorus"); }
    FEED(0xB2, 121, 0); FEED(0xB2, 11, 50); FEED(0xB2, 121, 0); replay();
    { int e = 0; for (int i = 0; i + 2 < log_n; i++) if (log_[i] == 0xB2 && log_[i + 1] == 11) e = 1; CHECK(!e, "reset all controllers: expression full again"); }
    FEED(0xF0,0x41,0x10,0x42,0x12,0x40,0x00,0x7F,0x00,0x41,0xF7); replay(); CHECK(msgs == 0, "GS Reset forgets it all");
    FEED(0xC0, 5); FEED(0xF0,0x7E,0x7F,0x09,0x01,0xF7); replay(); CHECK(msgs == 0, "GM System On too");
    FEED(0xC0, 5); FEED(0xF0,0x41,0x10,0x16,0x12,0x7F,0x00,0x00,0x01,0xF7); replay(); CHECK(msgs == 0, "the MT-32's reset too");
    FEED(0xC0, 5); FEED(0xF0,0x41,0x10,0x16,0x12,0x03,0x00,0x00,0x05,0x78,0xF7); replay(); CHECK(msgs == 1, "an MT-32 timbre write is no reset");
    printf(failures ? "UNIT MIDISTATE: %d FAILED\n" : "UNIT MIDISTATE: all pass\n", failures);
    return failures != 0;
}
