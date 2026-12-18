// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// synth_ctl.h — the gs2k persona's synth control: MIDI in (the merged
// stream), engine/effects register writes out (bulk link). The laws are
// gs2k_tables.h (formula) and the GS pack's ctl.bin (ROM-derived, read in
// place from flash).
// =============================================================================
#ifndef SYNTH_CTL_H
#define SYNTH_CTL_H
#include <stdint.h>

#define GS2K_SLOTS       128
#define GS2K_VOICE_HW    0x800000u      // voice v registers at + v * 64 (gs2k_core.sv)
#define GS2K_FX_HW       0x808000u      // effects registers

// ctl.bin in place (flash, memory-mapped on the card; a buffer on the host).
// Returns 0 ok, -1 bad magic/version. Resets every channel to the GS
// power-on state and writes the effects block + silence to every slot.
int  synth_ctl_init(const uint8_t *ctl_blob, uint32_t ctl_len);
void synth_ctl_byte(uint8_t b);         // one byte of the merged MIDI stream
void synth_ctl_all_off(void);           // fast-off every slot (GM / GS reset)
void synth_ctl_tick(uint32_t now_ms);   // main-loop pass: retire released slots whose release has run out
// diagnostics: 0 notes on, 1 slots stolen, 2 missing voices, 3 register bytes written, 4 active slots (est.)
uint32_t synth_ctl_stat(int id);
// The melodic voice that bank msb and program play: its name in the ROM (10
// characters, blank-padded) and the bank it is from, 0 when there is no such
// variation and the capital tone plays. -1 = none (no ROM data yet).
int synth_ctl_voice(int msb, int prog, char name[10]);
#endif
