// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// opl3_dmx.h: the OPL3 persona's second General MIDI driver, with the
// DMXOPL instruments, read in place from the flash block at
// RL_FLASH_OPL3_DMX_OFF (layout in tools/opl3_mkdmx.py). The same interface
// as opl3_ctl.h, whose register map it shares; main.c runs one of the two.
// =============================================================================
#ifndef OPL3_DMX_H
#define OPL3_DMX_H
#include <stdint.h>

#define OPL3_DMX_MAGIC    0x58444C52u   // 'RLDX'
#define OPL3_DMX_HDR      0x20u
#define OPL3_DMX_INSTR    175u          // 128 GM programs, percussion notes 35..81
#define OPL3_DMX_PAYLOAD  (24u + 64u + 128u + OPL3_DMX_INSTR * 25u)

int  opl3_dmx_check(const uint8_t *blk, uint32_t max);  // 1: the block is whole (magic, sizes, CRC)
int  opl3_dmx_name(const uint8_t *blk, char name[17]);      // a checked block's name, from the text behind its payload
void opl3_dmx_init(const uint8_t *blk);  // a checked block; OPL3 mode, every channel silent, GM power-on state
void opl3_dmx_byte(uint8_t b);           // one byte of the merged MIDI stream
void opl3_dmx_tick(void);                // every main-loop pass: the key ons and offs that are due
void opl3_dmx_all_off(void);             // key every voice off
// diagnostics: 0 notes on, 1 voices stolen, 2 register writes, 3 voices keyed now
uint32_t opl3_dmx_stat(int id);
#endif
