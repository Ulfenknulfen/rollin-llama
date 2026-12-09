// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// usb_audio.h — the UAC2 input interface (card only; see usb_audio.c).
#ifndef USB_AUDIO_H
#define USB_AUDIO_H
#include <stdint.h>

// Frames arrive in the FPGA's 0xA6 capture packets; every CRC-good packet
// is offered here regardless of whether a host is streaming.
void usb_audio_feed(const uint8_t *pkt, unsigned len);

// Main-loop probe (diagnostics): how long the iso IN packet stays armed.
void usb_audio_watch(void);

// Core-1 service hook: class requests that must be issued on the USB core.
void usb_audio_core1_poll(void);

// Persona boot bracket. paused: frames are dropped (the host gets zeros,
// its timeline stays continuous) — the link carries reconfigure garbage and
// a backlog the loop cannot drain in time, and the old resample ratio
// would run the ring off its target for seconds. Resume flushes the ring
// so the new persona starts from a clean, on-target level.
void usb_audio_pause(int paused);

// The live persona's frame rate (resampler input); the host always sees
// 48000.
void usb_audio_set_rate(uint32_t hz);

// diagnostics (SWD): frames refused because the USB FIFO was full while a
// host was streaming, and packets delivered
extern volatile uint32_t usb_audio_overrun, usb_audio_pkts;
extern volatile uint8_t  usb_audio_streaming;

#endif
