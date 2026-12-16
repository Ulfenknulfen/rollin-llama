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
#define RL_SYNTH_BYTES  (2 * SYNTHDEF_MT_N + 3 * SYNTHDEF_GS_N + 3)   // 73: + BB_BTS 1, OPL3 2
// BB_BTS and OPL3 send no MIDI. Their parameter 0 is the switch's start
// value (BB_BTS 1 = Beep mode, OPL3 1 = DMXOPL), read by main.c when the
// persona is entered. The OPL3's parameter 1 is the SB16 output filter
// (hdl/opl3/rl_opl3_lpf.sv, 0 = off, original = on): a register write to the
// bitstream when the OPL3 starts and whenever it changes while it runs.
#define SYNTHDEF_UNSET  0xFF

void synthdef_init(uint8_t *store);          // RL_SYNTH_BYTES in the settings record (copied to RAM)
int  synthdef_dirty(void);                   // the RAM copy differs from the record
int  synthdef_count(int kind);               // parameters of a persona kind, 0 = none
int  synthdef_get(int kind, int par);        // value, or -1 for original
// set (value >= 0) or back to original (-1) in RAM; clamps. Returns 1 if it changed.
int  synthdef_set(int kind, int par, int value);
void synthdef_running(int kind);             // the persona now running, -1 none
void synthdef_apply(int src);                // the running persona's values, queued on src
// midi_merge SysEx post tap (midi_merge_set_sysex_post): a reset -> apply
void synthdef_post(int src, const uint8_t *syx, uint16_t len);
// card-manager commands 08..0B (len and F7 checked by the caller's frame)
void synthdef_cmd(const uint8_t *syx, uint16_t len);
int  synthdef_take_save(void);               // 1: the record changed, write it now; clears
#endif
