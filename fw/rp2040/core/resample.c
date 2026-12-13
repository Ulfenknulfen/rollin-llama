// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// resample.c — see resample.h.
//
// Geometry: the kernel row for fractional position f covers input frames
// n-(T/2-1) .. n+T/2 around the integer position n (T = RS_TAPS). An output
// frame at input position n + f is therefore computable once frame n+T/2
// has been pushed; the ring holds the last RS_HIST frames, so frame
// n-(T/2-1) is still there when n+T/2 arrives (RS_HIST >= RS_TAPS).
// =============================================================================
#include <string.h>
#include "resample.h"
#include "resample_coef.h"
#include "rl_hal.h"

// The kernel table is const (flash). The converter runs on core 0 inside the
// link drain, 48000 output frames/s x RS_TAPS coefficient pairs, so it reads
// its table and runs its code from SRAM: an XIP cache miss costs ~80 clocks
// and the main loop shares that cache with everything else. 4 KB.
static int16_t rs_coef_ram[RS_PHASES + 1][RS_TAPS];
static int rs_coef_ready;


void rs_init(rs_t *rs, uint32_t in_rate_x100)
{
    if (!rs_coef_ready) { memcpy(rs_coef_ram, rs_coef, sizeof rs_coef_ram); rs_coef_ready = 1; }
    for (int i = 0; i < RS_HIST; i++) rs->hist[i][0] = rs->hist[i][1] = 0;
    rs->wr = 0;
    rs->primed = 0;
    rs->phase = 0;
    // step = in/out in Q32: (in_x100 << 32) / (48000 * 100), done in 64-bit.
    // An input already at 48 kHz (gs2k) would make it 2^32: step 0 marks
    // UNITY and rs_push passes the frames through untouched (bit-exact).
    uint64_t st = ((uint64_t)in_rate_x100 << 32) / (RS_OUT_RATE * 100ull);
    rs->step = (st >> 32) ? 0u : (uint32_t)st;
}

uint32_t rs_ratio_x1000(const rs_t *rs)
{
    return rs->step ? (uint32_t)(((uint64_t)1000 << 32) / rs->step) : 1000u;
}

// One output frame at fractional position `phase` (Q32) relative to the
// oldest of the RS_TAPS frames ending at the newest frame. Coefficients are
// interpolated between the two neighbouring phase rows.
static inline void RL_RAMFUNC(emit)(const rs_t *rs, uint32_t phase, int16_t *out)
{
    uint32_t p_fix = (uint32_t)(((uint64_t)phase * RS_PHASES) >> 32);   // 0..RS_PHASES-1
    uint32_t frac  = (uint32_t)(((uint64_t)phase * RS_PHASES) & 0xFFFFFFFFu) >> 17; // Q15
    const int16_t *c0 = rs_coef_ram[p_fix], *c1 = rs_coef_ram[p_fix + 1];
    int32_t accl = 0, accr = 0;
    // newest frame is at wr-1; the kernel's last tap (j = +8) sits on it
    int idx = (rs->wr - RS_TAPS) & (RS_HIST - 1);
    for (int k = 0; k < RS_TAPS; k++) {
        int32_t c = c0[k] + (int32_t)(((int32_t)(c1[k] - c0[k]) * (int32_t)frac) >> 15);
        accl += c * rs->hist[idx][0];
        accr += c * rs->hist[idx][1];
        idx = (idx + 1) & (RS_HIST - 1);
    }
    accl = (accl + (1 << 14)) >> 15;
    accr = (accr + (1 << 14)) >> 15;
    if (accl >  32767) accl =  32767;
    if (accl < -32768) accl = -32768;
    if (accr >  32767) accr =  32767;
    if (accr < -32768) accr = -32768;
    out[0] = (int16_t)accl;
    out[1] = (int16_t)accr;
}

int RL_RAMFUNC(rs_push)(rs_t *rs, const int16_t *in, int n, int16_t *out, int max_out)
{
    int produced = 0;
    if (rs->step == 0) {                                 // unity: straight through
        for (int i = 0; i < n && produced < max_out; i++, produced++) {
            out[2 * produced] = in[2 * i]; out[2 * produced + 1] = in[2 * i + 1];
        }
        return produced;
    }
    for (int i = 0; i < n; i++) {
        rs->hist[rs->wr][0] = in[2 * i];
        rs->hist[rs->wr][1] = in[2 * i + 1];
        rs->wr = (uint8_t)((rs->wr + 1) & (RS_HIST - 1));
        if (rs->primed < RS_TAPS) { rs->primed++; continue; }
        // The newest frame completes every output whose position lies in
        // [n_new-HALF, n_new-HALF+1): phase (Q32, always < 1 frame here)
        // counts from there. Emit until the phase steps past this frame,
        // then carry the remainder to the next input.
        for (;;) {
            if (produced >= max_out) break;              // caller's buffer full: drop
            emit(rs, rs->phase, out + 2 * produced);
            produced++;
            uint64_t np = (uint64_t)rs->phase + rs->step;
            if (np >> 32) { rs->phase = (uint32_t)np; break; }   // wrapped: next frame
            rs->phase = (uint32_t)np;
        }
    }
    return produced;
}
