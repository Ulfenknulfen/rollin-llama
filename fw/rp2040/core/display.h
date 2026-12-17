// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// display.h: what the running persona shows, for a host: a copy of its front
// panel, or its MIDI channels.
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
// The other personas (GS2K, BB_BTS, OPL3) have no panel and run no original
// firmware. For them the module follows the MIDI messages instead and holds
// what the 16 channels are set to and play.
//
// State of a panel, DISPLAY_BYTES: [0..79] display RAM (SED1200: the first 20), [80..143]
// character generator RAM (5 bits a row, 8 rows a character), [144] 1 = display
// on, [145..146] 0.
// State of the channels: 8 bytes each from [8 * channel]:
//   0 program   1 bank (CC 0)   2 volume   3 pan, bit 7 = drum channel
//   4 reverb send   5 chorus send
//   6 level of the loudest note started since the last message (velocity x
//     volume x expression, 0..127); bit 7 flips when there was one
//   7 notes held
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
//   F0 7D 52 4C 0F <count> <flags> <lost> <text...> F7   card -> host, MT-32 and
//                             CM-32L: a text message (DT1 to address 20 xx xx) on
//                             its way to the synth, as received. The synth may
//                             show it only for a moment or not at all: an early
//                             MT-32 ROM drops it with the next note. <count> goes
//                             up by one per text (mod 128); <flags> bit 0 = bad
//                             checksum, bit 1 = for another device number than
//                             17; <lost> = display packets lost on the FPGA link
//                             or before it since the persona started (up to 127).
// <kind> is the persona kind (PSEL_KIND_*).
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
void display_midi(const uint8_t *b, uint16_t n);   // one message for the persona (midi_merge tap)
void display_cmd(uint8_t n, uint32_t now_ms);   // SysEx 0C
void display_tick(uint32_t now_ms);      // main loop: send what changed
const uint8_t *display_state(void);      // DISPLAY_BYTES
#endif
