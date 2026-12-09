// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// settings.h — persistent card settings: one 4 KB flash sector at
// RL_FLASH_SETTINGS_OFF (inside the manifest region's 64 KB, OUTSIDE the
// 4 KB sector a release UF2 rewrites — settings survive firmware updates;
// a full-image flash blanks them, which reads back as the defaults).
//
// Record (little-endian, at the sector start):
//   0   u32  magic "RLST"
//   4   u32  version (RL_SETTINGS_VERSION, 2; version 1 is still read)
//   8   u32  flags   bit0 USB vendor (capture) interface enabled
//                    bit1 USB audio-class interface enabled
//                    bit3 vintage output stage on, MT-32/CM-32L (design/analog-stage.md)
//                    bit4 vintage output stage on, SC-55 mk1/mk2
//   12  char last_persona[8]   manifest name, NUL-padded; "" = none
//   20  u8   volume  DAC volume 0..127 (127 = 0 dB)  [v2]
//   21  u8   pad (0)                                                          [v2]
//   22  u16  crc16 (CCITT-FALSE over bytes 0..21)                             [v2]
// A version-1 record (22 bytes: crc over 0..19 at offset 20, no volume) is
// still accepted and reads as volume 127, so a card upgrades in place.
// Anything else (blank sector, bad magic/crc) = defaults.
//
// The web flasher edits the same record over PICOBOOT (read-modify-write,
// so last_persona is preserved) and must write version 2; the firmware
// writes it on persona changes and by the volume idle auto-save (volume.h).
// =============================================================================
#ifndef SETTINGS_H
#define SETTINGS_H
#include <stdint.h>

#define RL_SETTINGS_MAGIC    0x54534C52u   /* "RLST" */
#define RL_SETTINGS_VERSION  2u
#define RL_SETTINGS_REC_LEN  24          /* v2 record bytes incl. crc */
#define RL_SETTINGS_V1_LEN   22
#define RL_SET_USB_VENDOR    (1u << 0)   // capture stream (vendor class)
#define RL_SET_USB_AUDIO     (1u << 1)   // UAC2 audio input
/* bit 2 reserved (was an audio native-rate mode, removed: the audio
   interface is fixed at 48 kHz; the firmware ignores the bit) */
#define RL_SET_ANALOG_MT     (1u << 3)   // vintage output stage on, MT-32 family (volume.h an_*)
#define RL_SET_ANALOG_SC     (1u << 4)   // vintage output stage on, SC-55 family
#define RL_SET_ANALOG_MASK   (RL_SET_ANALOG_MT | RL_SET_ANALOG_SC)
#define RL_SETTINGS_DEFAULT_FLAGS 0u        // blank sector: MIDI only; the flasher switches the rest on

typedef struct {
    uint32_t flags;
    char     last_persona[8];    // NUL-terminated within 8
    uint8_t  volume;             // 0..127, default RL_VOL_DEFAULT (127)
} rl_settings_t;

void settings_load(rl_settings_t *s);        // from flash, or defaults
int  settings_save(const rl_settings_t *s);  // 0 ok; only writes if changed
int  settings_encode(const rl_settings_t *s, uint8_t *rec);     // RL_SETTINGS_REC_LEN bytes; for tests/tools
int  settings_decode(const uint8_t *rec, rl_settings_t *s);     // v2 or v1 record; 0 ok, -1 invalid

#endif
