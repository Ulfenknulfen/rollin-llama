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

#define STATUS_TELEM_TIMEOUT_MS 500

static status_state_t state;
static int      cur_persona;      // STATUS_PERSONA_*
static uint32_t last_frame_ms;
static uint8_t  last_bulk_err;
static int      have_baseline;

// Palette, 0-255 per channel. These are MEASURED on the card, not nominal:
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
#define LED_WHITE   60, 16, 40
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

// Bring-up blink: dimmer than the error red on purpose, so a card that is
// merely working never reads as alarming, and so the two red states differ in
// level as well as in motion.
#define LED_BUSY    20,  0,  0
#define LED_BUSY_HZ 16

// SOS: dot = 1 unit on, dash = 3 on; 1 off within a letter, 3 between
// letters, 7 after the word. S(1.1.1) 2 O(111.111.111) 2 S(1.1.1) 7 = 35 steps.
#define SOS_BITS    0x547771500ull       // 10101000 11101110111000 1010100000000 (35 bits, MSB first)
#define SOS_NBITS   35
#define SOS_UNIT_MS 150

static void show(void)
{
    switch (state) {
    case STATUS_INIT:
    case STATUS_CONFIG:
        // Blinking red, not amber: the LED has no diffuser, so a red+green mix
        // reads as two separate lit dies rather than one amber dot. Blink also
        // separates "working" from the steady red of ERROR.
        hal_led_blink(LED_BUSY, LED_BUSY_HZ);
        break;
    case STATUS_RUNNING:
        switch (cur_persona) {
        case STATUS_PERSONA_SC55MK1:  hal_led(LED_GREEN); break;
        case STATUS_PERSONA_MT32:  hal_led(LED_BLUE);  break;
        case STATUS_PERSONA_CM32L: hal_led(LED_CYAN);  break;
        case STATUS_PERSONA_MK2:   hal_led(LED_PURPLE); break;
        case STATUS_PERSONA_GS2K:  hal_led(LED_AMBER); break;
        // The BeepBlaster personas double-blink: a steady red+green mix reads
        // like gs2k amber on this LED, and no other state uses this rhythm.
        // The blink is at 65 % brightness (hal_pico.c LED_PAT_GAIN); MIDI
        // traffic flashes them at full brightness like the other personas.
        case STATUS_PERSONA_BB_BEEP: hal_led_pattern_midi(LED_ROSE, BB_BITS, BB_NBITS, BB_UNIT_MS); break;
        case STATUS_PERSONA_BB_BTS:  hal_led_pattern_midi(LED_YELLOW, BB_BITS, BB_NBITS, BB_UNIT_MS); break;
        // OPL3 shares the BeepBlaster's bitstream and its rhythm
        case STATUS_PERSONA_OPL3:    hal_led_pattern_midi(LED_SKY, BB_BITS, BB_NBITS, BB_UNIT_MS); break;
        case STATUS_PERSONA_OPL3_DMX: hal_led_pattern_midi(LED_VIOLET, BB_BITS, BB_NBITS, BB_UNIT_MS); break;
        // WHITE is now genuinely "persona I do not know about": mk2 shipped
        // as index 3 and fell through to it, because the colour was reserved
        // in the palette but never given a case.
        default:                   hal_led(LED_WHITE); break;
        }
        break;
    case STATUS_ERROR:   hal_led(LED_RED); break;
    // Image declares a board revision newer than this one (RLVR min hw vs
    // the flash JEDEC id): distinct from ERROR (steady) and from the
    // bring-up blink (dim, 16 Hz) — full red at a slow 2 Hz.
    case STATUS_HW_MISMATCH: hal_led_blink(LED_RED, 2); break;
    // Firmware image failed its CRC (main.c, fw_check.h): Morse SOS in full
    // red, 150 ms unit — unmistakably "something is wrong with the box
    // itself", and unlike every other red state it is not persona-related.
    // Of course this only shows if the corruption spared the code that runs
    // the check and the LED; the flasher reads the same CRC over PICOBOOT.
    case STATUS_FW_CORRUPT: hal_led_pattern(LED_RED, SOS_BITS, SOS_NBITS, SOS_UNIT_MS); break;
    }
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
