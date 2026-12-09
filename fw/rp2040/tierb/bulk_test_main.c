// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// bulk_test_main.c: bulk-link waveform smoke test. Push one known WRITE
// frame through the real PIO program, then idle. bulk_smoke.mjs reconstructs
// the frame from GP8-13 transitions and checks content + pacing.
#include "pico/stdlib.h"
#include "../core/rl_hal.h"
#include "../core/bulk_push.h"

void hal_bulk_init(void);

static const uint8_t payload[] = {
    0x11, 0x22, 0x33, 0x44, 0xAA, 0x55, 0xDE, 0xAD, 0xBE, 0xEF,
};

void hal_sys_init(void);
void hal_cfg_init(void);

int main(void)
{
    hal_sys_init();
    hal_cfg_init();
    hal_bulk_init();
    busy_wait_us(50);
    bulk_write(0x123456, payload, sizeof payload);
    while (1) tight_loop_contents();
}
