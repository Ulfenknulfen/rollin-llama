// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// display.h: a copy of the running persona's front-panel display, for a host.
//
// The FPGA sends every write the persona's control CPU makes to its LCD
// controller (link packet 0xA9, hdl/card/rl_disp_stream.sv). This module runs
// them through a model of the controller, so it always holds what the panel
// shows, and sends it over USB-MIDI while a host asks for it. The web flasher
// draws it (docs/display.js).
//
// Two controllers:
//   SC-55 mk1 / mk2  HD44780 type: 80 characters of display RAM (two lines of
//                    40), 64 bytes of character generator RAM
//   MT-32, CM-32L    SED1200: 20 characters, 4 user characters. The gate array
//                    queues data bytes until a control write sends that command
//                    and then the queued data. The CM-32L has no panel, but
//                    its ROM writes to one all the same.
//
// State, DISPLAY_BYTES: [0..79] display RAM (SED1200: the first 20), [80..143]
// character generator RAM (5 bits a row, 8 rows a character), [144] 1 = display
// on, [145..146] 0.
//
// SysEx (persona_select.h's card-manager space), USB-MIDI only:
//   F0 7D 52 4C 0C <n> F7     host -> card: 2 = send the whole display, then
//                             every change; 1 = go on; 0 = stop. Without a 1 or
//                             2 for DISPLAY_LEASE_MS it stops by itself, so a
//                             host that goes away leaves nothing running.
//   F0 7D 52 4C 0D <kind> <block> <data...> F7   card -> host: the state from
//                             byte 7 * <block> on. Every 8 data bytes carry 7
//                             bytes of state: their top bits first (bit 0 = the
//                             first byte's), then the 7 bytes' low 7 bits.
// <kind> is the persona kind (PSEL_KIND_*). A persona without a display sends
// nothing.
// =============================================================================
#ifndef DISPLAY_H
#define DISPLAY_H
#include <stdint.h>

#define DISPLAY_BYTES     147            // 21 blocks of 7
#define DISPLAY_BLOCKS    (DISPLAY_BYTES / 7)
#define DISPLAY_CG        80
#define DISPLAY_ON        144
#define DISPLAY_LEASE_MS  5000
#define DISPLAY_TICK_MS   30             // at most one round of messages per tick

void display_reset(int kind);            // a persona starts: blank panel
void display_packet(const uint8_t *pkt); // one CRC-good 0xA9 link packet
void display_cmd(uint8_t n, uint32_t now_ms);   // SysEx 0C
void display_tick(uint32_t now_ms);      // main loop: send what changed
const uint8_t *display_state(void);      // DISPLAY_BYTES
#endif
