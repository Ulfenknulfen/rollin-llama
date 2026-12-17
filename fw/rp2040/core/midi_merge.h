// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef MIDI_MERGE_H
#define MIDI_MERGE_H
#include <stdint.h>

#define MIDI_MERGE_SOURCES 3
#define MIDI_SRC_USB  0
#define MIDI_SRC_JACK 1     // DIN/TRS jack, uart0
#define MIDI_SRC_WT   2     // wavetable header, PIO UART on GP23

#define MIDI_SYX_MAX     512
#define MIDI_MERGE_QUEUE 1024

void     midi_merge_init(void);
void     midi_merge_byte(int src, uint8_t b);
int      midi_merge_poll(void);            // 1 if a unit was emitted
uint32_t midi_merge_dropped(int src);
// 1 while a source's queue can take whatever completes next (the largest
// SysEx and what the post tap adds behind it). The USB side stops reading at
// 0, so the host waits instead of messages getting lost (a burst of note offs
// at a player's stop left notes hanging).
int      midi_merge_room(int src);

// Optional SysEx tap: every complete SysEx unit (F0..F7 inclusive) is offered
// to the filter before queueing; a nonzero return consumes it (the unit is
// NOT forwarded to the card). Cleared by midi_merge_init().
typedef int (*midi_syx_filter_t)(const uint8_t *syx, uint16_t len);
void     midi_merge_set_sysex_filter(midi_syx_filter_t fn);
// Optional SysEx post tap: called with every SysEx unit that WAS queued for
// the card, right after it (synthdef.c: a reset, then its own settings).
// midi_merge_inject from inside it lands directly behind the unit.
typedef void (*midi_syx_post_t)(int src, const uint8_t *syx, uint16_t len);
void     midi_merge_set_sysex_post(midi_syx_post_t fn);

// Optional observer: every complete message as it is queued for the persona
// (the display copy of the personas without a panel, display.h). Not called
// for real-time bytes and card-manager SysEx, nor while a persona boots.
typedef void (*midi_tap_t)(const uint8_t *b, uint16_t n);
void midi_merge_set_tap(midi_tap_t fn);
// Queue one complete unit (status + data, or F0..F7) on a source's queue,
// as if it had come in there: paced, sunk and dropped like the rest.
void     midi_merge_inject(int src, const uint8_t *b, uint16_t n);
// >0: drain at most one byte per this many us toward the FPGA (matches the
// FPGA pacing FIFO's own 322 us drain so long SysEx cannot overflow it);
// 0 = legacy whole-unit-per-poll (default; sim harness and unit tests).
void     midi_merge_set_pace_us(uint32_t us);
// discard queued bytes + parser mid-state (drop counters/pace/filter kept);
// call at persona-ready so boot-time backlog never bursts out as stale notes
void     midi_merge_flush(void);
// boot discard: parse-but-drop everything while on (framing + SysEx filter
// stay live); enabling also flushes. Set at persona_boot entry, cleared at
// firmware-ready.
void     midi_merge_set_discard(int on);
// bytes offered from any source since init (mod 2^32): an activity counter
// for "has MIDI been quiet for N ms" decisions (volume idle auto-save)
// Output sink. Default (NULL) = hal_uart_send, the FPGA link; the gs2k
// persona installs synth_ctl's byte parser here while it runs (the synth
// lives in the RP2040, the card only takes register writes).
typedef void (*midi_sink_t)(uint8_t b);
void     midi_merge_set_sink(midi_sink_t fn);
uint32_t midi_merge_bytes_in(void);
uint32_t midi_merge_syx_ignored(void);   // host housekeeping SysEx swallowed (MIDI-CI, empty)
#endif
