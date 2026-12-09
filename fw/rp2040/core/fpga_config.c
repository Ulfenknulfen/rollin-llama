// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// fpga_config.c: Spartan-7 slave-serial bitstream loading.
//
// Stored bitstreams only (flash_layout.h, RL_CODEC_STORED).
// Sequence per UG470 slave serial. Timing verified against DS189 v1.2
// Table 51 (-1 grade): T_PROGRAM >= 250 ns (our 1 us pulse: 4x margin),
// T_PL <= 5 ms program latency (INIT_B poll below allows 100 ms), slave
// F_SCCK <= 100 MHz with >= 2.5 ns high/low (bit-bang is orders below),
// DIN setup/hold 4.0/0.0 ns (>= 6 ns guaranteed by GPIO writes @160 MHz).
// Flow: pulse PROG_B low, wait INIT_B high (housecleaning), stream the
// bitstream MSB-first on DIN with CCLK, wait DONE, extra startup CCLKs.
// INIT_B dropping mid-stream = CRC error.
// =============================================================================
#include "fpga_config.h"
#include "flash_layout.h"
#include "rl_hal.h"

// Flash -> config port in chunks: hal_cfg_send stages into a DMA ring and
// returns once the PREVIOUS chunk's DMA is done, so the next flash read
// overlaps the port. 162 ms per 1.6 MB bitstream = the 80 Mbit/s port.
#define CHUNK 512

// Bring-up diagnostic: the last config attempt's outcome, readable over SWD.
// A failed config leaves no telemetry to ask (the fabric never came up), so
// without this the only signal is a red LED.
//   [0] status [1] codec [2] unused, always 0xFFFFFFFF [3] bytes to the port
//   [4] DONE at the abort  [5] milliseconds inside fpga_configure
//   [6] microseconds inside the flash reads  [7] microseconds inside hal_cfg_send
volatile uint32_t g_cfg_diag[8];

fpga_cfg_status_t fpga_configure(uint32_t flash_off, uint32_t nbytes,
                                 uint8_t codec, uint32_t raw_bytes)
{
    g_cfg_diag[0] = 0xFFFFFFFFu; g_cfg_diag[1] = codec;
    g_cfg_diag[2] = 0xFFFFFFFFu; g_cfg_diag[3] = 0;
    g_cfg_diag[4] = 0xFFFFFFFFu; g_cfg_diag[5] = 0xFFFFFFFFu;
    g_cfg_diag[6] = 0; g_cfg_diag[7] = 0;
    uint32_t t_start = hal_millis();
    // Stored bitstreams only; an image that names another codec is refused.
    (void)raw_bytes;
    if (codec != RL_CODEC_STORED) {
        g_cfg_diag[0] = FPGA_CFG_ERR_CODEC;
        return FPGA_CFG_ERR_CODEC;
    }

    hal_cfg_prog(1);
    hal_sleep_us(1);                   // >= T_PROGRAM (DS189: 250 ns min)
    hal_cfg_prog(0);

    // INIT_B high = cleared and ready (ms-scale on real silicon)
    int up = 0;
    for (uint32_t t = 0; t < 100000; t += 100) {
        if (hal_cfg_init_b()) { up = 1; break; }
        hal_sleep_us(100);
    }
    if (!up)
        return FPGA_CFG_ERR_INIT_TIMEOUT;

    {
        static uint8_t buf[CHUNK];
        for (uint32_t off = 0; off < nbytes; off += CHUNK) {
            uint32_t n = (nbytes - off < CHUNK) ? (nbytes - off) : CHUNK;
            uint32_t t0 = (uint32_t)hal_time_us();
            hal_flash_read(flash_off + off, buf, n);
            uint32_t t1 = (uint32_t)hal_time_us();
            hal_cfg_send(buf, n);
            g_cfg_diag[6] += t1 - t0;
            g_cfg_diag[7] += (uint32_t)hal_time_us() - t1;
            g_cfg_diag[3] += n;
            if (!hal_cfg_init_b()) {
                g_cfg_diag[4] = (uint32_t)hal_cfg_done();
                g_cfg_diag[0] = FPGA_CFG_ERR_CRC;
                return FPGA_CFG_ERR_CRC;   // INIT_B low mid-stream = CRC error
            }
        }
    }

    hal_cfg_sync();          // the last bits may still be in flight (DMA)

    // DONE + startup: keep clocking while waiting
    for (uint32_t t = 0; t < 10000; t += 8) {
        if (hal_cfg_done()) {
            hal_cfg_clocks(64);        // finish the startup sequence
            g_cfg_diag[0] = FPGA_CFG_OK;
            g_cfg_diag[5] = hal_millis() - t_start;
            return FPGA_CFG_OK;
        }
        hal_cfg_clocks(8);
    }
    g_cfg_diag[0] = FPGA_CFG_ERR_DONE_TIMEOUT;
    return FPGA_CFG_ERR_DONE_TIMEOUT;
}
