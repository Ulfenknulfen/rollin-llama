// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef STATUS_H
#define STATUS_H
#include <stdint.h>
#include "telemetry.h"

typedef enum { STATUS_INIT, STATUS_CONFIG, STATUS_RUNNING, STATUS_ERROR,
               STATUS_HW_MISMATCH,                   // image needs a newer board
               STATUS_FW_CORRUPT } status_state_t;   // firmware failed its own CRC
#define STATUS_PERSONA_SC55MK1  0
#define STATUS_PERSONA_MT32  1
#define STATUS_PERSONA_CM32L 2
#define STATUS_PERSONA_MK2   3
#define STATUS_PERSONA_GS2K  4
#define STATUS_PERSONA_BB_BTS  5
#define STATUS_PERSONA_OPL3    7
#define STATUS_PERSONA_FB01    8
#define STATUS_PERSONA_MU50    9            // green, as the SC-55 mk1 whose place it takes
#define STATUS_PERSONA_AWE32  10            // orange
#define STATUS_PERSONA_OPL3_DMX 16          // the OPL3 with the DMXOPL bank: no manifest kind of its own
#define STATUS_PERSONA_BB_BEEP  17          // BB_BTS with Beep mode on: the same

void status_init(void);
void status_persona_starting(int persona);
void status_persona_running(int persona);
void status_error(void);
void status_hw_mismatch(void);       // slow red blink; only the flasher can fix it
void status_fw_corrupt(void);        // red SOS; reflash the firmware
void status_telemetry_frame(const telemetry_t *t);
void status_poll(void);
status_state_t status_state(void);
// the user's LED settings of a persona (synthdef_led), and: they changed, show them now
void status_set_led_cfg(int (*cfg)(int kind, int *blink, uint8_t rgb[3], int *idle_ms, int *tenths));
// the blink pattern's count: n short blinks, then a pause (the OPL3: its
// instrument set + 1); 0 = the double blink
void status_set_blinks(int n);
void status_led_refresh(void);
// What the LED does, for a host (the web flasher draws it), USB-MIDI only:
//   F0 7D 52 4C 10 <n> F7   host -> card: 2 = send now and when it changes,
//        1 = go on, 0 = stop; stops by itself after STATUS_LED_LEASE_MS
//   F0 7D 52 4C 10 <what> <phase> <r> <g> <b> <t> F7   card -> host: bits 0-1:
//        0 = red, a start or an error, 1 = the persona's own colour, 2 = the
//        user's (black: the LED off), r g b 0..127; bits 2-3: HAL_LED_*;
//        t the user's brightness in tenths (10 = full, always for red). Breath and blink are sent
//        once, with the phase 0..127, MIDI flashes at most every
//        STATUS_LED_FLASH_MS
#define STATUS_LED_LEASE_MS 5000
#define STATUS_LED_TICK_MS  20
#define STATUS_LED_FLASH_MS 100
void status_led_cmd(uint8_t n, uint32_t now_ms);
void status_led_tick(uint32_t now_ms);
#endif
