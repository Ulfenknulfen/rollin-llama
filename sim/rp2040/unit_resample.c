// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// unit_resample.c — the 48 kHz converter measured on host: output count vs
// the exact ratio, passband flatness + DC, image/alias level for a tone
// near the top of the band, at both persona rates.
#include <stdio.h>
#include <math.h>
#include <string.h>
#include "../../fw/rp2040/core/resample.h"
#include "../../fw/rp2040/core/resample_coef.h"

static int fails;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: "); printf(__VA_ARGS__); printf("\n"); } } while (0)

// run a stereo tone (L = f1, R = f2) of n_in frames through, chunked like
// the link packets (32 frames); return output frame count
static int run(uint32_t in_x100, double f1, double f2, int n_in, int16_t *out, int cap)
{
    rs_t rs; rs_init(&rs, in_x100);
    double fs = in_x100 / 100.0;
    int16_t buf[64];
    int total = 0;
    for (int i = 0; i < n_in; i += 32) {
        int n = n_in - i < 32 ? n_in - i : 32;
        for (int k = 0; k < n; k++) {
            buf[2*k]   = (int16_t)lrint(20000 * sin(2 * M_PI * f1 * (i + k) / fs));
            buf[2*k+1] = (int16_t)lrint(20000 * sin(2 * M_PI * f2 * (i + k) / fs));
        }
        total += rs_push(&rs, buf, n, out + 2 * total, cap - total);
    }
    return total;
}

// amplitude (dBFS re 20000) of the output at frequency f, Goertzel over a
// window well inside the run (skips the filter ramp)
static double level_db(const int16_t *out, int n, int ch, double f)
{
    int a = n / 4, b = n - n / 4;
    double re = 0, im = 0;
    for (int i = a; i < b; i++) {
        double w = 0.5 - 0.5 * cos(2 * M_PI * (i - a) / (b - a));
        re += out[2*i+ch] * w * cos(2 * M_PI * f * i / (double)RS_OUT_RATE);
        im += out[2*i+ch] * w * sin(2 * M_PI * f * i / (double)RS_OUT_RATE);
    }
    double mag = 2 * sqrt(re*re + im*im) / ((b - a) * 0.5);
    return 20 * log10(mag / 20000.0 + 1e-12);
}

static void at_rate(uint32_t in_x100)
{
    double fs = in_x100 / 100.0;
    static int16_t out[2 * 400000];
    int n_in = 200000;
    // 1 kHz on L, 10 kHz on R
    int n = run(in_x100, 1000, 10000, n_in, out, 400000);
    double expect = (n_in - RS_TAPS) * (double)RS_OUT_RATE / fs;     // priming eats RS_TAPS frames
    printf("  fs %.2f: %d in -> %d out (expected %.1f, ratio err %.1f ppm)\n", fs, n_in, n, expect, (n / expect - 1) * 1e6);
    CHECK(fabs(n - expect) <= 3, "output count");
    double l1 = level_db(out, n, 0, 1000), l10 = level_db(out, n, 1, 10000);
    printf("    1 kHz %.2f dB, 10 kHz %.2f dB\n", l1, l10);
    CHECK(fabs(l1) < 0.1, "1 kHz flat");
    CHECK(fabs(l10) < 0.3, "10 kHz flat");
    // 14 kHz on L (top of the musically relevant band): its image sits at
    // fs - 14k (18 k / 19.1 k). The kernel falls steeply from 14.5 kHz at
    // 32 kHz in: a real MT-32's analog stage ends at 16 kHz, and what passed
    // above it (the edge and its images) was a crackle on every attack.
    n = run(in_x100, 14000, 15000, n_in, out, 400000);
    double l14 = level_db(out, n, 0, 14000), img = level_db(out, n, 0, fs - 14000);
    double l15 = level_db(out, n, 1, 15000), img15 = level_db(out, n, 1, fs - 15000);
    printf("    14 kHz %.2f dB (image @%.0f Hz %.1f dB); 15 kHz %.2f dB (image %.1f dB)\n", l14, fs - 14000, img, l15, img15);
    CHECK(l14 > -2.0, "14 kHz within 2 dB");
    CHECK(img < -50, "14 kHz image below -50 dB");
    CHECK(img15 < -70, "15 kHz image below -70 dB");
    n = run(in_x100, 0, 1000, n_in, out, 400000);
    double noise = level_db(out, n, 0, 7000);       // silent channel floor
    CHECK(noise < -90, "silent channel silent (%.1f dB)", noise);
    // DC
    n = run(in_x100, 0, 0, 2000, out, 400000);      // sin(0) = 0 -> all-zero in, all-zero out
    int nz = 0; for (int i = 0; i < 2 * n; i++) nz += out[i] != 0;
    CHECK(nz == 0, "zero in -> zero out");
}

// 48 kHz in (gs2k): unity, the frames pass through untouched
static void at_unity(void)
{
    rs_t rs; rs_init(&rs, 4800000);
    int16_t in[2 * 100], out[2 * 100];
    for (int i = 0; i < 100; i++) { in[2 * i] = (int16_t)(i * 300 - 15000); in[2 * i + 1] = (int16_t)(-i * 200); }
    int n = rs_push(&rs, in, 100, out, 100);
    CHECK(n == 100, "unity: %d of 100 frames", n);
    CHECK(memcmp(in, out, sizeof in) == 0, "unity: frames changed");
    CHECK(rs_ratio_x1000(&rs) == 1000, "unity ratio");
    printf("  fs 48000: unity pass-through, %d frames\n", n);
}
int main(void)
{
    at_rate(3200000);
    at_rate(3310345);
    at_unity();
    printf("unit_resample: %s\n", fails ? "FAIL" : "ALL PASS");
    return fails ? 1 : 0;
}
