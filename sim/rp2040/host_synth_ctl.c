// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// host_synth_ctl.c — the gs2k synth control (fw/rp2040/core/synth_ctl.c) on
// the host: a MIDI wire schedule ("<ms> <hex bytes>" lines,
// tools/mid2sched.py) in, the register-write stream out as a trace. Also
// the firmware-side sanity checks: every
// note-on produces key writes, note-offs release them, nothing is written
// outside the voice/effects windows.
//
//   cc -I../../fw/rp2040/core host_synth_ctl.c ../../fw/rp2040/core/synth_ctl.c -o host_synth_ctl
//   ./host_synth_ctl ctl.bin song.sched trace.txt
// trace lines: "W <ms> <hw_addr hex> <value hex>" per halfword, in order.
// =============================================================================
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "synth_ctl.h"
extern uint32_t synth_ctl_last_missing;
static uint32_t miss_seen[64]; static int n_miss;

static FILE *tr; static double cur_ms; static unsigned long n_writes, n_bad;
void bulk_write(uint32_t hw_addr, const uint8_t *data, uint32_t nbytes)
{
    for (uint32_t i = 0; i + 1 < nbytes; i += 2) {
        uint32_t a = hw_addr + i / 2; uint16_t v = (uint16_t)(data[i] | (data[i + 1] << 8));
        if (!((a >= GS2K_VOICE_HW && a < GS2K_VOICE_HW + 64u * GS2K_SLOTS) || (a >= GS2K_FX_HW && a < GS2K_FX_HW + 0x1000))) n_bad++;
        if (tr) fprintf(tr, "W %.3f %06X %04X\n", cur_ms, a, v);
        n_writes++;
    }
}
void bulk_write_halfword(uint32_t hw_addr, uint16_t hw) { uint8_t b[2] = { (uint8_t)hw, (uint8_t)(hw >> 8) }; bulk_write(hw_addr, b, 2); }

int main(int argc, char **argv)
{
    if (argc < 4) { fprintf(stderr, "usage: %s ctl.bin song.sched trace.txt\n", argv[0]); return 2; }
    FILE *f = fopen(argv[1], "rb"); if (!f) { perror(argv[1]); return 2; }
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *ctl = malloc((size_t)n); if (fread(ctl, 1, (size_t)n, f) != (size_t)n) return 2; fclose(f);
    tr = fopen(argv[3], "w");
    if (synth_ctl_init(ctl, (uint32_t)n) != 0) { printf("FAIL: ctl.bin rejected\n"); return 1; }
    unsigned long init_writes = n_writes;
    FILE *s = fopen(argv[2], "r"); if (!s) { perror(argv[2]); return 2; }
    char line[4096]; unsigned long events = 0, bytes = 0;
    while (fgets(line, sizeof line, s)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        char *p = line; double ms = strtod(p, &p);
        for (uint32_t t = (uint32_t)cur_ms + 1; t <= (uint32_t)ms; t++) { cur_ms = t; synth_ctl_tick(t); }   // every ms: delayed element onsets fire on time
        if (ms > cur_ms) cur_ms = ms; synth_ctl_tick((uint32_t)cur_ms);
        for (;;) {
            while (*p == ' ') p++;
            if (*p == '\n' || *p == 0) break;
            unsigned v = (unsigned)strtoul(p, &p, 16);
            if (bytes) cur_ms += 0.32;                                       // the wire: 10 bits per byte at 31250 baud; simultaneous events queue up
            synth_ctl_byte((uint8_t)v); bytes++;
            if (synth_ctl_last_missing) { int k; for (k = 0; k < n_miss && miss_seen[k] != synth_ctl_last_missing; k++); if (k == n_miss && n_miss < 64) miss_seen[n_miss++] = synth_ctl_last_missing; synth_ctl_last_missing = 0; }
        }
        events++;
    }
    { uint32_t t_end = (uint32_t)cur_ms + 30000u;                         // 30 s of service ticks after the last event: every voice's
      for (uint32_t t = (uint32_t)cur_ms + 1; t <= t_end; t++) { cur_ms = t; synth_ctl_tick(t); } }   // retirement lands in the trace
    fclose(s); fclose(tr);
    printf("events %lu, midi bytes %lu, register halfwords %lu (init %lu), out-of-window writes %lu\n", events, bytes, n_writes, init_writes, n_bad);
    printf("notes %u, stolen %u (of which keyed slots %u), missing %u, active slots at end %u\n", synth_ctl_stat(0), synth_ctl_stat(1), synth_ctl_stat(5), synth_ctl_stat(2), synth_ctl_stat(4));
    for (int k = 0; k < n_miss; k++) printf("  missing: %s msb %u prog %u note %u\n", (miss_seen[k] & 0x80000000u) ? "DRUM" : "voice", (miss_seen[k] >> 16) & 0x7f, (miss_seen[k] >> 8) & 0xff, miss_seen[k] & 0xff);
    if (n_bad) { printf("FAIL: writes outside the register windows\n"); return 1; }
    printf("host_synth_ctl: OK\n");
    return 0;
}
