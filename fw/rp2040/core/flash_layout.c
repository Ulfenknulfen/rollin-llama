// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// flash_layout.c: manifest loader, persona descriptors from flash.
//
// The manifest (written by tools/rl_mkflash.py at RL_FLASH_MANIFEST_OFF)
// carries the actual offsets and lengths so firmware and flash image can't
// drift apart. Layout (little endian):
//   0x00 magic "RLFL"    0x04 version 4..8    0x08 u32 n_personas (1..9)
//   0x0C persona[n] of 80 bytes:
//        char name[8] (NUL-padded),
//        u32 bit_off, u32 bit_bytes, u32 n_images,
//        { u32 flash_off, u32 bytes, u32 hw_addr } images[4],
//        u32 sel_hw, u16 sel_val, u8 telem_fmt,
//        u8 codec (0x4B), u32 raw_bytes (0x4C)
//
// Versions 4 to 8 share this record layout; tools/rl_mkflash.py writes 8.
// Version 6 has room for seven records, version 7 for eight, 8 for nine; all keep the
// RLPH table at RL_PUSH_TBL_OFF_V6 (the records run past RL_PUSH_TBL_OFF). Any other
// version is refused here, so a firmware and image mismatch fails at load
// instead of pushing the wrong bytes at the FPGA. bit_bytes is the byte count
// stored in flash.
// =============================================================================
#include "flash_layout.h"
#include "rl_hal.h"

#define MANIFEST_MAGIC 0x4C464C52u     // "RLFL"
#define PERSONA_BYTES  80u

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static rl_image_t   images[RL_MAX_PERSONAS][RL_MAX_IMAGES];
static rl_persona_t personas[RL_MAX_PERSONAS];
static int          n_personas;

int rl_manifest_load(void)
{
    uint8_t buf[12 + RL_MAX_PERSONAS * PERSONA_BYTES];
    hal_flash_read(RL_FLASH_MANIFEST_OFF, buf, sizeof buf);
    uint32_t ver = rd32(buf + 4);
    if (rd32(buf) != MANIFEST_MAGIC || (ver < 4 || ver > 8))
        return -1;
    n_personas = (int)rd32(buf + 8);
    if (n_personas < 1 || n_personas > RL_MAX_PERSONAS) {
        n_personas = 0;
        return -1;
    }
    for (int p = 0; p < n_personas; p++) {
        const uint8_t *q = buf + 12 + p * PERSONA_BYTES;
        for (int c = 0; c < 8; c++) personas[p].name[c] = (char)q[c];
        personas[p].name[8]   = 0;
        personas[p].bit_off   = rd32(q + 8);
        personas[p].bit_bytes = rd32(q + 12);
        personas[p].n_images  = (int)rd32(q + 16);
        if (personas[p].n_images > RL_MAX_IMAGES) { n_personas = 0; return -1; }
        for (int i = 0; i < RL_MAX_IMAGES; i++) {
            images[p][i].flash_off = rd32(q + 20 + i * 12);
            images[p][i].bytes     = rd32(q + 24 + i * 12);
            images[p][i].hw_addr   = rd32(q + 28 + i * 12);
        }
        personas[p].images    = images[p];
        personas[p].push_hash = 0;
        /* GS Reset applies to the SC-55 family only: 0x51 mk1, 0x52 mk2,
           0x53 and 0x54 their instrumented builds. Not the MT-32/CM-32L
           (0x33-0x36) or gs2k (0x60): the message means nothing to them.
           Only the mk2 needs it (Master Tune starts off-centre from zeroed
           SRAM); for the mk1 it is a no-op in practice and kept for a
           uniform power-on state. See the struct comment. */
        personas[p].needs_gs_reset = (q[74] == 0x51 || q[74] == 0x52 ||
                                      q[74] == 0x53 || q[74] == 0x54);
        personas[p].sel_hw    = rd32(q + 68);
        personas[p].sel_val   = (uint16_t)(q[72] | (q[73] << 8));
        personas[p].telem_fmt = q[74];
        personas[p].bit_codec     = q[75];
        personas[p].bit_raw_bytes = rd32(q + 76);
    }

    /* Expected bulk-push hashes, from the table past the records. Absent or
     * short-changed leaves push_hash at 0, which persona.c reads as "this image
     * predates the table, skip the check" — an older image must still boot. */
    uint8_t tb[8 + RL_MAX_PERSONAS * 8];
    hal_flash_read(ver >= 6 ? RL_PUSH_TBL_OFF_V6 : RL_PUSH_TBL_OFF, tb, sizeof tb);
    if (rd32(tb) == RL_PUSH_TBL_MAGIC) {
        uint32_t cnt = rd32(tb + 4);
        if (cnt > (uint32_t)RL_MAX_PERSONAS) cnt = RL_MAX_PERSONAS;
        for (uint32_t p = 0; p < cnt && (int)p < n_personas; p++) {
            uint64_t v = 0;
            for (int b = 7; b >= 0; b--) v = (v << 8) | tb[8 + p * 8 + b];
            personas[p].push_hash = v;
        }
    }
    /* Resident map (RLRM, flash_layout.h). All-or-nothing: a table that does
     * not cover every persona leaves the whole map off. */
    for (int p = 0; p < n_personas; p++) {
        personas[p].ps_base_valid = 0; personas[p].ps_base_hw = 0;
        personas[p].ps_ext_hw = 0; personas[p].ps_volatile = 0;
        personas[p].hash_cold = personas[p].hash_warm = 0;
    }
    uint8_t rt[16 + RL_MAX_PERSONAS * 24];
    hal_flash_read(RL_RES_TBL_OFF, rt, sizeof rt);
    if (rd32(rt) == RL_RES_TBL_MAGIC && rd32(rt + 4) >= 1 && rd32(rt + 4) <= 3 &&
        rd32(rt + 8) >= (uint32_t)n_personas && rd32(rt + 8) <= RL_MAX_PERSONAS) {
        int ok = 1;
        for (int p = 0; p < n_personas; p++) {
            const uint8_t *e = rt + 16 + p * 24;
            uint32_t b = rd32(e);
            if (b & 0xFFFFu || b >= 0x800000u) { ok = 0; break; }
            personas[p].ps_base_hw = b;
            uint32_t x = rd32(e + 4);
            personas[p].ps_ext_hw = x & 0x7FFFFFFFu;
            personas[p].ps_volatile = rd32(rt + 4) >= 3 && (x >> 31);
            uint64_t hc = 0, hw = 0;
            for (int i = 7; i >= 0; i--) { hc = (hc << 8) | e[8 + i]; hw = (hw << 8) | e[16 + i]; }
            personas[p].hash_cold = hc;
            personas[p].hash_warm = hw;
        }
        for (int p = 0; p < n_personas; p++) personas[p].ps_base_valid = ok;
    }
    /* Solo-fill hashes (RLSH, flash_layout.h): only with the resident map,
     * all-or-nothing like it. */
    for (int p = 0; p < n_personas; p++) { personas[p].hash_solo = 0; personas[p].solo_valid = 0; }
    uint8_t sh[16 + RL_MAX_PERSONAS * 8];
    hal_flash_read(RL_SOLO_TBL_OFF, sh, sizeof sh);
    if (personas[0].ps_base_valid && rd32(sh) == RL_SOLO_TBL_MAGIC && rd32(sh + 4) == 1 &&
        rd32(sh + 8) >= (uint32_t)n_personas && rd32(sh + 8) <= RL_MAX_PERSONAS) {
        for (int p = 0; p < n_personas; p++) {
            uint64_t v = 0;
            for (int b = 7; b >= 0; b--) v = (v << 8) | sh[16 + p * 8 + b];
            personas[p].hash_solo = v;
            personas[p].solo_valid = v != 0;
        }
    }
    /* Firmware-table hashes (RLFT, flash_layout.h): per persona, the CRC-32 and
     * length its in-place table image must have. */
    for (int p = 0; p < n_personas; p++) {
        personas[p].fwtab_valid = 0; personas[p].fwtab_crc = personas[p].fwtab_bytes = 0;
    }
    uint8_t ft[16 + RL_MAX_PERSONAS * 8];
    hal_flash_read(RL_FWTAB_TBL_OFF, ft, sizeof ft);
    if (rd32(ft) == RL_FWTAB_TBL_MAGIC && rd32(ft + 4) == 1 &&
        rd32(ft + 8) >= (uint32_t)n_personas && rd32(ft + 8) <= RL_MAX_PERSONAS) {
        for (int p = 0; p < n_personas; p++) {
            personas[p].fwtab_crc = rd32(ft + 16 + 8 * p);
            personas[p].fwtab_bytes = rd32(ft + 20 + 8 * p);
            personas[p].fwtab_valid = personas[p].fwtab_bytes != 0;
        }
    }
    return 0;
}

int rl_manifest_count(void)
{
    return n_personas;
}

uint16_t rl_manifest_min_hw(void)
{
    /* RLVR: magic, fmt, version[32], git[24], date[16]; fmt 2 adds
     * u8 major, u8 minor at +0x50 (rl_mkflash.py). */
    uint8_t vb[0x52];
    hal_flash_read(RL_VER_BLK_OFF, vb, sizeof vb);
    if (rd32(vb) != RL_VER_BLK_MAGIC || rd32(vb + 4) < 2) return 0;
    return (uint16_t)(((uint16_t)vb[0x50] << 8) | vb[0x51]);
}

const rl_persona_t *rl_manifest_persona(int idx)
{
    if (n_personas == 0) return &personas[0];
    if (idx < 0) idx = 0;
    if (idx >= n_personas) idx = n_personas - 1;
    return &personas[idx];
}
