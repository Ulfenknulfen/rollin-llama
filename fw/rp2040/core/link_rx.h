// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// link_rx.h — demux for the FPGA -> RP2040 service link (rl_uart TX).
//
// The link carries two interleaved streams, each self-delimiting:
//   0xA5  telemetry frame        43 bytes, byte-sum == 0       (telemetry.c)
//   0xA6  audio capture packet  137 bytes, CRC-16/CCITT-FALSE  (rl_audio_stream)
//   0xA7  audio checkpoint       31 bytes, CRC-16/CCITT-FALSE
//   0xA9  display write packet   72 bytes, CRC-16/CCITT-FALSE  (rl_disp_stream)
// Every frame/packet is validated HERE before anything downstream sees it,
// so telemetry consumers keep their byte-feed interface but can never be
// handed audio bytes (an 8-bit checksum would false-accept ~1 in 256 of
// those), and the packet sink only ever receives CRC-good packets.
//
// Feed raw link bytes with link_rx_feed(); pull the validated telemetry
// byte stream back out with link_rx_get(). Sync loss (a ring-buffer
// overrun, a corrupted byte) is recovered by rescanning from the byte after
// a failed sync — nothing is skipped that could have been a real boundary.
// =============================================================================
#ifndef LINK_RX_H
#define LINK_RX_H
#include <stdint.h>

#define LINK_TELEM_LEN   43
#define LINK_AUDIO_LEN   137
#define LINK_CKPT_LEN    31
#define LINK_DISP_LEN    72
#define LINK_RAM_LEN     69   /* 0xAA: the FB-01's RAM, 64 bytes a packet (fb01_bat.h) */

typedef void (*link_rx_sink_t)(const uint8_t *pkt, unsigned len);

typedef struct {
    uint32_t telem_frames;   // validated telemetry frames passed through
    uint32_t packets;        // CRC-good audio/checkpoint packets delivered
    uint32_t bad_sum;        // telemetry frames failing the byte-sum
    uint32_t bad_crc;        // packets failing CRC
    uint32_t junk;           // bytes dropped while hunting for a sync
} link_rx_stats_t;

void link_rx_init(void);
void link_rx_set_sink(link_rx_sink_t sink);   // audio/checkpoint/display packets
void link_rx_set_ram_sink(link_rx_sink_t sink);   // 0xAA, the FB-01's RAM: to it alone
void link_rx_feed(uint8_t b);                 // one raw link byte
int  link_rx_get(void);                       // next telemetry byte, or -1
const link_rx_stats_t *link_rx_stats(void);

// DAC-truth audio activity from the capture stream: CRC-good audio packets
// seen, and how many carried a non-zero sample. The packet payload is what
// the DAC plays (post-saturation), ~1 ms after the fact — unlike the FPGA's
// raw pre-saturation nz counter, which never rests on hardware.
void link_rx_audio_pkts(uint32_t *all, uint32_t *nz);

uint16_t link_crc16(uint16_t crc, uint8_t b); // CCITT-FALSE step (init 0xFFFF)

// Blocking read of the next TELEMETRY byte (pulls raw link bytes through the
// demux via hal_uart_recv until one emerges); -1 on timeout. This is what
// the boot/supervision loops use in place of the raw HAL call.
int link_recv(uint32_t timeout_us);

// Main-loop service: drain the raw bytes available right now through the
// demux, non-blocking. Call it every pass. One call stops when the ring is
// empty or after LINK_SERVICE_BUDGET_US (600 us, plus at most one packet's
// processing); a backlog drains over several passes, and the drain must keep
// up on average or the DMA ring laps (see link_rx.c). Then read telemetry
// with link_rx_get().
void link_rx_service(void);

// Discard everything received so far (demux queue + raw bytes behind it):
// the next telemetry frame to complete was built after this call.
void link_rx_flush(void);

// The same, but the display packets among it still reach the sink: what the
// persona drew while it booted is drawn once only (MT-32).
void link_rx_flush_audio(void);

#endif
