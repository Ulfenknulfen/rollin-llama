// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// host_manifest_test.c: parse a REAL rl_mkflash.py image with the REAL
// firmware parser (fw/rp2040/core/flash_layout.c), on the host.
//
// A test that builds its own records checks the parser against itself. This
// one feeds the tool's own output to the firmware's own parser, so a layout
// disagreement between rl_mkflash.py and flash_layout.c (a record stride
// other than 80 bytes, a field at the wrong offset) shows up as a skewed
// persona. Nothing in here reimplements the layout.
//
//   cc -I../../fw/rp2040/core host_manifest_test.c \
//      ../../fw/rp2040/core/flash_layout.c -o host_manifest_test
//   ./host_manifest_test image.img [expected_persona_count]
// =============================================================================
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "flash_layout.h"

static FILE *g_img;

// the only HAL surface flash_layout.c needs
void hal_flash_read(uint32_t off, uint8_t *buf, uint32_t n)
{
    if (fseek(g_img, (long)off, SEEK_SET) != 0 || fread(buf, 1, n, g_img) != n) {
        fprintf(stderr, "image read failed at 0x%06X (%u bytes)\n", off, n);
        exit(2);
    }
}

uint32_t hal_flash_jedec_id(void) { return 0xEF4019u; }
int main(int argc, char **argv)
{
    if (argc < 2) { fprintf(stderr, "usage: %s image.img [n_expected]\n", argv[0]); return 2; }
    if (!(g_img = fopen(argv[1], "rb"))) { perror(argv[1]); return 2; }

    if (rl_manifest_load() != 0) {
        printf("FAIL  rl_manifest_load() rejected the image\n");
        return 1;
    }
    int n = rl_manifest_count(), bad = 0;
    printf("firmware parser: %d persona(s)\n", n);
    if (argc > 2 && n != atoi(argv[2])) {
        printf("FAIL  expected %s personas\n", argv[2]);
        bad++;
    }
    for (int i = 0; i < n; i++) {
        const rl_persona_t *p = rl_manifest_persona(i);
        printf("[%d] '%s'  bit @0x%06X %u B  codec=%u raw=%u  images=%d  "
               "sel_hw=0x%06X sel=0x%04X fmt=0x%02X\n",
               i, p->name, p->bit_off, p->bit_bytes, p->bit_codec,
               p->bit_raw_bytes, p->n_images, p->sel_hw, p->sel_val, p->telem_fmt);
        // a skewed record turns the name into binary; cheapest skew detector
        for (const char *c = p->name; *c; c++)
            if (*c < 32 || *c > 126) { printf("FAIL  persona %d name not printable\n", i); bad++; break; }
        // BB_BTS / BB_Beep / OPL3 carry no data images (the BeepBlaster's
        // firmware is in the bitstream, the OPL3's instruments in the RP2040
        // firmware); every other persona has at least one
        int bb = !strcmp(p->name, "BB_Beep") || !strcmp(p->name, "BB_BTS") || !strcmp(p->name, "OPL3");
        if (p->n_images < (bb ? 0 : 1) || p->n_images > RL_MAX_IMAGES || (bb && p->n_images)) {
            printf("FAIL  persona %d n_images=%d\n", i, p->n_images); bad++;
        }
        if (p->ps_base_valid)
            printf("      resident base 0x%06X  cold %016llx  warm %016llx\n", p->ps_base_hw,
                   (unsigned long long)p->hash_cold, (unsigned long long)p->hash_warm);
        if (p->bit_codec != RL_CODEC_STORED) {
            printf("FAIL  persona %d codec %u: the firmware boots stored bitstreams only\n",
                   i, p->bit_codec); bad++;
        }
        for (int k = 0; k < p->n_images; k++)
            printf("      image%d flash @0x%06X %u B -> hw 0x%06X\n",
                   k, p->images[k].flash_off, p->images[k].bytes, p->images[k].hw_addr);
    }
    printf(bad ? "\n%d problem(s)\n" : "\nfirmware parser agrees\n", bad);
    return bad ? 1 : 0;
}
