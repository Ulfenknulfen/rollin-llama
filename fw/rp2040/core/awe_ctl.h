// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// awe_ctl.h: the AWE32 persona on the RP2040. The EMU8000 has no MIDI of its
// own: the driver (awe_drv.c) runs here on the merged MIDI stream, and its
// register writes go to the card over the boot link (awe32_card.sv windows:
// 0x700000 the register-write queue, 0x710000 the effect set-up from
// awe_fxdec.c).
// =============================================================================
#ifndef AWE_CTL_H
#define AWE_CTL_H
#include <stdint.h>

#define AWE_REG_HW   0x700000u          // register writes: {port, hi, cmd} then the data, in pairs
#define AWE_FX_HW    0x710000u          // effect set-up: value k at + 2k (low half), + 2k + 1 (high half)

// tab: the persona's table image (two AWEB banks, GM then GS, the second at
// the first 4 KB boundary behind the first; awe_bank.h), read in place.
// gs: 1 the GS bank (SYNTHGS.SBK), 0 the GM bank. Returns 0, -1 if the table
// is not usable (then nothing was sent).
int  awe_ctl_init(const uint8_t *tab, uint32_t bytes, int gs);
void awe_ctl_byte(uint8_t b);          // one byte of the merged MIDI stream
void awe_ctl_tick(void);               // every main-loop pass: the driver's ms tick
void awe_ctl_all_off(void);
// The user's synth settings (synthdef.h, kind PSEL_KIND_AWE32), v < 0 = the
// driver's own: 0 bank (0 GS, 1 GM: a change re-initialises the chip), 1 master
// volume, 2 reverb type 0..7, 3 chorus type 0..7, 4 bass 0..11, 5 treble 0..11,
// 6 / 7 reverb / chorus send of every channel (controllers 91 / 93).
#define AWE_PAR_N 8
void awe_ctl_param(int par, int v);
uint32_t awe_ctl_stat(int id);         // 0 register writes sent, 1 link frames, 2 voices on
#endif
