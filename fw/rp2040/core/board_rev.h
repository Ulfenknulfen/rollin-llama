// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef BOARD_REV_H
#define BOARD_REV_H
#include <stdint.h>
// Board revision from the boot flash's JEDEC id (RDID, 9Fh): the one part
// that differs between revisions and that BOTH the firmware and the web
// flasher (in BOOTSEL, via an EXEC stub) can read without any provisioning.
//   W25Q128JV  EF 40 18  -> rev 1.0 (SDRAM board)
//   W25Q256JV  EF 40 19  -> rev 1.1 (PSRAM board, 32 MB flash)
// Returns (major << 8) | minor, or 0 for an unknown id (no gate applied).
uint16_t board_rev_from_jedec(uint32_t jedec);
#endif
