// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// bulk_push.c — dataset push over the quad bulk link.
//
// Frame format (proven in sim/bulk + on silicon):
//   [CMD][addr23..16][addr15..8][addr7..0][payload halfwords, LSB byte first]
// CMD 0xA5 = WRITE at halfword address, CMD 0x5A = DONE (no payload).
//
// PACING: the link has no wire flow control; the >=600 ns inter-halfword
// gap contract lives in hal_bulk_pair (see rl_hal.h) — PIO delay slots on
// the card, explicit waits in the sim HAL.
// =============================================================================
#include "bulk_push.h"
#include "rl_hal.h"

#define BULK_CMD_WRITE 0xA5
#define BULK_CMD_DONE  0x5A

static void frame_begin(uint8_t cmd, uint32_t hw_addr)
{
    hal_bulk_cs(1);
    hal_bulk_pair(cmd, (hw_addr >> 16) & 0xFF);
    hal_bulk_pair((hw_addr >> 8) & 0xFF, hw_addr & 0xFF);
}

static void frame_end(void)
{
    hal_bulk_cs(0);
}

// streaming variant: one WRITE frame fed in chunks (flash -> link)
void bulk_stream_begin(uint32_t hw_addr)
{
    frame_begin(BULK_CMD_WRITE, hw_addr);
}

void bulk_stream(const uint8_t *data, uint32_t nbytes)
{
    // Try the DMA block first — it is the whole reason the push overlaps with
    // the next flash read. It refuses anything not 4-aligned in both address
    // and length, and the sim HAL refuses everything, so the pair loop below
    // stays the correctness reference for both.
    uint32_t whole = nbytes & ~3u;
    uint32_t done  = 0;
    if (whole && hal_bulk_block(data, whole) == 0)
        done = whole;
    // callers keep chunks even-sized except possibly the last one
    for (uint32_t i = done; i < nbytes; i += 2)
        hal_bulk_pair(data[i], (i + 1 < nbytes) ? data[i + 1] : 0x00);
}

void bulk_stream_end(void)
{
    frame_end();
}

void bulk_write(uint32_t hw_addr, const uint8_t *data, uint32_t nbytes)
{
    bulk_stream_begin(hw_addr);
    bulk_stream(data, nbytes);
    bulk_stream_end();
}

void bulk_write_halfword(uint32_t hw_addr, uint16_t hw)
{
    uint8_t b[2] = { (uint8_t)(hw & 0xFF), (uint8_t)(hw >> 8) };
    bulk_write(hw_addr, b, 2);
}

void bulk_done(void)
{
    frame_begin(BULK_CMD_DONE, 0);
    frame_end();
}
