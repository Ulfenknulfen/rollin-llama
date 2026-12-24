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
#include "persona_select.h"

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
    memcpy(r + 22, s->synth, SYNTHDEF_FB_OFS);
    uint16_t c = rec_crc(r, 22 + SYNTHDEF_FB_OFS);
    r[22 + SYNTHDEF_FB_OFS] = (uint8_t)c; r[23 + SYNTHDEF_FB_OFS] = (uint8_t)(c >> 8);
    // the FB01's block behind it, only with something in it
    uint8_t *x = r + RL_SETTINGS_V7_LEN;
    memset(x, 0xFF, REC_LEN - RL_SETTINGS_V7_LEN);
    memcpy(x + 3, s->synth + SYNTHDEF_FB_OFS, RL_SETTINGS_FB_N);
    for (int i = 0; i < RL_SETTINGS_FB_N; i++) {
        if (x[3 + i] == SYNTHDEF_UNSET) continue;
        x[0] = 'F'; x[1] = 'B'; x[2] = RL_SETTINGS_FB_N;
        c = rec_crc(x, 3 + RL_SETTINGS_FB_N);
        x[3 + RL_SETTINGS_FB_N] = (uint8_t)c; x[4 + RL_SETTINGS_FB_N] = (uint8_t)(c >> 8);
        break;
    }
    // the MU50's and the AWE32's blocks behind that, the same way
    static const struct { uint16_t at, from; uint8_t n, t0, t1; } blk[2] = {
        { RL_SETTINGS_MU_OFF, SYNTHDEF_MU_OFS, RL_SETTINGS_MU_N, 'M', 'U' },
        { RL_SETTINGS_AW_OFF, SYNTHDEF_AW_OFS, RL_SETTINGS_AW_N, 'A', 'W' } };
    for (int b = 0; b < 2; b++) {
        uint8_t *y = r + blk[b].at, n = blk[b].n;
        memcpy(y + 3, s->synth + blk[b].from, n);
        for (int i = 0; i < n; i++) {
            if (y[3 + i] == SYNTHDEF_UNSET) continue;
            y[0] = blk[b].t0; y[1] = blk[b].t1; y[2] = n;
            c = rec_crc(y, 3 + n);
            y[3 + n] = (uint8_t)c; y[4 + n] = (uint8_t)(c >> 8);
            break;
        }
    }
    return REC_LEN;
}

int settings_decode(const uint8_t *r, rl_settings_t *s)
{
    uint32_t m = 0, v = 0, f = 0;
    for (int i = 3; i >= 0; i--) { m = (m << 8) | r[i]; v = (v << 8) | r[4+i]; f = (f << 8) | r[8+i]; }
    if (m != RL_SETTINGS_MAGIC) return -1;
    memset(s->synth, SYNTHDEF_UNSET, RL_SYNTH_BYTES);   // v1, v2: every synth parameter original
    if (v == 1) {                                   // pre-volume record
        if ((uint16_t)(r[20] | (r[21] << 8)) != rec_crc(r, 20)) return -1;
        s->volume = RL_VOL_DEFAULT;
    } else if (v == 2) {
        if ((uint16_t)(r[22] | (r[23] << 8)) != rec_crc(r, 22)) return -1;
        s->volume = r[20] > RL_VOL_MAX ? RL_VOL_MAX : r[20];
    } else if (v >= 3 && v <= RL_SETTINGS_VERSION) {   // v3: 72 synth bytes, v4: 73 (the OPL3 filter), v5: 77 (the output stages), v6: 105 (the LED), v7: 119 (its idle times and brightness)
        int sn = v == 3 ? 72 : v == 4 ? SYNTHDEF_STAGE_OFS : v == 5 ? SYNTHDEF_LED_OFS : v == 6 ? SYNTHDEF_IDLE_OFS : SYNTHDEF_FB_OFS, k = 22 + sn;
        if ((uint16_t)(r[k] | (r[k + 1] << 8)) != rec_crc(r, k)) return -1;
        s->volume = r[20] > RL_VOL_MAX ? RL_VOL_MAX : r[20];
        memcpy(s->synth, r + 22, sn);
        const uint8_t *x = r + RL_SETTINGS_V7_LEN;      // the FB01's block
        if (v == 7 && x[0] == 'F' && x[1] == 'B' && x[2] == RL_SETTINGS_FB_N
            && (uint16_t)(x[3 + RL_SETTINGS_FB_N] | (x[4 + RL_SETTINGS_FB_N] << 8)) == rec_crc(x, 3 + RL_SETTINGS_FB_N))
            memcpy(s->synth + SYNTHDEF_FB_OFS, x + 3, RL_SETTINGS_FB_N);
        const uint8_t *y = r + RL_SETTINGS_MU_OFF;      // the MU50's block
        if (v == 7 && y[0] == 'M' && y[1] == 'U' && y[2] == RL_SETTINGS_MU_N
            && (uint16_t)(y[3 + RL_SETTINGS_MU_N] | (y[4 + RL_SETTINGS_MU_N] << 8)) == rec_crc(y, 3 + RL_SETTINGS_MU_N))
            memcpy(s->synth + SYNTHDEF_MU_OFS, y + 3, RL_SETTINGS_MU_N);
        y = r + RL_SETTINGS_AW_OFF;                     // the AWE32's block
        if (v == 7 && y[0] == 'A' && y[1] == 'W' && y[2] == RL_SETTINGS_AW_N
            && (uint16_t)(y[3 + RL_SETTINGS_AW_N] | (y[4 + RL_SETTINGS_AW_N] << 8)) == rec_crc(y, 3 + RL_SETTINGS_AW_N))
            memcpy(s->synth + SYNTHDEF_AW_OFS, y + 3, RL_SETTINGS_AW_N);
    } else
        return -1;
    if (v < 5) {                                    // the output stage was two flags, one per family
        if (f & RL_SET_ANALOG_MT) s->synth[SYNTHDEF_STAGE_OFS + PSEL_KIND_MT32]    = s->synth[SYNTHDEF_STAGE_OFS + PSEL_KIND_CM32L] = 1;
        if (f & RL_SET_ANALOG_SC) s->synth[SYNTHDEF_STAGE_OFS + PSEL_KIND_SC55MK1] = s->synth[SYNTHDEF_STAGE_OFS + PSEL_KIND_MK2]   = 1;
    }
    s->flags = f & ~RL_SET_ANALOG_MASK;
    memcpy(s->last_persona, r + 12, 8);
    s->last_persona[7] = 0;
    return 0;
}

// ---- the log ----------------------------------------------------------------
// RL_SETTINGS_SLOTS slots of RL_SETTINGS_SLOT_LEN bytes (one flash page each,
// since a program covers whole pages). The newest valid slot holds the
// settings. A slot whose first REC_LEN bytes are all 0xFF is empty; a slot
// that is neither empty nor valid is a program torn by power loss, skipped
// on read and never written again until the next erase.
#define SLOT_OFF(i) (RL_FLASH_SETTINGS_OFF + (uint32_t)(i) * RL_SETTINGS_SLOT_LEN)

typedef struct {
    int     latest;             // newest valid slot, -1 = none
    int     next;               // first slot after the last non-empty one
    uint8_t rec[REC_LEN];       // the newest valid slot's first REC_LEN bytes
} scan_t;

static int is_empty(const uint8_t *r)
{
    for (int i = 0; i < REC_LEN; i++) if (r[i] != 0xFF) return 0;
    return 1;
}

static void scan(scan_t *sc)
{
    rl_settings_t tmp;
    uint8_t r[REC_LEN];
    sc->latest = -1; sc->next = 0;
    for (int i = 0; i < RL_SETTINGS_SLOTS; i++) {
        hal_flash_read(SLOT_OFF(i), r, REC_LEN);
        if (is_empty(r)) continue;
        sc->next = i + 1;
        if (settings_decode(r, &tmp) == 0) { sc->latest = i; memcpy(sc->rec, r, REC_LEN); }
    }
}

// A record that could not be appended because the sector is full: it waits
// in RAM for settings_service to erase the sector while nothing streams.
static uint8_t pend[REC_LEN];
static int     pending;

void settings_load(rl_settings_t *s)
{
    scan_t sc;
    scan(&sc);
    if (sc.latest < 0 || settings_decode(sc.rec, s) != 0) {
        s->flags = RL_SETTINGS_DEFAULT_FLAGS;
        s->last_persona[0] = 0;
        s->volume = RL_VOL_DEFAULT;
        memset(s->synth, SYNTHDEF_UNSET, RL_SYNTH_BYTES);
    }
}

int settings_save(const rl_settings_t *s)
{
    uint8_t want[REC_LEN];
    settings_encode(s, want);
    scan_t sc;
    scan(&sc);
    if (sc.latest >= 0 && memcmp(want, sc.rec, REC_LEN) == 0) {
        pending = 0;                                     // back to what flash holds
        return 0;
    }
    if (pending || sc.next >= RL_SETTINGS_SLOTS) {      // full: erase later
        memcpy(pend, want, REC_LEN);
        pending = 1;
        return 0;
    }
    static uint8_t page[RL_SETTINGS_SLOT_LEN];
    memset(page, 0xFF, sizeof page);
    memcpy(page, want, REC_LEN);
    return hal_flash_program_page(SLOT_OFF(sc.next), page);
}

int settings_pending(void) { return pending; }

// Erase the sector and write rec (REC_LEN bytes; NULL = leave it blank) in
// slot 0.
static int rewrite(const uint8_t *rec)
{
    static uint8_t sector[4096];
    memset(sector, 0xFF, sizeof sector);
    if (rec) memcpy(sector, rec, REC_LEN);
    return hal_flash_write_sector(RL_FLASH_SETTINGS_OFF, sector);
}

int settings_compact(void)
{
    scan_t sc;
    scan(&sc);
    if (sc.next <= 1) return 0;                          // one slot or none: nothing to do
    return rewrite(sc.latest >= 0 ? sc.rec : NULL);
}

int settings_service(int busy)
{
    if (!pending || busy) return 0;
    if (rewrite(pend) != 0) return -1;                   // stays pending; tried again
    pending = 0;
    return 1;
}
