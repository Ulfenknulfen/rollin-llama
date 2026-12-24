// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// synthdef.h: the synths' own defaults, set by the user. Per persona a
// list of the parameters its original takes over SysEx (MT-32 / CM-32L
// system area, GS system and effect parameters, the parts' reverb and
// chorus sends), each either "original" (nothing is sent: the ROM's value
// holds) or a value. The values go to the synth after the persona has
// booted and right behind every reset a game or player sends (GS Reset,
// GM / GM2 System On, an MT-32 reset), so they are the synth's starting
// point and whatever the music sets afterwards still wins.
//
// Stored in the settings record (settings.h v3, RL_SYNTH_BYTES, 0xFF =
// original). Edits change a copy in RAM, which the synths get at once;
// the flash is written only by the save command, so trying values out
// costs no flash writes. The web flasher edits them live over the
// card-manager SysEx (persona_select.h):
//   F0 7D 52 4C 08 <kind> <param> <set> <value> F7   set (set 1) or back
//        to original (set 0); a running persona gets a set value at once
//        (the flasher sends an original value itself)
//   F0 7D 52 4C 09 <kind> F7    query -> F0 7D 52 4C 09 <kind> <unsaved>
//        <n> { <set> <value> } x n F7   (<unsaved> 1: RAM differs from flash)
//   F0 7D 52 4C 0A <kind> F7    every parameter of that persona back to
//        original (nothing sent)
//   F0 7D 52 4C 0B F7           save: the RAM copy into the settings record
// <kind> is the persona kind (persona_select.h PSEL_KIND_*); kinds
// without parameters answer with n = 0. The start modes of BB_BTS and OPL3
// take effect the next time the persona starts: no restart, nothing sent.
// =============================================================================
#ifndef SYNTHDEF_H
#define SYNTHDEF_H
#include <stdint.h>

#define SYNTHDEF_MT_N   5     // MT-32, CM-32L: master tune, reverb mode / time / level, master volume
#define SYNTHDEF_GS_N   20    // SC-55 mk1 / mk2, GS2K: see synthdef.c gs_par
#define SYNTHDEF_STAGE_OFS (2 * SYNTHDEF_MT_N + 3 * SYNTHDEF_GS_N + 3)   // 73: after BB_BTS 1, OPL3 2
#define SYNTHDEF_STAGE_N   4  // the vintage output stage of SC-55 mk1, MT-32, CM-32L, SC-55 mk2 (PSEL_KIND_* 0..3)
#define SYNTHDEF_LED_OFS   (SYNTHDEF_STAGE_OFS + SYNTHDEF_STAGE_N)       // 77
#define SYNTHDEF_LED_N     6  // the status LED, the last six parameters of every kind: see below
#define SYNTHDEF_LED_ST    4  // of them stored per kind behind the stages (effect, red, green, blue)
#define SYNTHDEF_IDLE_OFS  (SYNTHDEF_LED_OFS + 7 * SYNTHDEF_LED_ST)      // 105: the fifth, one per kind (v7)
#define SYNTHDEF_BRIGHT_OFS (SYNTHDEF_IDLE_OFS + 7)                      // 112: the sixth, one per kind (v7)
#define SYNTHDEF_FB_OFS    (SYNTHDEF_BRIGHT_OFS + 7)                     // 119: up to here the v7 record: kinds 0..5, then the OPL3
#define SYNTHDEF_FB_N      20 // FB01: see synthdef.c fb_par; then its LED's six, all in one block
#define SYNTHDEF_MU_OFS    (SYNTHDEF_FB_OFS + SYNTHDEF_FB_N + SYNTHDEF_LED_N)   // 145: the MU50's, behind the FB01's
#define SYNTHDEF_MU_N      10 // MU50: see synthdef.c mu_par; then its LED's six, all in one block
#define SYNTHDEF_AW_OFS    (SYNTHDEF_MU_OFS + SYNTHDEF_MU_N + SYNTHDEF_LED_N)   // 161: the AWE32's, behind the MU50's
#define SYNTHDEF_AW_N      8  // AWE32: awe_ctl.h awe_ctl_param; then its LED's six, all in one block
#define RL_SYNTH_BYTES  (SYNTHDEF_AW_OFS + SYNTHDEF_AW_N + SYNTHDEF_LED_N)   // 175
// BB_BTS and OPL3 send no MIDI. Their parameter 0 is the switch's start
// value (BB_BTS 1 = Beep mode, OPL3 1 = DMXOPL, 2..5 = a bank of the user's), read by main.c when the
// persona is entered. The OPL3's parameter 1 is the SB16 output filter
// (hdl/opl3/rl_opl3_lpf.sv, 0 = off, original = on): a register write to the
// bitstream when the OPL3 starts and whenever it changes while it runs.
#define SYNTHDEF_UNSET  0xFF

// The vintage output stage (design/analog-stage.md), one switch per synth:
// the last parameter of the MT-32 and CM-32L (5) and of the SC-55 mk1 and
// mk2 (20); 0 = off, 1 = on, original = off. The GS2K has no stage. The
// card's register (RL_AN_HW, rl_bulk_rx -> rl_analog_stage: bit 0 stage on,
// bit 1 capture tap after the stage) is written at persona boot after DONE,
// like the volume, and on every change while the synth runs.
// SysEx F0 7D 'R' 'L' 05 <mm> F7 sets the stages per family, live and
// unsaved: bit 0 MT-32 and CM-32L, bit 1 both SC-55s, bit 2 the
// capture tap (never saved). 06 queries: a family bit is 1 if either is on.
#define RL_AN_HW        0xFFFF04u
#define RL_AN_MT        0x01u
#define RL_AN_SC        0x02u
#define RL_AN_TAP       0x04u
void    synthdef_stage_push(int kind);       // register write for this persona kind
void    synthdef_stage_set(uint8_t mode);    // SysEx 05
int synthdef_stage_post(void);   // 1: the running persona's capture stream is the filtered signal
uint8_t synthdef_stage_get(void);            // SysEx 06

// The status LED while the persona runs, its last six parameters: what it
// does without MIDI (0 = breathe, 1 = blink, 2 = off, original = the
// persona's own), then red, green, blue, 0..127 as on a screen, then the
// seconds without MIDI before it goes back to that, 1..10 (original 3 s),
// then the brightness in tenths, 1..10 (original 10 = full; squared on the
// LED, as the breath). The colour counts
// only with all three set. Applied live; synthdef_take_led() tells the main
// loop. kind: PSEL_KIND_*. *blink, *idle_ms and *tenths are left alone if
// original. Returns 1 = own colour. Never for an error: status.c.
int  synthdef_led(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths);
int  synthdef_take_led(void);                // 1: the running persona's LED changed; clears

void synthdef_init(uint8_t *store);          // RL_SYNTH_BYTES in the settings record (copied to RAM)
int  synthdef_dirty(void);                   // the RAM copy differs from the record
int  synthdef_count(int kind);               // parameters of a persona kind, 0 = none
int  synthdef_get(int kind, int par);        // value, or -1 for original
// set (value >= 0) or back to original (-1) in RAM; clamps. Returns 1 if it changed.
int  synthdef_set(int kind, int par, int value);
void synthdef_running(int kind);             // the persona now running, -1 none
void synthdef_apply(int src);                // the running persona's values, queued on src
// The MU50's sound module mode beyond XG and TG300B (2 C/M, 3 DOC, 4 PERFORM)
// has no message: the board presses the panel keys for it (main.c). Set by
// synthdef; 0 = nothing pending, else the wanted mode + 1.
int  synthdef_take_mu_keys(void);
// midi_merge SysEx post tap (midi_merge_set_sysex_post): a reset -> apply
void synthdef_post(int src, const uint8_t *syx, uint16_t len);
// card-manager commands 08..0B (len and F7 checked by the caller's frame)
void synthdef_cmd(const uint8_t *syx, uint16_t len);
int  synthdef_take_save(void);               // 1: the record changed, write it now; clears
#endif
