// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// midi_merge.c — merge three MIDI sources into one valid stream.
//
// Sources: USB-MIDI (unpacked to bytes), DIN jack (uart0), WT header (PIO
// UART). Output: the FPGA link (hal_uart_send).
//
// Merge rules (the parts that make naive byte interleaving WRONG):
//   - messages are emitted atomically — never interleaved mid-message
//   - every emitted message carries an EXPLICIT status byte: sources may use
//     running status, but interleaving breaks running-status continuity on
//     the merged stream, so each source's framer canonicalizes
//   - system realtime bytes (0xF8..0xFF) bypass everything and are sent the
//     moment they arrive (legal at any position per the MIDI spec — they may
//     even land inside another source's message)
//   - SysEx is accumulated per source and emitted atomically when F7 lands;
//     oversize SysEx (> MIDI_SYX_MAX) is dropped whole and counted. This adds
//     latency only to SysEx, which is not timing-critical note data.
//   - complete messages from different sources are emitted round-robin
//
// Single-threaded contract: midi_merge_byte() and midi_merge_poll() are
// called from one loop; realtime bypass can therefore never split an
// in-progress unit emission.
// =============================================================================
#include "midi_merge.h"
#include "rl_hal.h"

// data-byte counts for status bytes (0 = single-byte message)
static uint8_t status_datalen(uint8_t st)
{
    if (st >= 0xF0) {
        switch (st) {
        case 0xF1: case 0xF3: return 1;
        case 0xF2:            return 2;
        default:              return 0;    // F4-F6 (F0/F7 handled separately)
        }
    }
    return ((st & 0xE0) == 0xC0) ? 1 : 2;  // Cx/Dx one data byte, rest two
}

typedef struct {
    // framer
    uint8_t  run;                  // running status (channel messages only)
    uint8_t  st;                   // status of the message being assembled
    uint8_t  data[2];
    uint8_t  got, need;
    // sysex
    uint8_t  in_syx, syx_drop;
    uint16_t syx_len;
    uint8_t  syx[MIDI_SYX_MAX];
    // queue of complete units: [len_lo][len_hi][bytes...]
    uint8_t  q[MIDI_MERGE_QUEUE];
    uint16_t head, tail, used;
    uint32_t dropped;
} midi_src_t;

static midi_src_t srcs[MIDI_MERGE_SOURCES];
static int rr;
static midi_syx_filter_t syx_filter;
static midi_syx_post_t syx_post;
static midi_tap_t tap;
static int tap_origin;           // midi_merge_tap_origin(), while the tap runs
static int injecting;
int midi_merge_tap_origin(void) { return tap_origin; }
// The replay's own queue (midi_merge_inject): drained before any live source,
// so live music cannot overtake it, and outside the USB queue, where it
// would take room from the messages behind it. Tapped as the board's: it is the state
// coming back, not music.
static uint8_t  rq[MIDI_REPLAY_QUEUE];
static uint16_t rq_head, rq_tail, rq_used;
static int discarding;          // persona booting: parse (framing + SysEx
                                // filter stay live) but deliver NOTHING
static uint32_t bytes_in;       // activity counter (midi_merge_bytes_in)
static uint32_t syx_ignored;    // host housekeeping SysEx swallowed (SWD diag)
static midi_sink_t sink;        // NULL = the FPGA link
void midi_merge_set_sink(midi_sink_t fn) { sink = fn; }
static inline void out_byte(uint8_t b) { if (sink) sink(b); else hal_uart_send(b); }

uint32_t midi_merge_bytes_in(void) { return bytes_in; }
uint32_t midi_merge_syx_ignored(void) { return syx_ignored; }

// Host housekeeping SysEx that no persona has a use for and that must not
// pulse the activity LED: macOS CoreMIDI sends a MIDI-CI Discovery inquiry
// (F0 7E <dev> 0D ...) and an empty F0 F7 to every USB-MIDI device it
// enumerates, ~200 ms after the persona comes up on power-on and after
// every BOOTSEL round trip. Swallowed here, ahead of the card-manager filter, for all three sources.
static int syx_housekeeping(const uint8_t *syx, uint16_t len)
{
    if (len <= 2)                                    // F0 F7: nothing inside
        return 1;
    if (len >= 5 && syx[1] == 0x7E && syx[3] == 0x0D) // universal non-RT, MIDI-CI
        return 1;
    return 0;
}

void midi_merge_init(void)
{
    for (int i = 0; i < MIDI_MERGE_SOURCES; i++) {
        midi_src_t *s = &srcs[i];
        s->run = s->st = 0; s->got = s->need = 0;
        s->in_syx = s->syx_drop = 0; s->syx_len = 0;
        s->head = s->tail = s->used = 0;
        s->dropped = 0;
    }
    rr = 0;
    syx_filter = 0;
    syx_post = 0;
    tap = 0;
    rq_head = rq_tail = rq_used = 0;
}

void midi_merge_set_sysex_filter(midi_syx_filter_t fn)
{
    syx_filter = fn;
}

void midi_merge_set_sysex_post(midi_syx_post_t fn)
{
    syx_post = fn;
}

void midi_merge_set_tap(midi_tap_t fn) { tap = fn; }

static void q_push_unit(midi_src_t *s, const uint8_t *b, uint16_t n)
{
    // The tap sees every message, also those of a persona boot: they are
    // dropped, but what the music set up in them (a new song's reset and
    // setup) is still what the replay must carry.
    if (tap) {
        tap_origin = injecting ? MIDI_TAP_BOARD : discarding ? MIDI_TAP_BOOT : MIDI_TAP_LIVE;
        tap(b, n);
    }
    if (discarding)                 // boot discard: parsed, then dropped
        return;                     // without ceremony (plan pt. 4)
    if ((uint32_t)s->used + 2 + n > MIDI_MERGE_QUEUE) {
        s->dropped++;
        return;
    }
    // MIDI activity LED, like the MT-32's MIDI MESSAGE lamp: every message
    // that reaches the persona pulses it — notes, controllers, program
    // changes, pitch bend, SysEx, system common. Real-time bytes (F8..FF)
    // never come through here (sent straight through above), so a
    // sequencer's clock or active sensing does not strobe it; the card-
    // manager SysEx is consumed before this point and does not either.
    // Hooked at the push, not the paced drain, so the pulse timing is the
    // wire's, and one hook covers all three sources and both drain modes.
    hal_midi_activity();
    uint8_t hdr[2] = { (uint8_t)(n & 0xFF), (uint8_t)(n >> 8) };
    for (int i = 0; i < 2; i++) {
        s->q[s->tail] = hdr[i];
        s->tail = (uint16_t)((s->tail + 1) % MIDI_MERGE_QUEUE);
    }
    for (uint16_t i = 0; i < n; i++) {
        s->q[s->tail] = b[i];
        s->tail = (uint16_t)((s->tail + 1) % MIDI_MERGE_QUEUE);
    }
    s->used = (uint16_t)(s->used + 2 + n);
}

void midi_merge_byte(int src, uint8_t b)
{
    midi_src_t *s = &srcs[src];
    bytes_in++;

    if (b >= 0xF8) {                       // realtime: immediate, no state
        if (!discarding)
            out_byte(b);
        return;
    }

    if (s->in_syx) {
        if (b == 0xF7) {
            if (!s->syx_drop && s->syx_len < MIDI_SYX_MAX) {
                s->syx[s->syx_len++] = b;
                if (syx_housekeeping(s->syx, s->syx_len))
                    syx_ignored++;
                else if (!(syx_filter && syx_filter(s->syx, s->syx_len))) {
                    q_push_unit(s, s->syx, s->syx_len);
                    if (syx_post) syx_post(src, s->syx, s->syx_len);
                }
            }
            s->in_syx = 0; s->syx_drop = 0; s->syx_len = 0;
            return;
        }
        if (b < 0x80) {
            if (!s->syx_drop) {
                if (s->syx_len < MIDI_SYX_MAX - 1)
                    s->syx[s->syx_len++] = b;
                else { s->syx_drop = 1; s->dropped++; }
            }
            return;
        }
        // non-realtime status inside sysex: aborted — drop partial, fall through
        s->in_syx = 0; s->syx_drop = 0; s->syx_len = 0;
    }

    if (b == 0xF0) {
        s->in_syx = 1; s->syx_len = 0; s->syx_drop = 0;
        s->syx[s->syx_len++] = b;
        s->got = s->need = 0;
        return;
    }
    if (b == 0xF7)                          // stray end: ignore
        return;

    if (b & 0x80) {                         // status byte
        s->st = b;
        s->need = status_datalen(b);
        s->got = 0;
        if (b < 0xF0)
            s->run = b;                     // channel status arms running status
        else
            s->run = 0;                     // system common cancels it
        if (s->need == 0) {                 // single-byte message (F6 etc.)
            q_push_unit(s, &b, 1);
            s->st = 0;
        }
        return;
    }

    // data byte
    if (s->st == 0) {
        if (s->run == 0)
            return;                         // orphan data: discard
        s->st = s->run;                     // running status resumes
        s->need = status_datalen(s->st);
        s->got = 0;
    }
    s->data[s->got++] = b;
    if (s->got == s->need) {
        uint8_t unit[3] = { s->st, s->data[0], s->data[1] };
        q_push_unit(s, unit, (uint16_t)(1 + s->need));
        s->got = 0;
        s->st = 0;                          // explicit status re-emitted per unit;
                                            // s->run keeps the source's context
    }
}

// Byte pacing toward the FPGA. The uart1 link runs at 4.096 Mbaud but the
// FPGA-side pacing FIFO is 64 bytes deep and drains at one byte per 322 us
// (MIDI_GAP_STATES) into the MCS-96 serial port. Any unit longer than the
// FIFO — a bulk SysEx timbre write is 266 bytes in SQ3's soundtrack — loses
// its tail there (unpaced, mq_drop saturates at 255 on hardware: correct
// notes, wrong instruments). Pacing the DRAIN here to >= the FPGA's own
// drain period keeps that FIFO effectively empty, which is also exactly the
// byte cadence a real MT-32 sees from its DIN jack. 0 = unpaced
// (sim tests and unit tests).
static uint32_t pace_us;
static uint64_t next_send_us;
static struct { int active; int src; uint16_t left; } dr;

void midi_merge_set_pace_us(uint32_t us)
{
    pace_us = us;
}

// Boot discard: while a persona boots, the intake
// keeps being pumped and PARSED — hardware FIFOs never overflow, the host
// never accumulates a backlog, running-status framing stays aligned, and
// the persona-select SysEx filter stays live — but nothing is queued or
// sent. On (1) it also empties anything already queued, so enabling it IS
// the clean cut; the first unit after (0) pairs correctly with its stream.
void midi_merge_set_discard(int on)
{
    discarding = on;
    if (on)
        midi_merge_flush();
}

// Discard everything queued and every parser mid-state, keeping the drop
// counters, the pace setting and the SysEx filter. Called when a persona
// reaches READY: bytes that piled up during its boot must not burst out as
// stale notes the moment the drain unparks (the synth would have discarded
// them anyway had they been delivered live).
void midi_merge_flush(void)
{
    for (int i = 0; i < MIDI_MERGE_SOURCES; i++) {
        midi_src_t *s = &srcs[i];
        s->run = s->st = 0; s->got = s->need = 0;
        s->in_syx = s->syx_drop = 0; s->syx_len = 0;
        s->head = s->tail = s->used = 0;
    }
    rq_head = rq_tail = rq_used = 0;
    dr.active = 0;
}

static uint8_t rq_pop(void)
{
    uint8_t b = rq[rq_head];
    rq_head = (uint16_t)((rq_head + 1) % MIDI_REPLAY_QUEUE);
    rq_used--;
    return b;
}

// emit at most one complete unit (round-robin across sources)
int midi_merge_poll(void)
{
    if (pace_us == 0) {
        if (rq_used) {                 // the replay first
            uint16_t n = rq_pop();
            n |= (uint16_t)(rq_pop() << 8);
            for (uint16_t i = 0; i < n; i++)
                out_byte(rq_pop());
            return 1;
        }
        for (int k = 0; k < MIDI_MERGE_SOURCES; k++) {
            midi_src_t *s = &srcs[(rr + k) % MIDI_MERGE_SOURCES];
            if (s->used == 0)
                continue;
            uint16_t n = s->q[s->head];
            s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
            n |= (uint16_t)(s->q[s->head]) << 8;
            s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
            for (uint16_t i = 0; i < n; i++) {
                out_byte(s->q[s->head]);
                s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
            }
            s->used = (uint16_t)(s->used - 2 - n);
            rr = ((rr + k) % MIDI_MERGE_SOURCES + 1) % MIDI_MERGE_SOURCES;
            return 1;
        }
        return 0;
    }

    // paced: at most one BYTE per pace_us, non-blocking; returns 1 only when
    // a unit completes so callers keep the "unit emitted" convention.
    if (!dr.active && rq_used) {       // the replay first
        uint16_t n = rq_pop();
        n |= (uint16_t)(rq_pop() << 8);
        dr.active = 1;
        dr.src = -1;
        dr.left = n;
    }
    if (!dr.active) {
        for (int k = 0; k < MIDI_MERGE_SOURCES; k++) {
            int i = (rr + k) % MIDI_MERGE_SOURCES;
            midi_src_t *s = &srcs[i];
            if (s->used == 0)
                continue;
            uint16_t n = s->q[s->head];
            s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
            n |= (uint16_t)(s->q[s->head]) << 8;
            s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
            s->used = (uint16_t)(s->used - 2);
            dr.active = 1;
            dr.src = i;
            dr.left = n;
            rr = (i + 1) % MIDI_MERGE_SOURCES;
            break;
        }
        if (!dr.active)
            return 0;
    }
    uint64_t now = hal_time_us();
    if (now < next_send_us)
        return 0;
    if (now > next_send_us + 10000)      // idle resync: bursts start "now",
        next_send_us = now;              // not against an ancient deadline
    if (dr.src < 0)
        out_byte(rq_pop());
    else {
        midi_src_t *s = &srcs[dr.src];
        out_byte(s->q[s->head]);
        s->head = (uint16_t)((s->head + 1) % MIDI_MERGE_QUEUE);
        s->used--;
    }
    next_send_us += pace_us;
    if (--dr.left == 0) {
        dr.active = 0;
        return 1;
    }
    return 0;
}

void midi_merge_inject(int src, const uint8_t *b, uint16_t n)
{
    if (!n) return;
    if (src >= 0 && src < MIDI_MERGE_SOURCES) {     // behind what is queued there
        injecting = 1;
        q_push_unit(&srcs[src], b, n);
        injecting = 0;
        return;
    }
    if (src != MIDI_SRC_REPLAY || (uint32_t)rq_used + 2 + n > MIDI_REPLAY_QUEUE)
        return;
    if (tap) { tap_origin = MIDI_TAP_BOARD; tap(b, n); }
    uint8_t hdr[2] = { (uint8_t)(n & 0xFF), (uint8_t)(n >> 8) };
    for (int i = 0; i < 2 + n; i++) {
        rq[rq_tail] = i < 2 ? hdr[i] : b[i - 2];
        rq_tail = (uint16_t)((rq_tail + 1) % MIDI_REPLAY_QUEUE);
    }
    rq_used = (uint16_t)(rq_used + 2 + n);
}

int midi_merge_room(int src)
{
    return MIDI_MERGE_QUEUE - srcs[src].used >= MIDI_SYX_MAX + 2 + 128;
}

uint32_t midi_merge_dropped(int src)
{
    return srcs[src].dropped;
}
