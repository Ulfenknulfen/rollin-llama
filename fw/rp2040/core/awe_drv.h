// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// awe_drv.h: the AWE32 persona's driver. MIDI in, EMU8000 register writes
// out: what AWEUTIL / the Windows driver do on a real card. The EMU8000 has
// no MIDI of its own, so this runs on the RP2040 (and on the host, against
// the 86Box EMU8000 model, sim/awe32).
//
// The note handling follows the Linux emux / emu8000 driver (Steve
// Ratcliffe, Takashi Iwai; GPL-2.0-or-later), the zone parameters come from
// the bank table (awe_bank.h).
//
// Registers go out through awe_hw: port 0..3 = the EMU8000's DATA0 (0x620),
// DATA1 (0xA20), DATA2 (0xA22), DATA3 (0xE20); cmd = register << 5 | channel,
// as written to its pointer register. w32 writes a doubleword (low word
// first, as the card's port pair takes it).
// =============================================================================
#ifndef AWE_DRV_H
#define AWE_DRV_H
#include <stdint.h>

typedef struct {
    void (*w16)(void *ctx, int port, int cmd, uint16_t v);
    void (*w32)(void *ctx, int port, int cmd, uint32_t v);
    void *ctx;
} awe_hw;

// bank: an AWEB table (awe_bank.h), read in place. Returns 0, or -1 when it is
// not one. Initialises the chip (init arrays, effects, all voices off).
int  awe_init(const awe_hw *hw, const void *bank);
void awe_reset(void);                       // GM/GS reset: controllers, programs, drums
void awe_midi(uint8_t st, uint8_t d1, uint8_t d2);
void awe_sysex(const uint8_t *p, int n);    // F0 .. F7
void awe_tick(void);                        // call every ms: releases notes cut short
void awe_set_effects(int reverb_mode, int chorus_mode);   // 0..7 each, -1 = keep
void awe_set_master_volume(int v);          // 0..127 (a GM / GS reset sets 127)
void awe_set_eq(int bass, int treble);      // 0..11 each (the driver's power-up: 5, 9)
int  awe_active_voices(void);

#endif
