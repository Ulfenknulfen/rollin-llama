// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// unit_psel.c — host unit test for persona_select: manifest-keyed cycle,
// SysEx direct-select parsing, and button debounce.
//   cc -o unit_ps unit_psel.c ../../fw/rp2040/core/persona_select.c \
//      ../../fw/rp2040/core/flash_layout.c && ./unit_ps
// =============================================================================
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../../fw/rp2040/core/persona_select.h"
#include "../../fw/rp2040/core/flash_layout.h"
#include "../../fw/rp2040/core/volume.h"
#include "../../fw/rp2040/core/synthdef.h"

// flash model: manifest lives at RL_FLASH_MANIFEST_OFF
static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
static int reboot_calls;
int synth_ctl_voice(int msb, int prog, char name[10]) { (void)msb; (void)prog; (void)name; return -1; }
void hal_reboot_bootsel(void) { reboot_calls++; }
// bulk-link stub: record the halfword writes the volume path makes
static uint32_t bulk_last_addr; static uint16_t bulk_last_hw; static int bulk_writes, bulk_cs;
void bulk_write_halfword(uint32_t a, uint16_t h) { bulk_last_addr = a; bulk_last_hw = h; bulk_writes++; bulk_cs = 0; }
uint32_t hal_millis(void) { return 1234; }
static uint8_t reply[64]; static unsigned reply_n; static int replies;
void hal_midi_reply(const uint8_t *m, unsigned n) { reply_n = n > 64 ? 64 : n; memcpy(reply, m, reply_n); replies++; }
void status_led_cmd(uint8_t n, uint32_t now) { (void)n; (void)now; }
int hal_midi_reply_try(const uint8_t *m, unsigned n) { hal_midi_reply(m, n); return 1; }
void midi_merge_inject(int src, const uint8_t *b, uint16_t n) { (void)src; (void)b; (void)n; }   // synthdef.c: unit_synthdef tests it
void awe_ctl_param(int par, int v) { (void)par; (void)v; }

void hal_flash_read(uint32_t off, uint8_t *buf, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        buf[i] = (off + i < sizeof flash_img) ? flash_img[off + i] : 0xFF;
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24;
}

// write a v4 manifest (v6 past five records) with the given persona names
// (record bodies are dummies)
static void make_manifest(const char *const names[], int n)
{
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    memset(m, 0, 12 + n * 80);
    put32(m, 0x4C464C52u); put32(m + 4, n > 7 ? 7 : n > 5 ? 6 : 4); put32(m + 8, (uint32_t)n);
    for (int i = 0; i < n; i++) {
        uint8_t *q = m + 12 + i * 80;
        strncpy((char *)q, names[i], 8);
        put32(q + 16, 1);              // n_images (parser sanity)
        q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    }
    if (rl_manifest_load() != 0) { printf("FAIL manifest load\n"); }
}

static int failures;
static void eq(const char *name, int got, int want)
{
    if (got != want) { printf("FAIL %s: got %d want %d\n", name, got, want); failures++; }
    else printf("pass %s\n", name);
}

// SysEx builder: F0 7D 52 4C <cmd> <name> F7
static int rl_syx(uint8_t *b, uint8_t cmd, const char *name)
{
    int n = 0;
    b[n++] = 0xF0; b[n++] = 0x7D; b[n++] = 'R'; b[n++] = 'L'; b[n++] = cmd;
    for (const char *p = name; *p; p++) b[n++] = (uint8_t)*p;
    b[n++] = 0xF7;
    return n;
}

static int fake_bank(int b, char name[17])
{
    if (b != 3) return 0;
    memcpy(name, "0123456789abcdef", 17);
    return 1;
}

int main(void)
{
    // ---- cycle order: manifest order sc55mk1,mt32,cm32l -> UX order mt32,cm32l,sc55mk1
    const char *three[] = { "sc55mk1", "mt32", "cm32l" };
    make_manifest(three, 3);
    eq("init-count", psel_init(), 3);
    eq("boot-is-mt32", psel_current(), 1);
    eq("kind-mt32", psel_kind(1), PSEL_KIND_MT32);
    eq("kind-cm32l", psel_kind(2), PSEL_KIND_CM32L);
    eq("kind-sc55mk1", psel_kind(0), PSEL_KIND_SC55MK1);
    eq("advance-cm32l", psel_advance(), 2);
    eq("advance-sc55mk1", psel_advance(), 0);
    eq("advance-wraps-mt32", psel_advance(), 1);

    // ---- two-persona image still cycles
    const char *two[] = { "sc55mk1", "mt32" };
    make_manifest(two, 2);
    eq("two-count", psel_init(), 2);
    eq("two-boot-mt32", psel_current(), 1);
    eq("two-advance-sc55mk1", psel_advance(), 0);
    eq("two-wraps-mt32", psel_advance(), 1);

    // ---- unknown-name persona lands at the end of the cycle
    const char *four[] = { "sc55mk1", "mt32", "cm32l", "mk2" };
    make_manifest(four, 4);
    eq("four-count", psel_init(), 4);
    eq("mk2-kind", psel_kind(3), PSEL_KIND_UNKNOWN);
    psel_advance(); psel_advance();            // cm32l, sc55mk1
    eq("mk2-last", psel_advance(), 3);
    eq("mk2-wraps", psel_advance(), 1);

    // ---- 0x07 persona query and psel_report
    make_manifest(three, 3);
    psel_init();
    {
        uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x07, 0xF7 };
        int rb = replies;
        eq("syx-pq-none-consumed", psel_sysex_filter(q, sizeof q), 1);   // nothing reported yet
        eq("syx-pq-none-replied", replies - rb, 1);
        eq("syx-pq-none-len", reply_n, 7);
        eq("syx-pq-none-state", reply[5], PSEL_STATE_NONE);
        eq("syx-pq-none-end", reply[6], 0xF7);

        rb = replies;
        psel_report(2, PSEL_STATE_STARTING);                              // cm32l
        eq("rep-starting-sent", replies - rb, 1);
        eq("rep-starting-len", reply_n, 12);
        eq("rep-starting-hdr", reply[0] == 0xF0 && reply[1] == 0x7D && reply[2] == 'R' && reply[3] == 'L' && reply[4] == 0x07, 1);
        eq("rep-starting-state", reply[5], PSEL_STATE_STARTING);
        eq("rep-starting-name", memcmp(reply + 6, "cm32l", 5), 0);
        eq("rep-starting-end", reply[11], 0xF7);

        psel_report(0, PSEL_STATE_RUNNING);                               // sc55mk1: longest name
        rb = replies;
        psel_sysex_filter(q, sizeof q);
        eq("syx-pq-running-replied", replies - rb, 1);
        eq("syx-pq-running-len", reply_n, 14);
        eq("syx-pq-running-state", reply[5], PSEL_STATE_RUNNING);
        eq("syx-pq-running-name", memcmp(reply + 6, "sc55mk1", 7), 0);

        psel_report(1, PSEL_STATE_FAILED);
        psel_sysex_filter(q, sizeof q);
        eq("syx-pq-failed-state", reply[5], PSEL_STATE_FAILED);
        eq("syx-pq-failed-name", reply_n == 11 && memcmp(reply + 6, "mt32", 4) == 0, 1);

        psel_report(-1, PSEL_STATE_NONE);
        psel_sysex_filter(q, sizeof q);
        eq("syx-pq-reset-len", reply_n, 7);

        psel_report(9, PSEL_STATE_RUNNING);                               // out of range: no name
        eq("rep-badidx-len", reply_n, 7);

        uint8_t qbad[] = { 0xF0, 0x7D, 'R', 'L', 0x07, 0x00, 0xF7 };
        rb = replies;
        eq("syx-pq-badlen-consumed", psel_sysex_filter(qbad, sizeof qbad), 1);
        eq("syx-pq-badlen-noreply", replies - rb, 0);
        eq("syx-pq-no-pending", psel_take_pending(), -1);
    }

    // ---- SysEx direct-select
    make_manifest(three, 3);
    psel_init();
    uint8_t b[24];
    int n = rl_syx(b, 0x01, "cm32l");
    eq("syx-select-consumed", psel_sysex_filter(b, (uint16_t)n), 1);
    eq("syx-select-pending", psel_take_pending(), 2);
    eq("syx-pending-clears", psel_take_pending(), -1);
    eq("syx-set", psel_set(2), 2);
    eq("syx-set-cycle-resumes", psel_advance(), 0);   // cm32l -> sc55mk1

    n = rl_syx(b, 0x01, "xyz");                       // unknown name
    eq("syx-unknown-consumed", psel_sysex_filter(b, (uint16_t)n), 1);
    eq("syx-unknown-no-pending", psel_take_pending(), -1);

    n = rl_syx(b, 0x7F, "sc55mk1");                      // unknown cmd in our space
    eq("syx-badcmd-consumed", psel_sysex_filter(b, (uint16_t)n), 1);
    eq("syx-badcmd-no-pending", psel_take_pending(), -1);

    const uint8_t gs_reset[] = { 0xF0, 0x41, 0x10, 0x42, 0x12,
                                 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7 };
    eq("syx-roland-passes", psel_sysex_filter(gs_reset, sizeof gs_reset), 0);

    // 0x02 = reboot-to-BOOTSEL (the web flasher's doorbell)
    {
        uint8_t rb[] = { 0xF0, 0x7D, 'R', 'L', 0x02, 0xF7 };
        int before = reboot_calls;
        eq("syx-reboot-consumed", psel_sysex_filter(rb, sizeof rb), 1);
        eq("syx-reboot-called", reboot_calls - before, 1);
        uint8_t rb_bad[] = { 0xF0, 0x7D, 'R', 'L', 0x02, 0x00, 0xF7 };
        before = reboot_calls;
        eq("syx-reboot-badlen-consumed", psel_sysex_filter(rb_bad, sizeof rb_bad), 1);
        eq("syx-reboot-badlen-noreboot", reboot_calls - before, 0);
    }
    const uint8_t other_7d[] = { 0xF0, 0x7D, 0x01, 0x02, 0xF7 };
    eq("syx-other-7d-passes", psel_sysex_filter(other_7d, sizeof other_7d), 0);

    // 0x05 <mm>: vintage output stage per family — consumed, the synths' switches set, one
    // halfword pushed to RL_AN_HW; 0x06 query replies 7 bytes with the mode
    {
        static uint8_t store[RL_SYNTH_BYTES]; memset(store, SYNTHDEF_UNSET, sizeof store);
        synthdef_init(store); synthdef_running(PSEL_KIND_MK2);
        uint8_t m[] = { 0xF0, 0x7D, 'R', 'L', 0x05, 0x06, 0xF7 };   // SC-55 on + tap
        int wb = bulk_writes;
        eq("syx-an-consumed", psel_sysex_filter(m, sizeof m), 1);
        eq("syx-an-value", synthdef_stage_get(), 6);
        eq("syx-an-pushed", bulk_writes - wb, 1);
        eq("syx-an-push-addr", (int)bulk_last_addr, (int)RL_AN_HW);
        eq("syx-an-push-hw", bulk_last_hw, 3);                      // running SC-55: on + tap
        uint8_t m1[] = { 0xF0, 0x7D, 'R', 'L', 0x05, 0x79, 0xF7 };   // masked to 3 bits -> 1
        psel_sysex_filter(m1, sizeof m1);
        eq("syx-an-mask", synthdef_stage_get(), 1);
        eq("syx-an-push-hw-other-family", bulk_last_hw, 0);        // MT-32 bit, SC-55 running
        uint8_t mbad[] = { 0xF0, 0x7D, 'R', 'L', 0x05, 0xF7 };
        wb = bulk_writes;
        eq("syx-an-short-consumed", psel_sysex_filter(mbad, sizeof mbad), 1);
        eq("syx-an-short-ignored", synthdef_stage_get(), 1);
        eq("syx-an-short-nopush", bulk_writes - wb, 0);
        uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x06, 0xF7 };
        int rb = replies;
        eq("syx-anq-consumed", psel_sysex_filter(q, sizeof q), 1);
        eq("syx-anq-replied", replies - rb, 1);
        eq("syx-anq-len", reply_n, 7);
        eq("syx-anq-cmd", reply[4], 0x06);
        eq("syx-anq-value", reply[5], 1);
        uint8_t m0[] = { 0xF0, 0x7D, 'R', 'L', 0x05, 0x00, 0xF7 };
        psel_sysex_filter(m0, sizeof m0);
        eq("syx-an-off", synthdef_stage_get(), 0);
    }

    // 0x03 <vv>: DAC volume — consumed, RAM value set, one halfword pushed to
    // RL_VOL_HW; malformed lengths consumed and ignored; > 127 cannot occur
    // in a data byte but the setter clamps anyway
    {
        uint8_t v[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 0x40, 0xF7 };
        int wb = bulk_writes;
        eq("syx-vol-consumed", psel_sysex_filter(v, sizeof v), 1);
        eq("syx-vol-value", vol_get(), 0x40);
        eq("syx-vol-dirty", vol_dirty(), 1);
        eq("syx-vol-pushed", bulk_writes - wb, 1);
        eq("syx-vol-push-addr", (int)bulk_last_addr, (int)RL_VOL_HW);
        eq("syx-vol-push-hw", bulk_last_hw, 0x40);
        eq("syx-vol-push-cs-released", bulk_cs, 0);
        uint8_t v0[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 0x00, 0xF7 };
        psel_sysex_filter(v0, sizeof v0);
        eq("syx-vol-mute", vol_get(), 0);
        uint8_t vbad[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 0xF7 };
        wb = bulk_writes;
        eq("syx-vol-short-consumed", psel_sysex_filter(vbad, sizeof vbad), 1);
        eq("syx-vol-short-ignored", vol_get(), 0);
        eq("syx-vol-short-nopush", bulk_writes - wb, 0);
        uint8_t vlong[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 0x10, 0x20, 0xF7 };
        eq("syx-vol-long-consumed", psel_sysex_filter(vlong, sizeof vlong), 1);
        eq("syx-vol-long-ignored", vol_get(), 0);
        uint8_t v127[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 0x7F, 0xF7 };
        psel_sysex_filter(v127, sizeof v127);
        eq("syx-vol-max", vol_get(), 127);
        // 0x04 query: consumed, one 7-byte reply carrying the current value
        uint8_t v55[] = { 0xF0, 0x7D, 'R', 'L', 0x03, 55, 0xF7 };
        psel_sysex_filter(v55, sizeof v55);
        uint8_t q[] = { 0xF0, 0x7D, 'R', 'L', 0x04, 0xF7 };
        int rb = replies;
        eq("syx-volq-consumed", psel_sysex_filter(q, sizeof q), 1);
        eq("syx-volq-replied", replies - rb, 1);
        eq("syx-volq-len", reply_n, 7);
        eq("syx-volq-hdr", reply[0] == 0xF0 && reply[1] == 0x7D && reply[2] == 'R' && reply[3] == 'L' && reply[4] == 0x04 && reply[6] == 0xF7, 1);
        eq("syx-volq-value", reply[5], 55);
        uint8_t qbad[] = { 0xF0, 0x7D, 'R', 'L', 0x04, 0x00, 0xF7 };
        rb = replies;
        eq("syx-volq-badlen-consumed", psel_sysex_filter(qbad, sizeof qbad), 1);
        eq("syx-volq-badlen-noreply", replies - rb, 0);
    }

    // ---- button: debounce; a short press fires on release, a long one
    //      (PSEL_LONG_MS) once while still held
    eq("btn-idle", psel_button(0, 1000), PSEL_BTN_NONE);
    eq("btn-bounce1", psel_button(1, 1010), PSEL_BTN_NONE);       // raw edge
    eq("btn-bounce2", psel_button(0, 1020), PSEL_BTN_NONE);       // bounced back: re-arm
    eq("btn-press-edge", psel_button(1, 1030), PSEL_BTN_NONE);    // raw edge again
    eq("btn-press-early", psel_button(1, 1050), PSEL_BTN_NONE);   // 20 ms: below debounce
    eq("btn-press-stable", psel_button(1, 1061), PSEL_BTN_NONE);  // debounced press: no event yet
    eq("btn-short-held", psel_button(1, 1500), PSEL_BTN_NONE);
    eq("btn-release-edge", psel_button(0, 1510), PSEL_BTN_NONE);
    eq("btn-short-fires", psel_button(0, 1541), PSEL_BTN_SHORT);  // debounced release
    eq("btn-release-settles", psel_button(0, 1600), PSEL_BTN_NONE);
    eq("btn-long-press", psel_button(1, 2000), PSEL_BTN_NONE);
    eq("btn-long-stable", psel_button(1, 2031), PSEL_BTN_NONE);
    eq("btn-long-before", psel_button(1, 3030), PSEL_BTN_NONE);   // 999 ms held
    eq("btn-long-fires", psel_button(1, 3031), PSEL_BTN_LONG);    // 1000 ms held
    eq("btn-long-no-repeat", psel_button(1, 5000), PSEL_BTN_NONE);
    eq("btn-long-release", psel_button(0, 5010), PSEL_BTN_NONE);
    eq("btn-long-no-short", psel_button(0, 5041), PSEL_BTN_NONE); // the release after a long press
    eq("btn-next-press", psel_button(1, 5100), PSEL_BTN_NONE);
    eq("btn-next-stable", psel_button(1, 5131), PSEL_BTN_NONE);
    eq("btn-next-release", psel_button(0, 5200), PSEL_BTN_NONE);
    eq("btn-next-short", psel_button(0, 5231), PSEL_BTN_SHORT);

    // ---- the image's seven personas: the BeepBlaster and the OPL3 cycle after
    //      gs2k, Beep mode is a switch of BB_BTS
    {
        const char *seven[] = { "mt32", "cm32l", "sc55mk1", "sc55mk2", "gs2k", "BB_BTS", "OPL3" };
        make_manifest(seven, 7);
        eq("bb-count", psel_init(), 7);
        eq("bb-kind-BB_BTS", psel_kind(5), PSEL_KIND_BB_BTS);
        for (int k = 0; k < 4; k++) psel_advance();
        eq("bb-cycle-gs2k", psel_current(), 4);
        eq("bb-cycle-BB_BTS", psel_advance(), 5);
        eq("bb-beep-starts-off", psel_beep(), 0);
        eq("bb-cycle-OPL3", psel_advance(), 6);
        eq("bb-cycle-wraps", psel_advance(), 0);
        eq("bb-toggle-off-persona", psel_toggle_beep(), -1);      // mt32: no Beep mode
        eq("bb-set-off-persona", psel_set_beep(1), -1);
        eq("bb-toggle-nothing-changed", psel_current(), 0);
        for (int k = 0; k < 5; k++) psel_advance();
        eq("bb-toggle-on", psel_toggle_beep(), 5);                // the same persona, booted anew
        eq("bb-beep-on", psel_beep(), 1);
        eq("bb-current-stays-BB_BTS", psel_current(), 5);
        {
            unsigned rb = replies;
            psel_report(5, PSEL_STATE_RUNNING);
            eq("bb-beep-report", replies - rb == 1 && reply_n == 14 && memcmp(reply + 6, "BB_Beep", 7) == 0, 1);
        }
        eq("bb-toggle-off", psel_toggle_beep(), 5);
        eq("bb-beep-off", psel_beep(), 0);
        psel_report(5, PSEL_STATE_RUNNING);
        eq("bb-report-off", reply_n == 13 && memcmp(reply + 6, "BB_BTS", 6) == 0, 1);
        psel_toggle_beep();
        eq("bb-advance-clears-beep", (psel_advance(), psel_beep()), 0);
        psel_set(5);
        eq("bb-beep-stays-off", psel_beep(), 0);
        uint8_t b[16]; int n = rl_syx(b, 0x01, "bb_beep");        // ROLLIN.COM sends names lowercased
        psel_sysex_filter(b, (uint16_t)n);
        eq("bb-syx-BB_Beep", psel_take_pending(), 5);
        eq("bb-syx-BB_Beep-mode", psel_take_pending_mode(), 1);
        n = rl_syx(b, 0x01, "BB_BTS");
        psel_sysex_filter(b, (uint16_t)n);
        eq("bb-syx-BB_BTS", psel_take_pending(), 5);
        eq("bb-syx-BB_BTS-mode", psel_take_pending_mode(), 0);
        psel_set_beep(1);
        eq("bb-set-again-clears", (psel_set(5), psel_beep()), 0);
        psel_set_beep(1);
        eq("bb-set-other-clears", (psel_set(0), psel_beep()), 0);
        // the RLPH table behind RLFT: its entries reach the records
        uint8_t *tb = flash_img + RL_PUSH_TBL_OFF_V6;
        put32(tb, RL_PUSH_TBL_MAGIC); put32(tb + 4, 7);
        for (int p = 0; p < 7; p++) { put32(tb + 8 + 8 * p, 0x1000u + (uint32_t)p); put32(tb + 12 + 8 * p, 0); }
        rl_manifest_load();
        eq("bb-rlph-OPL3", (int)rl_manifest_persona(6)->push_hash, 0x1006);
        eq("bb-rlph-mt32", (int)rl_manifest_persona(0)->push_hash, 0x1000);
    }

    // ---- the FB01's record is the last, its place on the button before the OPL3
    {
        const char *fb[] = { "mt32", "cm32l", "sc55mk1", "sc55mk2", "gs2k", "BB_BTS", "OPL3", "FB01" };
        make_manifest(fb, 8);
        eq("fb-count", psel_init(), 8);
        for (int k = 0; k < 5; k++) psel_advance();
        eq("fb-cycle-BB_BTS", psel_current(), 5);
        eq("fb-cycle-FB01", psel_advance(), 7);
        eq("fb-cycle-OPL3", psel_advance(), 6);
        eq("fb-cycle-wraps", psel_advance(), 0);
    }

    // ---- an older eight-record image: its BB_Beep record is no persona
    {
        const char *eight[] = { "mt32", "cm32l", "sc55mk1", "sc55mk2", "gs2k", "BB_BTS", "BB_Beep", "OPL3" };
        make_manifest(eight, 8);
        eq("v7-count", psel_init(), 7);
        eq("v7-kind-OPL3", psel_kind(7), PSEL_KIND_OPL3);
        for (int k = 0; k < 5; k++) psel_advance();
        eq("v7-cycle-BB_BTS", psel_current(), 5);
        psel_toggle_beep();
        eq("v7-cycle-OPL3", psel_advance(), 7);                    // past the BB_Beep record
        eq("v7-OPL3-no-beep", psel_toggle_beep(), -1);
        eq("v7-cycle-wraps", psel_advance(), 0);
        uint8_t b[16]; int n = rl_syx(b, 0x01, "opl3");   // ROLLIN.COM: lowercased
        psel_sysex_filter(b, (uint16_t)n);
        eq("v7-syx-opl3", psel_take_pending(), 7);
        eq("v7-syx-opl3-bank-default", psel_take_pending_mode(), 0);
        eq("v7-syx-pending-dmx-clears", psel_take_pending_mode(), -1);
        n = rl_syx(b, 0x01, "opl3_dmx");                         // the OPL3 with DMXOPL
        psel_sysex_filter(b, (uint16_t)n);
        eq("v7-syx-opl3_dmx", psel_take_pending(), 7);
        eq("v7-syx-opl3_dmx-bank", psel_take_pending_mode(), 1);
        n = rl_syx(b, 0x01, "cm32l");
        psel_sysex_filter(b, (uint16_t)n);
        psel_take_pending();
        eq("v7-syx-other-no-bank", psel_take_pending_mode(), -1);
        // the bank: a switch of the OPL3 only, off on any persona switch
        psel_set(0);
        eq("v7-dmx-not-on-mt32", psel_set_bank(1), -1);
        eq("v7-dmx-off-mt32", psel_bank(), 0);
        psel_set(7);
        eq("v7-dmx-starts-off", psel_bank(), 0);
        eq("v7-dmx-set", psel_set_bank(1), 1);
        eq("v7-dmx-on", psel_bank(), 1);
        eq("v7-dmx-current-stays-OPL3", psel_current(), 7);
        {
            unsigned rb = replies;
            psel_report(7, PSEL_STATE_RUNNING);
            eq("v7-dmx-report", replies - rb == 1 && reply_n == 15 && memcmp(reply + 6, "OPL3_DMX", 8) == 0, 1);
            psel_set_bank(0);
            psel_report(7, PSEL_STATE_RUNNING);
            eq("v7-dmx-report-off", reply_n == 11 && memcmp(reply + 6, "OPL3", 4) == 0, 1);
        }
        psel_set_bank(1);
        eq("v7-dmx-set-again-clears", (psel_set(7), psel_bank()), 0);
        psel_set_bank(1);
        psel_advance();
        eq("v7-dmx-advance-clears", psel_bank(), 0);
        psel_set(7); psel_set_bank(1);
        psel_init();
        eq("v7-dmx-init-clears", psel_bank(), 0);
        // the user's own banks: by name, reported by name, and their names on request
        n = rl_syx(b, 0x01, "opl3_u4");
        psel_sysex_filter(b, (uint16_t)n);
        eq("bank-syx-u4", psel_take_pending(), 7);
        eq("bank-syx-u4-mode", psel_take_pending_mode(), 5);
        n = rl_syx(b, 0x01, "opl3_u5");
        psel_sysex_filter(b, (uint16_t)n);
        eq("bank-syx-u5-unknown", psel_take_pending(), -1);
        psel_set(7);
        eq("bank-set-3", psel_set_bank(3), 3);
        eq("bank-set-6-refused", psel_set_bank(6), 0);
        eq("bank-set-negative", psel_set_bank(-1), 0);
        psel_set_bank(2);
        psel_report(7, PSEL_STATE_RUNNING);
        eq("bank-report-u1", reply_n == 14 && memcmp(reply + 6, "OPL3_U1", 7) == 0, 1);
        {
            uint8_t q[7] = { 0xF0, 0x7D, 'R', 'L', 0x0E, 3, 0xF7 };
            unsigned rb = replies;
            psel_sysex_filter(q, 7);
            eq("bank-query-without-info", replies - rb, 0);
            psel_set_bank_info(fake_bank);
            psel_sysex_filter(q, 7);
            eq("bank-query", reply_n == 24 && reply[4] == 0x0E && reply[5] == 3 && reply[6] == 1 && memcmp(reply + 7, "0123456789abcdef", 16) == 0 && reply[23] == 0xF7, 1);
            q[5] = 2; psel_sysex_filter(q, 7);
            eq("bank-query-empty", reply_n == 8 && reply[5] == 2 && reply[6] == 0 && reply[7] == 0xF7, 1);
            rb = replies;
            q[5] = 0; psel_sysex_filter(q, 7); q[5] = 6; psel_sysex_filter(q, 7);
            eq("bank-query-range", replies - rb, 0);
        }
        uint8_t *tb = flash_img + RL_PUSH_TBL_OFF_V6;
        put32(tb, RL_PUSH_TBL_MAGIC); put32(tb + 4, 8);
        for (int p = 0; p < 8; p++) { put32(tb + 8 + 8 * p, 0x2000u + (uint32_t)p); put32(tb + 12 + 8 * p, 0); }
        rl_manifest_load();
        eq("v7-rlph-OPL3", (int)rl_manifest_persona(7)->push_hash, 0x2007);
    }

    if (failures) { printf("*** PSEL-UNIT FAIL (%d) ***\n", failures); return 1; }
    printf("*** PSEL-UNIT PASS ***\n");
    return 0;
}
