// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_settings.c — settings record round-trip, CRC rejection, defaults,
// save-when-changed against the sim HAL's flash overlay.
#include <stdio.h>
#include <string.h>
#include "../../fw/rp2040/core/settings.h"
#include "../../fw/rp2040/core/flash_layout.h"
#include "../../fw/rp2040/core/volume.h"
#include "../../fw/rp2040/core/link_rx.h"

static uint8_t flash[0x22000]; static int writes;
void hal_flash_read(uint32_t off, uint8_t *b, uint32_t n) { for (uint32_t i = 0; i < n; i++) b[i] = off + i < sizeof flash ? flash[off + i] : 0xFF; }
int hal_flash_write_sector(uint32_t off, const uint8_t *b) { memcpy(flash + off, b, 4096); writes++; return 0; }
uint64_t hal_time_us(void) { return 0; }
int hal_uart_recv(uint32_t t) { (void)t; return -1; }
void bulk_write_halfword(uint32_t a, uint16_t h) { (void)a; (void)h; }

static int fails; 
#define CHECK(c, m) do { if (!(c)) { fails++; printf("FAIL: %s\n", m); } } while (0)
int main(void)
{
    memset(flash, 0xFF, sizeof flash);
    rl_settings_t s;
    settings_load(&s);
    CHECK(s.flags == RL_SETTINGS_DEFAULT_FLAGS && s.last_persona[0] == 0, "blank sector -> defaults");
    strcpy(s.last_persona, "sc55mk2"); s.flags = RL_SET_USB_VENDOR;
    CHECK(settings_save(&s) == 0 && writes == 1, "first save writes");
    CHECK(settings_save(&s) == 0 && writes == 1, "unchanged save does not write");
    rl_settings_t t; settings_load(&t);
    CHECK(t.flags == RL_SET_USB_VENDOR && strcmp(t.last_persona, "sc55mk2") == 0, "round trip");
    flash[RL_FLASH_SETTINGS_OFF + 13] ^= 1;                    // corrupt the name
    settings_load(&t);
    CHECK(t.flags == RL_SETTINGS_DEFAULT_FLAGS && t.last_persona[0] == 0, "bad crc -> defaults");
    uint8_t r[RL_SETTINGS_REC_LEN]; settings_encode(&s, r);
    CHECK(r[0] == 'R' && r[1] == 'L' && r[2] == 'S' && r[3] == 'T', "magic bytes");
    CHECK(r[4] == 2 && r[20] == RL_VOL_DEFAULT && r[21] == 0, "v2 layout: version 2, volume at 20, pad 0");

    // volume round trip + clamp
    s.volume = 100;
    CHECK(settings_save(&s) == 0, "save volume");
    settings_load(&t);
    CHECK(t.volume == 100 && t.flags == RL_SET_USB_VENDOR && strcmp(t.last_persona, "sc55mk2") == 0, "volume round trip");
    s.volume = 200; settings_encode(&s, r);
    CHECK(r[20] == 127, "encode clamps volume to 127");
    CHECK(settings_decode(r, &t) == 0 && t.volume == 127, "decode of clamped record");

    // a version-1 record (22 bytes, crc over 0..19) still decodes, volume = 127
    {
        uint8_t v1[RL_SETTINGS_V1_LEN];
        memset(v1, 0, sizeof v1);
        memcpy(v1, "RLST", 4); v1[4] = 1; v1[8] = RL_SET_USB_AUDIO;
        memcpy(v1 + 12, "mt32", 4);
        uint16_t c = 0xFFFF;
        for (int i = 0; i < 20; i++) c = link_crc16(c, v1[i]);
        v1[20] = (uint8_t)c; v1[21] = (uint8_t)(c >> 8);
        memset(flash + RL_FLASH_SETTINGS_OFF, 0xFF, 4096);
        memcpy(flash + RL_FLASH_SETTINGS_OFF, v1, sizeof v1);
        settings_load(&t);
        CHECK(t.flags == RL_SET_USB_AUDIO && strcmp(t.last_persona, "mt32") == 0 && t.volume == RL_VOL_DEFAULT,
              "v1 record upgrades in place (volume 127)");
        v1[13] ^= 1;
        memcpy(flash + RL_FLASH_SETTINGS_OFF, v1, sizeof v1);
        settings_load(&t);
        CHECK(t.last_persona[0] == 0, "corrupt v1 record -> defaults");
        // an unknown version is rejected
        uint8_t v9[RL_SETTINGS_REC_LEN]; settings_encode(&s, v9); v9[4] = 9;
        CHECK(settings_decode(v9, &t) != 0, "unknown version rejected");
    }
    printf("unit_settings: %s\n", fails ? "FAIL" : "ALL PASS");
    return fails ? 1 : 0;
}
