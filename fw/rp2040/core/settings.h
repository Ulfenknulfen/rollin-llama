// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// settings.h — persistent card settings: one 4 KB flash sector at
// RL_FLASH_SETTINGS_OFF (inside the manifest region's 64 KB, OUTSIDE the
// 4 KB sector a release UF2 rewrites — settings survive firmware updates;
// a full-image flash blanks them, which reads back as the defaults).
//
// The sector is a log of RL_SETTINGS_SLOTS slots of RL_SETTINGS_SLOT_LEN
// bytes (one flash page each). A save programs the next empty slot, which
// parks core 1 (USB) for about a millisecond; only an erase takes ~50 ms,
// and it never runs while the UAC2 input streams:
//   - at power-up, before core 1 starts, settings_compact rewrites the
//     sector with the newest record in slot 0 if more than one slot is used;
//   - when the sector fills up at run time, the record waits in RAM until
//     settings_service runs with nothing busy (main.c: no USB audio stream,
//     no MIDI for VOL_SAVE_MIDI_QUIET_MS). Power lost before that keeps the
//     previous record.
// The newest slot with a valid magic and CRC holds the settings. A slot
// whose first 24 bytes are 0xFF is empty; one that is neither empty nor
// valid was torn by power loss: skipped, and the next save goes after it.
// A sector written by older firmware or the flasher has its one record in
// slot 0 and reads as a log of one.
//
// Record (little-endian, at the start of a slot, the rest of the slot 0xFF):
//   0   u32  magic "RLST"
//   4   u32  version (RL_SETTINGS_VERSION, 7; versions 1 to 6 are still read)
//   8   u32  flags   bit0 USB vendor (capture) interface enabled
//                    bit1 USB audio-class interface enabled
//                    bit3, bit4: up to v4 the vintage output stage of the
//                    MT-32/CM-32L and of the SC-55s; 0 since v5 (synth[])
//   12  char last_persona[8]   manifest name, NUL-padded; "" = none
//   20  u8   volume  DAC volume 0..127 (127 = 0 dB)  [v2]
//   21  u8   pad (0)                                                          [v2]
//   22  u16  crc16 (CCITT-FALSE over bytes 0..21)                             [v2]
//   22  u8   synth[0..118]  the synths' defaults (synthdef.h),
//            0xFF = the ROM's value                                     [v3 on]
//   141 u16  crc16 (CCITT-FALSE over bytes 0..140)                            [v7]
//   143 the FB01's values, only if any is set (else 0xFF as the rest):
//       "FB" | u8 n (26) | u8 synth[119..144] | u16 crc16 over "FB", n and
//       the n bytes. Not a version 8: firmware and flashers that do not know
//       it still read the record in front of it.
//   174 the MU50's values the same way: "MU" | u8 n (16) | u8 synth[145..160]
//       | u16 crc16 (only if any is set, else 0xFF)
//   195 the AWE32's the same way: "AW" | u8 n (14) | u8 synth[161..174] | u16 crc16
// A version-1 record (22 bytes: crc over 0..19 at offset 20, no volume) is
// still accepted and reads as volume 127, a version-2 record reads with
// every synth parameter original, a version-3 record (72 synth bytes, crc
// at 94) without the OPL3 filter's byte, a version-4 record (73, crc at 95)
// without the output stages' four, a version-5 record (77, crc at 99)
// without the LED's 28, a version-6 record (105, crc at 127) without the
// LED's idle times and brightness. Up to version 4 the flag bits 3 and 4
// set those: on for both synths of the family. So a card upgrades in place.
// Anything else (blank sector, bad magic/crc) = defaults.
//
// The web flasher reads the whole sector and takes the newest valid record
// (docs/settings.js decodeSettingsSector), and saves by erasing the sector
// and writing version 7 in slot 0 (the synth bytes it read kept), which
// compacts the log; the firmware
// writes on persona changes and by the volume idle auto-save (volume.h).
// =============================================================================
#ifndef SETTINGS_H
#define SETTINGS_H
#include <stdint.h>
#include "synthdef.h"

#define RL_SETTINGS_MAGIC    0x54534C52u   /* "RLST" */
#define RL_SETTINGS_VERSION  7u
#define RL_SETTINGS_V7_LEN   (24 + SYNTHDEF_FB_OFS)  /* v7 record bytes incl. crc: 143 */
#define RL_SETTINGS_FB_N     (SYNTHDEF_MU_OFS - SYNTHDEF_FB_OFS)                /* 26 */
#define RL_SETTINGS_MU_OFF   (RL_SETTINGS_V7_LEN + 3 + RL_SETTINGS_FB_N + 2)    /* 174: the MU50's block */
#define RL_SETTINGS_MU_N     (SYNTHDEF_AW_OFS - SYNTHDEF_MU_OFS)                /* 16 */
#define RL_SETTINGS_AW_OFF   (RL_SETTINGS_MU_OFF + 3 + RL_SETTINGS_MU_N + 2)    /* 195: the AWE32's block */
#define RL_SETTINGS_AW_N     (RL_SYNTH_BYTES - SYNTHDEF_AW_OFS)                 /* 14 */
#define RL_SETTINGS_REC_LEN  (RL_SETTINGS_AW_OFF + 3 + RL_SETTINGS_AW_N + 2)    /* with the FB01's, MU50's and AWE32's blocks: 214 */
#define RL_SETTINGS_V2_LEN   24
#define RL_SETTINGS_V1_LEN   22
#define RL_SETTINGS_SLOT_LEN 256         /* one flash page */
#define RL_SETTINGS_SLOTS    16          /* 4 KB sector */
#define RL_SET_USB_VENDOR    (1u << 0)   // capture stream (vendor class)
#define RL_SET_USB_AUDIO     (1u << 1)   // UAC2 audio input
/* bit 2 reserved (was an audio native-rate mode, removed: the audio
   interface is fixed at 48 kHz; the firmware ignores the bit) */
#define RL_SET_ANALOG_MT     (1u << 3)   // up to v4: vintage output stage on, MT-32 and CM-32L
#define RL_SET_ANALOG_SC     (1u << 4)   // up to v4: the same, SC-55 mk1 and mk2
#define RL_SET_ANALOG_MASK   (RL_SET_ANALOG_MT | RL_SET_ANALOG_SC)
#define RL_SETTINGS_DEFAULT_FLAGS 0u        // blank sector: MIDI only; the flasher switches the rest on

typedef struct {
    uint32_t flags;
    char     last_persona[8];    // NUL-terminated within 8
    uint8_t  volume;             // 0..127, default RL_VOL_DEFAULT (127)
    uint8_t  synth[RL_SYNTH_BYTES];   // synthdef.h, 0xFF = original
} rl_settings_t;

void settings_load(rl_settings_t *s);        // newest valid slot, or defaults
int  settings_save(const rl_settings_t *s);  // 0 ok; appends only if changed, or
                                             // keeps it pending when the log is full
int  settings_compact(void);                 // power-up, before core 1: one slot left; 0 ok
int  settings_service(int busy);             // main loop: erase + write a pending record
                                             // unless busy; 1 written, 0 nothing, -1 failed
int  settings_pending(void);                 // a record waits for settings_service
int  settings_encode(const rl_settings_t *s, uint8_t *rec);     // RL_SETTINGS_REC_LEN bytes; for tests/tools
int  settings_decode(const uint8_t *rec, rl_settings_t *s);     // v3, v2 or v1 record; 0 ok, -1 invalid

#endif
