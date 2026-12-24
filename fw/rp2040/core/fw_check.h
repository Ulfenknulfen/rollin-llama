// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// fw_check.h — firmware self-check: CRC-32 over the flashed RP2040 image.
//
// The image carries a trailer struct (magic + length + CRC-32) in .rodata.
// The build patches length and CRC into the linked ELF (tools/rl_fwcrc.py,
// POST_BUILD, before the SDK derives .bin/.uf2 from it), so every artifact
// carries them. At boot the firmware CRCs its own extent, read straight from
// XIP, with the trailer's CRC field taken as zero, and compares.
//
// CRC-32/ISO-HDLC (zlib.crc32, reflected, init/xorout 0xFFFFFFFF): the same
// function the web flasher and the host tools compute, so "verified" means
// the same thing everywhere.
//
// Not covered: the ROMs (push hash on the FPGA side, hash stub in the
// flasher) and the bitstreams (the FPGA's own configuration CRC).
// =============================================================================
#ifndef FW_CHECK_H
#define FW_CHECK_H
#include <stdint.h>

#define RL_FW_MAGIC "RLFW-CRC32-TRLR"      // 15 chars + NUL = 16 bytes

typedef struct {
    char     magic[16];
    uint32_t len;       // image bytes from the flash base, patched by the build
    uint32_t crc;       // CRC-32 over those bytes with this field read as 0
} rl_fw_trailer_t;

// The second slot (flash_ext.ld): where it is, how long, and its CRC-32. It lies
// in the main image, so the trailer's CRC covers it and ties the two parts to
// one build: a board with only one of them updated fails the check.
#define RL_FW_EXT_MAGIC "RLFW-EXT-IMAGE0"   // 15 chars + NUL

typedef struct {
    char     magic[16];
    uint32_t off;       // flash offset, patched by the build with the rest
    uint32_t len;
    uint32_t crc;       // CRC-32 over the len bytes at off
} rl_fw_ext_t;

#define RL_FW_OK           0
#define RL_FW_ERR_LEN      1   // trailer length is 0 or disagrees with the linker extent
#define RL_FW_ERR_CRC      2
#define RL_FW_ERR_EXT      3   // the second slot is missing, damaged or another build's

uint32_t rl_crc32(uint32_t crc, const uint8_t *p, uint32_t n);   // chainable, start at 0

// Verify `len` bytes at `base` against the trailer, which must lie inside
// that range. `expect_len` is the linker's own extent (0 = don't check).
// Returns RL_FW_*; `computed` (optional) gets the CRC actually calculated.
int rl_fw_verify(const uint8_t *base, uint32_t len, const rl_fw_trailer_t *tr,
                 uint32_t expect_len, uint32_t *computed);
// The second slot, base = the flash base, against the linker's own offset and length.
int rl_fw_verify_ext(const uint8_t *base, const rl_fw_ext_t *x, uint32_t expect_off,
                     uint32_t expect_len);
#endif
