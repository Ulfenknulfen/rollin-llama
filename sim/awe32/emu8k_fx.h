// SPDX-License-Identifier: GPL-2.0-or-later
// emu8k_fx.h: the EMU8000 in fixed point, the reference the HDL (hdl/awe32)
// matches bit for bit. See emu8k_fx.c.
#ifndef EMU8K_FX_H
#define EMU8K_FX_H
#include <stdint.h>

void emufx_init(const int16_t *rom, int rom_words, int16_t *ram, int ram_words);
// a register write as the card's ports take it: port 0..3 = DATA0, DATA1,
// DATA2, DATA3; cmd = register << 5 | channel; hi = the upper word of a
// doubleword register (DATA0 and CCCA: the 0x?22 address)
void emufx_write(int port, int cmd, int hi, uint16_t v);
// effect setup, what the init words decode to (emufx_write does it from the
// INITn / HWCFn words; the FPGA takes these values directly)
void emufx_fxcfg(int what, uint32_t v);
enum { FX_REVERB = 0, FX_CHO_FB, FX_CHO_DELAY, FX_CHO_DEPTH, FX_CHO_RIGHT, FX_CHO_LFO, FX_EQ_BASS, FX_EQ_TREBLE };
// one 44.1 kHz frame: l, r out (16 bit, saturated)
void emufx_frame(int16_t *l, int16_t *r);
// the tables, for the HDL ROMs (emufx_dump_tables writes them as hex)
void emufx_dump_tables(const char *dir);

#endif
