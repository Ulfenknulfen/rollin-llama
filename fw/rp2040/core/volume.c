// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// volume.c — DAC volume: value, card push, idle auto-save decision (volume.h).
// =============================================================================
#include "volume.h"
#include "bulk_push.h"

static uint8_t  cur = RL_VOL_DEFAULT;
static int      dirty;
static uint32_t t_change;      // ms of the last vol_set

void vol_init(uint8_t idx, uint32_t now_ms)
{
    cur = idx > RL_VOL_MAX ? RL_VOL_MAX : idx;
    dirty = 0;
    t_change = now_ms;
}

void vol_set(uint8_t idx, uint32_t now_ms)
{
    cur = idx > RL_VOL_MAX ? RL_VOL_MAX : idx;
    dirty = 1;
    t_change = now_ms;
    vol_push();
}

uint8_t vol_get(void) { return cur; }

void vol_push(void)
{
    // Harmless with no persona up (the link is idle and nothing decodes it);
    // never overlaps a persona push (SysEx is discarded during boot and the
    // push runs synchronously on this core).
    bulk_write_halfword(RL_VOL_HW, cur);
}

int  vol_dirty(void) { return dirty; }

static uint8_t an_mode;        // bit 0 MT-32 family on, bit 1 SC-55 family on, bit 2 tap post
static uint8_t an_fam_sc;      // running persona's family: 1 = SC-55, 0 = MT-32/CM-32L
static uint8_t an_stage;       // the running persona has an output stage (gs2k has none and ignores the register)

void an_init(uint8_t mode) { an_mode = mode & 7; }

void an_set(uint8_t mode, uint32_t now_ms)
{
    an_mode = mode & 7;
    dirty = 1;                 // shares the volume's idle auto-save (bits 0-1 are in the flags)
    t_change = now_ms;
    an_push();
}

uint8_t an_get(void) { return an_mode; }

void an_persona(const char *name)
{
    an_fam_sc = (name[0] == 's' && name[1] == 'c') ? 1 : 0;   // sc55mk1 / sc55mk2
    an_stage = an_fam_sc || name[0] == 'm' || name[0] == 'c';      // mt32 / cm32l
}

void an_push(void)
{
    // With the stage on, the capture stream and USB audio tap after it too, so
    // they carry what the DAC plays; off, they stay on the bit-exact frames.
    int on = (an_mode >> an_fam_sc) & 1;
    bulk_write_halfword(RL_AN_HW, (uint16_t)(on | ((on || (an_mode & RL_AN_TAP)) ? 2 : 0)));
}

int an_post(void)
{
    return an_stage && (((an_mode >> an_fam_sc) & 1) || (an_mode & RL_AN_TAP));
}

void vol_saved(void) { dirty = 0; }

int vol_save_due(uint32_t now_ms, uint32_t last_midi_ms, int audio_streaming)
{
    if (!dirty) return 0;
    uint32_t since = now_ms - t_change;                 // wrap-safe
    if (since >= VOL_SAVE_DEADLINE_MS) return 1;
    if (since < VOL_SAVE_IDLE_MS) return 0;
    if (audio_streaming) return 0;
    if (now_ms - last_midi_ms < VOL_SAVE_MIDI_QUIET_MS) return 0;
    return 1;
}
