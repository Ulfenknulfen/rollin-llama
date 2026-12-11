// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// usb_audio.c — UAC2 stereo input fed from the capture packets.
//
// Entities (ids fixed here and in usb_descriptors.c): input terminal 1
// (the card), output terminal 3 (USB streaming), clock source 4. The clock
// reports a fixed RS_OUT_RATE (48000), host-readable only; core/resample.c
// converts each persona's own rate (32000, or 33103.45 for the mk2), so a
// persona switch never changes what the host sees.
//
// Delivery: frames go into a ring; the iso endpoint is loaded once per USB
// frame (tud_audio_tx_done_pre_load_cb) with a PACED count — the nominal
// 48 frames per millisecond, trimmed by one frame while the ring sits above/below its
// target level. Zeros go out only when the ring is empty, and late frames
// are never delivered on top of them, so the host sees a steady rate with
// the ring absorbing main-loop jitter. (Writing frames straight into the
// class FIFO and letting the endpoint send "whatever is there" made packet
// sizes swing 0..49 per USB frame and the host's rate estimate wobble —
// audible as pitch wander; a time-based silence fill made it worse by
// delivering zeros AND the late real frames.)
#include <string.h>
#include "tusb.h"
#include "hardware/structs/usb.h"
#include "hardware/regs/usb.h"
#include "usb_audio.h"
#include "../core/resample.h"
#include "../core/rl_hal.h"
#include "../core/link_rx.h"
#include "../core/telemetry.h"

#define ENT_IN_TERM 1
#define ENT_CLOCK   4
#define RL_USB_AUDIO_EPNUM 3            // usb_descriptors.c EPNUM_AUDIO_IN = 0x83

extern uint8_t rl_usb_audio_itf;         // AC interface number (usb_descriptors.c)


volatile uint32_t usb_audio_overrun, usb_audio_pkts;
volatile uint8_t  usb_audio_streaming;
static rs_t       rs;                    // persona rate -> 48 kHz (fixed mode)
static uint32_t   in_rate_x100 = 3200000;
static const uint32_t cur_rate = RS_OUT_RATE;

// diag: control traffic seen (SWD)
volatile uint32_t usb_audio_itf_cnt, usb_audio_close_cnt, usb_audio_get_cnt,
                  usb_audio_set_itf_req, usb_audio_set_ep_req;
volatile uint8_t  usb_audio_last_alt, usb_audio_last_get_cs, usb_audio_last_get_ent;

// ---- delivery ring ----------------------------------------------------------
#define RING_FRAMES 4096                 // 85 ms at 48 kHz (power of 2)
#define RING_TARGET (RS_OUT_RATE / 125)  // 8 ms: latency floor vs jitter margin
#define RING_HYST   (RS_OUT_RATE / 250)  // +-4 ms before a +-1 frame trim kicks in
static int16_t  ring[RING_FRAMES][2];
static volatile uint32_t ring_w, ring_r;  // frame indices, free-running (w: core 0, r: core 1)
#define RING_LEVEL() ((uint32_t)(ring_w - ring_r))
static uint32_t nominal_q16;             // frames per USB frame, Q16
static uint32_t frac_acc;                // fractional accumulator, Q16
// diag (SWD): USB frames sent as zeros (ring empty); ring high-water mark;
// worst and count > 1.5 ms of gaps between endpoint loads (missed USB
// frames = main loop stalled)
volatile uint32_t usb_audio_padded, usb_audio_ring_max;
volatile uint32_t usb_audio_load_gap_max, usb_audio_load_gaps, usb_audio_loads;
// host-vs-device: USB frame-number delta between loads (max), loads that
// found the previous packet still armed (host never collected it), and the
// longest time the endpoint stayed armed as seen by usb_audio_watch()
volatile uint32_t usb_audio_sof_delta_max, usb_audio_still_armed, usb_audio_armed_max_us, usb_audio_armed_gt2ms;
volatile uint32_t usb_audio_missed_frames, usb_audio_missed_events;   // USB frames with no packet loaded (reload late)
volatile uint32_t usb_audio_sent_bytes, usb_audio_sent_pkts, usb_audio_short_writes, usb_audio_want_bytes, usb_audio_pid_fixed;

// what the class driver actually loaded into the endpoint — and a PID fix:
// full-speed isochronous packets must carry DATA0, but the RP2040 port
// toggles DATA0/DATA1 on every buffer for every endpoint type. The buffer
// was just armed by usbd_edpt_xfer (called between pre-load and here); the
// IN token that consumes it is up to a millisecond away, so clearing the
// DATA1 bit now is safe.
bool tud_audio_tx_done_post_load_cb(uint8_t rhport, uint16_t n, uint8_t func_id, uint8_t ep_in, uint8_t alt)
{
    (void)rhport; (void)func_id; (void)ep_in; (void)alt;
    usb_audio_sent_pkts++; usb_audio_sent_bytes += n;
    uint32_t bc = usb_dpram->ep_buf_ctrl[RL_USB_AUDIO_EPNUM].in;
    if (bc & USB_BUF_CTRL_DATA1_PID) { usb_dpram->ep_buf_ctrl[RL_USB_AUDIO_EPNUM].in = bc & ~USB_BUF_CTRL_DATA1_PID; usb_audio_pid_fixed++; }
    return true;
}

static void RL_RAMFUNC(ring_push)(const int16_t *fr, int n)
{
    for (int i = 0; i < n; i++) {
        if (RING_LEVEL() >= RING_FRAMES) { usb_audio_overrun++; return; }
        ring[ring_w & (RING_FRAMES - 1)][0] = fr[2 * i];
        ring[ring_w & (RING_FRAMES - 1)][1] = fr[2 * i + 1];
        __dmb();
        ring_w = ring_w + 1;
    }
    if (RING_LEVEL() > usb_audio_ring_max) usb_audio_ring_max = RING_LEVEL();
}

static volatile int feed_paused;          // persona boot in progress (core 0)
static volatile int ring_flush_req;       // core 0 asks core 1 to drop the ring

void usb_audio_pause(int paused)
{
    if (paused) { feed_paused = 1; return; }
    ring_flush_req = 1;                   // consumer catches up to the producer
    feed_paused = 0;
}

void RL_RAMFUNC(usb_audio_feed)(const uint8_t *pkt, unsigned len)
{
    if (len != 137 || pkt[0] != 0xA6 || !usb_audio_streaming || feed_paused) return;
    // 32 frames of {l lo, l hi, r lo, r hi} — already the UAC2 wire format
    int16_t in[64];
    memcpy(in, pkt + 7, 128);                // packet bytes are unaligned
    int16_t out[2 * 52];                     // 32 in -> at most 49 out (x1.5 max)
    int n = rs_push(&rs, in, 32, out, 52);
    ring_push(out, n);
    usb_audio_pkts++;
}

// One USB frame's worth, paced. Called by the class driver before each iso
// IN load — on core 1 (tud_task); the feed runs on core 0. SPSC ring.
bool tud_audio_tx_done_pre_load_cb(uint8_t rhport, uint8_t func_id, uint8_t ep_in, uint8_t alt)
{
    (void)rhport; (void)func_id; (void)ep_in; (void)alt;
    static uint64_t last_us;
    static uint32_t last_sof;
    uint64_t now = hal_time_us();
    uint32_t sof = usb_hw->sof_rd & 0x7FF;
    if (last_us) {
        uint32_t gap = (uint32_t)(now - last_us);
        if (gap > usb_audio_load_gap_max) usb_audio_load_gap_max = gap;
        if (gap > 1500) usb_audio_load_gaps++;
        uint32_t d = (sof - last_sof) & 0x7FF;
        if (d > usb_audio_sof_delta_max) usb_audio_sof_delta_max = d;
        if (d >= 2 && d < 64) { usb_audio_missed_frames += d - 1; usb_audio_missed_events++; }
    }
    if (usb_dpram->ep_buf_ctrl[RL_USB_AUDIO_EPNUM].in & USB_BUF_CTRL_AVAIL) usb_audio_still_armed++;
    last_us = now; last_sof = sof;
    usb_audio_loads++;

    if (ring_flush_req) { ring_flush_req = 0; ring_r = ring_w; }
    frac_acc += nominal_q16;
    int n = (int)(frac_acc >> 16);
    frac_acc &= 0xFFFF;
    uint32_t level = RING_LEVEL();
    if (level > RING_TARGET + RING_HYST) n += 1;
    else if (level && level < RING_TARGET - RING_HYST) n -= 1;
    if (n > (int)(RS_OUT_RATE / 1000 + 1)) n = (int)(RS_OUT_RATE / 1000 + 1);

    static int16_t buf[2 * (RS_OUT_RATE / 1000 + 1)];
    int have = (int)(level < (uint32_t)n ? level : (uint32_t)n);
    for (int i = 0; i < have; i++) {
        buf[2 * i]     = ring[(ring_r + i) & (RING_FRAMES - 1)][0];
        buf[2 * i + 1] = ring[(ring_r + i) & (RING_FRAMES - 1)][1];
    }
    for (int i = have; i < n; i++) buf[2 * i] = buf[2 * i + 1] = 0;
    if (have == 0) usb_audio_padded++;
// RL_UAC2_TEST_STATS extends the counter build, so it brings it along.
#if defined(RL_UAC2_TEST_STATS) && !defined(RL_UAC2_TEST_COUNTER)
#define RL_UAC2_TEST_COUNTER
#endif
#ifdef RL_UAC2_TEST_COUNTER
    // diagnostic build: L = running sample counter, R = (packet << 8 | index),
    // so a host recording shows exactly which samples a consumer dropped
    // (how ffmpeg's AVFoundation input was caught losing 512-frame buffers
    // while sox received every frame).
    // RL_UAC2_TEST_STATS additionally sets bit 7 of the index on frames the
    // ring could not supply (zero-padded), and replaces L of the first frames
    // of each packet with the delivery state at this load: [0] ring level,
    // [1] feed packets, [2] link CRC errors, [3] link junk bytes, [4] ring
    // overruns, [5] missed USB frames, [6] main-loop passes > 1 ms apart,
    // [7] worst main-loop period in us since the last persona switch,
    // saturated at 0xFFFF (main.c resets the maximum in boot_current);
    // the others are the low 16 bits of their counters. And from the last
    // FPGA telemetry frame (gs2k layout, fmt 0x60/0x61; other personas:
    // whatever those bytes hold): [8] engine starvations, [9] fetch
    // starvations, [10] PSRAM bursts, [11] peak active slots, [12] telemetry
    // frames seen. telem_last is read here on core 1 while core 0 may be
    // copying a new frame into it, unsynchronized: a read can mix bytes of two
    // frames. Good enough for a diagnostic build; don't reuse this as is.
    { static uint16_t seq, pkt;
      for (int i = 0; i < n; i++) {
          buf[2*i] = (int16_t)seq++;
          buf[2*i+1] = (int16_t)((pkt << 8) | i
#ifdef RL_UAC2_TEST_STATS
                       | (i >= have ? 0x80 : 0)
#endif
                       );
      }
#ifdef RL_UAC2_TEST_STATS
      { extern volatile uint32_t loop_hist[4];
        extern telemetry_t telem_last; extern volatile uint32_t telem_frames;
        const link_rx_stats_t *ls = link_rx_stats();
        const uint8_t *tp = TELEMETRY_PAYLOAD(&telem_last);
        uint32_t st[13] = { level, usb_audio_pkts, ls->bad_crc, ls->junk,
                            usb_audio_overrun, usb_audio_missed_frames,
                            loop_hist[0], loop_hist[3] > 0xFFFF ? 0xFFFF : loop_hist[3],
                            (uint32_t)tp[25] | ((uint32_t)tp[26] << 8),
                            (uint32_t)tp[17] | ((uint32_t)tp[18] << 8),
                            (uint32_t)tp[19] | ((uint32_t)tp[20] << 8),
                            tp[27], telem_frames };
        for (int i = 0; i < 13 && i < n; i++) buf[2*i] = (int16_t)st[i]; }
#endif
      pkt++; }
#endif
    // The class FIFO holds two packets: if a USB frame was missed the previous
    // packet is still queued and only part of this one fits — advance the ring
    // by what was accepted (frames stay whole: every size is a multiple of 4).
    uint16_t acc = tud_audio_write(buf, (uint16_t)(n * 4));
    usb_audio_want_bytes += (uint32_t)(n * 4);
    if (acc != n * 4) usb_audio_short_writes++;
    int acc_fr = acc / 4;
    ring_r += (uint32_t)(acc_fr < have ? acc_fr : have);
    return true;
}

// Main-loop probe: how long the iso IN buffer stays armed (loaded, not yet
// collected by the host). Long armed periods with the loop running = the
// host is not polling; short = device-side.
void usb_audio_watch(void)
{
    static uint64_t armed_since;
    if (!usb_audio_streaming) { armed_since = 0; return; }
    uint64_t now = hal_time_us();
    if (usb_dpram->ep_buf_ctrl[RL_USB_AUDIO_EPNUM].in & USB_BUF_CTRL_AVAIL) {
        if (!armed_since) armed_since = now;
        else {
            uint32_t a = (uint32_t)(now - armed_since);
            if (a > usb_audio_armed_max_us) usb_audio_armed_max_us = a;
        }
    } else {
        if (armed_since && now - armed_since > 2000) usb_audio_armed_gt2ms++;
        armed_since = 0;
    }
}

// Persona rate: re-seed the converter. The host keeps seeing 48000.
void usb_audio_set_rate(uint32_t hz)
{
    in_rate_x100 = hz == 33103 ? 3310345u : hz * 100u;
    rs_init(&rs, in_rate_x100);
    nominal_q16 = (uint32_t)(((uint64_t)RS_OUT_RATE << 16) / 1000u);   // per USB frame
}

// Core-1 service hook (nothing deferred at present).
void usb_audio_core1_poll(void) {}

bool tud_audio_set_req_itf_cb(uint8_t rhport, tusb_control_request_t const *req, uint8_t *buf)
{ (void)rhport; (void)req; (void)buf; usb_audio_set_itf_req++; return false; }
bool tud_audio_set_req_ep_cb(uint8_t rhport, tusb_control_request_t const *req, uint8_t *buf)
{ (void)rhport; (void)req; (void)buf; usb_audio_set_ep_req++; return false; }

// ---- class callbacks --------------------------------------------------------
bool tud_audio_set_itf_cb(uint8_t rhport, tusb_control_request_t const *req)
{
    (void)rhport;
    usb_audio_streaming = tu_u16_low(req->wValue) != 0;
    if (usb_audio_streaming) { ring_r = ring_w; frac_acc = 0; }   // start from "now"; core 0 owns ring_w/rs
    usb_audio_last_alt = tu_u16_low(req->wValue);
    usb_audio_itf_cnt++;
    return true;
}

// Host stopped streaming (AS alt 0). The RP2040 port never closes an iso
// endpoint, so the last IN buffer we loaded — which the host will not
// collect any more — stays armed in DPRAM (AVAIL set). The next stream
// start then panics inside the port ("ep 83 was already available") and
// the whole firmware is gone. Disarm it here: no host is polling this
// endpoint between alt 0 and the next alt 1.
bool tud_audio_set_itf_close_EP_cb(uint8_t rhport, tusb_control_request_t const *req)
{
    (void)rhport; (void)req;
    usb_dpram->ep_buf_ctrl[RL_USB_AUDIO_EPNUM].in = 0;
    usb_audio_streaming = 0;
    usb_audio_close_cnt++;
    return true;
}

bool tud_audio_get_req_entity_cb(uint8_t rhport, tusb_control_request_t const *req)
{
    uint8_t cs = tu_u16_high(req->wValue);
    uint8_t ent = tu_u16_high(req->wIndex);
    usb_audio_get_cnt++; usb_audio_last_get_cs = cs; usb_audio_last_get_ent = ent;
    if (ent == ENT_CLOCK) {
        if (cs == AUDIO_CS_CTRL_SAM_FREQ) {
            if (req->bRequest == AUDIO_CS_REQ_CUR)
                return tud_control_xfer(rhport, req, (void *)&cur_rate, sizeof cur_rate);
            if (req->bRequest == AUDIO_CS_REQ_RANGE) {
                audio_control_range_4_n_t(1) r = { .wNumSubRanges = tu_htole16(1) };
                r.subrange[0].bMin = (int32_t)RS_OUT_RATE;
                r.subrange[0].bMax = (int32_t)RS_OUT_RATE;
                r.subrange[0].bRes = 0;
                return tud_audio_buffer_and_schedule_control_xfer(rhport, req, &r, sizeof r);
            }
            return false;
        }
        if (cs == AUDIO_CS_CTRL_CLK_VALID) {
            static uint8_t valid = 1;
            return tud_control_xfer(rhport, req, &valid, 1);
        }
        return false;
    }
    if (ent == ENT_IN_TERM && cs == AUDIO_TE_CTRL_CONNECTOR) {
        audio_desc_channel_cluster_t c = {
            .bNrChannels = 2,
            .bmChannelConfig = AUDIO_CHANNEL_CONFIG_FRONT_LEFT | AUDIO_CHANNEL_CONFIG_FRONT_RIGHT,
            .iChannelNames = 0,
        };
        return tud_audio_buffer_and_schedule_control_xfer(rhport, req, &c, sizeof c);
    }
    return false;
}

// The clock is read-only and there is no feature unit: nothing is settable.
// Diagnostics: what a host tries to set anyway (SWD).
volatile uint32_t usb_audio_set_req_cnt, usb_audio_set_req_val;
volatile uint8_t  usb_audio_set_req_ent, usb_audio_set_req_cs;
bool tud_audio_set_req_entity_cb(uint8_t rhport, tusb_control_request_t const *req, uint8_t *buf)
{
    (void)rhport;
    usb_audio_set_req_cnt++;
    usb_audio_set_req_ent = tu_u16_high(req->wIndex);
    usb_audio_set_req_cs  = tu_u16_high(req->wValue);
    usb_audio_set_req_val = req->wLength >= 4 ? ((audio_control_cur_4_t *)buf)->bCur : 0;
    return false;
}
