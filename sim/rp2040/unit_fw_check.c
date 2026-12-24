// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_fw_check.c — host unit test for the firmware self-check (fw_check.h):
// rl_crc32 against zlib's crc32 (the reference the flasher and the tools
// use), and rl_fw_verify over a synthetic image with the trailer patched the
// way tools/rl_fwcrc.py does it.
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include <zlib.h>
#include "../../fw/rp2040/core/fw_check.h"

static int failures;
static void check(const char *n, int ok) { printf("%s %s\n", ok ? "pass" : "FAIL", n); if (!ok) failures++; }

int main(void)
{
    check("crc-check-value", rl_crc32(0, (const uint8_t *)"123456789", 9) == 0xCBF43926u);

    uint8_t *img = malloc(70000);
    uint32_t seed = 12345;
    for (int i = 0; i < 70000; i++) { seed = seed * 1103515245u + 12345u; img[i] = (uint8_t)(seed >> 16); }
    check("crc-matches-zlib", rl_crc32(0, img, 70000) == (uint32_t)crc32(0, img, 70000));
    // chained == one-shot
    uint32_t c = rl_crc32(0, img, 1000); c = rl_crc32(c, img + 1000, 69000);
    check("crc-chains", c == rl_crc32(0, img, 70000));

    // plant the trailer somewhere in the middle, patch like the build does
    uint32_t len = 64272;
    rl_fw_trailer_t *tr = (rl_fw_trailer_t *)(img + 20000);
    memset(tr, 0, sizeof *tr); memcpy(tr->magic, RL_FW_MAGIC, 16);
    check("unpatched-fails-len", rl_fw_verify(img, tr->len, tr, len, NULL) == RL_FW_ERR_LEN);
    tr->len = len; tr->crc = 0;
    uint32_t good = (uint32_t)crc32(0, img, len);          // crc field is 0 at this point
    check("zero-crc-fails-crc", rl_fw_verify(img, tr->len, tr, len, NULL) == RL_FW_ERR_CRC);
    tr->crc = good;
    uint32_t got = 0;
    check("patched-verifies", rl_fw_verify(img, tr->len, tr, len, &got) == RL_FW_OK && got == good);
    img[len - 1] ^= 1;
    check("flipped-last-byte-fails", rl_fw_verify(img, tr->len, tr, len, NULL) == RL_FW_ERR_CRC);
    img[len - 1] ^= 1;
    img[0] ^= 0x80;
    check("flipped-first-byte-fails", rl_fw_verify(img, tr->len, tr, len, NULL) == RL_FW_ERR_CRC);
    img[0] ^= 0x80;
    check("linker-extent-mismatch", rl_fw_verify(img, tr->len, tr, len + 4, NULL) == RL_FW_ERR_LEN);
    check("restored-verifies", rl_fw_verify(img, tr->len, tr, len, NULL) == RL_FW_OK);

    // the second slot, as the main image names it
    rl_fw_ext_t x = { RL_FW_EXT_MAGIC, 65536, 3000, (uint32_t)crc32(0, img + 65536, 3000) };
    check("ext-verifies", rl_fw_verify_ext(img, &x, 65536, 3000) == RL_FW_OK);
    check("ext-other-place-fails", rl_fw_verify_ext(img, &x, 65540, 3000) == RL_FW_ERR_EXT);
    check("ext-other-length-fails", rl_fw_verify_ext(img, &x, 65536, 3004) == RL_FW_ERR_EXT);
    img[65536 + 2999] ^= 1;
    check("ext-damaged-fails", rl_fw_verify_ext(img, &x, 65536, 3000) == RL_FW_ERR_EXT);
    x.len = 0;
    check("ext-unpatched-fails", rl_fw_verify_ext(img, &x, 65536, 0) == RL_FW_ERR_EXT);

    if (failures) { printf("*** FWCRC-UNIT FAIL (%d) ***\n", failures); return 1; }
    printf("*** FWCRC-UNIT PASS ***\n");
    return 0;
}
