// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef PERSONA_H
#define PERSONA_H
#include "flash_layout.h"
typedef enum {
    PERSONA_OK = 0,
    PERSONA_ERR_CONFIG,
    PERSONA_ERR_BOOT_TIMEOUT,
    PERSONA_ERR_PUSH_HASH,      /* the bytes that reached SDRAM are not the
                                   bytes in flash: the link carries no CRC, so
                                   this hash is the only thing that can say so */
} persona_status_t;
persona_status_t persona_boot(const rl_persona_t *p);

/* Bits ORed into the record's select value by the next persona_boot calls:
   the BeepBlaster's Beep mode (PSEL_SEL_BEEP), 0 for everything else. */
void persona_set_sel_bits(uint16_t bits);
/* Optional: called once per boot right after the persona's firmware is
   ready (or that wait timed out), in place of the 50 ms post-ready margin
   (the margin is topped up to 50 ms if the hook returns sooner). The MIDI
   discard is still on. The firmware only notes the persona here and saves
   the settings from its main loop a second later: a flash write inside this
   window disturbed the sc55mk1. Keep it short. */
void persona_set_confirmed_hook(void (*fn)(const rl_persona_t *p));
/* Resident map (flash_layout.h RLRM): a persona whose PSRAM data a fill
 * has put in place (the full cold fill: all of them; a solo fill, RLSH:
 * that one) pushes only its BRAM windows on later switches. Lives in RAM:
 * an RP2040 reset (power-up, flasher reboot) forgets it and the next boot
 * fills again. persona_resident() is nonzero while any persona is in place. */
int  persona_resident(void);
void persona_invalidate(void);        /* force the next boot to fill (full first) */
/* 1 (and cleared) when the last persona_boot failed in a way one more try
 * can fix: a WARM hash miss (the map was dropped), or a FULL cold fill that
 * missed while the image has solo hashes (the retry fills this persona alone). */
int  persona_take_retry(void);
// an image of the board's own, pushed after the persona's own and hashed
// with them; only for a persona whose push hash the board makes itself (the
// FB01). fn: 1 = *im is there.
void persona_set_extra_image(int (*fn)(const rl_persona_t *p, rl_image_t *im));

#endif
