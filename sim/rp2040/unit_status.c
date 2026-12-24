// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_status.c — host unit test for the status/LED state machine.
//
// The palette is calibrated to a badly unbalanced LED (see status.c), so these
// expectations are deliberately written as literal triples rather than derived
// from a single brightness constant: if someone "simplifies" the palette back
// into one scale factor, that is exactly the regression this should catch.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "../../fw/rp2040/core/status.h"
#include "../../fw/rp2040/core/rl_hal.h"

static uint32_t now;
static int led[3], blinking, blink_hz, muted = -1, failures;

uint32_t hal_millis(void) { return now; }
void hal_led(int r, int g, int b)
{
    led[0] = r; led[1] = g; led[2] = b; blinking = 0; blink_hz = 0;
}
void hal_led_blink(int r, int g, int b, int hz)
{
    led[0] = r; led[1] = g; led[2] = b; blinking = 1; blink_hz = hz;
}
static uint64_t pat_bits; static int pat_nbits, pat_unit;
void hal_led_pattern(int r, int g, int b, uint64_t bits, int nbits, int unit_ms)
{
    led[0] = r; led[1] = g; led[2] = b; blinking = 2; blink_hz = 0;
    pat_bits = bits; pat_nbits = nbits; pat_unit = unit_ms;
}
// blinking 3 = the pattern that MIDI activity flashes over (persona colours)
void hal_led_pattern_midi(int r, int g, int b, uint64_t bits, int nbits, int unit_ms)
{
    hal_led_pattern(r, g, b, bits, nbits, unit_ms);
    blinking = 3;
}
static int recolours; static uint8_t lvl; static uint8_t msg[16]; static int msgs, room = 1;
void hal_led_recolour(int r, int g, int b) { led[0] = r; led[1] = g; led[2] = b; recolours++; }
static int what; static uint32_t flash; int hal_led_state(uint8_t *p, uint32_t *f) { *p = lvl; *f = flash; return what; }
int hal_midi_reply_try(const uint8_t *m, unsigned n) { if (!room) return 0; memcpy(msg, m, n); msgs++; return 1; }
static int u_blink = -1, u_own; static uint8_t u_rgb[3]; static int u_kind;
static int u_idle = -1, u_tenths = -1, idle_now = 1500;
static int cfg(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths) { u_kind = kind; if (u_blink >= 0) *blink = u_blink; if (u_own) memcpy(rgb, u_rgb, 3); if (u_idle >= 0) *idle_ms = u_idle; if (u_tenths >= 0) *tenths = u_tenths; return u_own; }
void hal_led_idle_ms(uint32_t ms) { idle_now = (int)ms; }
void hal_mute(int m) { muted = m; }
void hal_uart_send(uint8_t b) { (void)b; }

// palette triples in 1/255, the HAL gets 1/16 steps of them
static int tol, unit = 16;
static void expect(const char *name, int r, int g, int b, int blink, int hz,
                   status_state_t st)
{
    r *= unit; g *= unit; b *= unit;
    if (abs(led[0] - r) > tol || abs(led[1] - g) > tol || abs(led[2] - b) > tol ||
        blinking != blink || blink_hz != hz || status_state() != st) {
        printf("FAIL %s: led=%d,%d,%d blink=%d hz=%d state=%d\n",
               name, led[0], led[1], led[2], blinking, blink_hz, status_state());
        failures++;
    } else printf("pass %s\n", name);
}
#define steady(n, r, g, b, st) expect(n, r, g, b, 0, 0, st)
#define blink(n, r, g, b, hz, st) expect(n, r, g, b, 1, hz, st)

static telemetry_t frame(uint8_t bulk_err)
{
    telemetry_t t;
    memset(&t, 0, sizeof t);
    TELEMETRY_PAYLOAD(&t)[33] = bulk_err;
    TELEMETRY_PAYLOAD(&t)[37] = 1;
    return t;
}

int main(void)
{
    now = 1000;
    status_init();
    blink("init-blinks-red", 20, 0, 0, 16, STATUS_INIT);

    status_persona_starting(STATUS_PERSONA_SC55MK1);
    blink("config-blinks-red", 20, 0, 0, 16, STATUS_CONFIG);

    status_persona_running(STATUS_PERSONA_SC55MK1);
    steady("sc55mk1-green", 0, 16, 0, STATUS_RUNNING);

    // healthy frames keep it green across time
    telemetry_t t = frame(0);
    for (int i = 0; i < 5; i++) { now += 200; status_telemetry_frame(&t); status_poll(); }
    steady("healthy-stays-green", 0, 16, 0, STATUS_RUNNING);

    // telemetry silence -> error + failsafe mute. Error red is STEADY and
    // BRIGHTER than the bring-up red: same hue, deliberately distinguishable.
    now += 600;
    status_poll();
    steady("silence-red", 60, 0, 0, STATUS_ERROR);
    if (muted != 1) { printf("FAIL silence-mutes\n"); failures++; } else printf("pass silence-mutes\n");

    status_persona_starting(STATUS_PERSONA_MT32);
    status_persona_running(STATUS_PERSONA_MT32);
    steady("mt32-blue", 0, 0, 40, STATUS_RUNNING);

    status_persona_running(STATUS_PERSONA_CM32L);
    steady("cm32l-cyan", 0, 10, 5, STATUS_RUNNING);

    status_persona_running(STATUS_PERSONA_MK2);
    steady("mk2-purple", 40, 0, 16, STATUS_RUNNING);

    status_persona_running(STATUS_PERSONA_BB_BEEP);
    expect("BB_Beep-rose-double-midi", 60, 5, 12, 3, 0, STATUS_RUNNING);
    if (pat_bits != 0x360 || pat_nbits != 10 || pat_unit != 100) { printf("FAIL bb-pattern\n"); failures++; }

    status_persona_running(STATUS_PERSONA_BB_BTS);
    expect("BB_BTS-yellow-double-midi", 36, 16, 0, 3, 0, STATUS_RUNNING);
    if (pat_bits != 0x360 || pat_nbits != 10 || pat_unit != 100) { printf("FAIL bb-pattern\n"); failures++; }

    status_persona_running(STATUS_PERSONA_OPL3);
    expect("OPL3-sky-double-midi", 6, 20, 60, 3, 0, STATUS_RUNNING);
    if (pat_bits != 0x360 || pat_nbits != 10 || pat_unit != 100) { printf("FAIL opl3-pattern\n"); failures++; }

    status_persona_running(STATUS_PERSONA_OPL3_DMX);
    expect("OPL3_DMX-violet-double-midi", 24, 0, 60, 3, 0, STATUS_RUNNING);
    if (pat_bits != 0x360 || pat_nbits != 10 || pat_unit != 100) { printf("FAIL opl3dmx-pattern\n"); failures++; }

    status_persona_running(STATUS_PERSONA_MU50);
    steady("MU50-green", 0, 16, 0, STATUS_RUNNING);
    status_persona_running(10);                        // the AWE32
    steady("awe32-orange", 60, 28, 0, STATUS_RUNNING);
    status_persona_running(11);                        // unrecognized manifest name (PSEL_KIND_UNKNOWN)
    steady("unknown-white", 36, 16, 8, STATUS_RUNNING);
    status_persona_running(STATUS_PERSONA_FB01);
    expect("FB01-wine-double-midi", 12, 1, 1, 3, 0, STATUS_RUNNING);

    // the user's LED settings: effect and colour on their own, live
    status_set_led_cfg(cfg);
    status_persona_running(STATUS_PERSONA_OPL3_DMX);
    if (u_kind != STATUS_PERSONA_OPL3) { printf("FAIL led-kind\n"); failures++; }
    u_blink = 0; status_led_refresh();
    steady("own-effect-breathe", 24, 0, 60, STATUS_RUNNING);
    u_own = 1; memset(u_rgb, 127, 3); recolours = 0; status_led_refresh();
    steady("own-colour-white", 36, 16, 8, STATUS_RUNNING);
    if (recolours != 1) { printf("FAIL recolour restarts the effect\n"); failures++; }
    u_rgb[0] = 0; u_rgb[1] = 5; u_rgb[2] = 64; status_led_refresh();
    unit = 1; steady("own-colour-dark-not-off", 0, 2, 163, STATUS_RUNNING);     // 1/16 steps from here
    // the palette's hues, picked as Web Llamero shows them, come out as the
    // palette has them (or as bright as the hue goes)
    { static const struct { const char *n; uint8_t c[3]; int w[3]; } h[] = {
          { "own-red", { 127, 0, 0 }, { 960, 0, 0 } }, { "own-green", { 0, 127, 0 }, { 0, 256, 0 } }, { "own-blue", { 0, 0, 127 }, { 0, 0, 640 } },
          { "own-yellow", { 127, 127, 0 }, { 576, 256, 0 } }, { "own-cyan", { 0, 127, 127 }, { 0, 256, 128 } },
          { "own-amber", { 127, 78, 0 }, { 960, 160, 0 } }, { "own-purple", { 95, 0, 127 }, { 960, 0, 384 } },
          { "own-dark-orange", { 32, 16, 0 }, { 61, 7, 0 } } };   // a sixteenth of { 60, 6.7, 0 }
      tol = 7;
      for (unsigned i = 0; i < sizeof h / sizeof h[0]; i++) { if (i == 7) tol = 0; memcpy(u_rgb, h[i].c, 3); status_led_refresh(); steady(h[i].n, h[i].w[0], h[i].w[1], h[i].w[2], STATUS_RUNNING); }
      tol = 0; }
    // brightness: tenths of every lit channel, a lit one stays lit; idle time to the HAL
    u_tenths = 5; u_idle = 7000; u_rgb[0] = 127; u_rgb[1] = 127; u_rgb[2] = 127; status_led_refresh();
    steady("own-brightness-half", 144, 64, 32, STATUS_RUNNING);
    if (idle_now != 7000) { printf("FAIL idle time\n"); failures++; }
    u_tenths = 1; u_rgb[0] = 0; u_rgb[1] = 5; u_rgb[2] = 64; status_led_refresh();
    steady("own-brightness-low-not-off", 0, 1, 1, STATUS_RUNNING);
    unit = 16;
    // off: dark, whatever the colour
    u_blink = 2; status_led_refresh();
    steady("own-off", 0, 0, 0, STATUS_RUNNING);
    // the OPL3's set by its blinks: n x 110, then 0000
    u_blink = 1; u_own = 0; u_tenths = -1; status_set_blinks(3); status_led_refresh();
    if (blinking != 3 || pat_bits != 0x1B60 || pat_nbits != 13 || pat_unit != 100) { printf("FAIL blinks-3 %llx %d\n", (unsigned long long)pat_bits, pat_nbits); failures++; }
    else printf("pass blinks-3\n");
    status_set_blinks(2); status_persona_running(STATUS_PERSONA_OPL3);
    if (pat_bits != 0x360 || pat_nbits != 10) { printf("FAIL blinks-2 = the double blink\n"); failures++; }
    status_set_blinks(0);
    // an error: none of the user's settings
    status_error();
    if (idle_now != 1500) { printf("FAIL error keeps the idle time\n"); failures++; }
    steady("error-red-full", 60, 0, 0, STATUS_ERROR);
    u_blink = 0; u_idle = -1; u_own = 1; u_rgb[0] = 0; u_rgb[1] = 5; u_rgb[2] = 64; status_persona_running(STATUS_PERSONA_OPL3_DMX);
    // the report: nothing unasked, on change only, again after a full ring, stops by itself
    now += 100; status_led_tick(now);
    if (msgs) { printf("FAIL led report unasked\n"); failures++; }
    lvl = 9; status_led_cmd(2, now); for (int i = 0; i < 100; i++) { now += 20; lvl++; status_led_tick(now); }
    { const uint8_t w[12] = { 0xF0, 0x7D, 'R', 'L', 0x10, 2, 10, 0, 5, 64, 10, 0xF7 };
      if (msgs != 1 || memcmp(msg, w, 12)) { printf("FAIL led report: the breath once (%d)\n", msgs); failures++; } }
    what = HAL_LED_MIDI; room = 0; now += 20; status_led_tick(now); room = 1; now += 20; status_led_tick(now);
    if (msgs != 2 || msg[5] != (2 | HAL_LED_MIDI << 2)) { printf("FAIL led report after a full ring\n"); failures++; }
    for (int i = 0; i < 50; i++) { now += 20; flash = now; status_led_tick(now); }
    if (msgs != 12) { printf("FAIL led flashes in 1 s: %d\n", msgs - 2); failures++; }
    what = 0; now += 20; status_led_tick(now); msgs = 11; status_persona_running(STATUS_PERSONA_MT32); now += 20; status_led_tick(now);
    if (msgs != 12) { printf("FAIL led report after a switch\n"); failures++; }
    now += 6000; what = 0; status_led_tick(now); now += 20; status_led_tick(now);
    if (msgs != 12) { printf("FAIL led report past its lease\n"); failures++; }
    u_blink = -1; u_own = 0;
    status_persona_running(STATUS_PERSONA_MT32);       // restore for the error leg
    t = frame(0); status_telemetry_frame(&t);          // baseline
    t = frame(3); status_telemetry_frame(&t);          // errors rose
    steady("bulkerr-red", 60, 0, 0, STATUS_ERROR);

    // firmware CRC failure: full red, Morse SOS (35 steps of 150 ms), and
    // no persona colour can be shown from it
    status_fw_corrupt();
    expect("fwcorrupt-sos", 60, 0, 0, 2, 0, STATUS_FW_CORRUPT);
    if (pat_bits != 0x547771500ull || pat_nbits != 35 || pat_unit != 150) {
        printf("FAIL fwcorrupt-pattern: %llx/%d/%d\n", (unsigned long long)pat_bits, pat_nbits, pat_unit);
        failures++;
    } else printf("pass fwcorrupt-pattern\n");

    if (failures) { printf("*** STATUS-UNIT FAIL (%d) ***\n", failures); return 1; }
    printf("*** STATUS-UNIT PASS ***\n");
    return 0;
}
