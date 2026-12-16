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
#endif
