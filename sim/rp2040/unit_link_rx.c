// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_link_rx.c — host unit test for the service-link demux (core/link_rx.c).
//
// Builds a synthetic link byte stream — telemetry frames, audio packets and
// checkpoints interleaved, then corruption, junk and a mid-unit cut — and
// checks that only validated units come out: telemetry bytes via
// link_rx_get(), CRC-good packets via the sink, every failure counted, and
// resync never skipping a real unit boundary.
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../../fw/rp2040/core/link_rx.h"

// rl_hal.h symbols link_rx.c's blocking helper needs; unused here
uint64_t hal_time_us(void) { return 0; }
static const uint8_t *wire; static unsigned wire_n;       // section 8: bytes waiting on the link
int hal_uart_recv(uint32_t t) { (void)t; if (!wire_n) return -1; wire_n--; return *wire++; }

static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static uint8_t stream[8192]; static unsigned sn;
static void put(uint8_t b) { stream[sn++] = b; }

static void put_telem(uint8_t seq, uint8_t fmt)
{
    uint8_t sum = 0, f[LINK_TELEM_LEN];
    f[0] = 0xA5; f[1] = seq; f[2] = fmt;
    for (int i = 3; i < LINK_TELEM_LEN - 1; i++) f[i] = (uint8_t)(i * 7 + seq);
    for (int i = 0; i < LINK_TELEM_LEN - 1; i++) sum += f[i];
    f[LINK_TELEM_LEN - 1] = (uint8_t)(0 - sum);
    for (int i = 0; i < LINK_TELEM_LEN; i++) put(f[i]);
}

// reference CRC-16/CCITT-FALSE step, bit by bit
static uint16_t crc_bitwise(uint16_t c, uint8_t b)
{
    c ^= (uint16_t)(b << 8);
    for (int k = 0; k < 8; k++) c = (c & 0x8000) ? (uint16_t)((c << 1) ^ 0x1021) : (uint16_t)(c << 1);
    return c;
}

static void put_pkt(uint8_t sync, uint8_t seq, int corrupt)
{
    unsigned len = (sync == 0xA6) ? LINK_AUDIO_LEN : (sync == 0xA9) ? LINK_DISP_LEN : (sync == 0xAA) ? LINK_RAM_LEN : LINK_CKPT_LEN;
    uint8_t p[LINK_AUDIO_LEN];
    p[0] = sync; p[1] = seq; p[2] = 0;
    for (unsigned i = 3; i < len - 2; i++) p[i] = (uint8_t)(0xA5 + i * 3 + seq); // sprinkle sync-looking bytes
    uint16_t c = 0xFFFF;
    for (unsigned i = 0; i < len - 2; i++) c = link_crc16(c, p[i]);
    p[len - 2] = c & 0xFF; p[len - 1] = c >> 8;
    if (corrupt) p[len / 2] ^= 0x10;
    for (unsigned i = 0; i < len; i++) put(p[i]);
}

static unsigned got_pkts, got_audio, got_ckpt, got_disp; static uint8_t last_seq[256]; static unsigned last_n;
static void sink(const uint8_t *p, unsigned n)
{
    got_pkts++;
    if (p[0] == 0xA6)      { got_audio++; CHECK(n == LINK_AUDIO_LEN, "audio len %u", n); }
    else if (p[0] == 0xA9) { got_disp++;  CHECK(n == LINK_DISP_LEN,  "disp len %u", n); }
    else                   { got_ckpt++;  CHECK(n == LINK_CKPT_LEN,  "ckpt len %u", n); }
    if (last_n < 256) last_seq[last_n++] = p[1];
}

static unsigned got_ram; static uint8_t ram_pages[8];
static void ram_sink(const uint8_t *p, unsigned n) { got_ram++; CHECK(n == LINK_RAM_LEN && p[0] == 0xAA, "ram packet len %u", n); if (got_ram <= 8) ram_pages[got_ram - 1] = p[1]; }

static unsigned drain_telem(uint8_t *out, unsigned max)
{
    unsigned n = 0; int b;
    while ((b = link_rx_get()) >= 0 && n < max) out[n++] = (uint8_t)b;
    return n;
}

int main(void)
{
    uint8_t tb[4096]; unsigned tn;
    // Before link_rx_init has ever run (the sim's fw tests never call it):
    // the demux must accept good packets. The packets are built with a local
    // bitwise CRC, so nothing in this test touches link_crc16 before the
    // demux checks them. Then link_crc16 itself is checked against the
    // bitwise form and the standard CCITT-FALSE check value.
    {
        link_rx_set_sink(sink);
        sn = 0;
        for (int k = 0; k < 3; k++) {
            uint8_t sync = k < 2 ? 0xA6 : 0xA7;
            unsigned len = sync == 0xA6 ? LINK_AUDIO_LEN : LINK_CKPT_LEN;
            uint8_t p[LINK_AUDIO_LEN];
            p[0] = sync; p[1] = (uint8_t)(k + 1); p[2] = 0;
            for (unsigned i = 3; i < len - 2; i++) p[i] = (uint8_t)(i * 5 + k);
            uint16_t c = 0xFFFF;
            for (unsigned i = 0; i < len - 2; i++) c = crc_bitwise(c, p[i]);
            p[len - 2] = c & 0xFF; p[len - 1] = c >> 8;
            for (unsigned i = 0; i < len; i++) put(p[i]);
        }
        for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
        CHECK(got_audio == 2 && got_ckpt == 1,
              "before link_rx_init: %u of 2 audio and %u of 1 checkpoint packets accepted",
              got_audio, got_ckpt);
        int bad = 0;
        for (unsigned c = 0; c < 65536; c += 251)
            for (unsigned b = 0; b < 256; b++)
                if (link_crc16((uint16_t)c, (uint8_t)b) != crc_bitwise((uint16_t)c, (uint8_t)b)) bad++;
        CHECK(bad == 0, "link_crc16 differs from the bitwise CRC in %d cases", bad);
        uint16_t c = 0xFFFF;
        for (const char *q = "123456789"; *q; q++) c = link_crc16(c, (uint8_t)*q);
        CHECK(c == 0x29B1, "link_crc16 check value %04X, want 29B1", c);
        sn = 0; got_pkts = got_audio = got_ckpt = got_disp = 0; last_n = 0;
    }
    link_rx_init(); link_rx_set_sink(sink);

    // ---- 1. clean interleave: T A A A T A C A ---------------------------------
    sn = 0;
    put_telem(0, 0x33); put_pkt(0xA6, 0, 0); put_pkt(0xA6, 1, 0); put_pkt(0xA6, 2, 0);
    put_telem(1, 0x33); put_pkt(0xA6, 3, 0); put_pkt(0xA7, 4, 0); put_pkt(0xA6, 5, 0);
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == 2 * LINK_TELEM_LEN, "telemetry bytes %u", tn);
    CHECK(tb[0] == 0xA5 && tb[1] == 0 && tb[LINK_TELEM_LEN] == 0xA5 && tb[LINK_TELEM_LEN + 1] == 1, "telemetry order");
    CHECK(got_audio == 5 && got_ckpt == 1, "packets audio %u ckpt %u", got_audio, got_ckpt);
    for (unsigned i = 0; i < 6; i++) CHECK(last_seq[i] == i, "seq order %u", i);
    const link_rx_stats_t *st = link_rx_stats();
    CHECK(st->bad_crc == 0 && st->bad_sum == 0 && st->junk == 0, "clean stats");

    // ---- 2. corrupt packet, then a good telemetry frame right after -------------
    // the corrupt unit's bytes contain 0xA5-ish values; the rescan must not
    // false-accept them, and must still find the real frame that follows.
    sn = 0; got_pkts = got_audio = got_ckpt = 0; last_n = 0;
    put_pkt(0xA6, 6, 1); put_telem(2, 0x33); put_pkt(0xA7, 7, 0);
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == LINK_TELEM_LEN && tb[1] == 2, "frame after corrupt packet (got %u bytes)", tn);
    CHECK(got_ckpt == 1 && got_audio == 0, "only the checkpoint delivered (a %u c %u)", got_audio, got_ckpt);
    CHECK(st->bad_crc >= 1, "bad_crc %u", st->bad_crc);

    // ---- 3. mid-unit cut (ring overrun): tail of a packet, then normal traffic --
    link_rx_init(); sn = 0; got_pkts = got_audio = got_ckpt = 0;
    put_pkt(0xA6, 8, 0);
    unsigned cut = 50;                    // start feeding from inside the packet
    unsigned tail_start = sn - (LINK_AUDIO_LEN - cut);
    memmove(stream, stream + tail_start, sn - tail_start); sn -= tail_start;
    put_telem(3, 0x33); put_pkt(0xA6, 9, 0); put_telem(4, 0x33);
    put_pkt(0xA6, 20, 0); put_pkt(0xA6, 21, 0);   // trailing traffic completes any false unit
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == 2 * LINK_TELEM_LEN, "frames after cut: %u bytes", tn);
    CHECK(tb[1] == 3 && tb[LINK_TELEM_LEN + 1] == 4, "frame seqs after cut");
    CHECK(got_audio == 3, "audio after cut %u", got_audio);
    CHECK(st->junk > 0, "junk counted after cut");

    // ---- 4. telemetry with bad checksum is dropped, counted, next frame OK ------
    link_rx_init(); sn = 0;
    put_telem(5, 0x33); stream[sn - 1] ^= 0x01;   // break the checksum
    put_telem(6, 0x33);
    put_pkt(0xA6, 30, 0); put_pkt(0xA6, 31, 0);   // trailing traffic completes any false unit
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == LINK_TELEM_LEN && tb[1] == 6, "bad-sum frame dropped, next kept (%u bytes)", tn);
    CHECK(st->bad_sum == 1, "bad_sum %u", st->bad_sum);

    // ---- 5. a packet whose body contains a full valid-looking telemetry frame ---
    // (units are delimited by length, so the frame inside must NOT surface)
    link_rx_init(); sn = 0; got_audio = 0;
    {
        uint8_t p[LINK_AUDIO_LEN]; p[0] = 0xA6; p[1] = 10; p[2] = 0;
        for (unsigned i = 3; i < LINK_AUDIO_LEN - 2; i++) p[i] = 0;
        // embed a valid frame at offset 20
        uint8_t f[LINK_TELEM_LEN], sum = 0; f[0] = 0xA5; f[1] = 99; f[2] = 0x33;
        for (int i = 3; i < LINK_TELEM_LEN - 1; i++) f[i] = 1;
        for (int i = 0; i < LINK_TELEM_LEN - 1; i++) sum += f[i];
        f[LINK_TELEM_LEN - 1] = (uint8_t)(0 - sum);
        memcpy(p + 20, f, LINK_TELEM_LEN);
        uint16_t c = 0xFFFF;
        for (unsigned i = 0; i < LINK_AUDIO_LEN - 2; i++) c = link_crc16(c, p[i]);
        p[LINK_AUDIO_LEN - 2] = c & 0xFF; p[LINK_AUDIO_LEN - 1] = c >> 8;
        for (unsigned i = 0; i < LINK_AUDIO_LEN; i++) put(p[i]);
    }
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == 0, "embedded frame must not surface (%u bytes)", tn);
    CHECK(got_audio == 1, "packet with embedded frame delivered");

    // ---- 6. DAC-truth counters: audio packets seen / with non-zero samples --
    {
        uint32_t all0, nz0, all1, nz1, all2, nz2;
        link_rx_init(); link_rx_audio_pkts(&all0, &nz0);
        sn = 0;
        // a silent packet (payload zero) and a sounding one (put_pkt's body is non-zero)
        uint8_t z[LINK_AUDIO_LEN]; memset(z, 0, sizeof z); z[0] = 0xA6; z[1] = 40;
        uint16_t c = 0xFFFF;
        for (unsigned i = 0; i < LINK_AUDIO_LEN - 2; i++) c = link_crc16(c, z[i]);
        z[LINK_AUDIO_LEN - 2] = c & 0xFF; z[LINK_AUDIO_LEN - 1] = c >> 8;
        for (unsigned i = 0; i < LINK_AUDIO_LEN; i++) put(z[i]);
        for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
        link_rx_audio_pkts(&all1, &nz1);
        CHECK(all1 == all0 + 1 && nz1 == nz0, "silent packet counted as audio, not nz (%u/%u)", all1, nz1);
        sn = 0; put_pkt(0xA6, 41, 0); put_pkt(0xA7, 42, 0);
        for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
        link_rx_audio_pkts(&all2, &nz2);
        CHECK(all2 == all1 + 1 && nz2 == nz1 + 1, "sounding packet counted once; checkpoint not counted (%u/%u)", all2, nz2);
    }

    // ---- 7. display packets: delivered whole, interleaved, corrupt one dropped --
    link_rx_init(); sn = 0; got_pkts = got_audio = got_ckpt = got_disp = 0; last_n = 0;
    put_pkt(0xA9, 50, 0); put_telem(7, 0x52); put_pkt(0xA6, 51, 0); put_pkt(0xA9, 52, 1);
    put_telem(8, 0x52); put_pkt(0xA9, 53, 0); put_pkt(0xA6, 54, 0);
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(tn == 2 * LINK_TELEM_LEN && tb[1] == 7 && tb[LINK_TELEM_LEN + 1] == 8, "telemetry around display packets (%u bytes)", tn);
    CHECK(got_disp == 2 && got_audio == 2 && got_ckpt == 0, "display %u audio %u ckpt %u", got_disp, got_audio, got_ckpt);
    CHECK(last_n == 4 && last_seq[0] == 50 && last_seq[1] == 51 && last_seq[2] == 53 && last_seq[3] == 54, "display/audio order");
    CHECK(st->bad_crc == 1, "corrupt display packet counted (bad_crc %u)", st->bad_crc);

    // ---- 8. flush_audio: the display packets of a backlog get through, the rest is dropped --
    link_rx_init(); sn = 0; got_pkts = got_audio = got_ckpt = got_disp = 0; last_n = 0;
    put_pkt(0xA6, 60, 0); put_pkt(0xA9, 61, 0); put_telem(9, 0x52); put_pkt(0xA7, 62, 0); put_pkt(0xA9, 63, 0); put(0xA6);
    wire = stream; wire_n = sn;
    link_rx_flush_audio();
    CHECK(wire_n == 0 && got_disp == 2 && got_audio == 0 && got_ckpt == 0 && link_rx_get() < 0, "flush_audio: display %u audio %u ckpt %u", got_disp, got_audio, got_ckpt);
    sn = 0; put_pkt(0xA6, 64, 0);
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    CHECK(got_audio == 1, "after flush_audio: audio flows again");

    // ---- 9. the FB-01's RAM packets (0xAA): to the ram sink alone, a corrupt one dropped --
    link_rx_init(); sn = 0; got_pkts = got_audio = got_ckpt = got_disp = 0; last_n = 0; got_ram = 0;
    link_rx_set_ram_sink(ram_sink);
    put_pkt(0xAA, 70, 0); put_pkt(0xA6, 71, 0); put_telem(10, 0x70); put_pkt(0xAA, 72, 1); put_pkt(0xA9, 73, 0); put_pkt(0xAA, 74, 0);
    for (unsigned i = 0; i < sn; i++) link_rx_feed(stream[i]);
    tn = drain_telem(tb, sizeof tb);
    CHECK(got_ram == 2 && ram_pages[0] == 70 && ram_pages[1] == 74, "ram packets %u", got_ram);
    CHECK(got_audio == 1 && got_disp == 1 && got_pkts == 2 && tn == LINK_TELEM_LEN, "the others as before, none of the ram ones in the capture sink");

    printf("unit_link_rx: %s (%u packets, %u telem, junk %u, bad_crc %u, bad_sum %u)\n",
           fails ? "FAIL" : "ALL PASS", st->packets, st->telem_frames, st->junk, st->bad_crc, st->bad_sum);
    return fails ? 1 : 0;
}
