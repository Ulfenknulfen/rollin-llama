// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// awe_fxdec.h: the AWE32 persona's effect decode. The EMU8000 runs its reverb
// and chorus as DSP microcode loaded through the init arrays; the card's
// effects unit (hdl/awe32/emu8k_fxu.sv) has the eight reverb rooms, the chorus
// and the two equaliser shelves built in, and takes their set-up as eight
// values. This follows the driver's register writes and finds which preset it
// loaded (as 86Box's EMU8000 does): what sim/awe32/emu8k_fx.c decodes, in the
// same order.
//   0 reverb preset 0..7, 1 chorus feedback, 2 chorus delay, 3 chorus depth,
//   4 chorus right-channel offset, 5 chorus LFO rate, 6 bass 0..11, 7 treble 0..11
// =============================================================================
#ifndef AWE_FXDEC_H
#define AWE_FXDEC_H
#include <stdint.h>

#define AWE_FX_N 8
void awe_fxdec_init(void);
void awe_fxdec_write(int port, int cmd, int hi, uint16_t val);
void awe_fxdec_state(uint32_t out[AWE_FX_N]);
#endif
