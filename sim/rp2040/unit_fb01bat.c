// unit_fb01bat.c: fb01_bat.c, the FB-01's battery, on a fake flash and a fake card.
#include <stdio.h>
#include <string.h>
#include "../../fw/rp2040/core/fb01_bat.h"
#include "../../fw/rp2040/core/link_rx.h"

static int failures;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL "); printf(__VA_ARGS__); printf("\n"); failures++; } } while (0)

static uint8_t flash[0x20000];           // 0xF40000.. as 0..
#define F(o) (flash + ((o) - RL_FLASH_FB01_BAT_OFF))
static int erases;
static uint32_t now;
uint32_t hal_millis(void) { return now; }
void hal_midi_pump(void) {}
void hal_flash_read(uint32_t off, uint8_t *b, uint32_t n) { memcpy(b, F(off), n); }
static int served, back_to_back;          // the save's service, and erases with none between
int hal_flash_write_sector(uint32_t off, const uint8_t *b)
{
    memcpy(F(off), b, 4096); erases++; now += 50;   // an erase: ~50 ms with core 1 parked
    if (!served) back_to_back++;
    served = 0;
    return 0;
}
uint32_t rl_crc32(uint32_t c, const uint8_t *p, uint32_t n)
{
    c = ~c;
    while (n--) { c ^= *p++; for (int k = 0; k < 8; k++) c = c & 1 ? (c >> 1) ^ 0xEDB88320u : c >> 1; }
    return ~c;
}
// the card: its RAM (the FB-01's 16 KB, or the JV-880's 32 KB in two
// halves), and what a dump request sends
static uint8_t ram[16384], jvram[32768];
static int dump_req, dump_half, drop_page = -1;
void bulk_write_halfword(uint32_t hw, uint16_t v)
{
    (void)v;
    if (hw == FB01_BAT_DUMP_HW) { dump_req = 1; dump_half = -1; }
    if (hw == JV880_BAT_DUMP_HW || hw == JV880_BAT_DUMP_HW + 1) { dump_req = 1; dump_half = hw & 1; }
}
void link_rx_service(void)
{
    now++;
    if (!dump_req) return;
    dump_req = 0;
    const uint8_t *src = dump_half < 0 ? ram : jvram + dump_half * 16384;
    for (int pg = 0; pg < 256; pg++) {
        if (pg == drop_page) continue;
        uint8_t p[69] = { 0xAA, (uint8_t)pg, (uint8_t)pg };
        memcpy(p + 3, src + pg * 64, 64);
        fb01_bat_packet(p, sizeof p);
    }
}

static int telem_runs;
static void my_service(void) { telem_runs++; served = 1; link_rx_service(); }

int main(void)
{
    memset(flash, 0xFF, sizeof flash);
    for (int i = 0; i < 16384; i++) ram[i] = (uint8_t)(i * 31 + 7);
    rl_image_t im;
    fb01_bat_init();
    CHECK(!fb01_bat_image(&FB01_BAT, &im) && !fb01_bat_stored(&FB01_BAT), "blank flash: no battery");
    const uint8_t note[] = { 0x90, 60, 100 }, syx[] = { 0xF0, 0x43, 0x10, 0x15, 0x00, 0x03, 0xF7 };
    fb01_bat_tap(syx, sizeof syx);
    CHECK(fb01_bat_save(0) == 0 && erases == 0, "not running: SysEx counts for nothing, nothing saved");
    fb01_bat_running(&FB01_BAT);
    fb01_bat_tap(note, sizeof note);
    CHECK(fb01_bat_save(0) == 0 && erases == 0, "notes only: nothing saved");
    fb01_bat_tap(syx, sizeof syx);
    CHECK(fb01_bat_save(0) == 0 && erases == 5, "SysEx: four sectors and the header (%d)", erases);
    CHECK(fb01_bat_image(&FB01_BAT, &im) && im.flash_off == RL_FLASH_FB01_BAT_OFF && im.bytes == 16384 && im.hw_addr == 0x704000 && !memcmp(F(RL_FLASH_FB01_BAT_OFF), ram, 16384),
          "the image: the card's RAM, pushed to 0x704000");
    erases = 0; fb01_bat_tap(syx, sizeof syx);
    CHECK(fb01_bat_save(0) == 0 && erases == 0, "the same RAM again: no flash write");
    ram[9000] ^= 0x55; fb01_bat_tap(syx, sizeof syx);
    CHECK(fb01_bat_save(0) == 0 && erases == 2, "one byte: its sector and the header (%d)", erases);
    CHECK(fb01_bat_image(&FB01_BAT, &im), "still there");
    // a lost packet: twice tried, nothing written
    erases = 0; ram[100] ^= 1; drop_page = 7; fb01_bat_tap(syx, sizeof syx);
    CHECK(fb01_bat_save(0) < 0 && erases == 0, "a packet missing: nothing written");
    drop_page = -1;
    // the idle save: 10 s after the last SysEx and the last MIDI
    now = 1000; fb01_bat_tap(syx, sizeof syx); now = 5000; fb01_bat_tap(note, sizeof note);
    erases = 0; now = 12000; fb01_bat_poll(now); CHECK(erases == 0, "MIDI 7 s ago: not yet");
    now = 15100; fb01_bat_poll(now); CHECK(erases == 2, "10 s quiet: saved (%d)", erases);
    erases = 0; now = 40000; fb01_bat_poll(now); CHECK(erases == 0, "saved: nothing more");
    // a damaged image is no battery
    F(RL_FLASH_FB01_BAT_OFF)[5] ^= 1; CHECK(!fb01_bat_image(&FB01_BAT, &im), "a damaged image: no battery");
    F(RL_FLASH_FB01_BAT_OFF)[5] ^= 1; CHECK(fb01_bat_image(&FB01_BAT, &im), "repaired: there again");
    // forced save without SysEx (the host's "save now")
    erases = 0; ram[200] ^= 1; CHECK(fb01_bat_save(1) == 0 && erases == 2, "save now: written without SysEx");
    // the service: the main loop's link drain (telemetry for the status failsafe) runs while it waits and after every sector
    fb01_bat_set_service(my_service);
    erases = 0; telem_runs = 0; back_to_back = 0; served = 1;
    for (int i = 0; i < 16384; i += 4096) ram[i] ^= 1;
    uint32_t t0 = now;
    CHECK(fb01_bat_save(1) == 0 && erases == 5, "five sectors (%d)", erases);
    CHECK(telem_runs > 5 && back_to_back == 0 && served, "the service between all sectors and after the last (%d runs, %d back to back)", telem_runs, back_to_back);
    CHECK(now - t0 < 500, "a whole save well under the failsafe's 500 ms per gap (%u ms total)", now - t0);
    fb01_bat_set_service(0);
    // out with the battery
    CHECK(fb01_bat_clear(&FB01_BAT) == 0 && !fb01_bat_image(&FB01_BAT, &im) && !fb01_bat_stored(&FB01_BAT), "taken out");
    erases = 0; CHECK(fb01_bat_clear(&FB01_BAT) == 0 && erases == 0, "out twice: no write");
    // the JV-880: 32 KB, read out in two halves, kept at its own place
    for (int i = 0; i < 32768; i++) jvram[i] = (uint8_t)(i * 13 + (i >> 9));
    CHECK(!fb01_bat_stored(&JV880_BAT), "JV-880: no battery yet");
    fb01_bat_running(&JV880_BAT);
    erases = 0; CHECK(fb01_bat_save(1) == 0 && erases == 9, "JV-880: eight sectors and the header (%d)", erases);
    CHECK(fb01_bat_image(&JV880_BAT, &im) && im.flash_off == RL_FLASH_JV880_BAT_OFF && im.bytes == 32768 && im.hw_addr == 0x710000
          && !memcmp(F(RL_FLASH_JV880_BAT_OFF), jvram, 32768), "JV-880: both halves, pushed to 0x710000");
    jvram[20000] ^= 1; erases = 0;
    CHECK(fb01_bat_save(1) == 0 && erases == 2 && !memcmp(F(RL_FLASH_JV880_BAT_OFF), jvram, 32768), "JV-880: a byte in the high half: its sector and the header (%d)", erases);
    drop_page = 9; erases = 0; jvram[30000] ^= 1;
    CHECK(fb01_bat_save(1) < 0 && erases == 0, "JV-880: a packet missing: nothing written");
    drop_page = -1;
    CHECK(fb01_bat_clear(&JV880_BAT) == 0 && !fb01_bat_stored(&JV880_BAT) && !fb01_bat_stored(&FB01_BAT), "JV-880 out, the FB-01's stays out");
    printf(failures ? "UNIT FB01BAT: %d FAILED\n" : "UNIT FB01BAT: all pass\n", failures);
    return failures != 0;
}
