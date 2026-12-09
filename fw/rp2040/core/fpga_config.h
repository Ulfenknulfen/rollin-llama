// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef FPGA_CONFIG_H
#define FPGA_CONFIG_H
#include <stdint.h>
typedef enum {
    FPGA_CFG_OK = 0,
    FPGA_CFG_ERR_INIT_TIMEOUT,
    FPGA_CFG_ERR_CRC,
    FPGA_CFG_ERR_DONE_TIMEOUT,
    FPGA_CFG_ERR_CODEC,          // manifest names a codec other than stored
} fpga_cfg_status_t;

// Stream a stored bitstream from flash into the FPGA. nbytes is the byte
// count in flash; raw_bytes is ignored. Any codec other than RL_CODEC_STORED
// is refused up front with FPGA_CFG_ERR_CODEC. Pushing those bytes at the
// config port would fail later as an obscure CRC error.
fpga_cfg_status_t fpga_configure(uint32_t flash_off, uint32_t nbytes,
                                 uint8_t codec, uint32_t raw_bytes);
#endif
