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
#define PSEL_KIND_BB_BTS  5            // the BeepBlaster 2.0; its Beep mode is a switch (psel_beep).
                                       // 6 is unused: the kinds are part of the 08 / 09 / 0A SysEx
#define PSEL_KIND_OPL3    7            // a Yamaha YMF262 with a GM driver (opl3_ctl.c), on the BeepBlaster's bitstream
#define PSEL_KIND_FB01    8            // a Yamaha FB-01 with its own firmware, on the BeepBlaster's bitstream
#define PSEL_KIND_MU50    9            // a Yamaha MU50 (in the sc55mk1's record, bitstream slot and button place)
#define PSEL_KIND_AWE32   10           // a Creative AWE32 (EMU8000) with its driver on the RP2040 (awe_ctl.c)
#define PSEL_KIND_UNKNOWN 11

#define PSEL_DEBOUNCE_MS  30
#define PSEL_LONG_MS      1000         // a press held this long is a long press

// Build the cycle table from the loaded manifest (call after
// rl_manifest_load). Cycle order: mt32, cm32l, sc55mk1, mu50, sc55mk2, gs2k,
// awe32, BB_BTS, FB01, OPL3, then
// any manifest personas with unrecognized names in manifest order, so
// future additions stay reachable from the button. Returns the persona
// count (0 = nothing to select). The current selection starts at the first
// cycle entry.
int  psel_init(void);

int  psel_current(void);              // manifest index of the current selection
int  psel_kind(int manifest_idx);     // PSEL_KIND_* from the manifest name
int  psel_advance(void);              // step the cycle (modes off); returns new index
int  psel_set(int manifest_idx);      // jump the cycle (SysEx path), modes off; returns index
// The BeepBlaster's Beep mode: the mode jumper of the real board, a bit of the
// select value (rl_top_bb.sv), so a change needs a boot. psel_report names
// BB_BTS BB_Beep while it is on.
#define PSEL_SEL_BEEP 0x0001u
int  psel_beep(void);                 // Beep mode on (BB_BTS selected)
int  psel_set_beep(int on);           // BB_BTS selected: set it, return it; else -1
int  psel_toggle_beep(void);          // BB_BTS selected: flip it, return the
                                      // index to boot; else -1, nothing changes
// The OPL3's bank: 0 the default (opl3_ctl.c), 1 DMXOPL, 2..5 the user's own
// (all opl3_dmx.c).
#define PSEL_BANK_MAX 5
// main.c switches it live; psel_report names the OPL3 OPL3_DMX or OPL3_U1..U4
// with one of the others.
int  psel_bank(void);                  // 0 also when the OPL3 is not selected
int  psel_set_bank(int b);             // OPL3 selected: set it, return it; else -1
void psel_set_bank_info(int (*fn)(int bank, char name[17]));   // for SysEx 0E: 1 = the bank is there, its name
// SysEx 13 <op>: the FB-01's battery (fb01_bat.h), op 0 ask, 1 save now,
// 2 take it out; fn runs later from the main loop and replies 13 <op> <result>
void psel_set_bat_cmd(void (*fn)(int op));
// F0 7D 52 4C 14 F7: the running card's last telemetry frame, for a look at its
// counters -> F0 7D 52 4C 14 <frames seen, 4 x 7 bit> <40 payload bytes as
// 80 nibbles, high first> <MIDI messages the board's merge dropped, 3 x 7 bit> F7
// (fmt byte first; all 0 before the first frame).
// Run from the main loop, as the battery's.
void psel_set_diag_cmd(void (*fn)(void));
// F0 7D 52 4C 15 <k0> <k1> <k2> F7: the panel keys held now, 15 bits (k0 bits
// 0..6, k1 7..13, k2 bit 0 = 14), 1 = held. The MU50 (mu50_card 0x719000):
// 0 Play, 1 Edit, 2 Mute/Solo, 3 Part -, 4 Part +, 5 Util, 6 Effect, 7 Enter,
// 8 Select <, 9 Select >, 10 Mode, 12 Exit, 13 Value -, 14 Value +. From the
// main loop; ignored unless such a synth runs.
void psel_set_keys_cmd(void (*fn)(uint16_t keys));

// Debounced button. Feed the raw level every loop iteration (pressed = 1).
// Returns PSEL_BTN_LONG once while a press is held PSEL_LONG_MS, else
// PSEL_BTN_SHORT on the release of a shorter press, else PSEL_BTN_NONE.
#define PSEL_BTN_NONE  0
#define PSEL_BTN_SHORT 1
#define PSEL_BTN_LONG  2
int  psel_button(int pressed, uint32_t now_ms);

// midi_merge SysEx filter (midi_merge_set_sysex_filter): consumes the card
// manager's SysEx subspace  F0 7D 52 4C ... F7  ("RL" under the educational
// manufacturer ID) and never forwards it to the persona core. Command 0x01 =
// select persona by manifest name:  F0 7D 52 4C 01 <ascii name> F7
// (any case; BB_Beep = the BeepBlaster with Beep mode on, BB_BTS = off;
// OPL3_DMX = the OPL3 with DMXOPL, OPL3 = with the default bank).
// A recognized name is latched for psel_take_pending(); anything else in the
// subspace is consumed and ignored. Non-RL SysEx passes through untouched.
int  psel_sysex_filter(const uint8_t *syx, uint16_t len);
int  psel_take_pending(void);          // latched manifest index or -1; clears
int  psel_take_pending_mode(void);     // the switch latched with it: 1 BB_Beep / OPL3_DMX,
                                       // 0 BB_BTS / OPL3, -1 other; clears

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
