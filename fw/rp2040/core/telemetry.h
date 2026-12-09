// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef TELEMETRY_H
#define TELEMETRY_H
#include <stdint.h>
#define TELEMETRY_FRAME_LEN 43          // A5 + seq + 40 payload + csum
#define TELEMETRY_PAYLOAD(t) (&(t)->buf[2])   // 40 bytes, fmt byte first
typedef struct {
    uint8_t buf[TELEMETRY_FRAME_LEN];
    int     n;
    uint8_t seq, fmt;
} telemetry_t;
void telemetry_reset(telemetry_t *t);
int  telemetry_feed(telemetry_t *t, uint8_t b);
#endif
