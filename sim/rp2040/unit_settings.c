// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_settings.c — settings record round-trip, CRC rejection, defaults,
// save-when-changed, and the settings log (settings.h) against a flash model
// in which an erase sets bytes to 0xFF and a page program only clears bits.
// With a directory argument it also writes the sector images it checks, as
// <name>.bin plus <name>.txt with the expected decode, for the web
// flasher's decoder (settings_js_test.mjs).
#include <stdio.h>
#include <string.h>
#include "../../fw/rp2040/core/settings.h"
#include "../../fw/rp2040/core/flash_layout.h"
#include "../../fw/rp2040/core/volume.h"
#include "../../fw/rp2040/core/link_rx.h"

static uint8_t flash[0x22000]; static int writes, programs;
void hal_flash_read(uint32_t off, uint8_t *b, uint32_t n) { for (uint32_t i = 0; i < n; i++) b[i] = off + i < sizeof flash ? flash[off + i] : 0xFF; }
int hal_flash_write_sector(uint32_t off, const uint8_t *b)   // erase + program
{
    if (off & 0xFFF) return -1;
    memcpy(flash + off, b, 4096); writes++; return 0;
}
int hal_flash_program_page(uint32_t off, const uint8_t *b)   // bits 1 -> 0 only
{
    if (off & 0xFF) return -1;
    for (int i = 0; i < 256; i++) flash[off + i] &= b[i];
    programs++; return 0;
}
uint64_t hal_time_us(void) { return 0; }
int hal_uart_recv(uint32_t t) { (void)t; return -1; }
void bulk_write_halfword(uint32_t a, uint16_t h) { (void)a; (void)h; }

static int fails; 
#define CHECK(c, m) do { if (!(c)) { fails++; printf("FAIL: %s\n", m); } } while (0)

#define SEC   (flash + RL_FLASH_SETTINGS_OFF)
#define SLOT(i) (SEC + (i) * RL_SETTINGS_SLOT_LEN)

static void erase_sector(void) { memset(SEC, 0xFF, 4096); }
static void set_rec(rl_settings_t *s, const char *name, uint32_t flags, uint8_t vol)
{
    memset(s, 0, sizeof *s);
    memset(s->synth, 0xFF, sizeof s->synth);
    strcpy(s->last_persona, name); s->flags = flags; s->volume = vol;
}
static int slot_is_empty(int i)
{
    for (int k = 0; k < RL_SETTINGS_SLOT_LEN; k++) if (SLOT(i)[k] != 0xFF) return 0;
    return 1;
}
static int slots_used(void)
{
    int n = 0;
    for (int i = 0; i < RL_SETTINGS_SLOTS; i++) n += !slot_is_empty(i);
    return n;
}
static int same(const rl_settings_t *a, const rl_settings_t *b)
{
    return a->flags == b->flags && a->volume == b->volume && strcmp(a->last_persona, b->last_persona) == 0
        && memcmp(a->synth, b->synth, RL_SYNTH_BYTES) == 0;
}

// Sector images for the web flasher's decoder: <dir>/<name>.bin is the
// sector, <name>.txt what decodeSettingsSector must return.
static const char *img_dir;
static void dump(const char *name)
{
    if (!img_dir) return;
    rl_settings_t t; settings_load(&t);
    int valid = 0;
    for (int i = 0; i < RL_SETTINGS_SLOTS; i++) { rl_settings_t x; valid |= settings_decode(SLOT(i), &x) == 0; }
    char path[512];
    snprintf(path, sizeof path, "%s/%s.bin", img_dir, name);
    FILE *f = fopen(path, "wb"); if (!f) { fails++; printf("FAIL: cannot write %s\n", path); return; }
    fwrite(SEC, 1, 4096, f); fclose(f);
    snprintf(path, sizeof path, "%s/%s.txt", img_dir, name);
    f = fopen(path, "w"); if (!f) { fails++; return; }
    fprintf(f, "%u %s %u %d\n", (unsigned)t.flags, t.last_persona[0] ? t.last_persona : "-", t.volume, valid);
    fclose(f);
}

static void log_tests(void)
{
    rl_settings_t s, t;
    static uint8_t before[4096];

    // a sector written by today's firmware or flasher: one record in slot 0
    erase_sector();
    set_rec(&s, "mt32", RL_SET_USB_AUDIO, 90);
    settings_encode(&s, SEC);
    dump("today");
    settings_load(&t);
    CHECK(same(&s, &t), "today's sector: slot 0 reads as a log of one");
    writes = programs = 0;
    CHECK(settings_compact() == 0 && writes == 0, "today's sector: no compaction");
    set_rec(&s, "sc55mk1", RL_SET_USB_AUDIO, 90);
    CHECK(settings_save(&s) == 0 && programs == 1 && writes == 0 && !slot_is_empty(1), "today's sector: the next save goes to slot 1");
    settings_load(&t);
    CHECK(same(&s, &t), "today's sector: slot 1 wins");

    // appending until the sector is full
    erase_sector();
    writes = programs = 0;
    for (int i = 0; i < RL_SETTINGS_SLOTS; i++) {
        set_rec(&s, (i & 1) ? "sc55mk2" : "gs2k", RL_SET_USB_AUDIO | RL_SET_USB_VENDOR, (uint8_t)(100 + i));
        CHECK(settings_save(&s) == 0, "append: save ok");
        settings_load(&t);
        CHECK(same(&s, &t), "append: load gives the record just saved");
        CHECK(slots_used() == i + 1, "append: one more slot used");
    }
    CHECK(programs == RL_SETTINGS_SLOTS && writes == 0, "append: 16 page programs, no erase");
    CHECK(settings_save(&s) == 0 && programs == RL_SETTINGS_SLOTS, "append: unchanged save writes nothing");
    dump("full");

    // the deferred erase: a full log keeps the next record pending while busy
    memcpy(before, SEC, 4096);
    rl_settings_t last = s;
    set_rec(&s, "cm32l", RL_SET_USB_AUDIO, 50);
    CHECK(settings_save(&s) == 0 && settings_pending(), "full: the save is pending");
    CHECK(programs == RL_SETTINGS_SLOTS && writes == 0 && memcmp(before, SEC, 4096) == 0, "full: flash untouched");
    settings_load(&t);
    CHECK(same(&last, &t), "full: flash still holds the previous record");
    set_rec(&s, "mt32", RL_SET_USB_AUDIO, 51);
    CHECK(settings_save(&s) == 0 && settings_pending() && writes == 0, "full: a newer record replaces the pending one");
    CHECK(settings_service(1) == 0 && writes == 0, "full: no erase while busy (USB audio streams)");
    CHECK(settings_service(0) == 1 && writes == 1 && !settings_pending(), "full: erase once idle");
    settings_load(&t);
    CHECK(same(&s, &t) && slots_used() == 1 && !slot_is_empty(0), "full: newest pending record alone in slot 0");
    CHECK(settings_service(0) == 0 && writes == 1, "full: nothing more to do");
    dump("after_service");
    // pending, then back to what flash holds: nothing to write any more
    erase_sector();
    for (int i = 0; i < RL_SETTINGS_SLOTS; i++) { set_rec(&s, "gs2k", 0, (uint8_t)i); settings_save(&s); }
    last = s;
    set_rec(&s, "mt32", 0, 1); settings_save(&s);
    CHECK(settings_pending(), "revert: pending");
    CHECK(settings_save(&last) == 0 && !settings_pending(), "revert: saving what flash holds drops the pending record");
    writes = 0;
    CHECK(settings_service(0) == 0 && writes == 0, "revert: no erase");

    // compaction at power-up
    erase_sector();
    for (int i = 0; i < 5; i++) { set_rec(&s, "sc55mk1", 0, (uint8_t)(10 + i)); settings_save(&s); }
    dump("five");
    writes = 0;
    CHECK(settings_compact() == 0 && writes == 1, "compact: five slots -> one erase");
    settings_load(&t);
    CHECK(same(&s, &t) && slots_used() == 1 && !slot_is_empty(0), "compact: newest record in slot 0");
    CHECK(settings_compact() == 0 && writes == 1, "compact: one slot -> nothing to do");
    erase_sector();
    CHECK(settings_compact() == 0 && writes == 1, "compact: blank sector -> nothing to do");

    // a torn write: slot 2 programmed only in part (power lost)
    erase_sector();
    rl_settings_t a, b;
    set_rec(&a, "mt32", 0, 70); settings_save(&a);
    set_rec(&b, "cm32l", 0, 71); settings_save(&b);
    uint8_t r[RL_SETTINGS_REC_LEN];
    set_rec(&s, "sc55mk2", 0, 72); settings_encode(&s, r);
    memcpy(SLOT(2), r, 10);                                  // the first 10 bytes made it
    dump("torn");
    settings_load(&t);
    CHECK(same(&b, &t), "torn: skipped, slot 1 holds the settings");
    programs = 0;
    set_rec(&s, "sc55mk2", 0, 73);
    CHECK(settings_save(&s) == 0 && programs == 1 && !slot_is_empty(3), "torn: the next save goes to slot 3");
    settings_load(&t);
    CHECK(same(&s, &t), "torn: slot 3 wins");
    dump("torn_then_saved");
    writes = 0;
    CHECK(settings_compact() == 0 && writes == 1 && slots_used() == 1, "torn: compaction leaves one slot");
    settings_load(&t);
    CHECK(same(&s, &t), "torn: compaction keeps the newest valid record");
    // the newest slot torn: compaction keeps the valid one before it
    erase_sector();
    settings_save(&a); settings_save(&b);
    memcpy(SLOT(2), r, 10);
    CHECK(settings_compact() == 0 && slots_used() == 1, "torn last: compacted");
    settings_load(&t);
    CHECK(same(&b, &t), "torn last: the valid record before it survives");
    // nothing valid at all: compaction blanks the sector
    erase_sector();
    memcpy(SLOT(0), r, 10); memcpy(SLOT(1), r, 10);
    dump("all_torn");
    CHECK(settings_compact() == 0 && slots_used() == 0, "all torn: compaction blanks the sector");
    settings_load(&t);
    CHECK(t.flags == RL_SETTINGS_DEFAULT_FLAGS && t.last_persona[0] == 0 && t.volume == RL_VOL_DEFAULT, "all torn: defaults");

    // a v1 record in slot 0 (firmware before the volume), then a save
    {
        uint8_t v1[RL_SETTINGS_V1_LEN];
        memset(v1, 0, sizeof v1);
        memcpy(v1, "RLST", 4); v1[4] = 1; v1[8] = RL_SET_USB_AUDIO;
        memcpy(v1 + 12, "mt32", 4);
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 20; i++) c = link_crc16(c, v1[i]);
        v1[20] = (uint8_t)c; v1[21] = (uint8_t)(c >> 8);
        erase_sector();
        memcpy(SLOT(0), v1, sizeof v1);
        dump("v1");
        settings_load(&t);
        set_rec(&s, "mt32", RL_SET_USB_AUDIO, RL_VOL_DEFAULT);
        CHECK(same(&s, &t), "v1 in slot 0: read as volume 127");
        programs = 0;
        CHECK(settings_save(&t) == 0 && programs == 1 && !slot_is_empty(1), "v1 in slot 0: an unchanged save still writes v3 to slot 1");
        settings_load(&t);
        CHECK(same(&s, &t) && SLOT(1)[4] == 7, "v1 in slot 0: slot 1 is v7");
    }
    erase_sector();
    dump("blank");
}

int main(int argc, char **argv)
{
    img_dir = argc > 1 ? argv[1] : NULL;
    memset(flash, 0xFF, sizeof flash);
    rl_settings_t s;
    settings_load(&s);
    CHECK(s.flags == RL_SETTINGS_DEFAULT_FLAGS && s.last_persona[0] == 0, "blank sector -> defaults");
    strcpy(s.last_persona, "sc55mk2"); s.flags = RL_SET_USB_VENDOR;
    CHECK(settings_save(&s) == 0 && programs == 1 && writes == 0, "first save programs slot 0, no erase");
    CHECK(settings_save(&s) == 0 && programs == 1 && writes == 0, "unchanged save does not write");
    rl_settings_t t; settings_load(&t);
    CHECK(t.flags == RL_SET_USB_VENDOR && strcmp(t.last_persona, "sc55mk2") == 0, "round trip");
    flash[RL_FLASH_SETTINGS_OFF + 13] ^= 1;                    // corrupt the name
    settings_load(&t);
    CHECK(t.flags == RL_SETTINGS_DEFAULT_FLAGS && t.last_persona[0] == 0, "bad crc -> defaults");
    uint8_t r[RL_SETTINGS_REC_LEN]; settings_encode(&s, r);
    CHECK(r[0] == 'R' && r[1] == 'L' && r[2] == 'S' && r[3] == 'T', "magic bytes");
    CHECK(r[4] == 7 && r[20] == RL_VOL_DEFAULT && r[21] == 0, "v7 layout: version 7, volume at 20, pad 0");
    CHECK(r[22] == 0xFF && r[21 + RL_SYNTH_BYTES] == 0xFF, "v7 layout: the synth bytes at 22, original = 0xFF");

    // the synth defaults round trip
    s.synth[0] = 5; s.synth[RL_SYNTH_BYTES - 1] = 127;
    CHECK(settings_save(&s) == 0, "save synth defaults");
    settings_load(&t);
    CHECK(same(&s, &t), "synth defaults round trip");
    s.synth[0] = s.synth[RL_SYNTH_BYTES - 1] = 0xFF;
    CHECK(settings_save(&s) == 0, "synth defaults back to original");
    // a version-3 record (72 synth bytes, crc at 94) reads with the OPL3 filter's byte original
    {
        uint8_t v3[96]; memset(v3, 0, sizeof v3);
        memcpy(v3, "RLST", 4); v3[4] = 3; memcpy(v3 + 12, "OPL3", 4); v3[20] = 77;
        memset(v3 + 22, 0xFF, 72); v3[22] = 9; v3[22 + 71] = 1;
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 94; i++) c = link_crc16(c, v3[i]);
        v3[94] = (uint8_t)c; v3[95] = (uint8_t)(c >> 8);
        uint8_t slot[RL_SETTINGS_REC_LEN]; memset(slot, 0xFF, sizeof slot); memcpy(slot, v3, sizeof v3);
        rl_settings_t u; memset(u.synth, 0, RL_SYNTH_BYTES);
        CHECK(settings_decode(slot, &u) == 0 && u.volume == 77 && u.synth[0] == 9 && u.synth[71] == 1 && u.synth[72] == 0xFF, "v3 record decodes, filter byte original");
    }
    // a version-4 record (73 synth bytes, crc at 95): its two family flags
    // become the switches of both synths of the family, all other bits stay
    for (int fl = 0; fl < 4; fl++) {
        uint8_t slot[RL_SETTINGS_REC_LEN]; memset(slot, 0xFF, sizeof slot);
        memset(slot, 0, 22);
        memcpy(slot, "RLST", 4); slot[4] = 4; slot[8] = (uint8_t)(RL_SET_USB_AUDIO | fl << 3); memcpy(slot + 12, "mt32", 4); slot[20] = 66;
        slot[22] = 9; slot[22 + 72] = 0;
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 95; i++) c = link_crc16(c, slot[i]);
        slot[95] = (uint8_t)c; slot[96] = (uint8_t)(c >> 8);
        rl_settings_t u; memset(u.synth, 0, RL_SYNTH_BYTES);
        int mt = fl & 1 ? 1 : 0xFF, sc = fl & 2 ? 1 : 0xFF;
        CHECK(settings_decode(slot, &u) == 0 && u.volume == 66 && u.synth[0] == 9 && u.synth[72] == 0 && u.flags == RL_SET_USB_AUDIO, "v4 record decodes, stage flags dropped");
        CHECK(u.synth[73] == sc && u.synth[74] == mt && u.synth[75] == mt && u.synth[76] == sc, "v4 stage flags -> the switch of each synth");
        char nm[16]; snprintf(nm, sizeof nm, "v4_stage%d", fl);
        erase_sector(); memcpy(SEC, slot, 97); dump(nm);
        rl_settings_t w; uint8_t out[RL_SETTINGS_REC_LEN]; settings_encode(&u, out);
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "rewritten as v7: the same");
    }
    // a version-5 record (77 synth bytes, crc at 99) reads with the LED's 28 original
    {
        uint8_t slot[RL_SETTINGS_REC_LEN]; memset(slot, 0xFF, sizeof slot);
        memset(slot, 0, 22);
        memcpy(slot, "RLST", 4); slot[4] = 5; memcpy(slot + 12, "mt32", 4); slot[20] = 66; slot[22] = 9; slot[22 + 76] = 1;
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 99; i++) c = link_crc16(c, slot[i]);
        slot[99] = (uint8_t)c; slot[100] = (uint8_t)(c >> 8);
        rl_settings_t u; memset(u.synth, 0, RL_SYNTH_BYTES);
        CHECK(settings_decode(slot, &u) == 0 && u.volume == 66 && u.synth[0] == 9 && u.synth[76] == 1, "v5 record decodes");
        int all = 1; for (int i = 77; i < RL_SYNTH_BYTES; i++) all &= u.synth[i] == 0xFF;
        CHECK(all && SYNTHDEF_FB_OFS == 119, "v5 record: the LED original");
        erase_sector(); memcpy(SEC, slot, 101); dump("v5");
    }
    // a version-6 record (105 synth bytes, crc at 127) reads with the LED's idle times and brightness original
    {
        uint8_t slot[RL_SETTINGS_REC_LEN]; memset(slot, 0xFF, sizeof slot);
        memset(slot, 0, 22);
        memcpy(slot, "RLST", 4); slot[4] = 6; memcpy(slot + 12, "mt32", 4); slot[20] = 66; slot[22] = 9; slot[22 + 104] = 100;
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 127; i++) c = link_crc16(c, slot[i]);
        slot[127] = (uint8_t)c; slot[128] = (uint8_t)(c >> 8);
        rl_settings_t u; memset(u.synth, 0, RL_SYNTH_BYTES);
        CHECK(settings_decode(slot, &u) == 0 && u.volume == 66 && u.synth[0] == 9 && u.synth[104] == 100, "v6 record decodes");
        int all = 1; for (int i = 105; i < RL_SYNTH_BYTES; i++) all &= u.synth[i] == 0xFF;
        CHECK(all, "v6 record: idle times and brightness original");
    }
    // the FB01's block behind the v7 record: written only if something is
    // set, a broken one leaves the record in front of it valid
    {
        rl_settings_t u, w; uint8_t out[RL_SETTINGS_REC_LEN], old[RL_SETTINGS_REC_LEN];
        memset(&u, 0, sizeof u); strcpy(u.last_persona, "FB01"); u.volume = 90; memset(u.synth, 0xFF, RL_SYNTH_BYTES); u.synth[118] = 4;
        settings_encode(&u, old);
        int all = 1; for (int i = RL_SETTINGS_V7_LEN; i < RL_SETTINGS_REC_LEN; i++) all &= old[i] == 0xFF;
        CHECK(all, "FB01 block: none while nothing is set");
        u.synth[119] = 2; u.synth[144] = 7;
        settings_encode(&u, out);
        CHECK(memcmp(old, out, RL_SETTINGS_V7_LEN) == 0 && out[143] == 'F' && out[144] == 'B' && out[145] == 26, "FB01 block: the v7 record in front unchanged");
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "FB01 block round trip");
        erase_sector(); memcpy(SEC, out, sizeof out); dump("fb01");
        out[150] ^= 1;
        CHECK(settings_decode(out, &w) == 0 && w.synth[118] == 4 && w.volume == 90 && w.synth[119] == 0xFF && w.synth[144] == 0xFF, "FB01 block broken: the rest stays");
        erase_sector(); memcpy(SEC, out, sizeof out); dump("fb01_broken");
    }
    // the MU50's block behind the FB01's, the same way; either can be there alone
    {
        rl_settings_t u, w; uint8_t out[RL_SETTINGS_REC_LEN];
        memset(&u, 0, sizeof u); strcpy(u.last_persona, "MU50"); u.volume = 80; memset(u.synth, 0xFF, RL_SYNTH_BYTES);
        u.synth[SYNTHDEF_MU_OFS] = 70; u.synth[SYNTHDEF_AW_OFS - 1] = 5;
        settings_encode(&u, out);
        CHECK(RL_SETTINGS_MU_OFF == 174 && RL_SETTINGS_AW_OFF == 195 && RL_SETTINGS_REC_LEN == 214 && RL_SETTINGS_REC_LEN <= RL_SETTINGS_SLOT_LEN, "MU50 block: where it is");
        CHECK(out[143] == 0xFF && out[174] == 'M' && out[175] == 'U' && out[176] == 16, "MU50 block without an FB01 block");
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "MU50 block round trip");
        erase_sector(); memcpy(SEC, out, sizeof out); dump("mu50");
        u.synth[119] = 1; settings_encode(&u, out);
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "FB01 and MU50 blocks round trip");
        out[180] ^= 1;
        CHECK(settings_decode(out, &w) == 0 && w.synth[119] == 1 && w.synth[SYNTHDEF_MU_OFS] == 0xFF, "MU50 block broken: the rest stays");
    }
    // the AWE32's block behind the MU50's, the same way
    {
        rl_settings_t u, w; uint8_t out[RL_SETTINGS_REC_LEN];
        memset(&u, 0, sizeof u); strcpy(u.last_persona, "awe32"); u.volume = 70; memset(u.synth, 0xFF, RL_SYNTH_BYTES);
        u.synth[SYNTHDEF_AW_OFS] = 1; u.synth[RL_SYNTH_BYTES - 1] = 7;
        settings_encode(&u, out);
        CHECK(out[174] == 0xFF && out[195] == 'A' && out[196] == 'W' && out[197] == 14, "AWE32 block alone");
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "AWE32 block round trip");
        erase_sector(); memcpy(SEC, out, sizeof out); dump("awe32");
        u.synth[SYNTHDEF_MU_OFS] = 3; settings_encode(&u, out);
        CHECK(settings_decode(out, &w) == 0 && same(&u, &w), "MU50 and AWE32 blocks round trip");
        out[200] ^= 1;
        CHECK(settings_decode(out, &w) == 0 && w.synth[SYNTHDEF_MU_OFS] == 3 && w.synth[SYNTHDEF_AW_OFS] == 0xFF, "AWE32 block broken: the rest stays");
    }
    // a version-2 record (24 bytes, crc over 0..21) reads with every synth parameter original
    {
        uint8_t v2[RL_SETTINGS_V2_LEN];
        memset(v2, 0, sizeof v2);
        memcpy(v2, "RLST", 4); v2[4] = 2; v2[8] = RL_SET_USB_AUDIO; memcpy(v2 + 12, "gs2k", 4); v2[20] = 90;
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 22; i++) c = link_crc16(c, v2[i]);
        v2[22] = (uint8_t)c; v2[23] = (uint8_t)(c >> 8);
        uint8_t slot[RL_SETTINGS_REC_LEN]; memset(slot, 0xFF, sizeof slot); memcpy(slot, v2, sizeof v2);
        rl_settings_t u; memset(u.synth, 0, RL_SYNTH_BYTES);
        CHECK(settings_decode(slot, &u) == 0 && u.volume == 90 && strcmp(u.last_persona, "gs2k") == 0, "v2 record decodes");
        int all = 1; for (int i = 0; i < RL_SYNTH_BYTES; i++) all &= u.synth[i] == 0xFF;
        CHECK(all, "v2 record: every synth parameter original");
    }

    // volume round trip + clamp
    s.volume = 100;
    CHECK(settings_save(&s) == 0, "save volume");
    settings_load(&t);
    CHECK(t.volume == 100 && t.flags == RL_SET_USB_VENDOR && strcmp(t.last_persona, "sc55mk2") == 0, "volume round trip");
    s.volume = 200; settings_encode(&s, r);
    CHECK(r[20] == 127, "encode clamps volume to 127");
    CHECK(settings_decode(r, &t) == 0 && t.volume == 127, "decode of clamped record");

    // a version-1 record (22 bytes, crc over 0..19) still decodes, volume = 127
    {
        uint8_t v1[RL_SETTINGS_V1_LEN];
        memset(v1, 0, sizeof v1);
        memcpy(v1, "RLST", 4); v1[4] = 1; v1[8] = RL_SET_USB_AUDIO;
        memcpy(v1 + 12, "mt32", 4);
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 20; i++) c = link_crc16(c, v1[i]);
        v1[20] = (uint8_t)c; v1[21] = (uint8_t)(c >> 8);
        memset(flash + RL_FLASH_SETTINGS_OFF, 0xFF, 4096);
        memcpy(flash + RL_FLASH_SETTINGS_OFF, v1, sizeof v1);
        settings_load(&t);
        CHECK(t.flags == RL_SET_USB_AUDIO && strcmp(t.last_persona, "mt32") == 0 && t.volume == RL_VOL_DEFAULT,
              "v1 record upgrades in place (volume 127)");
        v1[13] ^= 1;
        memcpy(flash + RL_FLASH_SETTINGS_OFF, v1, sizeof v1);
        settings_load(&t);
        CHECK(t.last_persona[0] == 0, "corrupt v1 record -> defaults");
        // an unknown version is rejected
        uint8_t v9[RL_SETTINGS_REC_LEN]; settings_encode(&s, v9); v9[4] = 9;
        CHECK(settings_decode(v9, &t) != 0, "unknown version rejected");
    }
    log_tests();
    printf("unit_settings: %s\n", fails ? "FAIL" : "ALL PASS");
    return fails ? 1 : 0;
}
