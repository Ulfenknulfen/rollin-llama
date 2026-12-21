// SPDX-License-Identifier: GPL-2.0-or-later
// midi_state.h — what the music has set up, kept across a persona switch.
//
// Every message the persona gets passes midi_state_tap() (the merge's tap,
// next to the display copy). It keeps per channel the bank (CC 0 and 32),
// the program, volume (CC 7), pan (CC 10), expression (CC 11), reverb and
// chorus send (CC 91, 93), and the GS effect settings (DT1 to 40 01 30..3F:
// reverb and chorus macro, type, level, time, ...). After a persona switch,
// midi_state_replay() sends what was set again, behind the user's synth
// defaults: the new persona plays on with the same instruments and effects
// instead of piano and its own reverb until the music happens to send them.
// A reset from the music (GS Reset, GM System On, the MT-32's) forgets all of
// it, as the synth itself does. Notes are not kept: a held note is cut by the
// switch anyway.
#ifndef MIDI_STATE_H
#define MIDI_STATE_H
#include <stdint.h>

void midi_state_tap(const uint8_t *b, uint16_t n);
// out: called once per message (status + data, or F0..F7)
void midi_state_replay(void (*out)(const uint8_t *b, uint16_t n));
void midi_state_clear(void);
#endif
