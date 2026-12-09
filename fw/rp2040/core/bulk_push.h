// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef BULK_PUSH_H
#define BULK_PUSH_H
#include <stdint.h>
// hw_addr is a HALFWORD address in the card memory map (sc55mk1/mt32 maps differ).
void bulk_write(uint32_t hw_addr, const uint8_t *data, uint32_t nbytes);
void bulk_stream_begin(uint32_t hw_addr);
void bulk_stream(const uint8_t *data, uint32_t nbytes);
void bulk_stream_end(void);
void bulk_write_halfword(uint32_t hw_addr, uint16_t hw);
void bulk_done(void);
#endif
