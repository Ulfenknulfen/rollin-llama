// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// awe_bank.h: the AWE32 persona's bank table ("AWEB"), what tools/awe/
// awe_mkbank makes from a SoundFont 1 bank (SYNTHGM.SBK, SYNTHGS.SBK) and what
// awe_drv.c reads in place. The zones carry what the AWE32 driver needs per
// note: sample addresses in EMU8000 words (ROM 0x000000-0x07FFFF, RAM from
// 0x200000), key and velocity range, tuning, and the envelope / LFO / filter
// words in EMU8000 register form (awesfx's conversion of the SoundFont
// generators). Little-endian, all fields naturally aligned.
//
//   header   awe_bank_hdr (32 bytes)
//   presets  n_presets x awe_preset, sorted by (bank, instr)
//   zones    n_zones x awe_zone, each preset's zones contiguous
//   ram      ram_words x int16: the RAM samples, loaded at EMU8000 0x200000
// =============================================================================
#ifndef AWE_BANK_H
#define AWE_BANK_H
#include <stdint.h>

#define AWE_BANK_MAGIC 0x42455741u   /* "AWEB" */
#define AWE_BANK_VER   1
#define AWE_RAM_BASE   0x200000u     /* EMU8000 word address of the sample RAM */

typedef struct {
    uint32_t magic, ver;
    uint16_t n_presets, n_zones;
    uint32_t ram_words;
    uint32_t off_presets, off_zones, off_ram;   /* byte offsets from the header */
    uint32_t reserved;
} awe_bank_hdr;

typedef struct {
    uint8_t  bank, instr;            /* bank 128 = drums */
    uint16_t first, n;               /* zones */
} awe_preset;

typedef struct {
    uint16_t moddelay, modatkhld, moddcysus, modrelease;
    uint16_t voldelay, volatkhld, voldcysus, volrelease;
    uint16_t lfo1delay, lfo2delay, pefe, fmmod, tremfrq, fm2frq2;
    uint8_t  cutoff, filterQ, chorus, reverb;
} awe_parm;                          /* 32 bytes */

typedef struct {
    uint32_t start, end, loopstart, loopend;    /* EMU8000 word addresses */
    int16_t  rate_offset;
    uint16_t mode;                   /* AWE_MODE_* */
    int16_t  root, tune;
    int8_t   low, high, vellow, velhigh;
    int8_t   fixkey, fixvel, pan, fixpan;
    int16_t  exclass;
    uint8_t  amplitude, attenuation;
    int16_t  scale_tuning;
    uint16_t sample_mode;            /* AWE_SMODE_* */
    awe_parm parm;
} awe_zone;                          /* 76 bytes */

#define AWE_MODE_ROMSOUND   0x8000
#define AWE_MODE_LOOPING    0x0002
#define AWE_SMODE_SINGLESHOT 0x0008

#endif
