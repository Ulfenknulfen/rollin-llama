// SPDX-License-Identifier: GPL-2.0-or-later
// fb01_bat.c: see fb01_bat.h.
#include "fb01_bat.h"
#include "rl_hal.h"
#include "bulk_push.h"
#include "link_rx.h"
#include "fw_check.h"
#include <string.h>

#define MAXB       32768u
#define PAGES      256u          // one read-out: 16 KB in 64-byte packets
#define MAGIC      0x42464C52u   /* "RLFB" */
#define WAIT_MS    600           // a read-out: 256 packets of 69 bytes, ~60 ms next to the audio stream

const bat_desc_t FB01_BAT  = { RL_FLASH_FB01_BAT_OFF,  FB01_BAT_BYTES,  FB01_BAT_HW,  FB01_BAT_DUMP_HW };
const bat_desc_t JV880_BAT = { RL_FLASH_JV880_BAT_OFF, JV880_BAT_BYTES, JV880_BAT_HW, JV880_BAT_DUMP_HW };
#define HDR_OFF(d) ((d)->flash_off + (d)->bytes)

static uint8_t  img[MAXB] __attribute__((aligned(4)));
static uint8_t  sec[4096] __attribute__((aligned(4)));   // a sector to compare or write
static uint8_t  got[PAGES / 8];
static unsigned got_n, half;
static int      collecting, dirty;
static const bat_desc_t *running;
static uint32_t syx_ms, midi_ms;

static void svc_default(void) { link_rx_service(); hal_midi_pump(); }
static void (*svc)(void) = svc_default;
void fb01_bat_set_service(void (*fn)(void)) { svc = fn ? fn : svc_default; }

void fb01_bat_init(void) { collecting = dirty = 0; running = 0; got_n = 0; }

// run the service for ms milliseconds: drains what piled up behind a flash write
static void serve(uint32_t ms)
{
    uint32_t t0 = hal_millis();
    do svc(); while ((uint32_t)(hal_millis() - t0) < ms);
}

static uint32_t rd32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static int stored(const bat_desc_t *d, uint32_t *crc)
{
    uint8_t h[16];
    hal_flash_read(HDR_OFF(d), h, sizeof h);
    if (rd32(h) != MAGIC || rd32(h + 4) != 1 || rd32(h + 8) != d->bytes) return 0;
    *crc = rd32(h + 12);
    return 1;
}

static uint32_t flash_crc(const bat_desc_t *d)
{
    static uint8_t b[256] __attribute__((aligned(4)));
    uint32_t c = 0;
    for (uint32_t o = 0; o < d->bytes; o += sizeof b) {
        hal_flash_read(d->flash_off + o, b, sizeof b);
        c = rl_crc32(c, b, sizeof b);
    }
    return c;
}

int fb01_bat_image(const bat_desc_t *d, rl_image_t *im)
{
    uint32_t crc;
    if (!d || !stored(d, &crc) || flash_crc(d) != crc) return 0;
    im->flash_off = d->flash_off;
    im->bytes = d->bytes;
    im->hw_addr = d->hw;
    return 1;
}

void fb01_bat_running(const bat_desc_t *d) { running = d; }
const bat_desc_t *fb01_bat_current(void) { return running; }

int fb01_bat_stored(const bat_desc_t *d) { rl_image_t im; return fb01_bat_image(d, &im); }

void fb01_bat_tap(const uint8_t *b, uint16_t n)
{
    if (!running || !n) return;
    midi_ms = hal_millis();
    if (b[0] == 0xF0) { dirty = 1; syx_ms = midi_ms; }
}

void fb01_bat_packet(const uint8_t *p, unsigned n)
{
    if (!collecting || n != 69 || p[0] != 0xAA) return;
    unsigned pg = p[2];
    memcpy(img + half * 16384u + pg * 64, p + 3, 64);
    if (!(got[pg >> 3] >> (pg & 7) & 1)) { got[pg >> 3] |= (uint8_t)(1u << (pg & 7)); got_n++; }
}

// the RAM out of the card into img, 16 KB per request (the JV-880's NVRAM
// in two: dump_hw + 0 and + 1); 0 complete
static int read_out(const bat_desc_t *d)
{
    for (half = 0; half < d->bytes / 16384u; half++) {
        int ok = 0;
        for (int attempt = 0; attempt < 2 && !ok; attempt++) {
            memset(got, 0, sizeof got); got_n = 0; collecting = 1;
            bulk_write_halfword(d->dump_hw + half, 0);
            uint32_t t0 = hal_millis();
            while (got_n < PAGES && (uint32_t)(hal_millis() - t0) < WAIT_MS)
                svc();
            collecting = 0;
            ok = got_n == PAGES;
        }
        if (!ok) return -1;
    }
    return 0;
}

int fb01_bat_save(int force)
{
    const bat_desc_t *d = running;
    if (!d || (!dirty && !force)) return 0;
    if (read_out(d)) return -1;
    uint32_t crc_old = 0;
    int had = stored(d, &crc_old);
    for (uint32_t o = 0; o < d->bytes; o += sizeof sec) {   // only the sectors that differ
        hal_flash_read(d->flash_off + o, sec, sizeof sec);
        if (!memcmp(sec, img + o, sizeof sec)) continue;
        if (hal_flash_write_sector(d->flash_off + o, img + o)) return -2;
        serve(5);                       // the link and its telemetry between the sectors
    }
    uint32_t crc = rl_crc32(0, img, d->bytes);
    if (!had || crc != crc_old) {
        memset(sec, 0xFF, sizeof sec);
        const uint32_t h[4] = { MAGIC, 1, d->bytes, crc };
        memcpy(sec, h, sizeof h);
        if (hal_flash_write_sector(HDR_OFF(d), sec)) return -2;
        serve(5);
    }
    dirty = 0;
    return 0;
}

void fb01_bat_poll(uint32_t now)
{
    if (running && dirty && (uint32_t)(now - syx_ms) >= FB01_BAT_IDLE_MS && (uint32_t)(now - midi_ms) >= FB01_BAT_IDLE_MS)
        if (fb01_bat_save(0) < 0) syx_ms = now;     // failed: try again later
}

int fb01_bat_clear(const bat_desc_t *d)
{
    uint32_t crc;
    dirty = 0;
    if (!d || !stored(d, &crc)) return 0;
    memset(sec, 0xFF, sizeof sec);
    return hal_flash_write_sector(HDR_OFF(d), sec);
}
