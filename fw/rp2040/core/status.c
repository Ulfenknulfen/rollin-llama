// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// status.c — card health consumer: telemetry -> LED color + failsafe mute.
//
// States and colors:
//   INIT/CONFIG   dim red, blinking 16 Hz   persona bring-up in progress
//   RUNNING mt32  blue
//   RUNNING cm32l cyan
//   RUNNING sc55mk1  green
//   RUNNING gs2k  amber
//   RUNNING BB_BTS  yellow, double blink
//   RUNNING BB_Beep rose (light pink), double blink (BB_BTS in Beep mode)
//   RUNNING OPL3    sky blue, double blink
//   RUNNING FB01    white, double blink
//   (these and breathing / double blink: the user's, if set, synthdef.h)
//   RUNNING other white          persona with an unrecognized manifest name
//   ERROR         red, steady    config failure, telemetry loss, link errors
//   HW_MISMATCH   red, 2 Hz      image built for a newer board revision
//   FW_CORRUPT    red, SOS       the firmware failed its own CRC-32 (fw_check.h)
//
// Failsafe: telemetry silence (> STATUS_TELEM_TIMEOUT_MS) or a rising bulk
// error count re-mutes the DAC and goes red — a wedged or misbehaving card
// should never be left driving the host's mixer.
// =============================================================================
#include "status.h"
#include "telemetry.h"
#include "rl_hal.h"
#include <string.h>

#define STATUS_TELEM_TIMEOUT_MS 500

static status_state_t state;
static int      cur_persona;      // STATUS_PERSONA_*
static uint32_t last_frame_ms;
static uint8_t  last_bulk_err;
static int      have_baseline;

// Palette, 0-255 per channel (HAL: 1/16 steps of that). These are MEASURED on the card, not nominal:
// the XL-1615RGBC-RF is heavily unbalanced, and not only because red sits
// behind a 620R ballast against 240R on green and blue. Red's die is about a
// quarter as bright as green's at equal current (datasheet 100-180 mcd vs
// 350-800), and its output collapses at the ~2.5 mA we run it at, where the
// efficiency curve has barely left the floor. Hence red 60 to green 16.
// Mixed colours are dimmed further so they don't outshine the single-channel
// ones. Scaling any channel on its own will break the match — treat a whole
// triple as one calibrated unit.
#define LED_RED     60,  0,  0
#define LED_GREEN    0, 16,  0
#define LED_BLUE     0,  0, 40
#define LED_CYAN     0, 10,  5
#define LED_WHITE   36, 16,  8   // the mix, not the three levels above: those look equally bright one by
                                 // one, and together lavender. Yellow (36, 16, 0) and cyan (0, 10, 5) give it
#define LED_PURPLE  40,  0, 16   // reserved for the SC-55 mk2 persona
#define LED_AMBER   60, 10,  0   // gs2k (PROVISIONAL: the red+green mix reads as two dies without a diffuser)
#define LED_YELLOW  36, 16,  0   // BB_BTS  (PROVISIONAL: check on the card)
// BeepBlaster personas: double blink, 100 ms units, MSB first:
// on 2, off 1, on 2, off 5 = one second per cycle.
#define BB_BITS     0x360ull             // 1101100000
#define BB_NBITS    10
#define BB_UNIT_MS  100
#define LED_ROSE    60,  5, 12   // BB_Beep (PROVISIONAL: red + a little green/blue, lighter than purple)
#define LED_SKY      6, 20, 60   // OPL3    (PROVISIONAL: lighter than the MT-32's blue; check on the card)
#define LED_VIOLET  24,  0, 60   // OPL3 with DMXOPL (PROVISIONAL: blue with some red, bluer than mk2 purple)
#define LED_ORANGE  60, 28,  0   // AWE32   (PROVISIONAL: between the gs2k's amber and yellow; check on the card)
#define LED_WINE    12,  1,  1   // FB01: #721510 through the LED's calibration, as a user colour would be (WHITE read as light green)

// Bring-up blink: dimmer than the error red on purpose, so a card that is
// merely working never reads as alarming, and so the two red states differ in
// level as well as in motion.
#define LED_BUSY    20,  0,  0
#define LED_BUSY_HZ 16
#define LED16(...)  LED16_(__VA_ARGS__)      // to the HAL's steps
#define LED16_(r, g, b) 16 * (r), 16 * (g), 16 * (b)

// SOS: dot = 1 unit on, dash = 3 on; 1 off within a letter, 3 between
// letters, 7 after the word. S(1.1.1) 2 O(111.111.111) 2 S(1.1.1) 7 = 35 steps.
#define SOS_BITS    0x547771500ull       // 10101000 11101110111000 1010100000000 (35 bits, MSB first)
#define SOS_NBITS   35
#define SOS_UNIT_MS 150

static int (*led_cfg)(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths);   // the user's LED settings (synthdef.c)
static int blinks;                // 0 = the double blink, else that many (status_set_blinks)
static uint8_t led_tenths = 10;   // the user's brightness, for the report
static int cur_blink;             // the effect shown: 1 = double blink
static uint8_t own[3]; static int is_own;   // the user's colour, 0..127 as on a screen

// A colour of the screen, 0..127 per channel, for the PWM: squared to light,
// each channel by its part in white, and the whole as bright as the palette
// has that hue (the first channel to reach its level alone, 60 / 16 / 40, sets
// the limit), so blue is not five times darker than on its own. In 1/16
// steps: whole ones shifted the hue of dark colours.
static void led_mix(const uint8_t c[3], uint16_t out[3])
{
    static const uint8_t white[3] = { LED_WHITE }, load[3] = { 240 * 36 / 60, 240 * 16 / 16, 240 * 8 / 40 };   // white in 1/240 of the limits
    uint32_t q = 0, m = 0;
    for (int i = 0; i < 3; i++) {
        uint32_t l = (uint32_t)c[i] * c[i];
        if (l > m) m = l;
        if (l * load[i] > q) q = l * load[i];
    }
    for (int i = 0; i < 3; i++) {
        uint64_t d = (uint64_t)q * (127 * 127);
        out[i] = q ? (uint16_t)(((uint64_t)(16 * 240 * white[i]) * c[i] * c[i] * m + d / 2) / d) : 0;
    }
}

// The running persona's colour for the PWM; returns 1 = double blink. The
// BeepBlaster and the OPL3 (one bitstream) blink by default: a steady red+green
// mix reads like gs2k amber on this LED. WHITE is "persona I do not know about".
static int led_now(uint16_t rgb[3])
{
    static const struct { uint8_t persona, blink, rgb[3]; } def[] = {
        { STATUS_PERSONA_SC55MK1,  0, { LED_GREEN } },
        { STATUS_PERSONA_MT32,     0, { LED_BLUE } },
        { STATUS_PERSONA_CM32L,    0, { LED_CYAN } },
        { STATUS_PERSONA_MK2,      0, { LED_PURPLE } },
        { STATUS_PERSONA_GS2K,     0, { LED_AMBER } },
        { STATUS_PERSONA_BB_BEEP,  1, { LED_ROSE } },
        { STATUS_PERSONA_BB_BTS,   1, { LED_YELLOW } },
        { STATUS_PERSONA_OPL3,     1, { LED_SKY } },
        { STATUS_PERSONA_OPL3_DMX, 1, { LED_VIOLET } },
        { STATUS_PERSONA_FB01,     1, { LED_WINE } },
        { STATUS_PERSONA_MU50,     0, { LED_GREEN } },
        { STATUS_PERSONA_AWE32,    0, { LED_ORANGE } },
    };
    static const uint8_t white[3] = { LED_WHITE };
    const uint8_t *pal = white;
    int blink = 0;
    for (unsigned i = 0; i < sizeof def / sizeof def[0]; i++)
        if (def[i].persona == cur_persona) { pal = def[i].rgb; blink = def[i].blink; }
    int kind = cur_persona == STATUS_PERSONA_OPL3_DMX ? STATUS_PERSONA_OPL3
             : cur_persona == STATUS_PERSONA_BB_BEEP ? STATUS_PERSONA_BB_BTS : cur_persona;
    int idle_ms = 3000, tenths = 10;
    is_own = led_cfg && led_cfg(kind, &blink, own, &idle_ms, &tenths);
    hal_led_idle_ms((uint32_t)idle_ms);
    led_tenths = (uint8_t)tenths;
    if (blink == 2) { memset(rgb, 0, 3 * sizeof rgb[0]); memset(own, 0, 3); is_own = 1; return 0; }   // off: dark, MIDI flashes too (reported as black)
    if (is_own) led_mix(own, rgb);
    else for (int i = 0; i < 3; i++) rgb[i] = (uint16_t)(16 * pal[i]);
    for (int i = 0; i < 3; i++) { // the user's brightness, own colour or not, squared as the breath; a lit channel stays lit
        int l = rgb[i] * tenths * tenths / 100;
        rgb[i] = (uint16_t)(l ? l : (is_own ? own[i] : pal[i]) != 0);
    }
    return blink;
}

static void show(void)
{
    uint16_t rgb[3];
    if (state != STATUS_RUNNING) hal_led_idle_ms(1500);   // an error's LED: none of the user's settings
    switch (state) {
    case STATUS_INIT:
    case STATUS_CONFIG:
        // Blinking red, not amber: the LED has no diffuser, so a red+green mix
        // reads as two separate lit dies rather than one amber dot. Blink also
        // separates "working" from the steady red of ERROR.
        hal_led_blink(LED16(LED_BUSY), LED_BUSY_HZ);
        break;
    case STATUS_RUNNING:
        // Two idle effects: the slow breath and the double blink. MIDI
        // traffic flashes either at full brightness (hal_pico.c).
        cur_blink = led_now(rgb);
        if (cur_blink && blinks) {      // n x (on 2, off 1 unit), then 4 more off: n = 2 is BB_BITS
            uint64_t bits = 0;
            for (int i = 0; i < blinks; i++) bits = bits << 3 | 6u;
            hal_led_pattern_midi(rgb[0], rgb[1], rgb[2], bits << 4, 3 * blinks + 4, BB_UNIT_MS);
        } else if (cur_blink) hal_led_pattern_midi(rgb[0], rgb[1], rgb[2], BB_BITS, BB_NBITS, BB_UNIT_MS);
        else           hal_led(rgb[0], rgb[1], rgb[2]);
        break;
    case STATUS_ERROR:   hal_led(LED16(LED_RED)); break;
    // Image declares a board revision newer than this one (RLVR min hw vs
    // the flash JEDEC id): distinct from ERROR (steady) and from the
    // bring-up blink (dim, 16 Hz) — full red at a slow 2 Hz.
    case STATUS_HW_MISMATCH: hal_led_blink(LED16(LED_RED), 2); break;
    // Firmware image failed its CRC (main.c, fw_check.h): Morse SOS in full
    // red, 150 ms unit — unmistakably "something is wrong with the box
    // itself", and unlike every other red state it is not persona-related.
    // Of course this only shows if the corruption spared the code that runs
    // the check and the LED; the flasher reads the same CRC over PICOBOOT.
    case STATUS_FW_CORRUPT: hal_led_pattern(LED16(LED_RED), SOS_BITS, SOS_NBITS, SOS_UNIT_MS); break;
    }
}

void status_set_led_cfg(int (*cfg)(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths)) { led_cfg = cfg; }
void status_set_blinks(int n) { blinks = n; }

void status_led_refresh(void)
{
    uint16_t rgb[3];
    if (state != STATUS_RUNNING) return;
    if (led_now(rgb) != cur_blink) show();
    else hal_led_recolour(rgb[0], rgb[1], rgb[2]);
}

// ---- the LED for a host ----------------------------------------------------------
static int led_stream, led_sent_ok;
static uint32_t led_lease, led_tick_ms;
static uint8_t led_sent[6];
static uint32_t led_sent_flash, led_sent_ms;

void status_led_cmd(uint8_t n, uint32_t now)
{
    if (n > 2) return;
    if (n == 2 || !led_stream) led_sent_ok = 0;
    led_stream = n != 0;
    led_lease = now;
}

void status_led_tick(uint32_t now)
{
    if (!led_stream) return;
    if (now - led_lease >= STATUS_LED_LEASE_MS) { led_stream = 0; return; }
    if (now - led_tick_ms < STATUS_LED_TICK_MS) return;
    led_tick_ms = now;
    int src = state != STATUS_RUNNING ? 0 : is_own ? 2 : 1;
    uint8_t phase; uint32_t flash;
    int what = hal_led_state(&phase, &flash);
    uint8_t m[12] = { 0xF0, 0x7D, 'R', 'L', 0x10, (uint8_t)(src | what << 2), 0, 0, 0, 0, src ? led_tenths : 10, 0xF7 };
    if (src == 2) memcpy(m + 7, own, 3);
    // only what is new: the host runs the breath and the blink itself
    int same = led_sent_ok && !memcmp(led_sent, m + 5, 6);
    if (same && (what != HAL_LED_MIDI || flash == led_sent_flash || now - led_sent_ms < STATUS_LED_FLASH_MS)) return;
    memcpy(led_sent, m + 5, 6);
    m[6] = phase;
    if (!hal_midi_reply_try(m, sizeof m)) { led_sent_ok = 0; return; }        // no room: the next tick
    led_sent_flash = flash; led_sent_ms = now;
    led_sent_ok = 1;
}

void status_init(void)
{
    state = STATUS_INIT;
    cur_persona = -1;
    last_frame_ms = hal_millis();
    have_baseline = 0;
    show();
}

void status_persona_starting(int persona)
{
    state = STATUS_CONFIG;
    cur_persona = persona;
    have_baseline = 0;
    last_frame_ms = hal_millis();
    show();
}

void status_persona_running(int persona)
{
    state = STATUS_RUNNING;
    cur_persona = persona;
    last_frame_ms = hal_millis();
    led_sent_ok = 0;             // the effect starts anew: tell the host
    show();
}

void status_hw_mismatch(void)
{
    state = STATUS_HW_MISMATCH;
    cur_persona = -1;
    show();
}

void status_fw_corrupt(void)
{
    state = STATUS_FW_CORRUPT;
    cur_persona = -1;
    show();
}

void status_error(void)
{
    if (state == STATUS_ERROR)
        return;
    state = STATUS_ERROR;
    hal_mute(1);                    // failsafe
    show();
}

status_state_t status_state(void) { return state; }

void status_telemetry_frame(const telemetry_t *t)
{
    const uint8_t *pl = TELEMETRY_PAYLOAD(t);
    last_frame_ms = hal_millis();
    if (!have_baseline) {
        last_bulk_err = pl[33];
        have_baseline = 1;
        return;
    }
    if (pl[33] != last_bulk_err) {  // link errors while running = trouble
        last_bulk_err = pl[33];
        status_error();
    }
}

void status_poll(void)
{
    if (state != STATUS_RUNNING)
        return;
    if ((uint32_t)(hal_millis() - last_frame_ms) > STATUS_TELEM_TIMEOUT_MS)
        status_error();
}
