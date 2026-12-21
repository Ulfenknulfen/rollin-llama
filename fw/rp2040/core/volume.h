// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// volume.h — DAC volume.
//
// One 7-bit value, 0..127: 127 = 0 dB (bit-exact bypass), 0.5 dB per step,
// 0 = mute. The FPGA applies it in rl_dac_gain (ramped, click-free); the
// firmware owns the value, pushes it to the card as a halfword write to
// RL_VOL_HW on the bulk link (consumed by rl_bulk_rx, never forwarded to a
// persona core; works after the DONE token), and persists it in the settings
// record by IDLE AUTO-SAVE: a flash write locks core 1 (USB) out and stalls
// the MIDI drain, so the record is written only once the volume has been
// untouched for VOL_SAVE_IDLE_MS, no MIDI byte has passed for
// VOL_SAVE_MIDI_QUIET_MS and the UAC2 input is not streaming — or after
// VOL_SAVE_DEADLINE_MS regardless (one page of the settings log, about 1 ms,
// so a host that streams forever still gets its volume persisted; a full
// log waits for settings_service, settings.h). The settings write after a
// persona switch also carries the current value.
//
// Set from the card-manager SysEx  F0 7D 'R' 'L' 03 <vv> F7  (persona_select.c)
// and cold from the web flasher's settings record.
// =============================================================================
#ifndef VOLUME_H
#define VOLUME_H
#include <stdint.h>

#define RL_VOL_HW               0xFFFF00u   // rl_bulk_rx VOL_ADDR (halfword address)
#define RL_VOL_MAX              127u
#define RL_VOL_DEFAULT          127u
#define VOL_SAVE_IDLE_MS        5000u
#define VOL_SAVE_MIDI_QUIET_MS  2000u
#define VOL_SAVE_DEADLINE_MS    60000u

void    vol_init(uint8_t idx, uint32_t now_ms);   // from the settings record; not dirty, no push
void    vol_set(uint8_t idx, uint32_t now_ms);    // clamp, RAM, push to the card, mark dirty
uint8_t vol_get(void);
void    vol_push(void);                           // bulk write of the current value (persona boot, after DONE)
int     vol_dirty(void);                          // 1 = unsaved change pending
void    vol_saved(void);                          // caller wrote the record: clear dirty
// Idle auto-save decision (pure; see the header comment). Returns 1 when the
// caller should write the settings record NOW (dirty is left set until
// vol_saved(); a save that fails simply retries next pass).
int     vol_save_due(uint32_t now_ms, uint32_t last_midi_ms, int audio_streaming);

// Vintage output stage (design/analog-stage.md). The firmware keeps one
// on/off per synth FAMILY — bit 0 MT-32/CM-32L, bit 1 SC-55 mk1/mk2 — plus
// bit 2 = capture tap after the stage even with it off (live only, not
// persisted; with the stage on the tap is always after it). The card's
// register (RL_AN_HW, rl_bulk_rx -> rl_analog_stage: bit 0 stage on,
// bit 1 tap post) gets the bit of the RUNNING persona's family, pushed like
// the volume after DONE at persona boot and on every change. Bits 0-1
// persist as settings flags RL_SET_ANALOG_MT / RL_SET_ANALOG_SC through the
// volume's idle auto-save. SysEx  F0 7D 'R' 'L' 05 <mm> F7  sets, 06 queries.
#define RL_AN_HW                0xFFFF04u
#define RL_AN_MT                0x01u
#define RL_AN_SC                0x02u
#define RL_AN_TAP               0x04u
void    an_init(uint8_t mode);                    // from the settings record; not dirty, no push
void    an_set(uint8_t mode, uint32_t now_ms);    // mask to 3 bits, RAM, push, mark dirty
uint8_t an_get(void);
void    an_persona(const char *name);             // the persona now running (family lookup)
void    an_push(void);                            // bulk write of the running family's bit (+ tap)
int     an_post(void);                            // 1: the running persona's capture stream is the filtered signal

#endif
