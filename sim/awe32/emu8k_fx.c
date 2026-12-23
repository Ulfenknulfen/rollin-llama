// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// emu8k_fx.c: the EMU8000 in fixed point, the reference for hdl/awe32.
//
// The behaviour is 86Box's EMU8000 (src/sound/snd_emu8k.c, GPL-2.0-or-later,
// by the 86Box developers, with the AWE32Emu measurements against a real
// card): the ISA voice path (a voice slot every 32 samples for the volume
// envelope, the measured attack curve and overshoot, the Creative attack /
// decay tables), the 4-point B-spline interpolation, the Chamberlin filter,
// the fitted reverb (comb / allpass network, early reflections, the two echo
// presets), the triangle-LFO chorus and the shelving equaliser. Everything
// 86Box computes in floating point is done here in integers with tables, so
// that the FPGA can compute the same numbers:
//   interpolation   1024-phase B-spline weights, Q14
//   filter          coefficient F (Q16) by cutoff in 1/4096 octave, damping
//                   1/Q (Q14) by Q and cutoff; state Q8
//   mod attack      1 - (1 - x)^13.5 at 2049 points, linear in between
//   overshoot       Q16 table, linear over its 2205-sample steps
//   reverb, chorus  Q15 gains, chorus delay in Q16 samples
//   equaliser       biquads with Q24 coefficients
// What is left out: the PCI voices, sample RAM DMA (the RAM is loaded in
// place), register reads.
// =============================================================================
#include "emu8k_fx.h"
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#define NVOICE 32
enum { ENV_STOPPED = 0, ENV_DELAY, ENV_ATTACK, ENV_HOLD, ENV_RAMP_DOWN, ENV_RAMP_UP, ENV_SUSTAIN };
enum { PEND_NONE = 0, PEND_ATTACK, PEND_RELEASE };

typedef struct {
    int     state;
    int32_t delay, hold;
    int32_t amp, db, sus, ramp, frac;
} env_t;

typedef struct {
    /* registers */
    uint16_t pitch, frac16;           /* CPF: current pitch, current fraction */
    uint8_t  pan_aux, rev_send; uint16_t pit_target;   /* PTRX */
    uint16_t cur_vol, cur_filt;       /* CVCF */
    uint16_t vol_target, filt_target; /* VTFT */
    uint32_t psst, csl, ccca, z1, z2;
    uint16_t envvol, dcysusv, envval, dcysus, atkhldv, atkhld, lfo1val, lfo2val;
    uint16_t ip, ifatn, pefe, fmmod, tremfrq, fm2frq2;
    /* state */
    uint64_t addr;                    /* 32.32: integer word address, fraction */
    uint32_t loop_start, loop_end;
    int      engine_on, pending; uint16_t trig_clock;
    int32_t  slide;
    env_t    ve, me;
    uint64_t lfo1, lfo2, lfo1_speed, lfo2_speed;     /* 16.32 */
    int32_t  lfo1_delay, lfo2_delay;
    int      vol_l, vol_r, q, filt_att;
    int16_t  h_menv_filt, h_menv_pitch, h_lfo1_filt, h_lfo1_vib, h_lfo1_trem, h_lfo2_vib;
    int32_t  oct_target, oct_curr;    /* filter modulation, 1/4096 octave */
    int32_t  lp, bp;                  /* Chamberlin state, Q8 */
    int32_t  ovs;                     /* overshoot: samples since the attack ended, -1 = none */
    int      ovi, ovr;                /* its table step and position in the step */
} voice_t;

static voice_t V[NVOICE];
int32_t emufx_sums[4];               /* the frame's voice sums: mix l, r, reverb, chorus send */
static const int16_t *ROM; static int ROMW; static int16_t *RAM; static int RAMW;
static uint16_t hwcf1, hwcf2, hwcf3; static uint32_t hwcf4, hwcf5, hwcf6, hwcf7;
static uint16_t init1[32], init2[32], init3[32], init4[32];
static uint16_t cur_frames;           /* wc: frames rendered, mod 65536 */

/* ------------------------------------------------------------------ tables */
static int16_t  W[1024][4];           /* B-spline weights, Q14 */
static uint32_t PITCH_M[4096];        /* 2^(m/4096) * 2^31 */
static uint32_t VOL_M[4096];          /* 65536 * 2^(-c/4096) */
static int32_t  DECAY[128];           /* Q16 attenuation units per sample */
static int32_t  MOD_ATK[128];         /* mod envelope attack per sample: (1<<21) / samples */
static int32_t  MOD_SHAPE[2049];      /* (1 - (1 - x)^13.5) * 2^21 */
static uint64_t LFO_SPEED[256];       /* 16.32 per sample */
static int16_t  HEIGHT[256];          /* signed byte -> * 0x4000 / (127 or 128) */
static int32_t  OVS[9];               /* overshoot excess, Q16 */
static int32_t  CHAM_F[3200];         /* 2 sin(pi fc / fs), Q16, by cutoff index >> 3 */
static int16_t  CHAM_QD[16][64];      /* damping 1/Q, Q14, by Q and cutoff index >> 9 */
static int32_t  FATT[16] = { 65536, 61869, 57079, 53269, 49145, 44820, 40877, 37690, 32845, 30653, 28607,
                             26392, 24630, 22463, 20487, 18470 };
static int32_t  KF, KL;               /* filter modulation scalers (see envelope_tick) */
static int      FIDX_MAX;             /* cutoff index of fs/6 */

#define CHAM_BASE_HZ 101.81
#define CHAM_CENTS   29.3843
#define CHAM_Q0      0.931

static int rate_divisor(unsigned rate)
{
    if (rate <= 16) return rate;
    unsigned code = rate - 1;
    return ((code & 15) + 17) << ((code >> 4) - 1);
}

static double cham_q_db(int q, double fc)
{
    static const double top[16] = { 0.0, 0.5, 1.25, 1.75, 2.5, 3.25, 4.25, 5.0, 6.25, 7.25, 9.0, 10.75, 12.5, 13.75, 15.25, 16.75 };
    double t = log2(fc / 2653.0) / log2(6870.0 / 2653.0);
    if (t < 0.0) t = 0.0;
    if (t > 1.0) t = 1.0;
    return (1.0 - t) * q * 1.5 + t * top[q];
}

static void make_tables(void)
{
    for (int i = 0; i < 1024; i++) {
        double g = i / 1024.0, g2 = g * g, g3 = g2 * g, u = 1.0 - g;
        double w[4] = { u * u * u / 6.0, (3 * g3 - 6 * g2 + 4) / 6.0, (-3 * g3 + 3 * g2 + 3 * g + 1) / 6.0, g3 / 6.0 };
        int s = 0;
        for (int k = 0; k < 4; k++) { W[i][k] = (int16_t)lrint(w[k] * 16384.0); s += W[i][k]; }
        W[i][1] += 16384 - s;
    }
    for (int m = 0; m < 4096; m++) PITCH_M[m] = (uint32_t)llrint(exp2(m / 4096.0) * 2147483648.0);
    for (int c = 0; c < 4096; c++) VOL_M[c] = (uint32_t)(65536.0 * exp2(-c / 4096.0));
    DECAY[0] = 0;
    for (int c = 1; c < 128; c++) {
        int idx = c - 1, group = (idx >> 4) & 7, m = idx & 15;
        int div = (group == 0) ? (m + 1) : ((m + 17) << (group - 1));
        double db_per_s = 100.0 / (47.513 / div);
        DECAY[c] = (int32_t)(db_per_s / 44100.0 * ((double)(1 << 21) / 96.0) * 65536.0 + 0.5);
    }
    for (int c = 0; c < 128; c++) {
        float millis = c ? (float)(11878.0 / rate_divisor(c)) : 0.0f;
        int32_t samples = (int32_t)(44.1 * millis);
        MOD_ATK[c] = samples ? (1 << 21) / samples : 0;
    }
    for (int i = 0; i <= 2048; i++) MOD_SHAPE[i] = (int32_t)((1.0 - pow(1.0 - i / 2048.0, 13.5)) * (double)(1 << 21));
    double out = 0.01;
    for (int c = 0; c < 256; c++) { LFO_SPEED[c] = (uint64_t)(out * 65536.0 / 44100.0 * 65536.0 * 65536.0); out += 0.042; }
    for (int b = 0; b < 256; b++) { int8_t s = (int8_t)b; HEIGHT[b] = (int16_t)(((int32_t)s * 0x4000) / (s < 0 ? 0x80 : 0x7F)); }
    static const double ov[9] = { 0.075, 0.081, 0.067, 0.053, 0.040, 0.029, 0.018, 0.007, 0.0 };
    for (int i = 0; i < 9; i++) OVS[i] = (int32_t)lrint(ov[i] * 65536.0);
    FIDX_MAX = (int)floor(log2(44100.0 / 6.0 / CHAM_BASE_HZ) * 4096.0);
    for (int i = 0; i < 3200; i++) {
        double fc = CHAM_BASE_HZ * exp2((i << 3) / 4096.0);
        if (fc > 44100.0 / 6.0) fc = 44100.0 / 6.0;
        CHAM_F[i] = (int32_t)lrint(2.0 * sin(M_PI * fc / 44100.0) * 65536.0);
    }
    for (int q = 0; q < 16; q++)
        for (int i = 0; i < 64; i++) {
            double fc = CHAM_BASE_HZ * exp2(((i << 9) + 256) / 4096.0);
            if (fc > 44100.0 / 6.0) fc = 44100.0 / 6.0;
            CHAM_QD[q][i] = (int16_t)lrint(16384.0 / (CHAM_Q0 * pow(10.0, cham_q_db(q, fc) / 20.0)));
        }
    /* oct = env (2^21 full) * pefe / 127 * 6 octaves, lfo (2^15 full) * fmmod / 127 * 3 octaves, in 1/4096 octave */
    KF = (int32_t)lrint(6.0 * 4096.0 * 4294967296.0 / (127.0 * 2097152.0));
    KL = (int32_t)lrint(3.0 * 4096.0 * 4294967296.0 / (127.0 * 32768.0));
}

static int32_t lfo_tri(uint64_t count)          /* the LFO wave at a count, +-32768 */
{
    int c = (int)((count >> 32) & 0xFFFF);
    int d = (c + 16384) & 65535;
    return d >= 32768 ? 32768 + ((32768 - d) * 2) : (d * 2) - 32768;
}

static int16_t sample(uint32_t a)
{
    a &= 0xFFFFFF;
    if (a < 0x80000) return a < (uint32_t)ROMW ? ROM[a] : 0;
    if (a >= 0x200000 && a < 0x200000u + (uint32_t)RAMW) return RAM[a - 0x200000];
    return 0;
}

static uint16_t pitch_target(int p)              /* freqtable[p] >> 18, as a 16-bit register */
{
    if (p <= 0) return 0;
    uint64_t f = (uint64_t)PITCH_M[p & 4095] << (p >> 12);   /* 2^((p - 0xE000) / 4096) << 45 */
    return (uint16_t)(f >> 31);
}

static int32_t mod_attack_value(int32_t phase)
{
    if (phase <= 0) return 0;
    if (phase >= (1 << 21)) return MOD_SHAPE[2048];
    int i = phase >> 10, r = phase & 1023;
    return MOD_SHAPE[i] + (((MOD_SHAPE[i + 1] - MOD_SHAPE[i]) * r) >> 10);
}

static int32_t isa_attack_att(int32_t phase)
{
    if (phase >= 8192) return (16384 - phase) >> 1;
    if (phase >= 4096) return 12288 - phase;
    if (phase >= 2048) return 24576 - 4 * phase;
    if (phase >= 1024) return 49152 - 16 * phase;
    if (phase >= 512) return 65536 - 32 * phase;
    return 81920 - 64 * phase;
}

static uint16_t isa_vol_target(unsigned att)
{
    if (att >= 0xF800) return 0;
    if (!att) return 0xFFFF;
    return (uint16_t)(VOL_M[att & 0xFFF] >> (att >> 12));
}

static int32_t ramp_step(env_t *e)
{
    int64_t s = (int64_t)e->ramp + e->frac;
    e->frac = (int32_t)(s & 0xFFFF);
    return (int32_t)(s >> 16);
}

#define SAMPLES_OF(v) (((v) & 0x8000) ? 0 : ((0x8000 - ((v) & 0x7FFF)) << 5))
#define VSUS(s) ((s) == 0 ? (1 << 21) : ((0x7F - (s)) << 14))
#define MSUS(s) ((s) == 0 ? 0 : ((1 << 21) - ((0x7F - (s)) << 14)))

static void trigger_vol(voice_t *v)
{
    env_t *e = &v->ve;
    v->trig_clock = cur_frames;
    v->pending = PEND_ATTACK;
    e->amp = (v->envvol & 0x8000) ? (v->envvol & 0x3FFF) << 7 : 0;
    v->ovs = -1;
    if (e->delay) e->state = ENV_DELAY;
    else if (!(v->atkhldv & 0x7F)) e->state = ENV_STOPPED;
    else e->state = ENV_ATTACK;
}

static void trigger_mod(voice_t *v)
{
    env_t *e = &v->me;
    e->amp = 0; e->db = 0;
    if (e->delay) e->state = ENV_DELAY;
    else if (!MOD_ATK[v->atkhld & 0x7F]) e->state = ENV_STOPPED;
    else e->state = ENV_ATTACK;
}

/* ------------------------------------------------------------ effects state */
static int rv_preset = 4, rv_mute, rv_init_done;
static int16_t  RV_FB, RV_DAMP, RV_IN, RV_OUT, RV_ER;   /* Q15 */
static int      rv_echo, rv_echo_per, rv_echo_d[2]; static int16_t rv_echo_fb, rv_echo_g[2];
static int32_t  rv_comb[2][8][1664]; static int rv_comb_len[2][8], rv_comb_pos[2][8]; static int32_t rv_store[2][8];
static int32_t  rv_ap[2][4][600];    static int rv_ap_len[2][4], rv_ap_pos[2][4];
static int32_t  rv_er[2400];         static int rv_er_pos;
static int32_t  rv_x[16384], rv_z[16384]; static int rv_echo_pos;
static const int   ER_TAP[2][17] = {
    { 57, 250, 327, 432, 596, 702, 778, 1030, 1135, 1388, 1493, 1570, 1646, 1927, 2003, 2197, 2273 },
    { 44, 220, 309, 397, 573, 662, 750, 1014, 1102, 1367, 1455, 1544, 1632, 1896, 1984, 2161, 2249 } };
static int16_t ER_W[17];
static const float ER_WF[17] = { 0.4528f, 0.3256f, 0.3362f, 0.1924f, 0.1673f, 0.4171f, 0.1225f, 0.2145f, 0.3240f, 0.1304f, 0.1673f, 0.1871f, 0.1265f, 0.1897f, 0.1049f, 0.0949f, 0.0837f };
static const float ER_GAIN[8] = { 0.639f, 0.417f, 0.409f, 0.408f, 0.324f, 0.435f, 0.0f, 0.0f };
static const float RV_ROOM[8][4] = {
    { 0.613f, 0.045f, 0.0f, 0.347f }, { 0.583f, 0.08f, 0.0f, 0.587f }, { 0.647f, 0.03f, 0.0f, 0.620f },
    { 0.692f, 0.09f, 0.0f, 0.849f }, { 0.672f, 0.06f, 0.0f, 0.988f }, { 0.694f, 0.10f, 0.0f, 0.912f },
    { 0.0f, 0.0f, 200.0f, 0.38f }, { 0.7f, 0.0f, 150.0f, 0.54f } };
static const struct { int per, d[2]; float fb, g[2]; } ECHO[2] = {
    { 5149, { 5060, 4906 }, 0.432f, { 0.945f, 0.945f } }, { 10408, { 5094, 10187 }, 0.313f, { 0.915f, 0.496f } } };

#define CHO_SIZE 4096
static int32_t cho_line[CHO_SIZE]; static int cho_write; static uint32_t cho_phase;   /* 16.16 */
static int cho_fb, cho_delay, cho_depth; static uint32_t cho_right, cho_lfo;
static int eq_bass = 5, eq_treble = 9; static int64_t EQC[2][5]; static int64_t eq_z[2][2][2];

#define RVQ 4
static int32_t sat18(int32_t v) { return v > 131071 ? 131071 : v < -131072 ? -131072 : v; }
#define MQ15(a, b) ((int32_t)(((int64_t)(a) * (b) + 16384) >> 15))   /* rounded: truncation would bias the feedback loops into a DC offset */
static int16_t q15(double x) { long v = lrint(x * 32768.0); return (int16_t)(v > 32767 ? 32767 : v < -32768 ? -32768 : v); }

static void rv_set(int p)
{
    const float *r = RV_ROOM[p];
    rv_preset = p;
    rv_echo = p == 6 ? 1 : p == 7 ? 2 : 0;
    if (rv_echo) {
        rv_echo_per = ECHO[p - 6].per; rv_echo_fb = q15(ECHO[p - 6].fb);
        for (int c = 0; c < 2; c++) { rv_echo_d[c] = ECHO[p - 6].d[c]; rv_echo_g[c] = q15(ECHO[p - 6].g[c]); }
    }
    /* a preset change starts from a clean reverb (the FPGA keeps rooms and echoes in one
     * memory and clears it): positions, stores and lines zeroed,
     * the return silent for the 32 frames the clearing takes (1024 words a frame) */
    memset(rv_comb, 0, sizeof rv_comb); memset(rv_ap, 0, sizeof rv_ap); memset(rv_er, 0, sizeof rv_er);
    memset(rv_store, 0, sizeof rv_store); memset(rv_comb_pos, 0, sizeof rv_comb_pos); memset(rv_ap_pos, 0, sizeof rv_ap_pos);
    rv_er_pos = 0; rv_echo_pos = 0; memset(rv_x, 0, sizeof rv_x); memset(rv_z, 0, sizeof rv_z);
    rv_mute = rv_init_done ? 32 : 0;
    float fb = 0.7f + r[0] * 0.28f;
    RV_FB = q15(fb); RV_DAMP = q15(r[1]); RV_IN = q15(1.0f - fb); RV_OUT = q15(r[3]); RV_ER = q15(ER_GAIN[p]);
}

static const double EQ_T[12][2] = { { -11.9, 1811 }, { -8.5, 1542 }, { -5.9, 1313 }, { -4.1, 1211 }, { -1.2, 1031 }, { 0.0, 1000 },
    { 1.9, 1261 }, { 3.5, 1671 }, { 5.97, 2231 }, { 7.90, 2457 }, { 9.69, 2188 }, { 11.16, 2231 } };
static const double EQ_B[12][2] = { { -11.9, 224 }, { -8.4, 273 }, { -5.9, 321 }, { -4.0, 362 }, { -1.1, 426 }, { 0.0, 100 },
    { 2.0, 500 }, { 3.5, 564 }, { 6.0, 636 }, { 8.0, 718 }, { 9.6, 778 }, { 12.0, 914 } };
static void eq_design(int64_t *q, double gain_db, double f0, int high)
{
    const double A = pow(10.0, gain_db / 40.0), w0 = 2.0 * M_PI * f0 / 44100.0, cw = cos(w0);
    const double alpha = sin(w0) / 2.0 * sqrt((A + 1.0 / A) * (1.0 / 0.5 - 1.0) + 2.0), sq = 2.0 * sqrt(A) * alpha;
    double b0, b1, b2, a0, a1, a2;
    if (high) { b0 = A * ((A + 1) + (A - 1) * cw + sq); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - sq);
                a0 = (A + 1) - (A - 1) * cw + sq; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - sq; }
    else      { b0 = A * ((A + 1) - (A - 1) * cw + sq); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - sq);
                a0 = (A + 1) + (A - 1) * cw + sq; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - sq; }
    double c[5] = { b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0 };
    for (int k = 0; k < 5; k++) q[k] = llrint(c[k] * 16777216.0);
}

void emufx_fxcfg(int what, uint32_t v)
{
    switch (what) {
    case FX_REVERB: if (v < 8 && (int)v != rv_preset) rv_set(v); break;
    case FX_CHO_FB: cho_fb = v & 0xFF; break;
    case FX_CHO_DELAY: cho_delay = v & 0x1FFF; break;
    case FX_CHO_DEPTH: cho_depth = v & 0xFF; break;
    case FX_CHO_RIGHT: cho_right = v & 0x1FFFFF; break;
    case FX_CHO_LFO: cho_lfo = v; break;
    case FX_EQ_BASS: if (v < 12 && (int)v != eq_bass) { eq_bass = v; eq_design(EQC[0], EQ_B[v][0], EQ_B[v][1], 0); } break;
    case FX_EQ_TREBLE: if (v < 12 && (int)v != eq_treble) { eq_treble = v; eq_design(EQC[1], EQ_T[v][0], EQ_T[v][1], 1); } break;
    }
}

/* the decode 86Box does from the init words (the driver's presets) */
static const uint8_t RV_SLOTS[28][2] = {
    { 1, 0x03 }, { 1, 0x05 }, { 4, 0x1F }, { 1, 0x07 }, { 2, 0x14 }, { 2, 0x16 }, { 1, 0x0F },
    { 1, 0x17 }, { 1, 0x1F }, { 2, 0x07 }, { 2, 0x0F }, { 2, 0x17 }, { 2, 0x1D }, { 2, 0x1F },
    { 3, 0x01 }, { 3, 0x03 }, { 1, 0x09 }, { 1, 0x0B }, { 1, 0x11 }, { 1, 0x13 }, { 1, 0x19 },
    { 1, 0x1B }, { 2, 0x01 }, { 2, 0x03 }, { 2, 0x09 }, { 2, 0x0B }, { 2, 0x11 }, { 2, 0x13 } };
static const uint16_t RV_PARM[8][28] = {
    { 0xB488, 0xA450, 0x9550, 0x84B5, 0x383A, 0x3EB5, 0x72F4, 0x72A4, 0x7254, 0x7204, 0x7204, 0x7204, 0x4416, 0x4516,
      0xA490, 0xA590, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
    { 0xB488, 0xA458, 0x9558, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4448, 0x4548,
      0xA440, 0xA540, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
    { 0xB488, 0xA460, 0x9560, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4416, 0x4516,
      0xA490, 0xA590, 0x842C, 0x852C, 0x842C, 0x852C, 0x842B, 0x852B, 0x842B, 0x852B, 0x842A, 0x852A, 0x842A, 0x852A },
    { 0xB488, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4448, 0x4548,
      0xA440, 0xA540, 0x842B, 0x852B, 0x842B, 0x852B, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529 },
    { 0xB488, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7254, 0x7234, 0x7224, 0x7254, 0x7264, 0x7294, 0x44C3, 0x45C3,
      0xA404, 0xA504, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
    { 0xB4FF, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7234, 0x7234, 0x7234, 0x7234, 0x7234, 0x7234, 0x4448, 0x4548,
      0xA440, 0xA540, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
    { 0xB4FF, 0xA470, 0x9500, 0x84B5, 0x333A, 0x39B5, 0x7204, 0x7204, 0x7204, 0x7204, 0x7204, 0x72F4, 0x4400, 0x4500,
      0xA4FF, 0xA5FF, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520 },
    { 0xB4FF, 0xA490, 0x9590, 0x8474, 0x333A, 0x39B5, 0x7204, 0x7204, 0x7204, 0x7204, 0x7204, 0x72F4, 0x4400, 0x4500,
      0xA4FF, 0xA5FF, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520 } };
static const uint16_t EQB_PARM[12][2] = {
    { 0xD26A, 0xD36A }, { 0xD25B, 0xD35B }, { 0xD24C, 0xD34C }, { 0xD23D, 0xD33D }, { 0xD21F, 0xD31F }, { 0xC208, 0xC308 },
    { 0xC219, 0xC319 }, { 0xC22A, 0xC32A }, { 0xC24C, 0xC34C }, { 0xC26E, 0xC36E }, { 0xC248, 0xC384 }, { 0xC26A, 0xC36A } };
static const uint16_t EQT_PARM[12][8] = {
    { 0x821E, 0xC26A, 0x031E, 0xC36A, 0x021E, 0xD208, 0x831E, 0xD308 }, { 0x821E, 0xC25B, 0x031E, 0xC35B, 0x021E, 0xD208, 0x831E, 0xD308 },
    { 0x821E, 0xC24C, 0x031E, 0xC34C, 0x021E, 0xD208, 0x831E, 0xD308 }, { 0x821E, 0xC23D, 0x031E, 0xC33D, 0x021E, 0xD208, 0x831E, 0xD308 },
    { 0x821E, 0xC21F, 0x031E, 0xC31F, 0x021E, 0xD208, 0x831E, 0xD308 }, { 0x821E, 0xD208, 0x031E, 0xD308, 0x021E, 0xD208, 0x831E, 0xD308 },
    { 0x821E, 0xD208, 0x031E, 0xD308, 0x021D, 0xD219, 0x831D, 0xD319 }, { 0x821E, 0xD208, 0x031E, 0xD308, 0x021C, 0xD22A, 0x831C, 0xD32A },
    { 0x821E, 0xD208, 0x031E, 0xD308, 0x021A, 0xD24C, 0x831A, 0xD34C }, { 0x821E, 0xD208, 0x031E, 0xD308, 0x0219, 0xD26E, 0x8319, 0xD36E },
    { 0x821D, 0xD219, 0x031D, 0xD319, 0x0219, 0xD26E, 0x8319, 0xD36E }, { 0x821C, 0xD22A, 0x031C, 0xD32A, 0x0219, 0xD26E, 0x8319, 0xD36E } };
static int eqw(uint16_t r, uint16_t t) { uint16_t s = (uint16_t)((r & 0xFF00) | ((r & 0x0F) << 4) | ((r & 0xF0) >> 4)); return r == t || s == t; }

static void decode_fx(void)
{
    int best = -1, bh = 0;
    for (int p = 0; p < 8; p++) {
        int h = 0;
        for (int i = 0; i < 28; i++) {
            int s = RV_SLOTS[i][1]; uint16_t v = RV_SLOTS[i][0] == 1 ? init1[s] : RV_SLOTS[i][0] == 2 ? init2[s] : RV_SLOTS[i][0] == 3 ? init3[s] : init4[s];
            h += v == RV_PARM[p][i];
        }
        if (h > bh) { bh = h; best = p; }
    }
    if (bh >= 24) emufx_fxcfg(FX_REVERB, best);
    for (int i = 0; i < 12; i++) if (eqw(init4[0x01], EQB_PARM[i][0]) && eqw(init4[0x11], EQB_PARM[i][1])) { emufx_fxcfg(FX_EQ_BASS, i); break; }
    const uint16_t t[8] = { init3[0x11], init3[0x13], init3[0x1B], init4[0x07], init4[0x0B], init4[0x0D], init4[0x17], init4[0x19] };
    for (int i = 0; i < 12; i++) { int ok = 1; for (int k = 0; k < 8 && ok; k++) ok = eqw(t[k], EQT_PARM[i][k]); if (ok) { emufx_fxcfg(FX_EQ_TREBLE, i); break; } }
}

/* -------------------------------------------------------------------- init */
void emufx_init(const int16_t *rom, int romw, int16_t *ram, int ramw)
{
    static int made;
    if (!made) { make_tables(); made = 1; }
    ROM = rom; ROMW = romw; RAM = ram; RAMW = ramw;
    memset(V, 0, sizeof V);
    hwcf1 = 0x59; hwcf2 = 0x20; hwcf3 = 0; hwcf4 = hwcf5 = hwcf6 = hwcf7 = 0;
    memset(init1, 0, sizeof init1); memset(init2, 0, sizeof init2); memset(init3, 0, sizeof init3); memset(init4, 0, sizeof init4);
    cur_frames = 0;
    static const int comb[8] = { 1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617 }, ap[4] = { 556, 441, 341, 225 };
    for (int c = 0; c < 2; c++) {
        for (int i = 0; i < 8; i++) { rv_comb_len[c][i] = comb[i] + (c ? 23 : 0); rv_comb_pos[c][i] = 0; rv_store[c][i] = 0; }
        for (int i = 0; i < 4; i++) { rv_ap_len[c][i] = ap[i] + (c ? 23 : 0); rv_ap_pos[c][i] = 0; }
    }
    memset(rv_comb, 0, sizeof rv_comb); memset(rv_ap, 0, sizeof rv_ap); memset(rv_er, 0, sizeof rv_er); rv_er_pos = 0;
    for (int t = 0; t < 17; t++) ER_W[t] = q15(ER_WF[t]);
    rv_init_done = 0; rv_preset = -1; rv_set(4); rv_init_done = 1;
    memset(cho_line, 0, sizeof cho_line); cho_write = 0; cho_phase = 0; cho_fb = cho_delay = cho_depth = 0; cho_right = cho_lfo = 0;
    eq_bass = eq_treble = -1; emufx_fxcfg(FX_EQ_BASS, 5); emufx_fxcfg(FX_EQ_TREBLE, 9); memset(eq_z, 0, sizeof eq_z);
}

/* ---------------------------------------------------------------- registers */
static void w16(uint32_t *r, int hi, uint16_t v) { *r = hi ? (*r & 0xFFFF) | ((uint32_t)v << 16) : (*r & 0xFFFF0000u) | v; }

void emufx_write(int port, int cmd, int hi, uint16_t val)
{
    int reg = (cmd >> 5) & 7, ch = cmd & 31;
    voice_t *v = &V[ch];
    uint32_t t;
    if (port == 1 && hi) port = 2;     /* the 0xA22 half of a DATA1 doubleword */
    if (port == 0) {
        switch (reg) {
        case 0: if (hi) v->pitch = val; else v->frac16 = val; break;
        case 1: if (hi) v->pit_target = val; else { v->pan_aux = val & 0xFF; v->rev_send = val >> 8; } break;
        case 2: if (hi) { v->cur_vol = val; v->slide = val; } else v->cur_filt = val; break;
        case 3: if (hi) v->vol_target = val; else v->filt_target = val; break;
        case 4: w16(&v->z2, hi, val); break;
        case 5: w16(&v->z1, hi, val); break;
        case 6: w16(&v->psst, hi, val); v->loop_start = v->psst & 0xFFFFFF;
                if (hi) { v->vol_l = v->psst >> 24; v->vol_r = 255 - v->vol_l; } break;
        case 7: w16(&v->csl, hi, val); v->loop_end = v->csl & 0xFFFFFF; break;
        }
        return;
    }
    if (port == 1 || port == 2) {
        int p2 = (port == 2);
        switch (reg) {
        case 0:
            w16(&v->ccca, p2, val);
            v->addr = ((uint64_t)(v->ccca & 0xFFFFFF) << 32) | (v->addr & 0xFFFFFFFFu);
            if (p2) { v->q = v->ccca >> 28; v->filt_att = FATT[v->q]; }
            return;
        case 1:
            switch (ch) {
            case 9:  t = hwcf4; w16(&t, p2, val); hwcf4 = t; if (p2 && init1[0] != 0x03FF) emufx_fxcfg(FX_CHO_RIGHT, hwcf4 & 0x1FFFFF); return;
            case 10: t = hwcf5; w16(&t, p2, val); hwcf5 = t; if (p2 && init1[0] != 0x03FF) emufx_fxcfg(FX_CHO_LFO, hwcf5); return;
            case 13: t = hwcf6; w16(&t, p2, val); hwcf6 = t; return;
            case 14: t = hwcf7; w16(&t, p2, val); hwcf7 = t; return;
            case 29: if (!p2) hwcf1 = val; return;
            case 30: if (!p2) hwcf2 = val; return;
            case 31: if (!p2) hwcf3 = val; return;
            default: return;           /* sample RAM DMA: not here */
            }
        case 2:
            if (!p2) init1[ch] = val; else init2[ch] = val;
            if (init1[0] != 0x03FF) decode_fx();
            return;
        case 3:
            if (!p2) init3[ch] = val; else init4[ch] = val;
            if (init1[0] != 0x03FF) {
                if (!p2 && ch == 9) emufx_fxcfg(FX_CHO_FB, val & 0xFF);
                if (!p2 && ch == 12) emufx_fxcfg(FX_CHO_DELAY, val & 0x1FFF);
                if (p2 && ch == 3) emufx_fxcfg(FX_CHO_DEPTH, val & 0xFF);
                decode_fx();
            }
            return;
        }
        if (!p2) switch (reg) {
        case 4: v->envvol = val; v->ve.delay = SAMPLES_OF(val); return;
        case 5: {
            env_t *e = &v->ve; int old = v->engine_on;
            v->dcysusv = val;
            v->engine_on = !(val & 0x0080);
            if (!v->engine_on || v->pending == PEND_RELEASE) v->pending = PEND_NONE;
            if (v->engine_on && old != v->engine_on) {
                v->lp = v->bp = 0;
                v->lfo1 = v->lfo2 = 0;
                if (!(v->atkhldv & 0x8000)) trigger_vol(v);
                if (!(v->atkhld & 0x8000)) trigger_mod(v);
            }
            e->sus = VSUS((val >> 8) & 0x7F);
            e->ramp = DECAY[val & 0x7F];
            if (val & 0x8000) {
                if (v->engine_on) { v->trig_clock = cur_frames; v->pending = PEND_RELEASE; }
                if (e->state == ENV_DELAY || e->state == ENV_ATTACK || e->state == ENV_HOLD) {
                    if (e->state == ENV_HOLD) e->db = 0;
                    else e->db = isa_attack_att(e->amp >> 7) << 5;
                    if (e->db > (1 << 21)) e->db = 1 << 21;
                }
                e->state = (e->db >= e->sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
            }
            return; }
        case 6: v->envval = val; v->me.delay = SAMPLES_OF(val); return;
        case 7: {
            env_t *e = &v->me;
            v->dcysus = val;
            e->sus = MSUS((val >> 8) & 0x7F);
            e->ramp = DECAY[val & 0x7F];
            if (val & 0x8000) {
                if (e->state == ENV_DELAY || e->state == ENV_ATTACK || e->state == ENV_HOLD) {
                    e->db = mod_attack_value(e->amp);
                    if (e->db >= (1 << 21)) e->db = (1 << 21) - 1;
                }
                e->state = (e->db >= e->sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
            }
            return; }
        }
        else switch (reg) {
        case 4:
            v->atkhldv = val;
            v->ve.hold = 4096 * (0x7F - ((val >> 8) & 0x7F));
            if (!(val & 0x8000) && v->engine_on) { v->lfo1 = v->lfo2 = 0; trigger_vol(v); }
            return;
        case 5: v->lfo1val = val; v->lfo1_delay = SAMPLES_OF(val); return;
        case 6:
            v->atkhld = val;
            v->me.hold = 4096 * (0x7F - ((val >> 8) & 0x7F));
            if (!(val & 0x8000) && v->engine_on) trigger_mod(v);
            return;
        case 7: v->lfo2val = val; v->lfo2_delay = SAMPLES_OF(val); return;
        }
        return;
    }
    switch (reg) {                    /* port 3 */
    case 0: v->ip = val; return;
    case 1: v->ifatn = val; return;
    case 2: v->pefe = val; v->h_menv_filt = HEIGHT[val & 0xFF]; v->h_menv_pitch = HEIGHT[val >> 8]; return;
    case 3: v->fmmod = val; v->h_lfo1_filt = HEIGHT[val & 0xFF]; v->h_lfo1_vib = HEIGHT[val >> 8]; return;
    case 4: v->tremfrq = val; v->lfo1_speed = LFO_SPEED[val & 0xFF]; v->h_lfo1_trem = HEIGHT[val >> 8]; return;
    case 5: v->fm2frq2 = val; v->lfo2_speed = LFO_SPEED[val & 0xFF]; v->h_lfo2_vib = HEIGHT[val >> 8]; return;
    }
}

/* ------------------------------------------------------------- per sample */
static int32_t vol_env_tick(voice_t *v, int latch)
{
    env_t *e = &v->ve;
    int32_t att = 0;
    switch (e->state) {
    case ENV_DELAY:
        if (--e->delay <= 0) { e->state = ENV_ATTACK; e->delay = 0; }
        att = 0x1FFFFF; break;
    case ENV_ATTACK:
        if (!latch) break;
        e->amp += rate_divisor(v->atkhldv & 0x7F) << 7;
        if (e->amp >= (1 << 21)) {
            e->amp = 1 << 21; v->ovs = 0; v->ovi = 0; v->ovr = 0; e->db = 0;
            e->state = e->hold ? ENV_HOLD : ENV_RAMP_UP;
        }
        att = isa_attack_att(e->amp >> 7) << 5; break;
    case ENV_HOLD:
        if (--e->hold <= 0) e->state = ENV_RAMP_UP;
        att += e->db; break;
    case ENV_RAMP_DOWN:
        e->db -= (v->dcysusv & 0x8000) ? rate_divisor((v->dcysusv & 0x7F) + 1) << 5 : ramp_step(e);
        if (e->db <= e->sus) { e->db = e->sus; e->state = ENV_SUSTAIN; }
        att += e->db; break;
    case ENV_RAMP_UP:
        e->db += (v->dcysusv & 0x8000) ? rate_divisor((v->dcysusv & 0x7F) + 1) << 5 : ramp_step(e);
        if (e->db >= e->sus) { e->db = e->sus; e->state = ENV_SUSTAIN; }
        att += e->db; break;
    case ENV_SUSTAIN: att += e->db; break;
    case ENV_STOPPED: att = 0x1FFFFF; break;
    }
    return att;
}

static void env_tick(voice_t *v, int advance, int latch)
{
    if (!v->engine_on) return;
    int32_t att = (int32_t)(v->ifatn & 0xFF) << 13;
    int32_t pitch = v->ip;
    if (advance) att += vol_env_tick(v, latch);
    env_t *m = &v->me;
    switch (m->state) {
    case ENV_DELAY: if (--m->delay <= 0) { m->state = ENV_ATTACK; m->delay = 0; } break;
    case ENV_ATTACK:
        m->amp += MOD_ATK[v->atkhld & 0x7F];
        m->db = mod_attack_value(m->amp);
        if (m->amp >= (1 << 21)) { m->amp = 1 << 21; m->db = 1 << 21; m->state = m->hold ? ENV_HOLD : ENV_RAMP_DOWN; }
        break;
    case ENV_HOLD: if (--m->hold <= 0) m->state = ENV_RAMP_DOWN; break;
    case ENV_RAMP_DOWN: m->db -= ramp_step(m); if (m->db <= m->sus) { m->db = m->sus; m->state = ENV_SUSTAIN; } break;
    case ENV_RAMP_UP: m->db += ramp_step(m); if (m->db >= m->sus) { m->db = m->sus; m->state = ENV_SUSTAIN; } break;
    }
    if (v->lfo1_delay) v->lfo1_delay--; else v->lfo1 = (v->lfo1 + v->lfo1_speed) & 0xFFFFFFFFFFFFull;
    if (v->lfo2_delay) v->lfo2_delay--; else v->lfo2 = (v->lfo2 + v->lfo2_speed) & 0xFFFFFFFFFFFFull;
    int32_t l1 = lfo_tri(v->lfo1), l2 = lfo_tri(v->lfo2);
    if (v->h_menv_pitch) pitch += ((m->db >> 9) * v->h_menv_pitch) >> 14;
    if (v->h_lfo1_vib) pitch += (l1 * v->h_lfo1_vib) >> 17;
    if (v->h_lfo2_vib) pitch += (l2 * v->h_lfo2_vib) >> 17;
    if (v->h_lfo1_trem) { int32_t tr = (l1 * v->h_lfo1_trem) >> 11; if (tr < 0) att -= tr; }
    v->oct_target = (int32_t)(((int64_t)m->db * (int8_t)(v->pefe & 0xFF) * KF) >> 32)
                  + (int32_t)(((int64_t)l1 * (int8_t)(v->fmmod & 0xFF) * KL) >> 32);
    if (pitch > 0xFFFF) pitch = 0xFFFF;
    if (pitch < 0) pitch = 0;
    if (att > 0x1FFFFF) att = 0x1FFFFF;
    if (att < 0) att = 0;
    if (latch) v->vol_target = isa_vol_target(att >> 5);
    v->pit_target = pitch_target(pitch);
}

static int32_t voice_sample(voice_t *v)
{
    uint32_t a = (uint32_t)(v->addr >> 32);
    int fi = (int)((v->addr >> 22) & 1023);       /* the top 10 bits of the fraction */
    int32_t dat = (sample(a) * W[fi][0] + sample(a + 1) * W[fi][1] + sample(a + 2) * W[fi][2] + sample(a + 3) * W[fi][3]) >> 14;
    { static long cnt; if (getenv("DBGF") && v == &V[0] && v->cur_vol && cnt++ < 12) fprintf(stderr, "fx dat %d a %06x fi %d oct %d\n", dat, a, fi, v->oct_curr); }
    int cut = v->ifatn >> 8;
    if (v->q || cut != 0xFF || v->oct_curr < 0) {
        int fidx = ((cut * 1605) >> 4) + v->oct_curr;
        if (fidx < 0) fidx = 0;
        if (fidx > FIDX_MAX) fidx = FIDX_MAX;
        int32_t F = CHAM_F[fidx >> 3], qd = CHAM_QD[v->q][fidx >> 9];
        int32_t in = (dat * v->filt_att) >> 16;
        v->lp += (int32_t)(((int64_t)F * v->bp) >> 16);
        int32_t hp = (in << 8) - v->lp - (int32_t)(((int64_t)qd * v->bp) >> 14);
        v->bp += (int32_t)(((int64_t)F * hp) >> 16);
        int32_t o = v->lp >> 8;
        dat = o > 32767 ? 32767 : o < -32768 ? -32768 : o;
    }
    return dat;
}

void emufx_frame(int16_t *outl, int16_t *outr)
{
    int32_t mix[2] = { 0, 0 }, rev = 0, cho = 0;
    for (int c = 0; c < NVOICE; c++) {
        voice_t *v = &V[c];
        if (v->cur_vol) {
            int32_t dat = voice_sample(v);
            if (hwcf3 & 4) {
                dat = (dat * v->cur_vol) >> 16;
                if (v->ovs >= 0) {
                    int32_t ex = OVS[v->ovi] + (int32_t)(((int64_t)(OVS[v->ovi + 1] - OVS[v->ovi]) * v->ovr * 30441) >> 26);
                    dat = (int32_t)(((int64_t)dat * (4096 + (ex >> 4))) >> 12);
                    v->ovs++; if (++v->ovr == 2205) { v->ovr = 0; v->ovi++; }
                    if (v->ovs >= 8 * 2205) v->ovs = -1;
                }
                mix[0] += (dat * v->vol_l) >> 8;
                mix[1] += (dat * v->vol_r) >> 8;
                rev += (dat * v->rev_send) >> 8;
                cho += (dat * (int)(v->csl >> 24)) >> 8;
            }
        }
        uint16_t clock = (uint16_t)(cur_frames + 1);
        int latch = (clock & 31) == ((c + 1) & 31);
        if (v->pending && latch && (uint16_t)(clock - v->trig_clock) >= 2) {
            latch = v->pending != PEND_RELEASE;
            v->pending = PEND_NONE;
        }
        int advance = !v->pending && (latch || !(v->dcysusv & 0x8000));
        env_tick(v, advance, latch && !v->pending);
        v->addr += (uint64_t)v->pitch << 18;
        v->pitch = v->pit_target;
        if (v->addr >= ((uint64_t)v->loop_end << 32)) {
            uint32_t a = (uint32_t)(v->addr >> 32) - (v->loop_end - v->loop_start);
            v->addr = ((uint64_t)(a & 0xFFFFFF) << 32) | (v->addr & 0xFFFFFFFFu);
        }
        /* latch: the current volume follows its target, 1/64 of the way a sample */
        int32_t d = v->vol_target - v->slide;
        if (d > 0) v->slide += (d + 63) >> 6; else if (d < 0) v->slide += d >> 6;
        v->cur_vol = (uint16_t)v->slide;
        v->cur_filt = v->filt_target;
        v->oct_curr = v->oct_target;
        v->ccca = (v->ccca & 0xFF000000u) | (uint32_t)((v->addr >> 32) & 0xFFFFFF);
        v->frac16 = (uint16_t)(v->addr >> 16);
    }
    emufx_sums[0] = mix[0]; emufx_sums[1] = mix[1]; emufx_sums[2] = rev; emufx_sums[3] = cho;
    /* reverb */
    int32_t in = sat18(rev * RVQ);     /* the reverb runs with 2 fraction bits, 18-bit words */
    int32_t out[2] = { mix[0], mix[1] };
    static int dry = -1; if (dry < 0) dry = getenv("DRY") != 0;
    if (dry) { for (int c = 0; c < 2; c++) { int64_t o = ((int64_t)out[c] * 57737) >> 16; out[c] = (int32_t)(o > 32767 ? 32767 : o < -32768 ? -32768 : o); }
               *outl = (int16_t)out[0]; *outr = (int16_t)out[1]; cur_frames++; return; }
    static int norev = -1, nocho = -1, noeq = -1; if (norev < 0) { norev = !!getenv("NOREV"); nocho = !!getenv("NOCHO"); noeq = !!getenv("NOEQ"); }
    if (norev) {} else if (rv_mute) { rv_mute--; } else if (rv_echo) {
        int pos = rv_echo_pos, old = (pos - rv_echo_per) & 16383;
        rv_z[pos] = sat18(MQ15(rv_echo_fb, rv_x[old] + rv_z[old]));
        rv_x[pos] = in;
        for (int c = 0; c < 2; c++) {
            int p = (pos - rv_echo_d[c]) & 16383;
            out[c] += MQ15(rv_x[p] + rv_z[p], rv_echo_g[c]) / RVQ;
        }
        rv_echo_pos = (pos + 1) & 16383;
    } else {
        int32_t scaled = MQ15(in, RV_IN), er[2] = { 0, 0 };
        if (RV_ER) {
            rv_er[rv_er_pos] = in;
            for (int c = 0; c < 2; c++) {
                int64_t s = 0;
                for (int t = 0; t < 17; t++) { int p = rv_er_pos - ER_TAP[c][t]; if (p < 0) p += 2400; s += (int64_t)rv_er[p] * ER_W[t]; }
                er[c] = MQ15((s + 16384) >> 15, RV_ER);
            }
            if (++rv_er_pos >= 2400) rv_er_pos = 0;
        }
        for (int c = 0; c < 2; c++) {
            int32_t acc = 0;
            for (int i = 0; i < 8; i++) {
                int32_t *line = rv_comb[c][i]; int pos = rv_comb_pos[c][i];
                int32_t o = line[pos];
                rv_store[c][i] = (int32_t)((((int64_t)o * (32768 - RV_DAMP)) + (int64_t)rv_store[c][i] * RV_DAMP + 16384) >> 15);
                line[pos] = sat18(scaled + MQ15(rv_store[c][i], RV_FB));
                if (++pos >= rv_comb_len[c][i]) pos = 0;
                rv_comb_pos[c][i] = pos;
                acc += o;
            }
            acc /= 8;
            for (int i = 0; i < 4; i++) {
                int32_t *line = rv_ap[c][i]; int pos = rv_ap_pos[c][i];
                int32_t b = line[pos];
                line[pos] = sat18(acc + b / 2);
                if (++pos >= rv_ap_len[c][i]) pos = 0;
                rv_ap_pos[c][i] = pos;
                acc = b - acc;
            }
            out[c] += (MQ15(acc, RV_OUT) + er[c]) / RVQ;   /* toward zero, as 86Box's float to int */
        }
    }
    /* chorus */
    if (!nocho) {
        int32_t tri = cho_phase < 0x80000000u ? (int32_t)(cho_phase >> 14) - 65536 : 196608 - (int32_t)(cho_phase >> 14);
        int64_t dl = ((int64_t)cho_delay << 16) + (int64_t)tri * cho_depth;
        int64_t dr = dl - ((int64_t)cho_right << 8);
        int32_t tap[2];
        for (int k = 0; k < 2; k++) {
            int64_t R = ((int64_t)cho_write << 16) - (k ? dr : dl);
            int rd = (int)(R >> 16), fr = (int)(R & 0xFFFF);
            int r0 = rd & (CHO_SIZE - 1), r1 = (rd + 1) & (CHO_SIZE - 1);
            tap[k] = cho_line[r0] + (int32_t)(((int64_t)(cho_line[r1] - cho_line[r0]) * fr) >> 16);
        }
        cho_line[cho_write] = sat18(cho + ((tap[0] * cho_fb + 128) >> 8));   /* 18-bit words, as the FPGA's */
        cho_write = (cho_write + 1) & (CHO_SIZE - 1);
        cho_phase += cho_lfo << 8;
        out[0] += tap[0]; out[1] += tap[1];
    }
    /* equaliser, output gain */
    for (int c = 0; c < 2; c++) {
        int64_t x = (int64_t)out[c] * 256;   /* 8 fraction bits through both shelves */
        for (int s = 0; s < 2 && !noeq; s++) {
            int64_t *q = EQC[s], *z = eq_z[s][c];
            int64_t y = (q[0] * x + z[0] + (1 << 23)) >> 24;
            z[0] = q[1] * x - q[3] * y + z[1];
            z[1] = q[2] * x - q[4] * y;
            x = y;
        }
        x = (x + 128) >> 8;                   /* lrint, as 86Box */
        int64_t o = (x * 57737) >> 16;
        out[c] = (int32_t)(o > 32767 ? 32767 : o < -32768 ? -32768 : o);
    }
    *outl = (int16_t)out[0]; *outr = (int16_t)out[1];
    cur_frames++;
}

static void dump(const char *dir, const char *name, int n, int bits, long long (*get)(int))
{
    char path[512]; snprintf(path, sizeof path, "%s/%s.hex", dir, name);
    FILE *f = fopen(path, "w");
    unsigned long long mask = bits >= 64 ? ~0ull : ((1ull << bits) - 1);
    for (int i = 0; i < n; i++) fprintf(f, "%0*llx\n", (bits + 3) / 4, (unsigned long long)get(i) & mask);
    fclose(f);
}
static long long g_w(int i) { /* four Q14 weights in 15-bit fields, w3 in the top */
    return ((long long)(W[i][3] & 0x7FFF) << 45) | ((long long)(W[i][2] & 0x7FFF) << 30) | ((long long)(W[i][1] & 0x7FFF) << 15) | (W[i][0] & 0x7FFF); }
static long long g_pm(int i) { return PITCH_M[i]; }
static long long g_vm(int i) { return VOL_M[i]; }
static long long g_dec(int i) { return DECAY[i]; }
static long long g_ma(int i) { return MOD_ATK[i]; }
static long long g_ms(int i) { return MOD_SHAPE[i]; }
static long long g_ls(int i) { return (long long)LFO_SPEED[i]; }
static long long g_h(int i) { return HEIGHT[i]; }
static long long g_cf(int i) { return CHAM_F[i]; }
static long long g_qd(int i) { return CHAM_QD[i >> 6][i & 63]; }
void emufx_dump_tables(const char *dir)
{
    if (!KF) make_tables();
    dump(dir, "awe_w", 1024, 60, g_w);
    dump(dir, "awe_pitch_m", 4096, 32, g_pm);
    dump(dir, "awe_vol_m", 4096, 17, g_vm);
    dump(dir, "awe_decay", 128, 28, g_dec);
    dump(dir, "awe_mod_atk", 128, 22, g_ma);
    dump(dir, "awe_mod_shape", 2049, 22, g_ms);
    dump(dir, "awe_lfo_speed", 256, 48, g_ls);
    dump(dir, "awe_height", 256, 16, g_h);
    dump(dir, "awe_cham_f", 3200, 17, g_cf);
    dump(dir, "awe_cham_qd", 1024, 15, g_qd);
    printf("KF %d KL %d FIDX_MAX %d\n", KF, KL, FIDX_MAX);
    /* the effect constants, as an include for emu8k_fxu.sv */
    char path[512]; snprintf(path, sizeof path, "%s/awe_fx_consts.svh", dir);
    FILE *f = fopen(path, "w");
    fprintf(f, "// generated by sim/awe32/emu8k_fx.c emufx_dump_tables: the effect constants\n");
    for (int p = 0; p < 8; p++) {
        float fb = 0.7f + RV_ROOM[p][0] * 0.28f;
        fprintf(f, "localparam signed [15:0] RVP%d_FB = %d, RVP%d_DAMP = %d, RVP%d_IN = %d, RVP%d_OUT = %d, RVP%d_ER = %d;\n",
                p, q15(fb), p, q15(RV_ROOM[p][1]), p, q15(1.0f - fb), p, q15(RV_ROOM[p][3]), p, q15(ER_GAIN[p]));
    }
    for (int e = 0; e < 2; e++)
        fprintf(f, "localparam integer ECHO%d_PER = %d, ECHO%d_D0 = %d, ECHO%d_D1 = %d; localparam signed [15:0] ECHO%d_FB = %d, ECHO%d_G0 = %d, ECHO%d_G1 = %d;\n",
                e, ECHO[e].per, e, ECHO[e].d[0], e, ECHO[e].d[1], e, q15(ECHO[e].fb), e, q15(ECHO[e].g[0]), e, q15(ECHO[e].g[1]));
    for (int t = 0; t < 17; t++) fprintf(f, "localparam signed [15:0] ER_W%d = %d; localparam integer ER_T0_%d = %d, ER_T1_%d = %d;\n", t, q15(ER_WF[t]), t, ER_TAP[0][t], t, ER_TAP[1][t]);
    fclose(f);
    /* the equaliser coefficients: 12 bass then 12 treble shelves, 5 Q24 words each (b0 b1 b2 a1 a2) */
    snprintf(path, sizeof path, "%s/awe_eq.hex", dir);
    f = fopen(path, "w");
    for (int sh = 0; sh < 2; sh++) for (int i = 0; i < 12; i++) {
        int64_t q[5]; if (sh) eq_design(q, EQ_T[i][0], EQ_T[i][1], 1); else eq_design(q, EQ_B[i][0], EQ_B[i][1], 0);
        for (int k = 0; k < 5; k++) fprintf(f, "%08llx\n", (unsigned long long)q[k] & 0xFFFFFFFFull);
        for (int k = 5; k < 8; k++) fprintf(f, "00000000\n");
    }
    fclose(f);
}

#include <stdlib.h>
void emufx_debug(void)
{
    for (int c = 0; c < NVOICE; c++) { voice_t *v = &V[c];
        if (v->engine_on || v->cur_vol)
            fprintf(stderr, "f%u v%d on %d vol %04x tgt %04x ve st %d amp %d db %d sus %d pend %d dcysusv %04x atk %04x ifatn %04x pitch %04x addr %06x ls %06x le %06x\n",
                cur_frames, c, v->engine_on, v->cur_vol, v->vol_target, v->ve.state, v->ve.amp, v->ve.db, v->ve.sus, v->pending, v->dcysusv, v->atkhldv, v->ifatn, v->pitch,
                (unsigned)(v->addr >> 32), v->loop_start, v->loop_end); }
}

void emufx_dbg_v0(void) { voice_t *v=&V[0]; fprintf(stderr,"fx f%u vol %04x tgt %04x st %d amp %d pend %d addr %06x pitch %04x\n", cur_frames, v->cur_vol, v->vol_target, v->ve.state, v->ve.amp, v->pending, (unsigned)(v->addr>>32), v->pitch); }

void emufx_vdump(int c, uint32_t *o) { voice_t *v=&V[c]; o[0]=v->cur_vol; o[1]=(uint32_t)(v->addr>>32); o[2]=(uint32_t)v->addr; o[3]=v->lp; o[4]=v->bp; o[5]=v->ve.state; o[6]=v->ve.db; o[7]=v->vol_target; o[8]=v->pitch; o[9]=v->oct_curr; o[10]=v->ovs; o[11]=v->me.db; o[12]=(uint32_t)(v->lfo1>>16); o[13]=v->pending; }

void emufx_fxstate(uint32_t *o) { o[0] = rv_preset; o[1] = cho_fb; o[2] = cho_delay; o[3] = cho_depth; o[4] = cho_right; o[5] = cho_lfo; o[6] = eq_bass; o[7] = eq_treble; }
