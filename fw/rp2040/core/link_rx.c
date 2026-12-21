// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// link_rx.c — service-link demux (see link_rx.h).
// =============================================================================
#include <string.h>
#include "link_rx.h"
#include "rl_hal.h"

// CRC-16/CCITT-FALSE (poly 0x1021), table-driven: every byte of the
// ~141 KB/s audio capture stream passes through here on core 0, and the
// bitwise form cost eight shift/xor rounds per byte. The table is a
// compile-time initializer, so there is nothing to build first (the sim's
// fw tests never call link_rx_init). RL_RAMDATA puts it in SRAM next to the
// RAM hot path; a const table would otherwise land in .rodata in XIP flash
// (and the compiler may move a never-written non-const one there too).
static const uint16_t RL_RAMDATA("link_crc") crc_tab[256] = {
    0x0000, 0x1021, 0x2042, 0x3063, 0x4084, 0x50A5, 0x60C6, 0x70E7,
    0x8108, 0x9129, 0xA14A, 0xB16B, 0xC18C, 0xD1AD, 0xE1CE, 0xF1EF,
    0x1231, 0x0210, 0x3273, 0x2252, 0x52B5, 0x4294, 0x72F7, 0x62D6,
    0x9339, 0x8318, 0xB37B, 0xA35A, 0xD3BD, 0xC39C, 0xF3FF, 0xE3DE,
    0x2462, 0x3443, 0x0420, 0x1401, 0x64E6, 0x74C7, 0x44A4, 0x5485,
    0xA56A, 0xB54B, 0x8528, 0x9509, 0xE5EE, 0xF5CF, 0xC5AC, 0xD58D,
    0x3653, 0x2672, 0x1611, 0x0630, 0x76D7, 0x66F6, 0x5695, 0x46B4,
    0xB75B, 0xA77A, 0x9719, 0x8738, 0xF7DF, 0xE7FE, 0xD79D, 0xC7BC,
    0x48C4, 0x58E5, 0x6886, 0x78A7, 0x0840, 0x1861, 0x2802, 0x3823,
    0xC9CC, 0xD9ED, 0xE98E, 0xF9AF, 0x8948, 0x9969, 0xA90A, 0xB92B,
    0x5AF5, 0x4AD4, 0x7AB7, 0x6A96, 0x1A71, 0x0A50, 0x3A33, 0x2A12,
    0xDBFD, 0xCBDC, 0xFBBF, 0xEB9E, 0x9B79, 0x8B58, 0xBB3B, 0xAB1A,
    0x6CA6, 0x7C87, 0x4CE4, 0x5CC5, 0x2C22, 0x3C03, 0x0C60, 0x1C41,
    0xEDAE, 0xFD8F, 0xCDEC, 0xDDCD, 0xAD2A, 0xBD0B, 0x8D68, 0x9D49,
    0x7E97, 0x6EB6, 0x5ED5, 0x4EF4, 0x3E13, 0x2E32, 0x1E51, 0x0E70,
    0xFF9F, 0xEFBE, 0xDFDD, 0xCFFC, 0xBF1B, 0xAF3A, 0x9F59, 0x8F78,
    0x9188, 0x81A9, 0xB1CA, 0xA1EB, 0xD10C, 0xC12D, 0xF14E, 0xE16F,
    0x1080, 0x00A1, 0x30C2, 0x20E3, 0x5004, 0x4025, 0x7046, 0x6067,
    0x83B9, 0x9398, 0xA3FB, 0xB3DA, 0xC33D, 0xD31C, 0xE37F, 0xF35E,
    0x02B1, 0x1290, 0x22F3, 0x32D2, 0x4235, 0x5214, 0x6277, 0x7256,
    0xB5EA, 0xA5CB, 0x95A8, 0x8589, 0xF56E, 0xE54F, 0xD52C, 0xC50D,
    0x34E2, 0x24C3, 0x14A0, 0x0481, 0x7466, 0x6447, 0x5424, 0x4405,
    0xA7DB, 0xB7FA, 0x8799, 0x97B8, 0xE75F, 0xF77E, 0xC71D, 0xD73C,
    0x26D3, 0x36F2, 0x0691, 0x16B0, 0x6657, 0x7676, 0x4615, 0x5634,
    0xD94C, 0xC96D, 0xF90E, 0xE92F, 0x99C8, 0x89E9, 0xB98A, 0xA9AB,
    0x5844, 0x4865, 0x7806, 0x6827, 0x18C0, 0x08E1, 0x3882, 0x28A3,
    0xCB7D, 0xDB5C, 0xEB3F, 0xFB1E, 0x8BF9, 0x9BD8, 0xABBB, 0xBB9A,
    0x4A75, 0x5A54, 0x6A37, 0x7A16, 0x0AF1, 0x1AD0, 0x2AB3, 0x3A92,
    0xFD2E, 0xED0F, 0xDD6C, 0xCD4D, 0xBDAA, 0xAD8B, 0x9DE8, 0x8DC9,
    0x7C26, 0x6C07, 0x5C64, 0x4C45, 0x3CA2, 0x2C83, 0x1CE0, 0x0CC1,
    0xEF1F, 0xFF3E, 0xCF5D, 0xDF7C, 0xAF9B, 0xBFBA, 0x8FD9, 0x9FF8,
    0x6E17, 0x7E36, 0x4E55, 0x5E74, 0x2E93, 0x3EB2, 0x0ED1, 0x1EF0
};

uint16_t RL_RAMFUNC(link_crc16)(uint16_t crc, uint8_t b)
{
    return (uint16_t)((crc << 8) ^ crc_tab[(uint8_t)((crc >> 8) ^ b)]);
}

enum { ST_HUNT, ST_COLLECT };

static struct {
    int      st;
    uint8_t  buf[LINK_AUDIO_LEN];      // the largest unit
    unsigned n, len;
    link_rx_sink_t sink, ram_sink;
    // validated telemetry bytes waiting for the consumer
    uint8_t  tq[256];
    uint8_t  tq_w, tq_r;
    // rescan set: bytes to re-feed after a unit fails validation. A failed
    // unit is always a suffix of what was fed, so this never exceeds one
    // unit's worth; sized for the worst nesting anyway.
    uint8_t  rs[2 * LINK_AUDIO_LEN];
    unsigned rs_i, rs_n;
    link_rx_stats_t stats;
    int      disp_only;                // link_rx_flush_audio: only 0xA9 to the sink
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
void link_rx_set_ram_sink(link_rx_sink_t sink) { L.ram_sink = sink; }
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
    case 0xAA: return LINK_RAM_LEN;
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
    if (L.buf[0] == 0xAA) { if (L.ram_sink) L.ram_sink(L.buf, L.len); }
    else if (L.sink && (!L.disp_only || L.buf[0] == 0xA9)) L.sink(L.buf, L.len);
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
// call, which capped the drain at 2 packets per main-loop pass. With the
// UAC2 converter running inside the feed (and the vendor capture interface
// on), passes slowed to ~2.7 ms and the drain to ~750 packets/s, below the
// stream's 1000 (32 kHz personas) / 1034 (sc55mk2) / 1500 (gs2k)
// packets/s: the ring lapped, stretches of the stream were lost without a
// CRC error, and the UAC2 ring ran short. That byte cap dated from when the
// UAC2 endpoint was re-armed from this loop; TinyUSB now runs on core 1, so
// a longer pass costs the iso endpoint nothing.
//
// One call runs until the ring is empty or LINK_SERVICE_BUDGET_US has
// passed; the clock is read once per packet's worth of bytes, so a call can
// overrun the budget by up to one packet's processing. In steady state a
// call finds about one packet and returns well inside the budget. While a
// backlog drains (after a persona switch or a stall), calls run the full
// budget, so the paced MIDI drain (midi_merge_poll, one byte per call, 325 us
// apart) gets a byte only about every 600 us instead of every 325 us; its
// queue holds the difference, and the pacing deadline catches up once the
// backlog is gone. A larger backlog spreads over more passes: the 32 KB ring
// holds ~230 ms of the sc55mk2 stream.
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

// Bounded by the ring: the CPU checks bytes faster than the link delivers
// them, and one ring's worth (32 KB) is all that can be waiting.
void link_rx_flush_audio(void)
{
    int r;
    L.disp_only = 1;
    for (int n = 0; n < 40000 && (r = hal_uart_recv(0)) >= 0; n++) link_rx_feed((uint8_t)r);
    L.disp_only = 0;
    link_rx_flush();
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
