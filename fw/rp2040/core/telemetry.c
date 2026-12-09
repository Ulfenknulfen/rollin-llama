// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// telemetry.c — incremental parser for the FPGA's UART telemetry frames.
//
// Frame: [0xA5][seq][40-byte payload][csum], byte-sum of all 43 bytes == 0.
// Feed bytes as they arrive; returns 1 exactly when a valid frame completes.
// =============================================================================
#include "telemetry.h"

void telemetry_reset(telemetry_t *t) { t->n = 0; }

int telemetry_feed(telemetry_t *t, uint8_t b)
{
    if (t->n == 0 && b != 0xA5)
        return 0;                       // hunt for sync
    t->buf[t->n++] = b;
    if (t->n < TELEMETRY_FRAME_LEN)
        return 0;
    t->n = 0;
    uint8_t sum = 0;
    for (int i = 0; i < TELEMETRY_FRAME_LEN; i++)
        sum += t->buf[i];
    if (sum != 0)
        return 0;                       // bad csum: resync from scratch
    t->seq = t->buf[1];
    t->fmt = t->buf[2];
    return 1;
}
