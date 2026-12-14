// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef PERSONA_SELECT_H
#define PERSONA_SELECT_H
#include <stdint.h>

// Persona kinds, keyed by manifest name. Values match STATUS_PERSONA_*
// (status.h) so main can pass a kind straight to the status LED layer.
#define PSEL_KIND_SC55MK1    0
#define PSEL_KIND_MT32    1
#define PSEL_KIND_CM32L   2
#define PSEL_KIND_MK2     3
#define PSEL_KIND_GS2K    4
#define PSEL_KIND_BB_BTS  5            // the BeepBlaster 2.0, Beeptable mode (jumper 2-3)
#define PSEL_KIND_BB_BEEP 6            // the BeepBlaster 2.0, BeepBlaster mode (jumper 1-2)
#define PSEL_KIND_OPL3    7            // a Yamaha YMF262 with a GM driver (opl3_ctl.c), on the BeepBlaster's bitstream
#define PSEL_KIND_UNKNOWN 8

#define PSEL_DEBOUNCE_MS  30

// Build the cycle table from the loaded manifest (call after
// rl_manifest_load). Cycle order: mt32, cm32l, sc55mk1, sc55mk2, gs2k,
// BB_BTS, BB_Beep, OPL3, then
// any manifest personas with unrecognized names in manifest order, so
// future additions stay reachable from the button. Returns the persona
// count (0 = nothing to select). The current selection starts at the first
// cycle entry.
int  psel_init(void);

int  psel_current(void);              // manifest index of the current selection
int  psel_kind(int manifest_idx);     // PSEL_KIND_* from the manifest name
int  psel_advance(void);              // step the cycle; returns new manifest index
int  psel_set(int manifest_idx);      // jump the cycle (SysEx path); returns index

// Debounced button edge detector. Feed the raw level every loop iteration
// (pressed = 1); returns 1 exactly once per debounced press.
int  psel_button(int pressed, uint32_t now_ms);

// midi_merge SysEx filter (midi_merge_set_sysex_filter): consumes the card
// manager's SysEx subspace  F0 7D 52 4C ... F7  ("RL" under the educational
// manufacturer ID) and never forwards it to the persona core. Command 0x01 =
// select persona by manifest name:  F0 7D 52 4C 01 <ascii name> F7.
// A recognized name is latched for psel_take_pending(); anything else in the
// subspace is consumed and ignored. Non-RL SysEx passes through untouched.
int  psel_sysex_filter(const uint8_t *syx, uint16_t len);
int  psel_take_pending(void);          // latched manifest index or -1; clears

// Persona state for the web flasher. Command 0x07 queries it; the reply is
//   F0 7D 52 4C 07 <state> <ascii name> F7
// with the name left out for PSEL_STATE_NONE. psel_report() stores the state
// and sends the same message unasked, so a button press shows up on the host
// without a query. USB-MIDI only, like the volume reply.
#define PSEL_STATE_STARTING 0          // persona_boot in progress
#define PSEL_STATE_RUNNING  1
#define PSEL_STATE_FAILED   2          // boot failed: red LED, no persona
#define PSEL_STATE_NONE     3          // nothing reported: no manifest, corrupt firmware, wrong board
void psel_report(int manifest_idx, int state);
#endif
