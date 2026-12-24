// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// fw_trailer.c — the firmware self-check trailer (fw_check.h), in a file of
// its own: len and crc are 0 in the source and patched into the linked ELF
// by tools/rl_fwcrc.py. Defining the const object in main.c let GCC fold
// the zero straight into the check, so the patched value was never read.
#include "../core/fw_check.h"

const rl_fw_trailer_t rl_fw_trailer __attribute__((used)) = { RL_FW_MAGIC, 0, 0 };
const rl_fw_ext_t     rl_fw_ext     __attribute__((used)) = { RL_FW_EXT_MAGIC, 0, 0, 0 };
