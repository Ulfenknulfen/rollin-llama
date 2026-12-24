// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// fw_check.c — see fw_check.h. Portable: compiled into the host unit test
// (sim/rp2040 unitfwcrc) against zlib.crc32 as well as into the firmware.
#include <string.h>
#include "fw_check.h"

static uint32_t table[256];
static int      table_ready;

static void make_table(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        table[i] = c;
    }
    table_ready = 1;
}

uint32_t rl_crc32(uint32_t crc, const uint8_t *p, uint32_t n)
{
    if (!table_ready) make_table();
    crc = ~crc;
    while (n--) crc = table[(crc ^ *p++) & 0xFF] ^ (crc >> 8);
    return ~crc;
}

int rl_fw_verify(const uint8_t *base, uint32_t len, const rl_fw_trailer_t *tr,
                 uint32_t expect_len, uint32_t *computed)
{
    if (computed) *computed = 0;
    if (tr->len == 0 || tr->len != len || (expect_len && tr->len != expect_len))
        return RL_FW_ERR_LEN;
    // the trailer's crc field must sit inside the image, and is hashed as zero
    const uint8_t *cp = (const uint8_t *)&tr->crc;
    if (cp < base || cp + 4 > base + len) return RL_FW_ERR_LEN;
    uint32_t before = (uint32_t)(cp - base);
    static const uint8_t zero[4];
    uint32_t c = rl_crc32(0, base, before);
    c = rl_crc32(c, zero, 4);
    c = rl_crc32(c, cp + 4, len - before - 4);
    if (computed) *computed = c;
    return c == tr->crc ? RL_FW_OK : RL_FW_ERR_CRC;
}

int rl_fw_verify_ext(const uint8_t *base, const rl_fw_ext_t *x, uint32_t expect_off, uint32_t expect_len)
{
    if (x->len == 0 || x->off != expect_off || x->len != expect_len) return RL_FW_ERR_EXT;
    return rl_crc32(0, base + x->off, x->len) == x->crc ? RL_FW_OK : RL_FW_ERR_EXT;
}
