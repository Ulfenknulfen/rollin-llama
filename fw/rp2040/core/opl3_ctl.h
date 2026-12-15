// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// opl3_ctl.h: the OPL3 persona's General MIDI driver. MIDI in (the merged
// stream), OPL3 register writes out over the bulk link (rl_top_bb maps
// 0x800000 + [8] bank, [7:0] register onto the chip, hdl/opl3/rl_opl3.sv).
// It plays MIDI as the Windows 9x Sound Blaster 16 FM driver does (a port of
// nukeykt/WinOPL3Driver's "Windows OPL" synth; timbres in opl3_bank.h).
// =============================================================================
#ifndef OPL3_CTL_H
#define OPL3_CTL_H
#include <stdint.h>

#define OPL3_REG_HW     0x800000u       // register r of bank b at + (b << 8 | r)
#define OPL3_VOICES     18              // 2-operator channels: 9 per bank

void opl3_ctl_init(void);               // OPL3 mode, every channel silent, GM power-on state
void opl3_ctl_byte(uint8_t b);          // one byte of the merged MIDI stream
void opl3_ctl_tick(void);               // every main-loop pass: the key ons and offs that are due
void opl3_ctl_all_off(void);            // key every voice off (GM / GS reset, All Sound Off)
// diagnostics: 0 notes on, 1 voices stolen, 2 register writes, 3 voices keyed now
uint32_t opl3_ctl_stat(int id);
#endif
