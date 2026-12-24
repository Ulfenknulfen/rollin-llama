// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// flash_layout.h: the boot flash map (map v8) and the persona descriptors
// the manifest fills.
//
// The RP2040 executes from the bottom of flash (XIP); everything else is
// data read through hal_flash_read. The firmware uses only the fixed
// addresses defined below (the manifest sector, the tables in it and the
// settings sector). Every persona's bitstream and image offsets come as
// absolute addresses in its 80-byte manifest record, so tools/rl_mkflash.py
// can move a slot without a firmware change. Map v8 on the W25Q256 (32 MB):
//
//   lower 16 MB (3-byte addresses, XIP)
//   0x000000  RP2040 firmware            128 KB
//   0x020000  manifest sector              4 KB  records, RLPH, RLVR, RLRM,
//                                                RLSH, RLFT (offsets below)
//   0x021000  settings record              4 KB  own sector (settings.h),
//                                                untouched by release UF2s
//   0x030000  mt32    control ROM         128 KB  MT-32 2.07 (the mt32 bitstream was here;
//                                                the mt32 runs on the cm32l's)
//   0x050000  RP2040 firmware, part 2     256 KB  the persona drivers, run in place
//                                                (tierb/flash_ext.ld, fw_check.h)
//   0x090000  free                       1408 KB
//   0x1F0000  cm32l   bitstream          1.75 MB
//   0x3B0000  mu50    bitstream          1.75 MB  (was the sc55mk1's)
//   0x570000  sc55mk2 bitstream          1.75 MB
//   0x730000  mt32    data                576 KB  PCM lower 512 KB + control ROM
//   0x7C0000  cm32l   data                576 KB  PCM upper 512 KB + control ROM;
//                                                the PCM lower half is an image
//                                                record pointing at mt32's copy
//   0x850000  mu50    program ROM         512 KB  (the rest of the old sc55mk1
//                                                data slot is free; it held 3 wave ROMs + rom2, rom1 at
//                                                +0x340000
//   0x8D0000  awe32   bitstream          1.75 MB  (in the rest of that slot)
//   0xA90000  awe32   sound ROM             1 MB  PSRAM hw 0
//   0xB98000  fb01    program ROM          32 KB  pushed into block RAM
//   0xBA0000  gs2k    bitstream          1.75 MB
//   0xD60000  gs2k    control tables      224 KB  read in place (RL_FW_TABLE_HW)
//   0xD98000  bb      bitstream          1.53 MB  BB_BTS, OPL3 AND FB01: one
//                                                bitstream, three records (the select
//                                                value picks the FB-01, the OPL3 or
//                                                the BeepBlaster and its mode)
//   0xF20000  sc55mk2 rom1                 32 KB
//   0xF28000  sc55mk2 rom_sm                4 KB
//   0xF30000  OPL3 DMXOPL bank              8 KB  read in place by core/opl3_dmx.c
//                                                (tools/opl3_mkdmx.py), in every
//                                                release UF2
//   0xF32000  OPL3 user banks         4 x 8 KB  the same block; the web flasher writes
//                                                them from the user's files, no release does
//   0xF40000  FB-01 battery RAM     16 + 4 KB  its RAM and a header (fb01_bat.h), written
//                                                by the board itself, no release does
//   0xF48000  MU50 battery RAM      64 + 4 KB  the same for the MU50
//   0xF60000  awe32   GS RAM samples      484 KB  PSRAM hw 0x080000
//   0xFD9000  awe32   bank tables         156 KB  GM + GS, read in place (awe_ctl.c)
//   upper 16 MB (4-byte-address commands only, hal_pico.c)
//   0x1000000 sc55mk2 wave ROMs + rom2    3.5 MB
//   0x1380000 gs2k    samples               8 MB
//   0x1B80000 mu50    waves                 4 MB
//   0x1F80000 free
//
// Bitstreams are stored as Vivado writes them (bitstream compression on,
// about 1.6 MB) and stream straight to the config port. The data slots
// hold ROM data only.
//
// SHARED-SEGMENT RULE: the mt32 PCM segment's flash bytes are used by
// both mt32 and cm32l, so any change to the map moves them together.
// =============================================================================
#ifndef FLASH_LAYOUT_H
#define FLASH_LAYOUT_H

#include <stdint.h>

#define RL_FLASH_MANIFEST_OFF   0x020000u
#define RL_FLASH_FW_EXT_OFF     0x050000u   /* the firmware's second slot (tierb/flash_ext.ld) */
#define RL_FLASH_FW_EXT_SLOT    0x040000u
#define RL_FLASH_SETTINGS_OFF   0x021000u   /* settings.h record, own sector */
#define RL_FLASH_OPL3_DMX_OFF   0xF30000u   /* the OPL3's DMXOPL bank (opl3_dmx.h) */
#define RL_FLASH_OPL3_DMX_SLOT  0x002000u
#define RL_FLASH_OPL3_USER_N    4           /* the user's own banks, in the slots right behind it */
#define RL_FLASH_FB01_BAT_OFF   0xF40000u   /* the FB-01's RAM, then its header sector (fb01_bat.h) */
#define RL_FLASH_MU50_BAT_OFF   0xF48000u   /* the MU50's RAM (64 KB), then its header sector */

/* Expected bulk-push hashes: 'RLPH', u32 count, then one u64 per persona in
 * manifest order. Past the 80-byte records but inside the same 4 KB manifest
 * sector, so one sector write updates both. Manifest versions 4 and 5 (up to
 * five records) keep it at 0x020200; versions 6 (seven records) and 7
 * (eight) run past 0x020200, so it moves behind RLFT. */
#define RL_PUSH_TBL_OFF         0x020200u
#define RL_PUSH_TBL_OFF_V6      0x020700u
#define RL_PUSH_TBL_MAGIC       0x48504C52u  /* "RLPH" */
#define RL_VER_BLK_OFF          0x020300u    /* "RLVR": release version block */
#define RL_VER_BLK_MAGIC        0x52564C52u
/* "RLRM": resident map (design/psram-design.md). u32 magic, u32 fmt (1|2), u32 n,
 * u32 0, then per persona in manifest order { u32 base_hw, u32 extent_hw,
 * u64 hash_cold, u64 hash_warm }. base_hw is the persona's PSRAM base in
 * halfwords (a multiple of 64 K: rl_bulk_rx's base register at
 * RL_BASE_REG_HW takes it in 64 K units); the hashes are what rl_bulk_rx
 * accumulates over the cold fill (every persona's PSRAM data + this one's
 * BRAM pushes) and over a warm switch (this one's BRAM pushes only).
 * In fmt 2 personas may SHARE a base (the CM-32L's PCM lower half is the
 * MT-32 PCM), and the cold fill sends an image already sent to the same
 * physical address from the same flash bytes only once (persona.c
 * fill_dup); the hash_cold values assume that. fmt 3: bit 31 of extent_hw
 * marks a VOLATILE persona, whose data overlaps another's (the MU50 runs
 * into the sc55mk2's base): the firmware then never cold-fills, every
 * persona fills solo, and a fill drops the personas it overlaps from the
 * resident set (persona.c). All three fmts are accepted.
 * Absent: ps_base_valid is 0 and every switch does a full push at base 0. */
#define RL_RES_TBL_OFF          0x020400u
/* "RLSH": u32 magic, u32 fmt (1), u32 n, u32 0, then per persona in
 * manifest order u64 hash_solo: what rl_bulk_rx accumulates over a SOLO fill
 * of that persona alone (its base register, its own PSRAM images, its base
 * register again, its BRAM images; no dedup). persona.c uses it when the full
 * cold fill cannot match because another persona's ROM data is missing, so
 * every persona boots from its own ROMs alone. Absent: no solo fill, and the
 * full cold fill is the only way in. */
#define RL_SOLO_TBL_OFF         0x020500u
#define RL_SOLO_TBL_MAGIC       0x48534C52u  /* "RLSH" */
/* "RLFT": u32 magic, u32 fmt (1), u32 n, u32 0, then per persona in
 * manifest order { u32 crc, u32 bytes } of its firmware-table image (hw_addr
 * RL_FW_TABLE_HW, read in place: the gs2k control tables), CRC-32 as rl_crc32
 * (zlib); { 0, 0 } = no such image. rl_mkflash computes it from the reference
 * pack, so the flasher and the boot can tell a damaged or foreign table set
 * from the right one. Absent -> not checked. */
#define RL_FWTAB_TBL_OFF        0x020600u
#define RL_FWTAB_TBL_MAGIC      0x54464C52u  /* "RLFT" */
#define RL_RES_TBL_MAGIC        0x4D524C52u
#define RL_BASE_REG_HW          0xFFFF02u    /* rl_bulk_rx PSRAM base register */
#define RL_BASE_UNIT_SHIFT      16           /* register value = base_hw >> 16 */
#define RL_BRAM_WINDOW_HW       0x700000u    /* >= this: BRAM windows, not PSRAM */
/* Board revisions as (major << 8) | minor, derived from the boot flash's
 * JEDEC id (board_rev.h). RLVR fmt 2 carries the image's minimum. */
#define RL_HW_REV_1_0           0x0100u
#define RL_HW_REV_1_1           0x0101u

/* Up to nine personas (manifest v8; v7 had eight): the records (12 + 9 x 80 = 732 B from
 * 0x020000, below RLVR at 0x020300), the RLRM table (16 + 9 x 24 = 232 B at
 * 0x020400), RLSH and RLFT (16 + 9 x 8 = 88 B each at 0x020500 / 0x020600)
 * and the RLPH table (8 + 9 x 8 = 80 B, at 0x020700 from v6 on) all fit
 * their spans. */
#define RL_MAX_PERSONAS 9
#define RL_MAX_IMAGES   4
/* An image record whose hw_addr is this is NOT pushed over the link: it
 * names flash bytes the FIRMWARE reads itself (the gs2k control tables:
 * voices, banks, zone headers, kits, pan/cutoff laws — core/synth_ctl.c).
 * Above every card window, so no top could ever have decoded it. */
#define RL_FW_TABLE_HW          0xFF0000u

// one bulk-push image: flash bytes -> card halfword address
typedef struct {
    uint32_t flash_off;
    uint32_t bytes;
    uint32_t hw_addr;
} rl_image_t;

// bitstream storage codec (record byte 0x4B). The firmware accepts STORED
// only: the .bit (Vivado compressed, about 1.6 MB) lives in a 1.75 MB slot
// and streams straight to the config port. Codecs 1 (DEFLATE) and 2 (LZ4)
// stay reserved so an image that uses them is refused (FPGA_CFG_ERR_CODEC),
// not misread.
#define RL_CODEC_STORED  0u              // raw config bytes
#define RL_CODEC_DEFLATE 1u              // reserved, refused
#define RL_CODEC_LZ4     2u              // reserved, refused

typedef struct {
    char              name[9];               // manifest tag, NUL-terminated
    uint32_t          bit_off, bit_bytes;    // bitstream slot; bit_bytes is
                                             // the bytes stored in flash
    uint8_t           bit_codec;             // RL_CODEC_*
    uint32_t          bit_raw_bytes;         // record byte 0x4C, 0 if stored
    const rl_image_t *images;
    int               n_images;
    int               needs_gs_reset;         // GS Reset after boot: the mk2
                                             // powers up with a zeroed SRAM
                                             // where real hardware has
                                             // battery-backed system params,
                                             // so Master Tune starts
                                             // off-centre and everything is a
                                             // semitone flat until reset.
    uint64_t          push_hash;             // expected bulk-push hash, or 0 if
                                             // the image predates the table.
                                             // The link has no CRC and no
                                             // readback: this is the only check
                                             // that the right BYTES landed in
                                             // SDRAM, as opposed to the right
                                             // NUMBER of them (wr_cnt).
    uint32_t          ps_base_hw;            // resident map: PSRAM base (halfwords)
    uint32_t          ps_ext_hw;             // ...its extent (halfwords), and
    int               ps_volatile;           // ...overlaps another's (RLRM fmt 3)
    uint64_t          hash_cold, hash_warm;  // ...and the two expected fill hashes
    int               ps_base_valid;         // RLRM present: resident map in force
    uint64_t          hash_solo;             // RLSH: expected hash of this persona's solo fill
    int               solo_valid;            // RLSH present (and RLRM in force)
    uint32_t          fwtab_crc, fwtab_bytes; // RLFT: expected CRC-32 / length of the
    int               fwtab_valid;           // firmware-table image (0: none / no table)
    uint32_t          sel_hw;                // piece-select halfword address (rl_bulk_rx
                                             // 0xFFFF06 for the Roland personas)
    uint16_t          sel_val;               // boot select value: [2:0] piece,
                                             // [3] demo, [4] live MIDI (0x0010)
    uint8_t           telem_fmt;             // expected telemetry format byte
} rl_persona_t;

// manifest access (written by tools/rl_mkflash.py; see flash_layout.c)
int rl_manifest_load(void);                  // 0 ok, -1 missing/bad
int rl_manifest_count(void);                 // personas in the manifest
/* Minimum board revision the flashed image declares (RLVR fmt >= 2), as
 * (major << 8) | minor; 0 when the block is absent or predates the field. */
uint16_t rl_manifest_min_hw(void);
const rl_persona_t *rl_manifest_persona(int idx);   // clamped to count

#endif
