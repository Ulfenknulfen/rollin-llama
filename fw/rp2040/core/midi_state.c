// SPDX-License-Identifier: GPL-2.0-or-later
// midi_state.c: see midi_state.h.
#include "midi_state.h"
#include <string.h>

enum { K_B0, K_B32, K_PROG, K_VOL, K_PAN, K_EXPR, K_REV, K_CHO, K_N };
static const uint8_t cc_of[K_N] = { 0, 32, 0xFF, 7, 10, 11, 91, 93 };
static uint8_t val[16][K_N];
static uint8_t fx[16];          // GS 40 01 30..3F
static uint16_t set[16];        // bit k: val[c][k] seen; fx: bit i of fx_set
static uint16_t fx_set;

void midi_state_clear(void) { memset(set, 0, sizeof set); fx_set = 0; }

static int is_reset(const uint8_t *s, uint16_t n)
{
    if (n >= 10 && s[1] == 0x41 && s[3] == 0x16 && s[4] == 0x12 && s[5] == 0x7F) return 1;   // MT-32
    if (n == 11 && s[1] == 0x41 && s[3] == 0x42 && s[4] == 0x12 && s[5] == 0x40 && s[6] == 0x00 && s[7] == 0x7F) return 1;   // GS Reset
    return n == 6 && s[1] == 0x7E && s[3] == 0x09 && (s[4] == 0x01 || s[4] == 0x03);   // GM / GM2 System On
}

void midi_state_tap(const uint8_t *b, uint16_t n)
{
    if (!n) return;
    uint8_t st = b[0];
    if (st == 0xF0) {
        if (is_reset(b, n)) { midi_state_clear(); return; }
        // GS DT1, one or more bytes from 40 01 xx: the effect block 30..3F
        if (n >= 11 && b[1] == 0x41 && b[3] == 0x42 && b[4] == 0x12 && b[5] == 0x40 && b[6] == 0x01)
            for (int i = 0; i < n - 10; i++) {
                int a = b[7] + i;
                if (a < 0x30 || a > 0x3F || b[8 + i] >= 0x80) continue;
                // a macro (reverb 30, chorus 38) sets the rest of its block on
                // the synth: what was kept of that block is overwritten
                if (a == 0x30) fx_set &= (uint16_t)~0x00FEu;
                if (a == 0x38) fx_set &= (uint16_t)~0xFE00u;
                fx[a - 0x30] = b[8 + i]; fx_set |= (uint16_t)(1u << (a - 0x30));
            }
        return;
    }
    int c = st & 15;
    if ((st & 0xF0) == 0xC0 && n >= 2) { val[c][K_PROG] = b[1]; set[c] |= 1u << K_PROG; return; }
    if ((st & 0xF0) != 0xB0 || n < 3) return;
    if (b[1] == 121) { set[c] &= (uint16_t)~(1u << K_EXPR); return; }   // reset all controllers: expression back to full
    for (int k = 0; k < K_N; k++)
        if (cc_of[k] == b[1]) { val[c][k] = b[2]; set[c] |= (uint16_t)(1u << k); return; }
}

void midi_state_replay(void (*out)(const uint8_t *b, uint16_t n))
{
    for (int a = 0; a < 16; a++) {
        if (!(fx_set >> a & 1)) continue;
        uint8_t m[11] = { 0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x01, (uint8_t)(0x30 + a), fx[a], 0, 0xF7 };
        m[9] = (uint8_t)((128 - ((0x40 + 0x01 + m[7] + m[8]) & 127)) & 127);
        out(m, sizeof m);
    }
    for (int c = 0; c < 16; c++) {
        // the bank first: the program change takes it
        for (int k = 0; k < K_N; k++) {
            if (!(set[c] >> k & 1)) continue;
            if (k == K_PROG) { uint8_t m[2] = { (uint8_t)(0xC0 | c), val[c][k] }; out(m, 2); }
            else { uint8_t m[3] = { (uint8_t)(0xB0 | c), cc_of[k], val[c][k] }; out(m, 3); }
        }
    }
}
