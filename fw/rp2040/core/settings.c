// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// settings.c — persistent card settings (see settings.h).
// =============================================================================
#include <string.h>
#include "settings.h"
#include "flash_layout.h"
#include "link_rx.h"       // link_crc16: the project's CRC-16/CCITT-FALSE
#include "rl_hal.h"

#include "volume.h"

#define REC_LEN RL_SETTINGS_REC_LEN

static uint16_t rec_crc(const uint8_t *r, int n)   // over the n bytes before the crc
{
    uint16_t c = 0xFFFF;
    for (int i = 0; i < n; i++) c = link_crc16(c, r[i]);
    return c;
}

int settings_encode(const rl_settings_t *s, uint8_t *r)
{
    uint32_t m = RL_SETTINGS_MAGIC, v = RL_SETTINGS_VERSION, f = s->flags;
    for (int i = 0; i < 4; i++) { r[i] = (uint8_t)(m >> 8*i); r[4+i] = (uint8_t)(v >> 8*i); r[8+i] = (uint8_t)(f >> 8*i); }
    memset(r + 12, 0, 8);
    strncpy((char *)(r + 12), s->last_persona, 8);
    r[20] = s->volume > RL_VOL_MAX ? RL_VOL_MAX : s->volume;
    r[21] = 0;
    uint16_t c = rec_crc(r, 22);
    r[22] = (uint8_t)c; r[23] = (uint8_t)(c >> 8);
    return REC_LEN;
}

int settings_decode(const uint8_t *r, rl_settings_t *s)
{
    uint32_t m = 0, v = 0, f = 0;
    for (int i = 3; i >= 0; i--) { m = (m << 8) | r[i]; v = (v << 8) | r[4+i]; f = (f << 8) | r[8+i]; }
    if (m != RL_SETTINGS_MAGIC) return -1;
    if (v == 1) {                                   // pre-volume record
        if ((uint16_t)(r[20] | (r[21] << 8)) != rec_crc(r, 20)) return -1;
        s->volume = RL_VOL_DEFAULT;
    } else if (v == RL_SETTINGS_VERSION) {
        if ((uint16_t)(r[22] | (r[23] << 8)) != rec_crc(r, 22)) return -1;
        s->volume = r[20] > RL_VOL_MAX ? RL_VOL_MAX : r[20];
    } else
        return -1;
    s->flags = f;
    memcpy(s->last_persona, r + 12, 8);
    s->last_persona[7] = 0;
    return 0;
}

void settings_load(rl_settings_t *s)
{
    uint8_t r[REC_LEN];
    hal_flash_read(RL_FLASH_SETTINGS_OFF, r, REC_LEN);
    if (settings_decode(r, s) != 0) {
        s->flags = RL_SETTINGS_DEFAULT_FLAGS;
        s->last_persona[0] = 0;
        s->volume = RL_VOL_DEFAULT;
    }
}

int settings_save(const rl_settings_t *s)
{
    uint8_t want[REC_LEN], have[REC_LEN];
    settings_encode(s, want);
    hal_flash_read(RL_FLASH_SETTINGS_OFF, have, REC_LEN);
    if (memcmp(want, have, REC_LEN) == 0) return 0;      // no erase for no change
    static uint8_t sector[4096];
    memset(sector, 0xFF, sizeof sector);
    memcpy(sector, want, REC_LEN);
    return hal_flash_write_sector(RL_FLASH_SETTINGS_OFF, sector);
}
