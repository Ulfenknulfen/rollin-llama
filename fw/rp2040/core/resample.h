// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// resample.h — stereo s16 sample-rate converter, persona rate -> RS_OUT_RATE.
//
// Feeds the UAC2 audio input at one fixed rate whatever persona is live
// (32000 Hz for mt32/cm32l/sc55mk1, 33103.45 Hz for the sc55mk2, 48000 =
// unity pass-through for gs2k), so the
// host never sees a rate change. Polyphase windowed-sinc (RS_TAPS input
// samples wide, table in resample_coef.h) with linear interpolation between
// adjacent phases; a Q32 phase accumulator steps by in_rate/out_rate, so
// any ratio works and the long-run output rate is exact. The bit-exact
// capture stream (vendor interface) does not pass through here.
//
// Cost on the RP2040 (M0+, 160 MHz): 48 taps x (2 channels + coefficient
// interpolation) x 48k frames/s, ~23-29 % of one core (1.5 x the 32-tap
// kernel's 15-19 %; scaled, not re-measured). Passband at fs 32000: flat to
// 12 kHz, -1.6 dB at 14 kHz, -13 dB at 15 kHz, -54 dB at 16 kHz; images of
// 14 kHz content below -78 dB. The steep edge is the point: a real MT-32's
// analog stage ends at 16 kHz, and the 32-tap kernel (-16 dB at 16 kHz) let
// the edge and its images through as a crackle on every attack. Latency 24
// input frames.
// =============================================================================
#ifndef RESAMPLE_H
#define RESAMPLE_H
#include <stdint.h>

#define RS_OUT_RATE 48000u
#define RS_HIST     64              // frames of history kept (>= RS_TAPS, power of 2)

typedef struct {
    int16_t  hist[RS_HIST][2];      // last RS_HIST input frames, ring
    uint8_t  wr;                    // ring write index (next slot)
    uint32_t step;                  // Q32: input frames per output frame
    uint32_t phase;                 // Q32 fraction of the next output within
                                    // the input stream, relative to the newest
                                    // history frame minus RS_TAPS/2
    uint32_t primed;                // input frames seen (kernel needs RS_TAPS)
} rs_t;

// (Re)start for an input rate given as rate x 100 (3310345 = 33,103.45 Hz).
void rs_init(rs_t *rs, uint32_t in_rate_x100);

// Push n interleaved stereo frames; writes the output frames that become
// computable into out (capacity max_out frames). Returns the number written.
// With max_out >= n * 48000 / in_rate + 2 nothing is ever dropped.
int  rs_push(rs_t *rs, const int16_t *in, int n, int16_t *out, int max_out);

// Frames the converter would emit per input frame, x1000 (diagnostics).
uint32_t rs_ratio_x1000(const rs_t *rs);

#endif
