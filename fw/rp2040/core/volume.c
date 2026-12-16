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
