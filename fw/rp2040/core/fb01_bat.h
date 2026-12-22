// SPDX-License-Identifier: GPL-2.0-or-later
// fb01_bat.h — the FB-01's battery: its 16 KB RAM kept in the board's flash;
// the MU50's 64 KB RAM the same way (MU50_BAT: read out in four quarters).
//
// The original keeps its configurations, voice banks and settings in a RAM
// with a battery. The persona's RAM is block RAM in the FPGA: before every
// start of the FB01 persona the board pushes back the RAM it read out the
// last time (persona.c, through fb01_bat_image), and the FB-01 starts as one
// with a full battery. Read out (hdl/fb01/fb_ram_dump.sv, 0xAA packets on
// the link) and stored in flash:
//   - when the board switches away from the FB01 persona, and
//   - FB01_BAT_IDLE_MS after the last SysEx to it, if no MIDI came meanwhile,
// both only when SysEx went to it since the last save (notes alone change
// nothing worth keeping), and in flash only the 4 KB sectors that differ.
// fb01_bat_clear() takes the battery out: the next start is as after a dead
// one. A full recovery UF2 blanks it too.
//
// Flash: RL_FLASH_FB01_BAT_OFF, 16 KB of RAM image, then one sector of header
// { "RLFB", u32 fmt 1, u32 bytes 16384, u32 crc32 of the image } written last,
// so a save cut short leaves the old header (crc no longer matches: no
// battery) rather than a half-new image under a valid one.
#ifndef FB01_BAT_H
#define FB01_BAT_H
#include <stdint.h>
#include "flash_layout.h"

#define FB01_BAT_BYTES    16384u
#define FB01_BAT_HW       0x704000u     /* rl_top_bb: the RAM, 8 K halfwords */
#define FB01_BAT_DUMP_HW  0x706000u     /* rl_top_bb: a write sends the RAM out */
#define FB01_BAT_IDLE_MS  10000u
#define MU50_BAT_BYTES    65536u
#define MU50_BAT_HW       0x710000u     /* mu50_card: the RAM image, 32 K halfwords (MAME's nvram file) */
#define MU50_BAT_DUMP_HW  0x718000u     /* mu50_card: + 0..3 sends that 16 KB quarter out */

// one battery: where it is kept, how big, where it is pushed, how read out
typedef struct { uint32_t flash_off, bytes, hw, dump_hw; } bat_desc_t;
extern const bat_desc_t FB01_BAT, MU50_BAT;

void fb01_bat_init(void);
// What a save runs while it waits and between its flash sectors: the link
// (with the telemetry the status failsafe watches, which goes red after
// 500 ms without a frame) and the MIDI inputs. Default: link_rx_service and
// hal_midi_pump alone.
void fb01_bat_set_service(void (*fn)(void));
// 1: a stored RAM; *im is the image to push (flash_off, bytes, hw_addr)
int  fb01_bat_image(const bat_desc_t *d, rl_image_t *im);
// the merge's tap: SysEx while the FB01 runs makes the RAM worth saving;
// every message counts as MIDI for the idle time
void fb01_bat_tap(const uint8_t *b, uint16_t n);
// the persona with this battery runs (and gets the MIDI); 0: none
void fb01_bat_running(const bat_desc_t *d);
const bat_desc_t *fb01_bat_current(void);
// a 0xAA link packet (link_rx)
void fb01_bat_packet(const uint8_t *p, unsigned n);
// the main loop: the idle save. now = hal_millis()
void fb01_bat_poll(uint32_t now);
// 1: a stored RAM
int  fb01_bat_stored(const bat_desc_t *d);
// read out and store now, if worth it (force: even without SysEx since the
// last save). 0 stored or nothing to do, < 0 the read-out failed.
int  fb01_bat_save(int force);
// the battery out: no stored RAM any more
int  fb01_bat_clear(const bat_desc_t *d);
#endif
