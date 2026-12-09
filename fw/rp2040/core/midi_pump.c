// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// midi_pump.c — USB-MIDI event packets -> raw MIDI bytes -> FPGA UART.
//
// USB-MIDI 1.0: each event is 4 bytes [cable<<4 | CIN][b0][b1][b2]; the CIN
// determines how many of b0..b2 are real MIDI bytes. The FPGA side wants the
// raw byte stream (rl_uart RX is a transparent pipe into the persona core).
// =============================================================================
#include "midi_pump.h"
#include "rl_hal.h"

// bytes carried per CIN (USB Device Class Definition for MIDI Devices, t. 4-1)
static const uint8_t cin_len[16] = {
    0, 0,        // 0x0 misc, 0x1 cable event: reserved, carry nothing for us
    2, 3,        // 0x2 two-byte system common, 0x3 three-byte system common
    3, 1, 2, 3,  // 0x4 sysex start/cont, 0x5 sysex end 1, 0x6 end 2, 0x7 end 3
    3, 3, 3, 3,  // 0x8 note off, 0x9 note on, 0xA poly keypress, 0xB CC
    2, 2, 3, 1   // 0xC program, 0xD channel pressure, 0xE pitch bend, 0xF single
};

uint8_t midi_pump_bytes(const uint8_t pkt[4], uint8_t out[3])
{
    uint8_t n = cin_len[pkt[0] & 0x0F];
    for (uint8_t i = 0; i < n; i++)
        out[i] = pkt[1 + i];
    return n;
}

void midi_pump_packet(const uint8_t pkt[4])
{
    uint8_t buf[3];
    uint8_t n = midi_pump_bytes(pkt, buf);
    for (uint8_t i = 0; i < n; i++)
        hal_uart_send(buf[i]);
}
