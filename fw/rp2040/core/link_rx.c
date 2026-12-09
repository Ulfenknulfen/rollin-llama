// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// link_rx.c — service-link demux (see link_rx.h).
// =============================================================================
#include <string.h>
#include "link_rx.h"
#include "rl_hal.h"

uint16_t link_crc16(uint16_t crc, uint8_t b)
{
    crc ^= (uint16_t)b << 8;
    for (int i = 0; i < 8; i++)
        crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ 0x1021) : (uint16_t)(crc << 1);
    return crc;
}

enum { ST_HUNT, ST_COLLECT };

static struct {
    int      st;
    uint8_t  buf[LINK_AUDIO_LEN];      // the largest unit
    unsigned n, len;
    link_rx_sink_t sink;
    // validated telemetry bytes waiting for the consumer
    uint8_t  tq[256];
    uint8_t  tq_w, tq_r;
    // rescan set: bytes to re-feed after a unit fails validation. A failed
    // unit is always a suffix of what was fed, so this never exceeds one
    // unit's worth; sized for the worst nesting anyway.
    uint8_t  rs[2 * LINK_AUDIO_LEN];
    unsigned rs_i, rs_n;
    link_rx_stats_t stats;
    uint32_t audio_pkts, audio_nz_pkts;   // CRC-good audio packets / with non-zero samples
} L;

void link_rx_init(void)
{
    L.st = ST_HUNT; L.n = 0; L.len = 0;
    L.tq_w = L.tq_r = 0;
    L.rs_i = L.rs_n = 0;
    L.stats = (link_rx_stats_t){0};
}

void link_rx_set_sink(link_rx_sink_t sink) { L.sink = sink; }
const link_rx_stats_t *link_rx_stats(void) { return &L.stats; }

static void tq_push(uint8_t b)
{
    uint8_t nw = (uint8_t)(L.tq_w + 1);
    if (nw == L.tq_r) return;          // consumer asleep: drop (frames repeat)
    L.tq[L.tq_w] = b; L.tq_w = nw;
}

int link_rx_get(void)
{
    if (L.tq_r == L.tq_w) return -1;
    return L.tq[L.tq_r++];
}

static unsigned unit_len(uint8_t sync)
{
    switch (sync) {
    case 0xA5: return LINK_TELEM_LEN;
    case 0xA6: return LINK_AUDIO_LEN;
    case 0xA7: return LINK_CKPT_LEN;
    case 0xA9: return LINK_DISP_LEN;
    default:   return 0;
    }
}

// A complete unit sits in L.buf: validate and deliver. Returns 0 when the
// unit is bad — a false sync inside junk, or a corrupted unit — and the
// bytes after its first must be rescanned.
static int unit_done(void)
{
    if (L.buf[0] == 0xA5) {
        uint8_t sum = 0;
        for (unsigned i = 0; i < LINK_TELEM_LEN; i++) sum += L.buf[i];
        if (sum != 0) { L.stats.bad_sum++; return 0; }
        for (unsigned i = 0; i < LINK_TELEM_LEN; i++) tq_push(L.buf[i]);
        L.stats.telem_frames++;
        return 1;
    }
    uint16_t c = 0xFFFF;
    for (unsigned i = 0; i < L.len - 2; i++) c = link_crc16(c, L.buf[i]);
    if (c != (uint16_t)(L.buf[L.len - 2] | (L.buf[L.len - 1] << 8))) {
        L.stats.bad_crc++;
        return 0;
    }
    if (L.buf[0] == 0xA6) {
        // DAC-truth audio activity: this packet IS what the DAC will play,
        // so "any non-zero sample" here is audibility, ~1 ms after the fact.
        L.audio_pkts++;
        for (unsigned i = 7; i < 7 + 128; i++)
            if (L.buf[i]) { L.audio_nz_pkts++; break; }
    }
    if (L.sink) L.sink(L.buf, L.len);
    L.stats.packets++;
    return 1;
}

void link_rx_audio_pkts(uint32_t *all, uint32_t *nz)
{
    if (all) *all = L.audio_pkts;
    if (nz)  *nz  = L.audio_nz_pkts;
}

// Prepend the failed unit's bytes [1..len-1] to whatever rescan bytes are
// still pending, so scanning resumes from the byte after the false sync.
static void rescan_push(void)
{
    unsigned head = L.len - 1, tail = L.rs_n - L.rs_i;
    memmove(L.rs + head, L.rs + L.rs_i, tail);
    memcpy(L.rs, L.buf + 1, head);
    L.rs_i = 0; L.rs_n = head + tail;
}

static void step(uint8_t b)
{
    if (L.st == ST_HUNT) {
        unsigned len = unit_len(b);
        if (len == 0) { L.stats.junk++; return; }
        L.buf[0] = b; L.n = 1; L.len = len; L.st = ST_COLLECT;
        return;
    }
    L.buf[L.n++] = b;
    if (L.n == L.len) {
        L.st = ST_HUNT;
        if (!unit_done()) rescan_push();
    }
}

void link_rx_feed(uint8_t b)
{
    L.rs_i = L.rs_n = 0;
    step(b);
    while (L.rs_i < L.rs_n) step(L.rs[L.rs_i++]);
}

// Main-loop service: drain every raw byte the HAL holds right now through
// the demux (non-blocking). The DMA ring is lapped — a ring's worth of
// stream silently lost — if the loop consumes slower than the link
// delivers, so this must run every pass and must not be rate-limited.
// Bounded per call (~2 audio packets of raw bytes) so one pass of the main
// loop never runs longer than a USB frame: the UAC2 iso endpoint is
// re-armed only from that loop, and a late re-arm is an empty USB frame.
// The ring holds 32 KB, so a backlog just spreads over more passes.
void link_rx_service(void)
{
    int r, n = 0;
    while (n++ < 2 * LINK_AUDIO_LEN && (r = hal_uart_recv(0)) >= 0)
        link_rx_feed((uint8_t)r);
}

// Discard everything received so far — the demux queue and the raw bytes
// behind it — so the next telemetry frame to complete was built after this
// point. The "skip stale frames" primitive for the boot sequencer.
void link_rx_flush(void)
{
    while (hal_uart_recv(0) >= 0)
        ;
    L.st = ST_HUNT; L.n = 0;
    L.rs_i = L.rs_n = 0;
    L.tq_r = L.tq_w = 0;
}

// Blocking telemetry read for the boot/supervision loops: pulls raw link
// bytes through the demux until a telemetry byte is available or timeout.
// Bounded two ways: wall time, and a raw-byte budget (the link cannot
// deliver more than one byte per ~2.4 us at 4.096 Mbaud), so a link that
// streams audio forever without telemetry still returns -1 — and so a HAL
// whose clock is coarse (the sim's is ms-granular) cannot stretch the wait.
int link_recv(uint32_t timeout_us)
{
    int b = link_rx_get();
    if (b >= 0) return b;
    uint64_t t0 = hal_time_us();
    uint32_t budget = timeout_us / 2 + 8;
    for (;;) {
        uint64_t el = hal_time_us() - t0;
        uint32_t left = (el >= timeout_us) ? 0 : (uint32_t)(timeout_us - el);
        int r = hal_uart_recv(left);
        if (r < 0) return -1;
        link_rx_feed((uint8_t)r);
        b = link_rx_get();
        if (b >= 0) return b;
        if (left == 0 || --budget == 0) return -1;
    }
}
