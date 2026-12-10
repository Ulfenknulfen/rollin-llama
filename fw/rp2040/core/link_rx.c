// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// link_rx.c — service-link demux (see link_rx.h).
// =============================================================================
#include <string.h>
#include "link_rx.h"
#include "rl_hal.h"

// CRC-16/CCITT-FALSE, table-driven: every byte of the ~141 KB/s audio
// capture stream passes through here on core 0, and the bitwise form cost
// eight shift/xor rounds per byte. The table is built on first use and lives
// in RAM (not XIP), like the rest of this hot path.
static uint16_t crc_tab[256];
static int crc_tab_ok;

static void crc_tab_init(void)
{
    for (int b = 0; b < 256; b++) {
        uint16_t c = (uint16_t)(b << 8);
        for (int i = 0; i < 8; i++)
            c = (c & 0x8000) ? (uint16_t)((c << 1) ^ 0x1021) : (uint16_t)(c << 1);
        crc_tab[b] = c;
    }
    crc_tab_ok = 1;
}

uint16_t RL_RAMFUNC(link_crc16)(uint16_t crc, uint8_t b)
{
    if (!crc_tab_ok) crc_tab_init();
    return (uint16_t)((crc << 8) ^ crc_tab[(uint8_t)((crc >> 8) ^ b)]);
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
    if (!crc_tab_ok) crc_tab_init();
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
static int RL_RAMFUNC(unit_done)(void)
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
    for (unsigned i = 0; i < L.len - 2; i++)
        c = (uint16_t)((c << 8) ^ crc_tab[(uint8_t)((c >> 8) ^ L.buf[i])]);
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

static void RL_RAMFUNC(step)(uint8_t b)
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

void RL_RAMFUNC(link_rx_feed)(uint8_t b)
{
    L.rs_i = L.rs_n = 0;
    step(b);
    while (L.rs_i < L.rs_n) step(L.rs[L.rs_i++]);
}

// Main-loop service: drain the raw bytes the HAL holds right now through
// the demux (non-blocking). The DMA ring is lapped — a ring's worth of
// stream silently lost — if the loop consumes slower than the link
// delivers, so this must run every pass and must keep up on average.
//
// Bounded by TIME, not by bytes. It used to stop after ~2 audio packets per
// call, which capped the drain at 2 packets per main-loop pass: with the
// UAC2 converter running inside the feed, passes slowed to ~2.7 ms and the
// drain to ~750 packets/s, below the stream's 1000 (32 kHz personas) /
// 1034 (sc55mk2) / 1500 (gs2k) packets/s. The ring lapped about once a
// second, and the lost stretches reached USB audio as one empty 1 ms packet
// every 20 ms or so (the vendor capture endpoint, fed from the same drain,
// would lose the same stretches while UAC2 streams). That byte cap dated from when the UAC2 endpoint was re-armed
// from this loop; TinyUSB now runs on core 1, so a longer pass costs the
// iso endpoint nothing. The time bound keeps one pass short enough for the
// paced MIDI drain (midi_merge, 325 us/byte) while letting a backlog drain
// as fast as core 0 can take it. The clock is read once per packet's worth.
#define LINK_SERVICE_BUDGET_US 600
void RL_RAMFUNC(link_rx_service)(void)
{
    uint64_t t0 = hal_time_us();
    for (;;) {
        for (int n = 0; n < LINK_AUDIO_LEN; n++) {
            int r = hal_uart_recv(0);
            if (r < 0) return;
            link_rx_feed((uint8_t)r);
        }
        if (hal_time_us() - t0 >= LINK_SERVICE_BUDGET_US) return;
    }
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
