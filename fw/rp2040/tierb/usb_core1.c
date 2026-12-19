// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// usb_core1.c — see usb_core1.h.
#include <string.h>
#include "pico/multicore.h"
#include "tusb.h"
#include "usb_core1.h"
#include "usb_audio.h"
#include "../core/midi_pump.h"
#include "../core/rl_hal.h"

// ---- rings (SPSC; indices free-running, masks power of 2) -------------------
// Cortex-M0+ is in-order and these are single-writer per index, so a
// volatile index published after the payload is enough; __dmb() keeps the
// compiler honest about ordering across the two cores.
#define VND_SLOTS 64                     // ~60 ms of audio packets
#define VND_LEN   140
static uint8_t  vnd_buf[VND_SLOTS][VND_LEN];
static uint8_t  vnd_len[VND_SLOTS];
static volatile uint32_t vnd_w, vnd_r;

#define MIDI_RING 512
static uint8_t  midi_buf[MIDI_RING];
static volatile uint32_t midi_w, midi_r;

#define REPLY_RING 256                   // host-bound replies, whole messages only
static uint8_t  reply_buf[REPLY_RING];
static volatile uint32_t reply_w, reply_r;

static volatile int core1_up;
volatile uint32_t usb_core1_loops, usb_core1_loop_max_us;
volatile uint32_t usb_midi_reply_sent, usb_midi_reply_dropped;   // diagnostics (SWD)

int usb_vendor_push(const uint8_t *pkt, unsigned len)
{
    if (len > VND_LEN) return -1;
    if (vnd_w - vnd_r >= VND_SLOTS) return -1;
    uint32_t i = vnd_w & (VND_SLOTS - 1);
    memcpy(vnd_buf[i], pkt, len);
    vnd_len[i] = (uint8_t)len;
    __dmb();
    vnd_w = vnd_w + 1;
    return 0;
}

int usb_midi_pop(void)
{
    if (midi_r == midi_w) return -1;
    uint8_t b = midi_buf[midi_r & (MIDI_RING - 1)];
    __dmb();
    midi_r = midi_r + 1;
    return b;
}

int usb_midi_reply_push(const uint8_t *msg, unsigned n)
{
    if (n == 0 || n > REPLY_RING) return -1;
    if (REPLY_RING - (reply_w - reply_r) < n) return -1;    // never split a message
    for (unsigned k = 0; k < n; k++)
        reply_buf[(reply_w + k) & (REPLY_RING - 1)] = msg[k];
    __dmb();
    reply_w = reply_w + n;
    return 0;
}

int usb_core1_up(void) { return core1_up; }

static void core1_main(void)
{
    multicore_lockout_victim_init();     // core 0 parks us for flash writes
    tusb_init();
    core1_up = 1;
    for (;;) {
        uint64_t t0 = hal_time_us();
        tud_task();
        // vendor capture: hand queued packets to the class FIFO; a full FIFO
        // leaves the packet in the ring for the next pass (never split)
        while (vnd_r != vnd_w) {
            uint32_t i = vnd_r & (VND_SLOTS - 1);
            unsigned len = vnd_len[i];
            if (!tud_vendor_mounted()) { vnd_r = vnd_r + 1; continue; }   // nobody listening: discard
            if (tud_vendor_write_available() < len) break;
            tud_vendor_write(vnd_buf[i], len);
            tud_vendor_write_flush();
            __dmb();
            vnd_r = vnd_r + 1;
        }
        // USB-MIDI in -> byte ring for core 0's merge layer
        // (no room: the packets stay in the class FIFO and the host waits)
        while (tud_midi_available() && MIDI_RING - (midi_w - midi_r) >= 3) {
            uint8_t pkt[4], b[3];
            if (!tud_midi_packet_read(pkt)) break;
            uint8_t n = midi_pump_bytes(pkt, b);
            for (uint8_t k = 0; k < n; k++) {
                midi_buf[midi_w & (MIDI_RING - 1)] = b[k];
                __dmb();
                midi_w = midi_w + 1;
            }
        }
        // host-bound MIDI (SysEx replies): stream the queued bytes out; the
        // class driver packetises them. Discarded when no host is mounted.
        while (reply_r != reply_w) {
            if (!tud_midi_mounted()) { usb_midi_reply_dropped += reply_w - reply_r; reply_r = reply_w; break; }
            uint8_t b = reply_buf[reply_r & (REPLY_RING - 1)];
            if (tud_midi_stream_write(0, &b, 1) != 1) break;    // FIFO full: next pass
            usb_midi_reply_sent++;
            __dmb();
            reply_r = reply_r + 1;
        }
        usb_audio_core1_poll();          // deferred class requests (rate interrupt)
        uint32_t dt = (uint32_t)(hal_time_us() - t0);
        if (dt > usb_core1_loop_max_us) usb_core1_loop_max_us = dt;
        usb_core1_loops++;
    }
}

void usb_core1_start(void)
{
    multicore_launch_core1(core1_main);
    while (!core1_up) tight_loop_contents();
}
