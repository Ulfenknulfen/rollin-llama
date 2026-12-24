// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// persona_select.c: persona selection by button cycle and SysEx
// direct-select, both resolved against the flash manifest by NAME.
//
// The cycle is keyed on manifest names, not indices, so its order holds
// whatever the manifest record order: mt32, cm32l, sc55mk1, mu50, sc55mk2, gs2k,
// awe32, BB_BTS, FB01, OPL3, then any unrecognized names in manifest order. An image with
// fewer personas yields a shorter cycle.
//
// The BeepBlaster is ONE persona, BB_BTS, with its Beep mode (the real
// board's mode jumper) as a switch, kept here as `beep`; main.c boots the
// persona anew with the mode's select bit (PSEL_SEL_BEEP). The SysEx name
// BB_Beep selects BB_BTS with Beep mode on, BB_BTS with it off, and while it
// is on the persona reports itself as BB_Beep. Beep mode is not saved: it
// starts off, and goes off on any switch to another persona.
//
// The OPL3 has two instrument banks, the Windows 9x SB16 FM driver's
// (default, opl3_ctl.c) and DMXOPL (opl3_dmx.c). The bank is a switch of the
// OPL3 persona too, kept here as `bank`; main.c changes it live, without a
// new boot. Banks 2..5 are the user's own, in DMXOPL's format. The SysEx
// names OPL3_DMX and OPL3_U1..OPL3_U4 select the OPL3 with one of them, OPL3
// with the default bank, and the persona reports itself by that name. Not saved either: it starts off and goes off on any switch.
// =============================================================================
#include "persona_select.h"
#include "flash_layout.h"
#include "rl_hal.h"
#include "volume.h"
#include "synthdef.h"
#include "display.h"
#include "status.h"

// Keep in step with status.h's STATUS_PERSONA_*: the LED table is keyed on
// these same numbers.
static const char *const kind_names[] = { "sc55mk1", "mt32", "cm32l", "sc55mk2", "gs2k",
                                          "BB_BTS", 0 /* unused */, "OPL3", "FB01", "mu50", "awe32" };
static const int cycle_pref[] = { PSEL_KIND_MT32, PSEL_KIND_CM32L, PSEL_KIND_SC55MK1, PSEL_KIND_MU50,
                                  PSEL_KIND_MK2, PSEL_KIND_GS2K, PSEL_KIND_AWE32,
                                  PSEL_KIND_BB_BTS, PSEL_KIND_FB01, PSEL_KIND_OPL3 };

static int cycle[RL_MAX_PERSONAS];     // manifest indices in cycle order
static int n_cycle;
static int cur_pos;                    // position in cycle[]
static int pending;                    // SysEx-latched manifest index or -1
// Last psel_report(). The name is copied, not kept as an index, so a
// psel_init() on another manifest cannot make it point at the wrong record.
static uint8_t st_state = PSEL_STATE_NONE;
static char    st_name[9];

static int beep;                       // BeepBlaster with Beep mode on
static int bb_idx;                     // its manifest index, -1 = absent
static int bank;                       // the OPL3's bank: 0 default, 1 DMXOPL, 2.. the user's
static int opl3_idx;                   // its manifest index, -1 = absent
static int pending_mode;               // SysEx-latched switch: -1 none, 0 off, 1 on (Beep mode), or the OPL3's bank
static const char beep_name[] = "BB_Beep";   // a mode's name, not a manifest record
static const char *const bank_names[1 + PSEL_BANK_MAX] = { 0, "OPL3_DMX", "OPL3_U1", "OPL3_U2", "OPL3_U3", "OPL3_U4" };
static int (*bank_info)(int bank, char name[17]);
static void (*bat_cmd)(int op);
static void (*diag_cmd)(void);
static void (*keys_cmd)(uint16_t keys);

static uint8_t  btn_stable, btn_raw_last, btn_long_sent;
static uint32_t btn_raw_since, btn_press_ms;

// Names match whatever their case: ROLLIN.COM sends them lowercased, and
// BB_BTS is upper case in the manifest.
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
        if (kind_names[k] && name_eq(name, kind_names[k]))
            return k;
    return PSEL_KIND_UNKNOWN;
}

int psel_init(void)
{
    int n = rl_manifest_count();
    bb_idx = opl3_idx = -1;
    for (int i = 0; i < n; i++) {
        if (psel_kind(i) == PSEL_KIND_OPL3   && opl3_idx < 0) opl3_idx = i;
        if (psel_kind(i) == PSEL_KIND_BB_BTS && bb_idx   < 0) bb_idx   = i;
    }
    n_cycle = 0;
    for (unsigned p = 0; p < sizeof cycle_pref / sizeof cycle_pref[0]; p++) {
        for (int i = 0; i < n; i++)
            if (psel_kind(i) == cycle_pref[p])
                cycle[n_cycle++] = i;
    }
    for (int i = 0; i < n; i++)        // unrecognized names stay reachable (an older
                                       // image's BB_Beep record is no persona)
        if (psel_kind(i) == PSEL_KIND_UNKNOWN && !name_eq(rl_manifest_persona(i)->name, beep_name))
            cycle[n_cycle++] = i;
    cur_pos = 0;
    pending = -1;
    pending_mode = -1;
    beep = 0;
    bank = 0;
    btn_stable = btn_raw_last = btn_long_sent = 0;
    btn_raw_since = btn_press_ms = 0;
    return n_cycle;
}

static int bb_selected(void)
{
    return n_cycle && bb_idx >= 0 && cycle[cur_pos] == bb_idx;
}

int psel_current(void)
{
    return n_cycle ? cycle[cur_pos] : -1;
}

int psel_beep(void)
{
    return beep && bb_selected();
}

int psel_set_beep(int on)
{
    if (!bb_selected()) return -1;
    beep = on != 0;
    return beep;
}

int psel_toggle_beep(void)
{
    return psel_set_beep(!beep) < 0 ? -1 : psel_current();
}

int psel_bank(void)
{
    return n_cycle && opl3_idx >= 0 && cycle[cur_pos] == opl3_idx ? bank : 0;
}

void psel_set_bank_info(int (*fn)(int bank, char name[17])) { bank_info = fn; }
void psel_set_bat_cmd(void (*fn)(int op)) { bat_cmd = fn; }
void psel_set_diag_cmd(void (*fn)(void)) { diag_cmd = fn; }
void psel_set_keys_cmd(void (*fn)(uint16_t keys)) { keys_cmd = fn; }

int psel_set_bank(int b)
{
    if (!n_cycle || opl3_idx < 0 || cycle[cur_pos] != opl3_idx) return -1;
    bank = b > 0 && b <= PSEL_BANK_MAX ? b : 0;
    return bank;
}

int psel_advance(void)
{
    beep = 0;
    bank = 0;
    if (n_cycle)
        cur_pos = (cur_pos + 1) % n_cycle;
    return psel_current();
}

int psel_set(int manifest_idx)
{
    for (int i = 0; i < n_cycle; i++)
        if (cycle[i] == manifest_idx) {
            cur_pos = i;
            beep = 0;
            bank = 0;
        }
    return psel_current();
}

int psel_button(int pressed, uint32_t now_ms)
{
    if ((uint8_t)pressed != btn_raw_last) {
        btn_raw_last = (uint8_t)pressed;
        btn_raw_since = now_ms;
        return PSEL_BTN_NONE;
    }
    if ((uint32_t)(now_ms - btn_raw_since) >= PSEL_DEBOUNCE_MS && btn_raw_last != btn_stable) {
        btn_stable = btn_raw_last;
        if (btn_stable) {              // debounced press: wait to see how long
            btn_press_ms = now_ms;
            btn_long_sent = 0;
            return PSEL_BTN_NONE;
        }
        return btn_long_sent ? PSEL_BTN_NONE : PSEL_BTN_SHORT;   // release
    }
    if (btn_stable && !btn_long_sent && (uint32_t)(now_ms - btn_press_ms) >= PSEL_LONG_MS) {
        btn_long_sent = 1;             // while still held, once per press
        return PSEL_BTN_LONG;
    }
    return PSEL_BTN_NONE;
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
        if (manifest_idx == opl3_idx && psel_bank()) name = bank_names[psel_bank()];
        if (manifest_idx == bb_idx && psel_beep()) name = beep_name;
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
    // 0x05 <mm>: vintage output stage per family (bit 0 MT-32/CM-32L on, bit 1
    // SC-55 on, bit 2 capture tap after the stage), live (synthdef.h: the
    // switch per synth is a parameter of 0x08)
    if (syx[4] == 0x05 && len == 7 && syx[6] == 0xF7) {
        synthdef_stage_set(syx[5]);
        return 1;
    }
    // 0x06: mode query -> reply F0 7D 52 4C 06 <mm> F7
    if (syx[4] == 0x06 && len == 6 && syx[5] == 0xF7) {
        uint8_t r[7] = { 0xF0, 0x7D, 'R', 'L', 0x06, synthdef_stage_get(), 0xF7 };
        hal_midi_reply(r, sizeof r);
        return 1;
    }
    // 0x07: persona query -> reply F0 7D 52 4C 07 <state> <name> F7
    // (persona_select.h). The web flasher's persona section reads it.
    if (syx[4] == 0x07 && len == 6 && syx[5] == 0xF7) {
        send_state();
        return 1;
    }
    // 0x0C <n>: the front-panel display to the host (display.h)
    if (syx[4] == 0x0C && len == 7 && syx[6] == 0xF7) {
        display_cmd(syx[5], hal_millis());
        return 1;
    }
    // 0x10 <n>: what the LED does, to the host (status.h)
    if (syx[4] == 0x10 && len == 7 && syx[6] == 0xF7) {
        status_led_cmd(syx[5], hal_millis());
        return 1;
    }
    // 0x0E <n>: one of the OPL3's other banks, 1..5 -> F0 7D 52 4C 0E <n>
    // <1 = there> <name, up to 16 characters> F7
    if (syx[4] == 0x0E && len == 7 && syx[6] == 0xF7) {
        char name[17] = "";
        if (syx[5] < 1 || syx[5] > PSEL_BANK_MAX || !bank_info) return 1;
        uint8_t r[25] = { 0xF0, 0x7D, 'R', 'L', 0x0E, syx[5], (uint8_t)(bank_info(syx[5], name) != 0) };
        unsigned k = 7;
        for (int i = 0; i < 16 && name[i]; i++) r[k++] = (uint8_t)name[i] & 0x7F;
        r[k++] = 0xF7;
        hal_midi_reply(r, k);
        return 1;
    }
    // 0x13 <op>: the FB-01's battery (psel_set_bat_cmd)
    if (syx[4] == 0x13 && len == 7 && syx[6] == 0xF7) {
        if (bat_cmd && syx[5] <= 2) bat_cmd(syx[5]);
        return 1;
    }
    // 0x15 <k0> <k1> <k2>: the running synth's panel keys held (psel_set_keys_cmd)
    if (syx[4] == 0x15 && len == 9 && syx[8] == 0xF7) {
        if (keys_cmd) keys_cmd((uint16_t)(syx[5] | syx[6] << 7 | (syx[7] & 1) << 14));
        return 1;
    }
    // 0x14: the running card's last telemetry frame (psel_set_diag_cmd)
    if (syx[4] == 0x14 && len == 6 && syx[5] == 0xF7) {
        if (diag_cmd) diag_cmd();
        return 1;
    }
    // 0x08..0x0B: the synths' defaults (synthdef.h)
    if (syx[4] >= 0x08 && syx[4] <= 0x0B && syx[len - 1] == 0xF7) {
        synthdef_cmd(syx, len);
        return 1;
    }
    if (syx[4] == 0x01 && len >= 7 && len <= 14 && syx[len - 1] == 0xF7) {
        char name[9];
        int n = len - 6;               // F0 7D 52 4C 01 <name...> F7
        for (int i = 0; i < n; i++)
            name[i] = (char)syx[5 + i];
        name[n] = 0;
        int b = PSEL_BANK_MAX;
        while (b > 0 && !name_eq(bank_names[b], name)) b--;
        if (opl3_idx >= 0 && b) {
            pending = opl3_idx;        // the OPL3 with one of its other banks
            pending_mode = b;
        } else if (bb_idx >= 0 && name_eq(beep_name, name)) {
            pending = bb_idx;          // the BeepBlaster with Beep mode on
            pending_mode = 1;
        } else
            for (int i = 0; i < rl_manifest_count(); i++)
                if (name_eq(rl_manifest_persona(i)->name, name)) {
                    pending = i;
                    pending_mode = (i == opl3_idx || i == bb_idx) ? 0 : -1;
                    break;
                }
    }
    return 1;                          // ours: consumed even if unrecognized
}

int psel_take_pending_mode(void)
{
    int m = pending_mode;
    pending_mode = -1;
    return m;
}

int psel_take_pending(void)
{
    int p = pending;
    pending = -1;
    return p;
}
