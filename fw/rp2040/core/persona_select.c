// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// persona_select.c: persona selection by button cycle and SysEx
// direct-select, both resolved against the flash manifest by NAME.
//
// The cycle is keyed on manifest names, not indices, so its order holds
// whatever the manifest record order: mt32, cm32l, sc55mk1, sc55mk2, gs2k,
// BB_BTS, BB_Beep, OPL3, then any unrecognized names in manifest order. An image with fewer
// personas yields a shorter cycle.
// =============================================================================
#include "persona_select.h"
#include "flash_layout.h"
#include "rl_hal.h"
#include "volume.h"

// Keep in step with status.h's STATUS_PERSONA_*: the LED table is keyed on
// these same numbers.
static const char *const kind_names[] = { "sc55mk1", "mt32", "cm32l", "sc55mk2", "gs2k",
                                          "BB_BTS", "BB_Beep", "OPL3" };
static const int cycle_pref[] = { PSEL_KIND_MT32, PSEL_KIND_CM32L, PSEL_KIND_SC55MK1,
                                  PSEL_KIND_MK2, PSEL_KIND_GS2K,
                                  PSEL_KIND_BB_BTS, PSEL_KIND_BB_BEEP, PSEL_KIND_OPL3 };

static int cycle[RL_MAX_PERSONAS];     // manifest indices in cycle order
static int n_cycle;
static int cur_pos;                    // position in cycle[]
static int pending;                    // SysEx-latched manifest index or -1
// Last psel_report(). The name is copied, not kept as an index, so a
// psel_init() on another manifest cannot make it point at the wrong record.
static uint8_t st_state = PSEL_STATE_NONE;
static char    st_name[9];

static uint8_t  btn_stable, btn_raw_last;
static uint32_t btn_raw_since;

// Names match whatever their case: ROLLIN.COM sends them lowercased, and
// BB_BTS / BB_Beep are mixed case in the manifest.
static char lc(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c; }
static int name_eq(const char *name, const char *want)
{
    for (int i = 0; i < 9; i++) {
        if (lc(name[i]) != lc(want[i])) return 0;
        if (name[i] == 0)       return 1;
    }
    return 0;
}

int psel_kind(int manifest_idx)
{
    const char *name = rl_manifest_persona(manifest_idx)->name;
    for (int k = 0; k < (int)(sizeof kind_names / sizeof kind_names[0]); k++)
        if (name_eq(name, kind_names[k]))
            return k;
    return PSEL_KIND_UNKNOWN;
}

int psel_init(void)
{
    int n = rl_manifest_count();
    n_cycle = 0;
    for (unsigned p = 0; p < sizeof cycle_pref / sizeof cycle_pref[0]; p++)
        for (int i = 0; i < n; i++)
            if (psel_kind(i) == cycle_pref[p])
                cycle[n_cycle++] = i;
    for (int i = 0; i < n; i++)        // unrecognized names stay reachable
        if (psel_kind(i) == PSEL_KIND_UNKNOWN)
            cycle[n_cycle++] = i;
    cur_pos = 0;
    pending = -1;
    btn_stable = btn_raw_last = 0;
    btn_raw_since = 0;
    return n_cycle;
}

int psel_current(void)
{
    return n_cycle ? cycle[cur_pos] : -1;
}

int psel_advance(void)
{
    if (n_cycle)
        cur_pos = (cur_pos + 1) % n_cycle;
    return psel_current();
}

int psel_set(int manifest_idx)
{
    for (int i = 0; i < n_cycle; i++)
        if (cycle[i] == manifest_idx)
            cur_pos = i;
    return psel_current();
}

int psel_button(int pressed, uint32_t now_ms)
{
    if ((uint8_t)pressed != btn_raw_last) {
        btn_raw_last = (uint8_t)pressed;
        btn_raw_since = now_ms;
        return 0;
    }
    if ((uint32_t)(now_ms - btn_raw_since) < PSEL_DEBOUNCE_MS)
        return 0;
    if (btn_raw_last != btn_stable) {
        btn_stable = btn_raw_last;
        return btn_stable;             // event on the debounced press edge only
    }
    return 0;
}

// F0 7D 52 4C 07 <state> <name> F7: at most 6 + 8 + 1 = 15 bytes.
static void send_state(void)
{
    uint8_t r[16];
    unsigned n = 0;
    r[n++] = 0xF0; r[n++] = 0x7D; r[n++] = 'R'; r[n++] = 'L';
    r[n++] = 0x07; r[n++] = st_state;
    for (int i = 0; i < 8 && st_name[i]; i++)
        r[n++] = (uint8_t)st_name[i] & 0x7F;
    r[n++] = 0xF7;
    hal_midi_reply(r, n);
}

void psel_report(int manifest_idx, int state)
{
    st_state = (uint8_t)state;
    st_name[0] = 0;
    if (state != PSEL_STATE_NONE && manifest_idx >= 0 && manifest_idx < rl_manifest_count()) {
        const char *name = rl_manifest_persona(manifest_idx)->name;
        int i = 0;
        for (; i < 8 && name[i]; i++)
            st_name[i] = name[i];
        st_name[i] = 0;
    }
    send_state();
}

int psel_sysex_filter(const uint8_t *syx, uint16_t len)
{
    if (len < 5 || syx[0] != 0xF0 || syx[1] != 0x7D ||
        syx[2] != 'R' || syx[3] != 'L')
        return 0;                      // not ours: forward to the persona
    // 0x02: reboot to the RP2040 ROM bootloader (BOOTSEL). The web flasher's
    // doorbell: everything else it does — version read, ROM state, firmware
    // and ROM writes — happens over PICOBOOT once the card re-enumerates as
    // RPI-RP2, so this is the ONLY live-mode op it needs. No reply exists or
    // is needed: the MIDI device disappearing IS the acknowledgement. The
    // BOOTSEL button remains the recovery path for blank/broken firmware.
    if (syx[4] == 0x02 && len == 6 && syx[5] == 0xF7) {
        hal_reboot_bootsel();
        return 1;                      // (not reached on the card)
    }
    // 0x03 <vv>: DAC volume 0..127, live (volume.h; persisted by idle auto-save)
    if (syx[4] == 0x03 && len == 7 && syx[6] == 0xF7) {
        vol_set(syx[5], hal_millis());
        return 1;
    }
    // 0x04: volume query -> reply F0 7D 52 4C 04 <vv> F7 on USB-MIDI (the
    // web flasher reads the current level with it; DIN hosts get no reply)
    if (syx[4] == 0x04 && len == 6 && syx[5] == 0xF7) {
        uint8_t r[7] = { 0xF0, 0x7D, 'R', 'L', 0x04, vol_get(), 0xF7 };
        hal_midi_reply(r, sizeof r);
        return 1;
    }
    // 0x05 <mm>: vintage output stage (bit 0 MT-32/CM-32L on, bit 1 SC-55 on,
    // bit 2 capture tap after the stage), live; bits 0-1 persisted by the
    // idle auto-save (volume.h)
    if (syx[4] == 0x05 && len == 7 && syx[6] == 0xF7) {
        an_set(syx[5], hal_millis());
        return 1;
    }
    // 0x06: mode query -> reply F0 7D 52 4C 06 <mm> F7
    if (syx[4] == 0x06 && len == 6 && syx[5] == 0xF7) {
        uint8_t r[7] = { 0xF0, 0x7D, 'R', 'L', 0x06, an_get(), 0xF7 };
        hal_midi_reply(r, sizeof r);
        return 1;
    }
    // 0x07: persona query -> reply F0 7D 52 4C 07 <state> <name> F7
    // (persona_select.h). The web flasher's persona section reads it.
    if (syx[4] == 0x07 && len == 6 && syx[5] == 0xF7) {
        send_state();
        return 1;
    }
    if (syx[4] == 0x01 && len >= 7 && len <= 14 && syx[len - 1] == 0xF7) {
        char name[9];
        int n = len - 6;               // F0 7D 52 4C 01 <name...> F7
        for (int i = 0; i < n; i++)
            name[i] = (char)syx[5 + i];
        name[n] = 0;
        for (int i = 0; i < rl_manifest_count(); i++)
            if (name_eq(rl_manifest_persona(i)->name, name)) {
                pending = i;
                break;
            }
    }
    return 1;                          // ours: consumed even if unrecognized
}

int psel_take_pending(void)
{
    int p = pending;
    pending = -1;
    return p;
}
