// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// usb_core1.h — TinyUSB lives on core 1.
//
// Everything that touches the USB stack runs on core 1 in a tight loop
// (tud_task at tens of kHz), so the UAC2 iso endpoint is re-armed within
// microseconds of every completion whatever core 0 is doing — the persona
// boot included. Core 0 talks to it through single-producer/single-consumer
// rings only; no TinyUSB call is ever made from core 0.
#ifndef USB_CORE1_H
#define USB_CORE1_H
#include <stdint.h>

void usb_core1_start(void);          // launches core 1: tusb_init + service loop
int  usb_core1_up(void);             // 1 once the stack is initialised

// core 0 -> core 1: a verified link packet (or the 0xA8 info packet) for
// the vendor capture interface. Returns 0 if queued, -1 if the ring is
// full (caller counts the drop).
int  usb_vendor_push(const uint8_t *pkt, unsigned len);

// core 1 -> core 0: bytes received on USB-MIDI, in wire order. -1 = none.
int  usb_midi_pop(void);

// core 0 -> core 1: one complete host-bound MIDI message (SysEx reply).
// Returns 0 if queued, -1 if the ring cannot take it whole.
int  usb_midi_reply_push(const uint8_t *msg, unsigned n);

// diagnostics
extern volatile uint32_t usb_core1_loops, usb_core1_loop_max_us;
extern volatile uint32_t usb_midi_reply_sent, usb_midi_reply_dropped;

#endif
