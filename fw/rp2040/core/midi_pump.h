// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef MIDI_PUMP_H
#define MIDI_PUMP_H
#include <stdint.h>
void midi_pump_packet(const uint8_t pkt[4]);   // one USB-MIDI 4-byte event
uint8_t midi_pump_bytes(const uint8_t pkt[4], uint8_t out[3]);
#endif
