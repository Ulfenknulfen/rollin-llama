// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// fw_tests.c: firmware scenarios run against the Verilated sc55mk1 card.
//
// These are the *firmware core* modules (fw/rp2040/core) exercised end-to-end
// through the real pins. Scenario selection comes from the tb (+test plusarg).
// =============================================================================
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../../fw/rp2040/core/rl_hal.h"
#include "../../fw/rp2040/core/bulk_push.h"
#include "../../fw/rp2040/core/midi_pump.h"
#include "../../fw/rp2040/core/telemetry.h"
#include "../../fw/rp2040/core/link_rx.h"
#include "../../fw/rp2040/core/flash_layout.h"
#include "../../fw/rp2040/core/persona.h"
#include "../../fw/rp2040/core/fpga_config.h"
#include "../../fw/rp2040/core/persona_select.h"

void fw_test_flash_set(const uint8_t *buf, uint32_t len);

// The sc55mk1 top's telemetry format id: 0x51 for the production top
// (rl_top_sc55mk1.sv, TELEM_INSTR = 0). A top built with TELEM_INSTR = 1
// sends 0x53, and these tests fail on the format check unless told:
//     RL_SC55MK1_FMT=0x53 make persona
static uint8_t sc55mk1_fmt(void)
{
    const char *e = getenv("RL_SC55MK1_FMT");
    return e ? (uint8_t)strtoul(e, 0, 0) : 0x51;
}

#define SC55MK1_MIDI_PACK_HW  0x200000u   // halfword addr of the midi-pack slot
#define SC55MK1_SEL_HW        0xFFFF06u   // piece-select register (rl_bulk_rx)
#define SEL_LIVE           0x0010u     // sel bit 4: live MIDI mode

// ---- data: midi-pack image (hex byte per line, sc55mk1_mkmem.py output) --------
static uint8_t midi_img[262144];
static uint32_t load_mem(const char *path, uint8_t *dst, uint32_t cap)
{
    FILE *f = fopen(path, "r");
    if (!f) { fprintf(stderr, "fw: cannot open %s\n", path); exit(2); }
    uint32_t n = 0;
    char line[64];
    while (fgets(line, sizeof line, f) && n < cap) {
        unsigned v;
        if (sscanf(line, "%x", &v) == 1)
            dst[n++] = (uint8_t)v;
    }
    fclose(f);
    return n;
}

static int wait_boot_done(uint32_t timeout_ms)
{
    for (uint32_t i = 0; i < timeout_ms; i++) {
        if (hal_status(HAL_STATUS_BOOT_DONE))
            return 1;
        hal_sleep_us(1000);
    }
    return 0;
}

// ---- test 0: boot push + telemetry health -----------------------------------
static int test_boot(void)
{
    uint32_t nbytes = load_mem("midi_chord.mem", midi_img, sizeof midi_img);
    FILE *f = fopen("midi_bytes.txt", "r");
    unsigned expect = 0;
    if (f) { fscanf(f, "%u", &expect); fclose(f); }
    if (expect && nbytes > expect) nbytes = expect;
    printf("fw: pushing %u midi bytes\n", nbytes);

    hal_sleep_us(12000);               // MMCM lock + post-lock reset stretch

    bulk_write(SC55MK1_MIDI_PACK_HW, midi_img, nbytes);
    bulk_write_halfword(SC55MK1_SEL_HW, 0x0000);   // piece 0, acceptance mode
    bulk_done();

    if (!wait_boot_done(50)) {
        printf("fw: FAIL boot_done timeout\n");
        return 1;
    }
    printf("fw: boot_done\n");

    // pull telemetry until one clean frame; verify fmt + bulk error counter
    telemetry_t t;
    telemetry_reset(&t);
    for (int tries = 0; tries < 4000; tries++) {
        int b = link_recv(5000);
        if (b < 0) continue;
        if (telemetry_feed(&t, (uint8_t)b)) {
            const uint8_t *pl = TELEMETRY_PAYLOAD(&t);
            printf("fw: telemetry seq=%u fmt=%02x bulk_err=%u bulk_wr_lo=%u\n",
                   t.seq, t.fmt, pl[33], pl[34]);
            if (t.fmt != sc55mk1_fmt()) { printf("fw: FAIL fmt (want %02x)\n", sc55mk1_fmt()); return 1; }
            if (pl[33] != 0)   { printf("fw: FAIL bulk err_cnt=%u\n", pl[33]); return 1; }
            printf("fw: PASS boot\n");
            return 0;
        }
    }
    printf("fw: FAIL no telemetry frame\n");
    return 1;
}

// ---- test 1: live-MIDI pump -------------------------------------------------
static int test_midi(void)
{
    hal_sleep_us(12000);
    bulk_write_halfword(SC55MK1_SEL_HW, SEL_LIVE);
    bulk_done();
    if (!wait_boot_done(50)) { printf("fw: FAIL boot_done timeout\n"); return 1; }

    // a chord + release as USB-MIDI events (cable 0)
    static const uint8_t evs[][4] = {
        {0x09, 0x90, 60, 100}, {0x09, 0x90, 64, 100}, {0x09, 0x90, 67, 100},
        {0x0B, 0xB0, 7, 127},                       // CC volume
        {0x0C, 0xC0, 19, 0},                        // program change (2 bytes)
        {0x08, 0x80, 60, 0}, {0x08, 0x80, 64, 0}, {0x08, 0x80, 67, 0},
    };
    uint32_t sent_bytes = 0;
    for (unsigned i = 0; i < sizeof evs / sizeof evs[0]; i++) {
        midi_pump_packet(evs[i]);
        sent_bytes += (evs[i][0] == 0x0C) ? 2 : 3;
        hal_sleep_us(300);             // ~real event spacing at the USB frame scale
    }
    hal_sleep_us(2000);                // let the last byte drain through rl_uart

    uint32_t got = hal_status(HAL_STATUS_EXT_MIDI_CNT);
    printf("fw: sent %u midi bytes, core saw %u\n", sent_bytes, got);
    if (got != sent_bytes) { printf("fw: FAIL midi count\n"); return 1; }
    printf("fw: PASS midi\n");
    return 0;
}

// ---- test 2: sustained sample-ROM push + readback verify --------------------
// 256 KB of LCG pattern into wave space: long enough that any pacing-contract
// violation (afifo overrun) or address-phase bug shows; bump PUSH_BYTES for a
// full-image run.
#define PUSH_BYTES (256u * 1024u)
static int test_rompush(void)
{
    hal_sleep_us(12000);

    uint32_t lcg = 0xC0FFEE01u;
    for (uint32_t off = 0; off < PUSH_BYTES; off += 4096) {
        uint8_t chunk[4096];
        for (uint32_t i = 0; i < sizeof chunk; i++) {
            lcg = lcg * 1664525u + 1013904223u;
            chunk[i] = (uint8_t)(lcg >> 24);
        }
        bulk_write(off / 2, chunk, sizeof chunk);   // wave space starts at hw 0
    }
    printf("fw: pushed %u bytes\n", PUSH_BYTES);

    // verify: regenerate the pattern, spot-check halfwords across the range
    lcg = 0xC0FFEE01u;
    static uint8_t img[PUSH_BYTES];
    for (uint32_t i = 0; i < PUSH_BYTES; i++) {
        lcg = lcg * 1664525u + 1013904223u;
        img[i] = (uint8_t)(lcg >> 24);
    }
    uint32_t bad = 0, checks = 0;
    for (uint32_t hw = 0; hw < PUSH_BYTES / 2; hw += 997) {   // prime stride
        uint16_t want = (uint16_t)(img[2*hw] | (img[2*hw + 1] << 8));
        uint16_t got  = hal_sdram_peek(hw);
        checks++;
        if (got != want && bad++ < 5)
            printf("fw: MISMATCH hw=%05x got=%04x want=%04x\n", hw, got, want);
    }
    // boundaries
    const uint32_t edges[] = {0, 1, PUSH_BYTES/2 - 2, PUSH_BYTES/2 - 1};
    for (unsigned e = 0; e < 4; e++) {
        uint32_t hw = edges[e];
        uint16_t want = (uint16_t)(img[2*hw] | (img[2*hw + 1] << 8));
        checks++;
        if (hal_sdram_peek(hw) != want) bad++;
    }
    printf("fw: verify %u checks, %u bad\n", checks, bad);
    if (bad) { printf("fw: FAIL rompush\n"); return 1; }
    printf("fw: PASS rompush\n");
    return 0;
}

// ---- test 4: full persona bring-up (config model + real card push) ---------
// Fake flash: 512-byte "bitstream" at 0x1000 (matches the cfg model's 4096
// NBITS), persona data image at 0x2000. Content checks: the cfg model's
// bit count + byte-sum, the card's telemetry, and the mute discipline.
#define FLASH_BIT_OFF  0x1000u
#define FLASH_DATA_OFF 0x2000u
// The sc55mk1 core's rom1 BRAM is empty until the persona push fills it
// through the 0x700000 window (rl_mkflash places rom1 after the PSRAM
// images). Every sc55mk1-flavoured test persona carries it as image 1 —
// without it the H8 never boots and firmware-ready never comes.
#define FLASH_ROM1_OFF 0x18000u
#define ROM1_WINDOW_HW 0x700000u
static uint8_t fake_flash[0x50000];
static uint32_t load_rom1(void)
{
    return load_mem("rom1.hex", fake_flash + FLASH_ROM1_OFF, 32768);
}

// FNV-1a, matching rl_s7_cfg_model.sv — the expectation is computed here from
// the bytes we meant to send, so the check is "did the config port see exactly
// this", independent of how they got there.
static uint32_t fnv1a(const uint8_t *p, uint32_t n)
{
    uint32_t h = 0x811C9DC5u;
    for (uint32_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x01000193u; }
    return h;
}

static int persona_common(const char *data_file, uint32_t data_cap,
                          uint32_t hw_addr, uint32_t sel_hw, uint16_t sel_val,
                          uint8_t fmt)
{
    for (uint32_t i = 0; i < 512; i++)
        fake_flash[FLASH_BIT_OFF + i] = (uint8_t)((i * 2654435761u) >> 24);
    uint32_t csum = fnv1a(fake_flash + FLASH_BIT_OFF, 512);
    uint32_t dn = load_mem(data_file, fake_flash + FLASH_DATA_OFF, data_cap);
    uint32_t rn = load_rom1();         // the sc55mk1 top needs rom1
    fw_test_flash_set(fake_flash, sizeof fake_flash);

    rl_image_t imgs[2] = { { FLASH_DATA_OFF, dn, hw_addr },
                           { FLASH_ROM1_OFF, rn, ROM1_WINDOW_HW } };
    rl_persona_t p = {
        .name = "test", .bit_off = FLASH_BIT_OFF, .bit_bytes = 512,
        .images = imgs, .n_images = rn ? 2 : 1,
        .sel_hw = sel_hw, .sel_val = sel_val, .telem_fmt = fmt,
    };

    hal_sleep_us(12000);               // MMCM lock (card side)
    persona_status_t rc = persona_boot(&p);
    printf("fw: persona_boot rc=%d\n", rc);
    if (rc != PERSONA_OK) return 1;

    uint32_t bits = hal_status(2), mcsum = hal_status(3), viol = hal_status(100);
    printf("fw: cfg bits=%u hash=%08x (want %08x) mute_violations=%u\n",
           bits, mcsum, csum, viol);
    if (bits != 4096)          { printf("fw: FAIL cfg bit count\n"); return 1; }
    if (mcsum != csum)         { printf("fw: FAIL cfg hash\n"); return 1; }
    if (viol != 0)             { printf("fw: FAIL mute discipline\n"); return 1; }
    printf("fw: PASS persona\n");
    return 0;
}

static int test_persona_sc55mk1(void)
{
    return persona_common("midi_chord.mem", 262144,
                          SC55MK1_MIDI_PACK_HW, SC55MK1_SEL_HW, 0x0000, sc55mk1_fmt());
}

// ---- test 6: manifest-driven persona boot (binary format round-trip) --------
static void put32(uint8_t *p, uint32_t v)
{
    p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24;
}
static int test_manifest_persona(void)
{
    // bitstream + data as in the persona tests
    for (uint32_t i = 0; i < 512; i++)
        fake_flash[FLASH_BIT_OFF + i] = (uint8_t)((i * 2654435761u) >> 24);
    uint32_t csum = fnv1a(fake_flash + FLASH_BIT_OFF, 512);
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    uint32_t rn = load_rom1();

    // manifest at 0x80000? fake_flash is small — the loader reads from
    // RL_FLASH_MANIFEST_OFF, so place the manifest there via a big buffer
    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    put32(m, 0x4C464C52u); put32(m + 4, 4); put32(m + 8, 1);   // v4, 1 persona
    uint8_t *q = m + 12;                         // persona 0 = sc55mk1
    memcpy(q, "sc55mk1\0\0\0\0", 8);
    put32(q + 8, FLASH_BIT_OFF); put32(q + 12, 512);
    put32(q + 16, 2);
    put32(q + 20, FLASH_DATA_OFF); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);
    put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
    put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
    q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    fw_test_flash_set(flash_img, sizeof flash_img);

    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    const rl_persona_t *p = rl_manifest_persona(0);
    printf("fw: manifest persona '%s' bit=%u data=%u@%06x\n",
           p->name, p->bit_bytes, p->images[0].bytes, p->images[0].hw_addr);

    hal_sleep_us(12000);
    if (persona_boot(p) != PERSONA_OK) { printf("fw: FAIL persona_boot\n"); return 1; }
    uint32_t bits = hal_status(2), mcsum = hal_status(3);
    if (bits != 4096 || mcsum != csum) { printf("fw: FAIL cfg content\n"); return 1; }
    printf("fw: PASS manifest persona\n");
    return 0;
}

// ---- test 9: the bulk-push content hash agrees end to end -------------------
// rl_bulk_rx folds every accepted halfword; rl_mkflash.py predicts the result
// and the firmware compares. THREE implementations have to agree, so this
// checks all of them against the real Verilated receiver rather than assuming.
// (The other manifest tests hand-build records with push_hash = 0, which the
// firmware reads as "no table, skip", so without this test the feature would
// go unexercised while every other test passes.)
extern volatile uint32_t g_push_diag[5];   /* persona.c */

// seq is GLOBAL across a persona's images (rl_mkflash push_hash), so a
// multi-image reference threads it through.
static uint64_t push_hash_ref_seq(uint64_t h, uint32_t *seqp, uint32_t hw_addr,
                                  const uint8_t *b, uint32_t n, uint32_t chunk)
{
    uint32_t seq = *seqp;
    for (uint32_t off = 0; off < n; off += chunk) {
        uint32_t addr = hw_addr + off / 2;
        uint32_t len  = (n - off < chunk) ? (n - off) : chunk;
        for (uint32_t j = 0; j + 1 < len; j += 2) {
            uint64_t v = (((uint64_t)addr << 16) | ((uint64_t)b[off + j + 1] << 8)
                          | b[off + j]) + seq;
            h = ((h << 1) | (h >> 63)) ^ v;
            addr = (addr + 1) & 0xFFFFFF;
            seq  = (seq + 1) & 0xFFFF;
        }
    }
    *seqp = seq;
    return h;
}
static uint64_t push_hash_ref(uint32_t hw_addr, const uint8_t *b, uint32_t n,
                              uint32_t chunk)
{
    uint32_t seq = 0;
    return push_hash_ref_seq(0, &seq, hw_addr, b, n, chunk);
}

static int test_push_hash(void)
{
    // fixed vector, cross-checked against tools/rl_mkflash.py push_hash()
    static uint8_t vec[2048];
    for (int i = 0; i < 2048; i++) vec[i] = (uint8_t)i;
    uint64_t fixed = push_hash_ref(0, vec, sizeof vec, 1024);
    if (fixed != 0x36700000b2577656ULL) {
        printf("fw: FAIL push-hash C vs python: %016llx != 36700000b2577656\n",
               (unsigned long long)fixed);
        return 1;
    }
    printf("fw: push-hash C reference agrees with the python generator\n");

    // ...and now the leg that actually matters: does the REAL rl_bulk_rx agree?
    // Boot a persona with the expected value in an RLPH table and require
    // PERSONA_OK, then corrupt it and require the mismatch to be caught.
    for (uint32_t i = 0; i < 512; i++)
        fake_flash[FLASH_BIT_OFF + i] = (uint8_t)((i * 2654435761u) >> 24);
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    uint32_t rn = load_rom1();

    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    put32(m, 0x4C464C52u); put32(m + 4, 4); put32(m + 8, 1);
    uint8_t *q = m + 12;
    memcpy(q, "sc55mk1\0\0\0\0", 8);
    put32(q + 8, FLASH_BIT_OFF); put32(q + 12, 512);
    put32(q + 16, 2);
    put32(q + 20, FLASH_DATA_OFF); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);
    put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
    put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
    q[75] = RL_CODEC_STORED; put32(q + 76, 0);

    uint32_t hseq = 0;
    uint64_t want = push_hash_ref_seq(0, &hseq, SC55MK1_MIDI_PACK_HW,
                                      fake_flash + FLASH_DATA_OFF, dn, 1024);
    want = push_hash_ref_seq(want, &hseq, ROM1_WINDOW_HW,
                             fake_flash + FLASH_ROM1_OFF, rn, 1024);
    uint8_t *tb = flash_img + RL_PUSH_TBL_OFF;
    put32(tb, RL_PUSH_TBL_MAGIC); put32(tb + 4, 1);
    for (int b = 0; b < 8; b++) tb[8 + b] = (uint8_t)(want >> (8 * b));
    fw_test_flash_set(flash_img, sizeof flash_img);

    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    const rl_persona_t *pp = rl_manifest_persona(0);
    if (pp->push_hash != want) { printf("fw: FAIL table not parsed\n"); return 1; }
    hal_sleep_us(12000);
    if (persona_boot(pp) != PERSONA_OK) {
        printf("fw: FAIL rl_bulk_rx hash %08x%08x != expected %016llx\n",
               (unsigned)g_push_diag[4], (unsigned)g_push_diag[3],
               (unsigned long long)want);
        return 1;
    }
    printf("fw: rl_bulk_rx agrees with the reference over %u bytes\n", dn + rn);

    // negative: a wrong expectation must be REJECTED, or the check is decorative
    for (int b = 0; b < 8; b++) tb[8 + b] = (uint8_t)((want ^ 0x40) >> (8 * b));
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest reload\n"); return 1; }
    hal_sleep_us(12000);
    if (persona_boot(rl_manifest_persona(0)) != PERSONA_ERR_PUSH_HASH) {
        printf("fw: FAIL corrupted expectation was accepted\n");
        return 1;
    }
    printf("fw: PASS push hash (agrees, and rejects a mismatch)\n");
    return 0;
}

// ---- test 7: button-cycle persona switch -----------------------------------
// Two manifest personas named mt32/sc55mk1 (both carry sc55mk1-flavored data — the
// harness card is the sc55mk1 top; the NAMES drive the cycle) with DISTINCT fake
// bitstreams. psel must boot the mt32-named entry first; a debounced button
// press must reconfigure to the sc55mk1-named one — proven by the cfg model's
// csum flipping to the second bitstream — with zero mute violations.
#define FLASH_BIT_B_OFF 0x1800u
static int test_cycle(void)
{
    for (uint32_t i = 0; i < 512; i++) {
        uint8_t x = (uint8_t)((i * 2654435761u) >> 24);
        fake_flash[FLASH_BIT_OFF + i]   = x;
        fake_flash[FLASH_BIT_B_OFF + i] = (uint8_t)(x ^ 0x5A);
    }
    uint32_t csum_a = fnv1a(fake_flash + FLASH_BIT_OFF, 512);
    uint32_t csum_b = fnv1a(fake_flash + FLASH_BIT_B_OFF, 512);
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    uint32_t rn = load_rom1();

    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    put32(m, 0x4C464C52u); put32(m + 4, 4); put32(m + 8, 2);
    for (int p = 0; p < 2; p++) {
        uint8_t *q = m + 12 + p * 80;
        memcpy(q, p ? "mt32\0\0\0\0" : "sc55mk1\0\0\0\0", 8);
        put32(q + 8, p ? FLASH_BIT_B_OFF : FLASH_BIT_OFF); put32(q + 12, 512);
        put32(q + 16, 2);
        put32(q + 20, FLASH_DATA_OFF); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);
        put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
        put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
        q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    }
    fw_test_flash_set(flash_img, sizeof flash_img);

    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    if (psel_init() != 2)        { printf("fw: FAIL psel count\n"); return 1; }
    if (psel_current() != 1)     { printf("fw: FAIL boot persona not mt32-named\n"); return 1; }

    hal_sleep_us(12000);
    if (persona_boot(rl_manifest_persona(psel_current())) != PERSONA_OK) {
        printf("fw: FAIL first boot\n"); return 1;
    }
    uint32_t csum = hal_status(3);
    printf("fw: first boot hash=%08x (want B=%08x, A=%08x)\n", csum, csum_b, csum_a);
    if (csum != csum_b) { printf("fw: FAIL first hash\n"); return 1; }

    // debounced short press -> cycle to the sc55mk1-named persona (a short
    // press fires on its debounced release)
    if (psel_button(1, hal_millis()) != PSEL_BTN_NONE) { printf("fw: FAIL btn early fire\n"); return 1; }
    hal_sleep_us(31000);
    if (psel_button(1, hal_millis()) != PSEL_BTN_NONE) { printf("fw: FAIL btn fired on press\n"); return 1; }
    psel_button(0, hal_millis());
    hal_sleep_us(31000);
    if (psel_button(0, hal_millis()) != PSEL_BTN_SHORT) { printf("fw: FAIL btn no fire\n"); return 1; }
    int next = psel_advance();
    if (next != 0) { printf("fw: FAIL cycle target %d\n", next); return 1; }

    if (persona_boot(rl_manifest_persona(next)) != PERSONA_OK) {
        printf("fw: FAIL second boot\n"); return 1;
    }
    csum = hal_status(3);
    printf("fw: second boot hash=%08x (want %08x)\n", csum, csum_a);
    if (csum != csum_a) { printf("fw: FAIL second hash\n"); return 1; }
    if (hal_status(100) != 0)    { printf("fw: FAIL mute discipline\n"); return 1; }
    printf("fw: PASS cycle\n");
    return 0;
}

// ---- test 8: stored bitstreams only; any other codec is REFUSED ------------
// Flash images store the .bit as is and the firmware carries no decoder. A
// stored fake bitstream must reach the config port intact (bit count + hash
// against the source bytes); records tagged with the reserved DEFLATE or LZ4
// codec, or an unknown one, must be refused before a single bit is clocked,
// so the card ends up with a red LED instead of a garbage config.
extern volatile uint32_t g_cfg_diag[8];   /* fpga_config.c */

static int push_bitstream(const uint8_t *stored, uint32_t stored_len,
                          uint8_t codec, uint32_t raw_len, uint32_t *hash_out)
{
    memcpy(fake_flash + FLASH_BIT_OFF, stored, stored_len);
    fw_test_flash_set(fake_flash, sizeof fake_flash);

    fpga_cfg_status_t rc = fpga_configure(FLASH_BIT_OFF, stored_len, codec, raw_len);
    if (rc != FPGA_CFG_OK) { printf("fw: fpga_configure rc=%d\n", rc); return 1; }
    uint32_t bits = hal_status(2);
    if (bits != 4096) { printf("fw: FAIL bit count %u\n", bits); return 1; }
    *hash_out = hal_status(3);
    return 0;
}

static int test_compressed_cfg(void)
{
    uint8_t plain[512];
    for (uint32_t i = 0; i < sizeof plain; i++)
        plain[i] = (uint8_t)("Rollin' Llama"[i % 11] + (i / 64));
    uint32_t want = fnv1a(plain, sizeof plain);

    hal_sleep_us(12000);
    uint32_t h_stored = 0;
    if (push_bitstream(plain, sizeof plain, RL_CODEC_STORED, 0, &h_stored)) {
        printf("fw: FAIL stored config\n"); return 1;
    }
    printf("fw: stored config hash=%08x (want %08x)\n", h_stored, want);
    if (h_stored != want) { printf("fw: FAIL stored hash != expected\n"); return 1; }

    // the historical codecs: refused up front, nothing clocked out
    static const uint8_t codecs[] = { RL_CODEC_DEFLATE, RL_CODEC_LZ4, 7 };
    for (unsigned i = 0; i < sizeof codecs; i++) {
        hal_sleep_us(12000);
        memcpy(fake_flash + FLASH_BIT_OFF, plain, sizeof plain);
        fw_test_flash_set(fake_flash, sizeof fake_flash);
        fpga_cfg_status_t rc = fpga_configure(FLASH_BIT_OFF, sizeof plain, codecs[i], sizeof plain);
        if (rc != FPGA_CFG_ERR_CODEC) {
            printf("fw: FAIL codec %u: rc=%d, want FPGA_CFG_ERR_CODEC\n", codecs[i], rc); return 1;
        }
        if (g_cfg_diag[3] != 0) {
            printf("fw: FAIL codec %u: %u bytes reached the port\n", codecs[i], (unsigned)g_cfg_diag[3]); return 1;
        }
    }
    printf("fw: PASS codec refuse (stored ok; deflate/lz4/unknown refused, 0 bytes clocked)\n");
    return 0;
}

// ---- test 10: resident map ----------------------------------------------------
// Two personas with an RLRM table (bases 0x300000 and 0): the first boot is
// COLD (both personas' PSRAM images + the booted one's BRAM image), the
// switch is WARM (BRAM only), both hash-checked by the real rl_bulk_rx against
// the reference computed here the way rl_mkflash does it (register halfwords
// included). The chip models are then peeked at the PHYSICAL addresses: each
// persona's pack must sit base up — the whole point of the base register,
// proven through the real top. Finally a corrupted warm hash must be refused,
// drop the map, and the retry must fill cold again.
extern volatile uint32_t g_resident_diag[5];
static uint64_t ref_base(uint64_t h, uint32_t *seq, uint32_t base_hw)
{
    uint8_t b[2] = { (uint8_t)(base_hw >> 16), 0 };
    return push_hash_ref_seq(h, seq, RL_BASE_REG_HW, b, 2, 1024);
}
static int test_resident(void)
{
    for (uint32_t i = 0; i < 512; i++) {
        uint8_t x = (uint8_t)((i * 2654435761u) >> 24);
        fake_flash[FLASH_BIT_OFF + i]   = x;
        fake_flash[FLASH_BIT_B_OFF + i] = (uint8_t)(x ^ 0x5A);
    }
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    uint32_t rn = load_rom1();
    const uint32_t base[2] = { 0x300000u, 0u };          // persona 0 (sc55mk1), 1 (mt32)

    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    put32(m, 0x4C464C52u); put32(m + 4, 4); put32(m + 8, 2);
    for (int p = 0; p < 2; p++) {
        uint8_t *q = m + 12 + p * 80;
        memcpy(q, p ? "mt32\0\0\0\0" : "sc55mk1\0\0\0\0", 8);
        put32(q + 8, p ? FLASH_BIT_B_OFF : FLASH_BIT_OFF); put32(q + 12, 512);
        put32(q + 16, 2);
        put32(q + 20, FLASH_DATA_OFF); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);
        put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
        put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
        q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    }
    // the reference hashes, composed as rl_mkflash.resident_map does
    uint64_t fill = 0; uint32_t fseq = 0;
    for (int p = 0; p < 2; p++) {
        fill = ref_base(fill, &fseq, base[p]);
        fill = push_hash_ref_seq(fill, &fseq, SC55MK1_MIDI_PACK_HW, fake_flash + FLASH_DATA_OFF, dn, 1024);
    }
    uint64_t hc[2], hw[2];
    for (int p = 0; p < 2; p++) {
        uint32_t sq = fseq; uint64_t h = ref_base(fill, &sq, base[p]);
        hc[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
        sq = 0; h = ref_base(0, &sq, base[p]);
        hw[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
    }
    uint8_t *rt = flash_img + RL_RES_TBL_OFF;
    put32(rt, RL_RES_TBL_MAGIC); put32(rt + 4, 1); put32(rt + 8, 2); put32(rt + 12, 0);
    for (int p = 0; p < 2; p++) {
        uint8_t *e = rt + 16 + p * 24;
        put32(e, base[p]); put32(e + 4, 0x40000);
        for (int b = 0; b < 8; b++) { e[8 + b] = (uint8_t)(hc[p] >> (8 * b)); e[16 + b] = (uint8_t)(hw[p] >> (8 * b)); }
    }
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    if (!rl_manifest_persona(0)->ps_base_valid || rl_manifest_persona(0)->ps_base_hw != 0x300000u ||
        rl_manifest_persona(1)->hash_warm != hw[1]) { printf("fw: FAIL RLRM not parsed\n"); return 1; }
    persona_invalidate();

    // 1. cold boot of persona 1 (base 0): fills both
    hal_sleep_us(12000);
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK) {
        printf("fw: FAIL cold boot (hash %08x%08x)\n", (unsigned)g_push_diag[4], (unsigned)g_push_diag[3]); return 1;
    }
    if (g_push_diag[1] != 2 * dn + rn || !persona_resident()) {
        printf("fw: FAIL cold push %u bytes (want %u), resident %d\n", g_push_diag[1], 2 * dn + rn, persona_resident()); return 1;
    }
    printf("fw: cold boot OK, %u bytes\n", g_push_diag[1]);
    // 2. warm switch to persona 0 (base 0x300000): BRAM only
    if (persona_boot(rl_manifest_persona(0)) != PERSONA_OK) {
        printf("fw: FAIL warm boot (hash %08x%08x)\n", (unsigned)g_push_diag[4], (unsigned)g_push_diag[3]); return 1;
    }
    if (g_push_diag[1] != rn) { printf("fw: FAIL warm push %u bytes (want %u)\n", g_push_diag[1], rn); return 1; }
    printf("fw: warm switch OK, %u bytes\n", g_push_diag[1]);
    // 3. the packs sit where the bases say (physical peeks into the chip models)
    {
        const uint8_t *pk = fake_flash + FLASH_DATA_OFF;
        uint32_t bad = 0;
        for (uint32_t hwa = 0; hwa < dn / 2; hwa += 331) {
            uint16_t want = (uint16_t)(pk[2 * hwa] | (pk[2 * hwa + 1] << 8));
            for (int p = 0; p < 2; p++)
                if (hal_sdram_peek(base[p] + SC55MK1_MIDI_PACK_HW + hwa) != want && bad++ < 4)
                    printf("fw: MISMATCH persona %d hw=%06x\n", p, SC55MK1_MIDI_PACK_HW + hwa);
        }
        if (bad) { printf("fw: FAIL resident data placement (%u bad)\n", bad); return 1; }
        printf("fw: both packs resident at their bases\n");
    }
    // 4. a corrupted warm hash is refused, drops the map; the retry is cold.
    // The retry's firmware-ready wait falls through on its 10 s timeout here
    // (the testbench's emulated reconfiguration restarts the reset stretcher and
    // the receiver, not the H8's own registers, so the core does not re-arm
    // SCR.RE the way a GSR'd bitstream does) — persona_boot still returns
    // OK, as designed; hence +wdog_s=20 in the Makefile.
    for (int b = 0; b < 8; b++) rt[16 + 1 * 24 + 16 + b] = (uint8_t)((hw[1] ^ 0x80) >> (8 * b));
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest reload\n"); return 1; }
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_ERR_PUSH_HASH || !persona_take_retry() || persona_resident()) {
        printf("fw: FAIL corrupted warm hash accepted / map kept\n"); return 1;
    }
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK || g_push_diag[1] != 2 * dn + rn) {
        printf("fw: FAIL cold retry (%u bytes)\n", g_push_diag[1]); return 1;
    }
    if (hal_status(100) != 0) { printf("fw: FAIL mute discipline\n"); return 1; }
    printf("fw: resident diag: cold %u warm %u misses %u solo %u failed %u\n", g_resident_diag[0], g_resident_diag[1],
           g_resident_diag[2], g_resident_diag[3], g_resident_diag[4]);
    printf("fw: PASS resident\n");
    return 0;
}

// ---- test 11: resident map fmt 2, a SHARED base ------------------------------
// The MT-32 / CM-32L case: persona 1 carries an image IDENTICAL to persona
// 0's (same flash bytes, same raw address) plus one of its own, and both sit
// at one base. The cold fill must send the shared image ONCE (persona.c
// fill_dup), the real rl_bulk_rx must agree with the reference hash composed
// the way rl_mkflash.resident_map does (fmt 2 dedup), and both images must
// sit base up in the chip models. Then a warm switch pushes BRAM only.
#define FLASH_DATA_B_OFF 0x10000u
#define FLASH_UPPER_OFF  0x1000000u   // the W25Q256's upper half (test 12)
void fw_test_flash_set_upper(const uint8_t *buf, uint32_t len);
static uint8_t upper_flash[0x1000];
static int test_resident_shared(int upper)
{
    for (uint32_t i = 0; i < 512; i++) {
        uint8_t x = (uint8_t)((i * 2654435761u) >> 24);
        fake_flash[FLASH_BIT_OFF + i]   = x;
        fake_flash[FLASH_BIT_B_OFF + i] = (uint8_t)(x ^ 0x5A);
    }
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    for (uint32_t i = 0; i < dn; i++) fake_flash[FLASH_DATA_B_OFF + i] = (uint8_t)(fake_flash[FLASH_DATA_OFF + i] ^ 0x33);
    // test 12: persona 1's own image lives in the upper 16 MB of flash
    const uint32_t b_off = upper ? FLASH_UPPER_OFF : FLASH_DATA_B_OFF;
    if (upper) {
        memcpy(upper_flash, fake_flash + FLASH_DATA_B_OFF, dn);
        memset(fake_flash + FLASH_DATA_B_OFF, 0xFF, dn);      // only the upper copy exists
        fw_test_flash_set_upper(upper_flash, sizeof upper_flash);
    }
    uint32_t rn = load_rom1();
    const uint32_t base = 0u;     // both personas (non-zero bases: test 10; base 0 keeps the H8's preloaded waves/rom2 under it)
    const uint32_t hw_b = SC55MK1_MIDI_PACK_HW + 0x10000u;      // persona 1's own image, above the shared one

    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    memset(m, 0, 0x600);
    put32(m, 0x4C464C52u); put32(m + 4, 4); put32(m + 8, 2);
    for (int p = 0; p < 2; p++) {
        uint8_t *q = m + 12 + p * 80;
        memcpy(q, p ? "cm32l\0\0\0" : "sc55mk1\0", 8);
        put32(q + 8, p ? FLASH_BIT_B_OFF : FLASH_BIT_OFF); put32(q + 12, 512);
        put32(q + 16, p ? 3 : 2);
        put32(q + 20, FLASH_DATA_OFF); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);   // the shared image
        if (p) {
            put32(q + 32, b_off); put32(q + 36, dn); put32(q + 40, hw_b);
            put32(q + 44, FLASH_ROM1_OFF); put32(q + 48, rn); put32(q + 52, ROM1_WINDOW_HW);
        } else {
            put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
        }
        put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
        q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    }
    // reference, as rl_mkflash.resident_map (fmt 2): base reg + A for
    // persona 0, base reg + B for persona 1 (A already sent), then the
    // booted persona's base reg + rom1
    uint64_t fill = 0; uint32_t fseq = 0;
    fill = ref_base(fill, &fseq, base);
    fill = push_hash_ref_seq(fill, &fseq, SC55MK1_MIDI_PACK_HW, fake_flash + FLASH_DATA_OFF, dn, 1024);
    fill = ref_base(fill, &fseq, base);
    fill = push_hash_ref_seq(fill, &fseq, hw_b, upper ? upper_flash : fake_flash + FLASH_DATA_B_OFF, dn, 1024);
    uint64_t hc[2], hw[2];
    for (int p = 0; p < 2; p++) {
        uint32_t sq = fseq; uint64_t h = ref_base(fill, &sq, base);
        hc[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
        sq = 0; h = ref_base(0, &sq, base);
        hw[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
    }
    uint8_t *rt = flash_img + RL_RES_TBL_OFF;
    put32(rt, RL_RES_TBL_MAGIC); put32(rt + 4, 2); put32(rt + 8, 2); put32(rt + 12, 0);
    for (int p = 0; p < 2; p++) {
        uint8_t *e = rt + 16 + p * 24;
        put32(e, base); put32(e + 4, 0x220000);
        for (int b = 0; b < 8; b++) { e[8 + b] = (uint8_t)(hc[p] >> (8 * b)); e[16 + b] = (uint8_t)(hw[p] >> (8 * b)); }
    }
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    if (!rl_manifest_persona(1)->ps_base_valid || rl_manifest_persona(1)->ps_base_hw != base) {
        printf("fw: FAIL RLRM fmt 2 not parsed\n"); return 1;
    }
    persona_invalidate();

    // 1. cold boot of persona 1: A once, B, rom1
    hal_sleep_us(12000);
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK) {
        printf("fw: FAIL cold boot (hash %08x%08x)\n", (unsigned)g_push_diag[4], (unsigned)g_push_diag[3]); return 1;
    }
    if (g_push_diag[1] != 2 * dn + rn || !persona_resident()) {
        printf("fw: FAIL cold push %u bytes (want %u: the shared image once), resident %d\n",
               g_push_diag[1], 2 * dn + rn, persona_resident()); return 1;
    }
    printf("fw: cold boot OK, %u bytes (shared image sent once)\n", g_push_diag[1]);
    // 2. warm switch to persona 0: BRAM only
    if (persona_boot(rl_manifest_persona(0)) != PERSONA_OK) {
        printf("fw: FAIL warm boot (hash %08x%08x)\n", (unsigned)g_push_diag[4], (unsigned)g_push_diag[3]); return 1;
    }
    if (g_push_diag[1] != rn) { printf("fw: FAIL warm push %u bytes (want %u)\n", g_push_diag[1], rn); return 1; }
    printf("fw: warm switch OK, %u bytes\n", g_push_diag[1]);
    // 3. both images base up in the chip models
    {
        uint32_t bad = 0;
        for (uint32_t hwa = 0; hwa < dn / 2; hwa += 7) {
            const uint8_t *a = fake_flash + FLASH_DATA_OFF, *b = upper ? upper_flash : fake_flash + FLASH_DATA_B_OFF;
            uint16_t wa = (uint16_t)(a[2 * hwa] | (a[2 * hwa + 1] << 8));
            uint16_t wb = (uint16_t)(b[2 * hwa] | (b[2 * hwa + 1] << 8));
            if (hal_sdram_peek(base + SC55MK1_MIDI_PACK_HW + hwa) != wa && bad++ < 4) printf("fw: MISMATCH shared hw=%06x\n", hwa);
            if (hal_sdram_peek(base + hw_b + hwa) != wb && bad++ < 4) printf("fw: MISMATCH own hw=%06x\n", hwa);
        }
        if (bad) { printf("fw: FAIL shared-base placement (%u bad)\n", bad); return 1; }
        printf("fw: shared and own image at the common base\n");
    }
    if (hal_status(100) != 0) { printf("fw: FAIL mute discipline\n"); return 1; }
    printf(upper ? "fw: PASS resident shared, own image in the upper 16 MB\n" : "fw: PASS resident shared\n");
    return 0;
}

// ---- test 13: solo fills (RLSH): each persona boots from its own ROMs -------
// The board of a user who owns only some of the originals: persona 0's data
// slot is erased, persona 1's holds its data. The full cold fill's hash
// covers both and cannot match, so the firmware must see the blank slot and
// fill persona 1 ALONE against its RLSH hash, refuse persona 0 (its own data
// is missing), and switch back to persona 1 warm. Then, with every slot
// filled but the full cold hash wrong, the full fill must miss, ask for a
// retry, and the retry must come in solo.
static int test_solo(void)
{
    for (uint32_t i = 0; i < 512; i++) {
        uint8_t x = (uint8_t)((i * 2654435761u) >> 24);
        fake_flash[FLASH_BIT_OFF + i]   = x;
        fake_flash[FLASH_BIT_B_OFF + i] = (uint8_t)(x ^ 0x5A);
    }
    uint32_t dn = load_mem("midi_chord.mem", fake_flash + FLASH_DATA_OFF, 262144);
    static uint8_t ref0[262144];       // persona 0's reference data (not on the board at first)
    for (uint32_t i = 0; i < dn; i++) ref0[i] = (uint8_t)(fake_flash[FLASH_DATA_OFF + i] ^ 0x33);
    uint32_t rn = load_rom1();
    const uint32_t base[2] = { 0x300000u, 0u };
    const uint32_t doff[2] = { FLASH_DATA_B_OFF, FLASH_DATA_OFF };

    static uint8_t flash_img[RL_FLASH_MANIFEST_OFF + 0x1000];
    for (uint32_t i = 0; i < sizeof fake_flash && i < sizeof flash_img; i++)
        flash_img[i] = fake_flash[i];
    memset(flash_img + FLASH_DATA_B_OFF, 0xFF, dn);          // persona 0: ROMs not uploaded
    uint8_t *m = flash_img + RL_FLASH_MANIFEST_OFF;
    memset(m, 0, 0x700);
    put32(m, 0x4C464C52u); put32(m + 4, 5); put32(m + 8, 2);
    for (int p = 0; p < 2; p++) {
        uint8_t *q = m + 12 + p * 80;
        memcpy(q, p ? "mt32\0\0\0\0" : "sc55mk1\0", 8);
        put32(q + 8, p ? FLASH_BIT_B_OFF : FLASH_BIT_OFF); put32(q + 12, 512);
        put32(q + 16, 2);
        put32(q + 20, doff[p]); put32(q + 24, dn); put32(q + 28, SC55MK1_MIDI_PACK_HW);
        put32(q + 32, FLASH_ROM1_OFF); put32(q + 36, rn); put32(q + 40, ROM1_WINDOW_HW);
        put32(q + 68, SC55MK1_SEL_HW); q[72] = 0x00; q[73] = 0x00; q[74] = sc55mk1_fmt();
        q[75] = RL_CODEC_STORED; put32(q + 76, 0);
    }
    const uint8_t *data[2] = { ref0, fake_flash + FLASH_DATA_OFF };
    // reference hashes, as rl_mkflash resident_map / solo_hashes compose them
    uint64_t fill = 0; uint32_t fseq = 0;
    for (int p = 0; p < 2; p++) {
        fill = ref_base(fill, &fseq, base[p]);
        fill = push_hash_ref_seq(fill, &fseq, SC55MK1_MIDI_PACK_HW, data[p], dn, 1024);
    }
    uint64_t hc[2], hw[2], hs[2];
    for (int p = 0; p < 2; p++) {
        uint32_t sq = fseq; uint64_t h = ref_base(fill, &sq, base[p]);
        hc[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
        sq = 0; h = ref_base(0, &sq, base[p]);
        hw[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
        sq = 0; h = ref_base(0, &sq, base[p]);
        h = push_hash_ref_seq(h, &sq, SC55MK1_MIDI_PACK_HW, data[p], dn, 1024);
        h = ref_base(h, &sq, base[p]);
        hs[p] = push_hash_ref_seq(h, &sq, ROM1_WINDOW_HW, fake_flash + FLASH_ROM1_OFF, rn, 1024);
    }
    uint8_t *rt = flash_img + RL_RES_TBL_OFF, *st = flash_img + RL_SOLO_TBL_OFF;
    put32(rt, RL_RES_TBL_MAGIC); put32(rt + 4, 2); put32(rt + 8, 2); put32(rt + 12, 0);
    put32(st, RL_SOLO_TBL_MAGIC); put32(st + 4, 1); put32(st + 8, 2); put32(st + 12, 0);
    for (int p = 0; p < 2; p++) {
        uint8_t *e = rt + 16 + p * 24;
        put32(e, base[p]); put32(e + 4, 0x40000);
        for (int b = 0; b < 8; b++) {
            e[8 + b] = (uint8_t)(hc[p] >> (8 * b)); e[16 + b] = (uint8_t)(hw[p] >> (8 * b));
            st[16 + p * 8 + b] = (uint8_t)(hs[p] >> (8 * b));
        }
    }
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest load\n"); return 1; }
    if (!rl_manifest_persona(1)->solo_valid || rl_manifest_persona(1)->hash_solo != hs[1]) {
        printf("fw: FAIL RLSH not parsed\n"); return 1;
    }
    persona_invalidate();
    uint32_t d0[5]; for (int i = 0; i < 5; i++) d0[i] = g_resident_diag[i];

    // 1. persona 1 with persona 0's slot blank: solo, its own data only
    hal_sleep_us(12000);
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK) {
        printf("fw: FAIL solo boot (hash %08x%08x)\n", (unsigned)g_push_diag[4], (unsigned)g_push_diag[3]); return 1;
    }
    if (g_push_diag[1] != dn + rn || g_resident_diag[3] != d0[3] + 1 || g_resident_diag[0] != d0[0]) {
        printf("fw: FAIL solo push %u bytes (want %u), solo fills %u\n", g_push_diag[1], dn + rn, g_resident_diag[3] - d0[3]); return 1;
    }
    printf("fw: solo boot OK with the other persona's ROMs missing, %u bytes\n", g_push_diag[1]);
    // 2. persona 0 (its own ROMs missing) is refused, without a retry
    if (persona_boot(rl_manifest_persona(0)) != PERSONA_ERR_PUSH_HASH || persona_take_retry()) {
        printf("fw: FAIL persona without its ROMs not refused\n"); return 1;
    }
    printf("fw: persona without its ROMs refused\n");
    // 3. back to persona 1: still resident, warm
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK || g_push_diag[1] != rn) {
        printf("fw: FAIL warm return (%u bytes, want %u)\n", g_push_diag[1], rn); return 1;
    }
    printf("fw: warm return OK, %u bytes\n", g_push_diag[1]);
    // 4. every slot filled, the full cold hash wrong: full fill misses, the
    //    retry comes in solo
    memcpy(flash_img + FLASH_DATA_B_OFF, ref0, dn);
    for (int b = 0; b < 8; b++) rt[16 + 1 * 24 + 8 + b] = (uint8_t)((hc[1] ^ 0x80) >> (8 * b));
    fw_test_flash_set(flash_img, sizeof flash_img);
    if (rl_manifest_load() != 0) { printf("fw: FAIL manifest reload\n"); return 1; }
    persona_invalidate();
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_ERR_PUSH_HASH || g_push_diag[1] != 2 * dn + rn || !persona_take_retry()) {
        printf("fw: FAIL full fill miss (%u bytes) not retried\n", g_push_diag[1]); return 1;
    }
    if (persona_boot(rl_manifest_persona(1)) != PERSONA_OK || g_push_diag[1] != dn + rn) {
        printf("fw: FAIL solo retry (%u bytes)\n", g_push_diag[1]); return 1;
    }
    printf("fw: full fill miss -> solo retry OK\n");
    // 5. persona 0, its data now present, comes in solo too (no full retry this power-up)
    if (persona_boot(rl_manifest_persona(0)) != PERSONA_OK || g_push_diag[1] != dn + rn) {
        printf("fw: FAIL solo switch (%u bytes)\n", g_push_diag[1]); return 1;
    }
    {
        uint32_t bad = 0;
        for (uint32_t hwa = 0; hwa < dn / 2; hwa += 331)
            for (int p = 0; p < 2; p++) {
                uint16_t want = (uint16_t)(data[p][2 * hwa] | (data[p][2 * hwa + 1] << 8));
                if (hal_sdram_peek(base[p] + SC55MK1_MIDI_PACK_HW + hwa) != want && bad++ < 4)
                    printf("fw: MISMATCH persona %d hw=%06x\n", p, SC55MK1_MIDI_PACK_HW + hwa);
            }
        if (bad) { printf("fw: FAIL solo data placement (%u bad)\n", bad); return 1; }
    }
    if (hal_status(100) != 0) { printf("fw: FAIL mute discipline\n"); return 1; }
    printf("fw: resident diag: cold %u warm %u misses %u solo %u failed %u\n", g_resident_diag[0], g_resident_diag[1],
           g_resident_diag[2], g_resident_diag[3], g_resident_diag[4]);
    printf("fw: PASS solo\n");
    return 0;
}

int fw_main(int test_id)
{
    switch (test_id) {
    case 0: return test_boot();
    case 1: return test_midi();
    case 2: return test_rompush();
    case 4: return test_persona_sc55mk1();
    case 6: return test_manifest_persona();
    case 7: return test_cycle();
    case 8: return test_compressed_cfg();
    case 9: return test_push_hash();
    case 10: return test_resident();
    case 11: return test_resident_shared(0);
    case 12: return test_resident_shared(1);
    case 13: return test_solo();
    default:
        printf("fw: unknown test %d\n", test_id);
        return 1;
    }
}
