// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#include "board_rev.h"
#include "flash_layout.h"

uint16_t board_rev_from_jedec(uint32_t jedec)
{
    switch (jedec & 0xFFFFFFu) {
    case 0xEF4018u: return RL_HW_REV_1_0;   // W25Q128JV
    case 0xEF4019u: return RL_HW_REV_1_1;   // W25Q256JV
    default:        return 0;
    }
}
