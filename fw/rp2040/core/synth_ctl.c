// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// synth_ctl.c — see synth_ctl.h. Per MIDI event: channel state -> per
// element (melodic) or per drum record one 128-slot engine voice: register
// image (64 halfwords) written as two bulk frames (block B 0x20..0x2D,
// block A 0x00..0x1E) and the key halfword last. Live updates (bend,
// CC7/11, pan, mod wheel, sends) rewrite single halfwords of every slot the
// channel owns.
//
// Units: pitch in 1/12288 octave (1/1024 semitone), attenuation in 1/1024
// octave (6 dB = 1024, 16384 = silent), send bytes x64 units (255 = mute).
// Integer only: the RP2040 has no FPU. The host harness in sim/rp2040
// builds this same file, so the simulations see the register values the
// card writes.
//
// The voice-control and effects-control rules here follow S-MU2000
// (https://github.com/tarboh/S-MU2000). Comments of the form
// "S-MU2000 6.nnn" cite sections of its doc/native-engine.md. S-MU2000 is
// under the BSD 3-Clause License:
//   Copyright (c) 2026, tarboh
//   Portions Copyright (c) MAME contributors
// The full notice is in LICENSE-S-MU2000 at the top of this repository.
// =============================================================================
#include "synth_ctl.h"
#include "gs2k_tables.h"
#include "gs2k_meg_tables.h"
#include "bulk_push.h"
#include <string.h>

// ---- the GS pack's control blob (ctl.bin from docs/gs2kpack.js, "GS2K" v6: + the effects section "MEG2") ----------
static const uint8_t *blob;
static uint32_t blob_len;
static const uint8_t *voices, *headers, *kits, *kitprog, *lsbrow;
static const uint8_t *banks; static uint32_t nrows, nheaders, nkits;
static const uint8_t *kitdir, *vdir; static uint32_t nvoices;
// the MU2000 firmware's conversion tables (ctl.bin 'tables' part, fixed layout: TABLES in docs/gs2kpack.js) and key-scaling curves
static const uint8_t *tbl, *t_L, *t_V, *t_VC, *t_PT, *t_PU, *t_TS, *t_EP, *t_EPN, *t_FR, *t_VD, *t_PR, *t_LD, *t_LC, *t_AT, *t_RT, *t_VR, *t_VDT, *t_DLT, *t_TMOD, *t_KF, *t_PL, *t_PTR, *t_FT, *t_SR, *t_SA, *t_SD, *cdir, *cblob; static uint32_t ncdir;
#define T_TL(i)   ((uint32_t)tbl[2 * (i)] | ((uint32_t)tbl[2 * (i) + 1] << 8))      // cutoff byte -> chip filter base + 2048
#define T_FR(i)   ((uint32_t)t_FR[2 * (i)] | ((uint32_t)t_FR[2 * (i) + 1] << 8))    // FEG rate -> increment per 10 ms service
#define T_PR(i)   ((uint32_t)t_PR[2 * (i)] | ((uint32_t)t_PR[2 * (i) + 1] << 8))    // PEG rate -> chip pitch-EG speed code (slot 0x0b)
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }
static uint32_t rd16(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8); }
static uint32_t rd32be(const uint8_t *p) { return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]; }

// ---- channel + slot state -------------------------------------------------------
typedef struct {
    uint8_t msb, lsb, prog, vol, expr, pan, mod, rev, cho, level, drums, sus, bend_range;
    uint8_t rpn_msb, rpn_lsb, nrpn_msb, nrpn_lsb, last_nrpn;
    uint8_t cut_off, res_off, att, dec, rel, vib_rate, vib_depth, vib_delay;   // GS part offsets (TG300B part bytes 24-28, 21-23), 64 = neutral
    int16_t bend;                           // -8192..8191
} chan_t;
typedef struct {
    uint8_t on;                             // 0 free, 1 keyed, 2 released (sounding a while)
    uint8_t ch, note, held, drum, group, rcv_off;
    uint32_t age;
    int32_t pitch;                          // 1/12288 oct, without bend
    uint16_t l0;                            // level before the part volume product: element byte 57 x voice volume / 99 + key scaling; drums byte 2 + 1
    uint8_t vterm;                          // velocity attenuation (0.75 dB units) + zone attenuation (header byte 0)
    uint8_t vpan;                           // element / drum pan (added to the part pan as a second attenuation pair)
    uint8_t rev_scale, cho_scale;           // drum records: send scaling bytes 5/6 + 1; melodic 128
    int32_t cut_a;                          // chip filter parameter before the part offset (live CC74 / NRPN rewrites 0x11)
    uint8_t res_raw;                        // resonance 0..63 before the part offset (live CC71 rewrites 0x16)
    uint8_t depth2, da_byte;                // 2 x the element's pitch-LFO depth, and the amp depth byte (live CC1 rewrites 0x12)
    uint16_t da_half;                       // half the amp-LFO peak, carried in the slot attenuation (the chip's LFO attenuates from zero)
    uint8_t fade_c, fade_step, fade_stop;   // vibrato fade-in: depth counter, its step per 20 ms, its stop (element bytes 11/12)
    uint32_t fade_ms;                       // next ramp step time (0 = no ramp running)
    uint8_t has_lfo;                        // the element carries its own LFO (the mod wheel then leaves 0x12/0x14 alone)
    uint16_t rel_ms;                        // release length to -48 dB (the MU frees a slot there: S-MU2000 6.207), for retirement
    uint32_t off_ms;                        // when it was released
    uint32_t nid;                           // note-on id: every element of one note-on shares it (a note-off releases one note-on)
    uint32_t end_ms;                        // drums (no note-off): when the hit is estimated below -48 dB (0 = sustains; stays keyed)
    int32_t sh_off;                         // sample-and-hold pitch offset (1/12288 oct), element byte 7 = 2
    uint8_t sh_depth, sh_period, sh_cnt;    // ... its depth (byte 12), period in 20 ms ticks (0x40 - byte 9), countdown
    uint32_t sh_ms;                         // next 20 ms S&H tick (0 = none)
    uint16_t r_rel, r_d2;                   // AEG release and decay-2 rates (a damper pressed during the release falls back to decay 2)
    uint32_t fall;                          // released: what is left of the 48 dB at off_ms, in 1/256 level units
    uint8_t damped;                         // the release is currently held at the decay-2 rate by the damper
} slot_t;
static chan_t ch[16];
static slot_t sl[GS2K_SLOTS];
static uint32_t age_ctr, stat_notes, stat_stolen, stat_missing, stat_bytes, stat_stolen_keyed, nid_ctr;
static uint8_t rng_x;                       // the firmware's 8-bit LCG (pan Rnd / S&H / free-running LFO phase): x = (0xB3 x + 0x11) & 0xff
static uint8_t rnd(void) { rng_x = (uint8_t)(0xB3u * rng_x + 0x11u); return rng_x; }
static uint8_t pitch_dirty[16]; static uint32_t last10;   // bend / bend-range updates wait for the next 10 ms service tick (the MU's grid)
uint32_t synth_ctl_last_missing;         // diag: (msb << 16) | (prog << 8) | note of the last voice not found
static uint8_t master_vol = 127; static uint32_t now_ms_g;
// delayed element onsets (element byte 70): the finished register image waits here until its due time (synth_ctl_tick)
typedef struct { uint8_t used, slot; uint32_t age, due_ms; uint16_t hw[46]; } pend_t;
static pend_t pend[16];
// drum NRPNs (GS: MSB 0x14..0x1E, LSB = note): two channel banks, 10 bytes per note — 14 cutoff, 15 resonance, 16 attack, 17 decay (both
// stages), 18 coarse, 19 fine as OFFSETS (64 = none) on the kit record; 1A level, 1C pan, 1D reverb, 1E chorus REPLACE the setup byte (255 = unset)
static uint8_t dnrpn[2][128][10]; static uint8_t dnrpn_ch[2] = { 255, 255 }; static uint8_t dnrpn_next;
static const uint8_t dnrpn_default[10] = { 64, 64, 64, 64, 64, 64, 255, 255, 255, 255 };
// the effects DSP (hdl/gs2k/gs_meg.sv). Its data has three parts. Our microprogram and the measured MU2000 effect
// parameters are firmware tables (gs2k_meg_tables.h). The MU2000 firmware's own parameter routines are code here: the reverb
// time routine and the chorus feedback, depth, delay and rate laws. The small ROM tables those routines read come from the
// user's own MU2000 program ROM in the pack's "MEG2" section: raw slices, big-endian as in the ROM. Reverb: family F (set by
// the macro), the starting macro's hidden triple, the character, pre-LPF and time; set s = F x 8 + c, 24 = the GS reset's own. Chorus: the reset
// form plus the GS delay / depth (both recomputed when either is set), feedback and rate. Levels and the chorus -> reverb send are
// mixer gains (EL).
static const uint8_t *meg;                  // the MEG2 section, or 0: no effects (a pack without it plays dry)
#define M2_EL     8u                        // 128 B  GS reverb / chorus level -> attenuation step
#define M2_T      136u                      //  70 B  reverb-time step -> gain-table position
#define M2_ROWS   208u                      //  30 B  per-family line offsets (5 rows x 6)
#define M2_MAPS   240u                      // 256 B  GS time 0..127 -> step, two maps
#define M2_LIST   496u                      //  48 B  the routine's constant list (u16 BE: input, tap, tap, pole per line)
#define M2_GAIN   544u                      // 1 KB   (loop, input) gain pairs (u16 BE)
#define M2_LEN    1568u
static struct { uint8_t F, c, l, t, start, level; } rv;
static struct { uint8_t dly, dep, fb, rate, has_fb, has_rate, dd, level, c2r; } chs;
#define MOD_INC         7                   // mod-wheel vibrato ~5 Hz: 5 x 65536 / 48000
#define ATT_START       (126 * 64)          // attack start volume: chip byte 63 << 1 (-47 dB); instant attacks start at 0

uint32_t synth_ctl_stat(int id)
{
    switch (id) {
    case 0: return stat_notes; case 1: return stat_stolen; case 2: return stat_missing; case 3: return stat_bytes; case 5: return stat_stolen_keyed;
    default: { uint32_t n = 0; for (int i = 0; i < GS2K_SLOTS; i++) n += sl[i].on != 0; return n; }
    }
}

// ---- register writes ------------------------------------------------------------
static void wr_hw(uint32_t addr, uint16_t v) { bulk_write_halfword(addr, v); stat_bytes += 2; }
static void wr_block(uint32_t addr, const uint16_t *hw, int n)
{
    uint8_t b[2 * 64];
    for (int i = 0; i < n; i++) { b[2 * i] = (uint8_t)hw[i]; b[2 * i + 1] = (uint8_t)(hw[i] >> 8); }
    bulk_write(addr, b, (uint32_t)(2 * n)); stat_bytes += (uint32_t)(2 * n);
}
static inline uint32_t slot_hw(int s) { return GS2K_VOICE_HW + (uint32_t)s * 64u; }

// ---- laws (gs2k_tables.h) -----------------------------------------------------
static int32_t floordiv(int32_t a, int32_t b) { int32_t q = a / b; if ((a % b) && ((a < 0) != (b < 0))) q--; return q; }
static uint32_t step_of(int32_t p12k)
{
    int32_t oct = floordiv(p12k, 12288), f = p12k - oct * 12288;
    uint32_t i = (uint32_t)f >> 3, r = (uint32_t)f & 7;
    uint32_t m0 = gs2k_exp2_12k[i], m1 = gs2k_exp2_12k[i + 1];
    uint64_t m = m0 + (((uint64_t)(m1 - m0) * r) >> 3);
    int sh = 22 - oct;
    uint64_t v = sh >= 0 ? (m * GS2K_STEP_K) >> sh : (m * GS2K_STEP_K) << (-sh);
    return v > 0xffffffffu ? 0xffffffffu : (uint32_t)v;
}
static uint16_t g44(uint32_t a)                // 4.4 attenuation byte -> Q1.15 gain, (32-m)/32 / 2^e; 255 = mute
{
    if (a >= 255) return 0;
    uint32_t e = a >> 4, m = a & 15, g = ((32u - m) << 10) >> e;
    return g > 32767 ? 32767 : (uint16_t)g;
}
static void pan_bytes(uint8_t cpan, uint8_t vpan, uint32_t *l, uint32_t *r)   // firmware 0x12b794: PT[part pan] + PU[voice pan] per side (4.4)
{
    if (!vpan) vpan = 64;                                           // drum pan 0 = random: centre; part pan 0 is hard left (PT[0], PT[128] = mute)
    uint32_t a = (uint32_t)t_PTR[cpan] + t_PU[vpan], b = (uint32_t)t_PTR[128 - cpan] + t_PU[128 - vpan];   // PTR: the rounded CC10 curve (S-MU2000 6.100)
    *l = a > 255 ? 255 : a; *r = b > 255 ? 255 : b;
}
static void pan_gains(uint8_t cpan, uint8_t vpan, uint16_t *gl, uint16_t *gr)
{
    uint32_t l, r; pan_bytes(cpan, vpan, &l, &r); *gl = g44(l); *gr = g44(r);
}
static int32_t curve(uint32_t cid, int note)   // key-scaling curve byte (signed), 0 when the curve is not packed
{
    if (cid >= ncdir) return 0;
    uint32_t k = rd16(cdir + 2 * cid); if (k == 0xffff) return 0;
    return (int8_t)cblob[128 * k + (note & 127)];
}
static int32_t cutoff_e_of(int32_t a)          // chip filter parameter (unclamped) -> engine exponent, linear outside 1..0x7ff (4 units per chip unit)
{
    if (a < 1) return (int32_t)gs2k_e_of_a[1] - 4 * (1 - a);
    if (a > 0x7ff) return (int32_t)gs2k_e_of_a[0x7ff] + 4 * (a - 0x7ff);
    return gs2k_e_of_a[a];
}
static uint16_t sat_att(int32_t a) { return a < 0 ? 0 : a > 32767 ? 32767 : (uint16_t)a; }
static uint16_t sat16(int32_t v) { return v < 0 ? 0 : v > 65535 ? 65535 : (uint16_t)v; }
static uint8_t vel_curved(int vel, int sens, int sel)   // firmware 0x128da0: sensitivity byte 34, curve byte 66 (drums: 0, 1)
{
    int v = vel + ((36 * sens * (127 - vel)) >> 8); if (v > 127) v = 127;
    return t_VC[128 * (sel < 7 ? sel : 0) + v];
}
static int clamp_rate(int r, int hi); static int ks_rate(int sens, int x, int base);
static int32_t shr_floor(int32_t v, int sh) { return v >= 0 ? v >> sh : ~((~v) >> sh); }   // floor(v / 2^sh) without relying on signed >>
static int knob_rate(int r, int cc, int down_ok)   // 0x128a5a: a part EG knob on a FEG/PEG stage rate byte: > 64 ceiling FT[cc], < 64 floor FT[cc] (not downward stages)
{
    if (cc == 64) return r;
    int t = t_FT[cc & 127];
    return cc > 64 ? (r < t ? r : t) : (down_ok ? (r > t ? r : t) : r);
}
static int32_t cut_clamp(int32_t a, int ri)        // 0x127e8e / 0x12e79c: a sum <= 0 is 1 (closed); 0x7ff; 0x7c0 when the resonance index < 4
{
    if (a <= 0) a = 1;
    int32_t hi = ri < 4 ? 0x7c0 : 0x7ff; return a > hi ? hi : a;
}
static int select_key(const uint8_t *el, int note)  // the key the wave zone is chosen by: pivot + (note - pivot) x follow / 100 + coarse (S-MU2000 6.31 / 6.110)
{
    int kf = t_KF[el[17] < 6 ? el[17] : 0], piv = el[18];
    int k = piv + ((note - piv) * kf) / 100 + ((int)el[15] - 64); return k < 0 ? 0 : k > 127 ? 127 : k;
}
static int part_res(int raw, const chan_t *C)      // 0x1280d8: offset >= 0 is a floor, < 0 subtracts; then >> 1, 5 bits
{
    int o = (int)C->res_off - 64; int v = o >= 0 ? (raw > o ? raw : o) : (raw + o < 0 ? 0 : raw + o);
    return (v >> 1) & 31;
}
static int32_t part_cut(const chan_t *C) { return ((int32_t)C->cut_off - 64) * 16; }   // TG300B: 16 chip units per step
static void eg_rates(const uint8_t *el, int note, const chan_t *C, int r[4])   // 0x127288 / 0x1272f4 / 0x127338 / 0x127384 + voice byte 109
{
    int v109 = ks_rate(el[68], note, el[69]);
    int a = el[71] & 63, d1 = el[72] & 63, d2 = el[73] & 63, rl = el[74] & 63;
    int pa = (int)C->att - 64, pd = (int)C->dec - 64, pr = (int)C->rel - 64;
    if (pa < 0) { a += (-pa) >> 1; if (a > 63) a = 63; } else if (pa > 0) { int lim = t_AT[pa > 63 ? 63 : pa]; if (a > lim) a = lim; }
    if (a == 0) a = 4;
    if (pa > 0) { int lim = ((63 - pa) >> 2) + 2; if (d1 > lim) d1 = lim; }
    d1 = clamp_rate(d1 + v109, 63); if (d1 < 1) d1 = 1;
    d2 = clamp_rate(d2 - (pd > 0 ? (112 * pd) >> 8 : -((-pd) >> 2)) + v109, 63);
    if (pr > 0) { int lim = t_RT[pr + 1 > 127 ? 127 : pr + 1]; if (rl > lim) rl = lim; }
    else if (pr < 0 && rl <= 55) { rl += (-pr) >> 1; if (rl > 55) rl = 55; }
    rl = clamp_rate(rl + v109, 63); if (rl < 1) rl = 1;
    r[0] = a; r[1] = d1; r[2] = d2; r[3] = rl;
}
static uint16_t rate_feg(int r) { return r >= 63 ? 65535 : (uint16_t)T_FR(r & 63); }   // whole units per 10 ms tick: the FR table as is (the engine's FEG runs on the 10 ms grid)
static uint16_t rate_peg(int r)                    // PEG rate byte -> PR = chip speed code (slot 0x0b) -> the chip's level_step law 16 codes down (gs2k_peg_rate)
{
    if (r >= 63) return 65535;
    uint32_t sp = T_PR(r & 63); return gs2k_peg_rate[sp > 127 ? 127 : sp];
}
static int8_t peg_byte(int lv, int code, int d)    // 0x12bac8: (lv - 64) x 75 cents >> (2 - code) into the chip's 256/oct target = 16 engine units per step
{                                                  // at code 2, less the d/256 velocity share; register byte = units >> GS2K_PEG_SHIFT (S-MU2000 6.68)
    int32_t v = code < 3 ? shr_floor((lv - 64) * 16, 2 - code) : (lv - 64) * 32;
    int32_t rr = v >= 0 ? (v * d) >> 8 : -(((-v) * d) >> 8); v = shr_floor(v - rr, GS2K_PEG_SHIFT);
    return (int8_t)(v > 127 ? 127 : v < -128 ? -128 : v);
}
static int clamp_rate(int r, int hi) { return r < 0 ? 0 : r > hi ? hi : r; }
static int ks_rate(int sens, int x, int base)      // (byte - 64) << 4 x (x - base) >> 8, sign-aware (0x12bc72 / 0x1289b2)
{
    int s = sens - 64; if (!s) return 0;
    int v = (s << 4) * (x - base); return v >= 0 ? v >> 8 : -((-v) >> 8);
}
static int vel_rate(int sens, int vel)              // (0x12bcb2 / 0x1289f6)
{
    int s = sens - 64; if (!s) return 0;
    return s > 0 ? ((s << 4) * vel) >> 8 : -((((-s) << 4) * (128 - vel)) >> 8);
}
static int depth_share(int s, int t)                // 0x128adc / 0x12bd40: d = (72 x |s| x (128 - t) or t) >> 8
{
    if (!s) return 0;
    int d = (72 * (s > 0 ? s : -s) * (s > 0 ? 128 - t : t)) >> 8; return d > 255 ? 255 : d;
}
static int8_t eg_level(int lv, int d, int num, int den)   // 0x12897e: (lv - 64) x 2 less its d/256 share, times num/den, clipped to a byte
{
    int v = 2 * (lv - 64); int rr = v >= 0 ? (v * d) >> 8 : -(((-v) * d) >> 8);
    v = ((v - rr) * num) / den; return (int8_t)(v > 127 ? 127 : v < -128 ? -128 : v);
}

// ---- per-channel derived values --------------------------------------------------
static uint32_t chan_pv(int c)                  // part volume product 0..128 (firmware 0x12a5c8, part +0x12f): CC7 x CC11, then the master (S-MU2000 6.106)
{
    if (!ch[c].vol || !ch[c].expr) return 0;
    uint32_t pv = ((ch[c].vol + 1u) * (ch[c].expr + 1u)) >> 7; if (!pv) pv = 1;
    pv = (pv * ((uint32_t)master_vol + 1)) >> 7; return pv ? pv : 1;
}
static int32_t chan_bend12k(int c) { return ((int32_t)ch[c].bend * ch[c].bend_range) / 8; }   // bend/8192 x range semitones x 1024
static uint16_t slot_atten(const slot_t *s)     // min(127, L[(l0 x pv) >> 7] + velocity/zone term) x 0.75 dB (firmware 0x12a404), + half the amp-LFO peak
{
    uint32_t l0 = s->l0 > 128 ? 128 : s->l0;                                        // the scale is clamped to 128 before the part product (0x12abe0)
    uint32_t idx = (l0 * chan_pv(s->ch) + (s->drum ? 64u : 0u)) >> 7; if (idx > 128) idx = 128;   // drums round, elements truncate (S-MU2000 6.155/6.158)
    uint32_t u = (uint32_t)t_L[idx] + s->vterm; if (u > 127) u = 127;
    uint32_t a = u * GS2K_ATT_UNIT + GS2K_OUT_TRIM + s->da_half; return a > 32767 ? 32767 : (uint16_t)a;   // + the output trim (gs2k_mkctltables.py)
}
static uint8_t slot_send(const slot_t *s, int rev)   // 0x12c3f8: TS[part send (drums: x setup send / 127)] + PL[pan position]; TS[0] = mute
{                                                    // PL = 16 at centre, 0 at the edges: the dry pan law's loss given back to the send (S-MU2000 6.99 / 6.155)
    uint32_t cc = rev ? ch[s->ch].rev : ch[s->ch].cho, sc = rev ? s->rev_scale : s->cho_scale;
    uint32_t x = s->drum ? (cc * sc) / 127 : cc;
    uint32_t b = t_TS[x > 127 ? 127 : x];
    if (b >= 255) return 255;
    int pos = (int)ch[s->ch].pan + (int)(s->vpan ? s->vpan : 64) - 64; pos = pos < 0 ? 0 : pos > 127 ? 127 : pos;
    uint32_t v = b + t_PL[pos]; return v > 254 ? 254 : (uint8_t)v;
}
static uint16_t slot_send_lr(const slot_t *s, int rev)   // the chip's mixer adds the voice's pan byte to the send byte per side and decodes
{                                                        // the 4.4 sum once: R[15:8] L[7:0], 255 = mute (registers 0x0A reverb, 0x18 chorus)
    uint32_t b = slot_send(s, rev); if (b >= 255) return 0xffff;
    uint32_t l, r; pan_bytes(ch[s->ch].pan, s->vpan, &l, &r);
    l += b; r += b; if (l > 255) l = 255; if (r > 255) r = 255;
    return (uint16_t)((r << 8) | l);
}

// ---- GS pack lookups --------------------------------------------------------------
static const uint8_t *bank_row(uint32_t row)
{
    for (uint32_t r = 0; r < nrows; r++) if (rd32(banks + r * 516) == row) return banks + r * 516 + 4;
    return 0;
}
static const uint8_t *voice_of(int msb, int prog)   // voice record in voices.bin, or NULL
{
    uint32_t row = msb == 0 ? 0 : (msb == 127 ? 75 : lsbrow[msb]);
    for (int pass = 0; pass < 2; pass++, row = 0) {
        const uint8_t *r = bank_row(row);
        if (!r) continue;
        uint32_t off = rd32(r + 4 * prog);
        if (off == 0xffffffffu) continue;
        const uint8_t *v = voices + off;
        if (memcmp(v + 2, "Silence", 7) == 0) continue;
        return v;
    }
    return 0;
}
static const uint8_t *melodic_voice(int c) { return voice_of(ch[c].msb, ch[c].prog); }
int synth_ctl_voice(int msb, int prog, char name[10])
{
    const uint8_t *v = voices ? voice_of(msb, prog) : 0;
    if (!v) return -1;
    memcpy(name, v + 2, 10);
    return v == voice_of(0, prog) ? 0 : msb;
}
static const uint8_t *drum_record(int c, int note)
{
    uint32_t kit = kitprog[ch[c].prog & 127];
    const uint8_t *map = 0;
    for (int pass = 0; pass < 2 && !map; pass++, kit = 0)
        for (uint32_t k = 0; k < nkits; k++)
            if (rd32(kitdir + 8 * k) == kit) { map = kits + rd32(kitdir + 8 * k + 4); break; }
    if (!map) return 0;
    uint32_t off = rd16(map + 2 * note);
    return off == 0xffff ? 0 : kits + off;
}
static const uint8_t *zone_for(uint32_t h, int note)
{
    for (;;) {
        const uint8_t *z = headers + 16 * h;
        if ((z[3] & 0x7f) >= note || (z[3] & 0x80) || h + 1 >= nheaders) return z;
        h++;
    }
}

// ---- register image for one slot ----------------------------------------------------
typedef struct {
    uint32_t base; uint8_t fmt, scale, mode; uint32_t pre, loop; uint8_t oneshot, backwards, adj; int8_t lfine;
} zone_t;
static void parse_hdr(const uint8_t *h, zone_t *z)   // 12-byte header (bytes 4..15 of the 16-byte one), big-endian words
{
    uint32_t st = rd32be(h), lp = rd32be(h + 4), ad = rd32be(h + 8);
    uint32_t ft = (lp >> 24) & 0x7f;
    z->pre = st & 0xffffff; z->oneshot = (st >> 30) & 1; z->adj = (st >> 24) & 0x3f;
    z->loop = lp & 0xffffff; z->backwards = lp >> 31; z->lfine = (int8_t)((ft & 0x40) ? (int)ft - 0x80 : (int)ft);
    z->fmt = ad >> 30; z->mode = (ad >> 25) & 3; z->scale = (ad >> 27) & 7; z->base = ad & 0x1ffffff;
}
typedef struct { uint16_t r[4]; int8_t lv[5]; } egx_t;        // PEG/FEG: rates (ctl tick), levels as signed element steps
typedef struct { uint16_t inc, delay, da, ph0; uint8_t dp, dc, depth2, wave; } lfo_t;   // da = half the amp-LFO peak; wave 0 tri, 2 saw; ph0 start phase
static uint8_t lfo_dp(int depth2, int mod)           // 0x129d62: LD[max(TMOD[(part 32 x CC1) >> 7], 2 x depth)], coarse bit = x8, peak = half
{
    int idx = t_TMOD[(GS2K_MW_PMOD * mod) >> 7 > 127 ? 127 : (GS2K_MW_PMOD * mod) >> 7]; if (depth2 > idx) idx = depth2;
    int v = t_LD[idx > 255 ? 255 : idx]; v = v >= 128 ? (v & 127) << 3 : v;
    return (uint8_t)((v >> 1) > 255 ? 255 : (v >> 1));
}
static void flush_slot_regs(int s, const uint16_t *hw)
{
    uint32_t a = slot_hw(s);
    wr_block(a + 0x20, hw + 0x20, 14);          // block B: PEG/FEG (zeros)
    wr_block(a + 0x00, hw + 0x00, 31);          // block A: 0x00..0x1E
    wr_hw(a + 0x1F, 1);                         // key on: LAST
}
static void write_slot_regs(int s, const zone_t *z, int32_t pitch, uint16_t atten, uint16_t gl, uint16_t gr, uint16_t rev_lr, uint16_t cho_lr,
                            const uint16_t aeg_r[4], uint8_t aeg_S, uint8_t aeg_L1, uint8_t aeg_L2, int32_t cut, uint8_t res, uint8_t mod,
                            const egx_t *peg, const egx_t *feg, const lfo_t *lfo, uint32_t delay_ms)
{
    uint16_t hw[46]; memset(hw, 0, sizeof hw);
    hw[0x00] = (uint16_t)z->base;
    hw[0x01] = (uint16_t)((z->fmt << 14) | (z->scale << 11) | (z->mode << 9) | ((z->base >> 16) & 0x1ff));
    hw[0x02] = (uint16_t)z->pre;
    hw[0x03] = (uint16_t)((z->oneshot << 15) | (z->backwards << 14) | ((z->adj & 63) << 8) | ((z->pre >> 16) & 0xff));
    hw[0x04] = (uint16_t)z->loop;
    hw[0x05] = (uint16_t)(((uint8_t)z->lfine << 8) | ((z->loop >> 16) & 0xff));
    uint32_t step = step_of(pitch);
    hw[0x06] = (uint16_t)step; hw[0x07] = (uint16_t)(step >> 16);
    hw[0x08] = atten;
    hw[0x09] = gl; hw[0x15] = gr;
    hw[0x0A] = rev_lr; hw[0x18] = cho_lr;
    for (int i = 0; i < 4; i++) hw[0x0B + i] = aeg_r[i];
    hw[0x0F] = (uint16_t)((aeg_L2 << 8) | aeg_L1);
    hw[0x10] = aeg_S;
    hw[0x11] = (uint16_t)(cut < -32768 ? -32768 : cut > 32767 ? 32767 : cut);
    // LFO: the element's (chip formulas) plus the mod wheel's pitch depth; sine flag off = triangle (chip type 1)
    {
        uint32_t dp = lfo ? lfo->dp : lfo_dp(0, mod);                                 // the mod wheel's own vibrato on LFO-less elements
        uint32_t da = lfo ? lfo->da : 0, dc = lfo ? (uint32_t)lfo->dc * 128u : 0;   // amp: half the chip's unipolar peak (the other half in the attenuation); filter: 128 per ramp unit
        if (da > 32767) da = 32767; if (dc > 2040) dc = 2040;
        hw[0x12] = (uint16_t)(((da >> GS2K_LFO_DA_SHIFT) << 8) | dp); sl[s].da_byte = (uint8_t)(da >> GS2K_LFO_DA_SHIFT);
        hw[0x13] = (uint16_t)(((lfo ? ((lfo->delay + 128) >> 8) : 0) << 8) | (dc >> 3));
        hw[0x14] = (lfo && (lfo->dp || lfo->da || lfo->dc)) ? lfo->inc : (dp ? MOD_INC : 0);
        hw[0x16] = (uint16_t)(((lfo ? lfo->wave & 3 : 0) << 5) | (res & 31));             // resonance (the chip's 32 steps) + LFO waveform
        hw[0x17] = lfo ? lfo->ph0 : 0;                                                   // LFO start phase
    }
    // PEG (x16 units per step) and FEG (x64) blocks: rates in the ctl tick, levels as signed bytes
    if (peg) { for (int i = 0; i < 4; i++) hw[0x20 + i] = peg->r[i]; hw[0x24] = (uint16_t)(((uint8_t)peg->lv[1] << 8) | (uint8_t)peg->lv[0]); hw[0x25] = (uint16_t)(((uint8_t)peg->lv[3] << 8) | (uint8_t)peg->lv[2]); hw[0x26] = (uint8_t)peg->lv[4]; }
    if (feg) { for (int i = 0; i < 4; i++) hw[0x27 + i] = feg->r[i]; hw[0x2B] = (uint16_t)(((uint8_t)feg->lv[1] << 8) | (uint8_t)feg->lv[0]); hw[0x2C] = (uint16_t)(((uint8_t)feg->lv[3] << 8) | (uint8_t)feg->lv[2]); hw[0x2D] = (uint8_t)feg->lv[4]; }
    if (delay_ms) {                             // delayed element onset: park the image until it is due (synth_ctl_tick)
        for (int i = 0; i < 16; i++) if (!pend[i].used) {
            pend[i].used = 1; pend[i].slot = (uint8_t)s; pend[i].age = sl[s].age; pend[i].due_ms = now_ms_g + delay_ms;
            memcpy(pend[i].hw, hw, sizeof pend[i].hw); return;
        }
    }
    flush_slot_regs(s, hw);
}

// ---- slot allocation ------------------------------------------------------------
static int alloc_slot(void)
{
    int best = -1; uint32_t best_age = 0xffffffffu;
    for (int i = 0; i < GS2K_SLOTS; i++) if (!sl[i].on) return i;
    for (int i = 0; i < GS2K_SLOTS; i++)             // oldest released first
        if (sl[i].on == 2 && sl[i].age < best_age) { best = i; best_age = sl[i].age; }
    if (best < 0) { for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].age < best_age) { best = i; best_age = sl[i].age; } stat_stolen_keyed++; }
    stat_stolen++;
    return best;
}
static void release_slot(int i, int fast)
{
    if (!sl[i].on) return;
    wr_hw(slot_hw(i) + 0x1F, fast ? 3 : 2);
    sl[i].on = 2; sl[i].fall = 8192u * 256u; sl[i].held = 0; sl[i].age = ++age_ctr; sl[i].off_ms = now_ms_g;
    if (fast) sl[i].rel_ms = 10;
}
static uint16_t release_ms(uint16_t r3)        // frames to fall 8192 units (48 dB) at r3/256 per frame, in ms: the MU frees a slot at -48 dB.
{                                              // Counted from full level, so never short (a retirement now stops the engine voice too);
    uint32_t frames = r3 ? (8192u * 256u) / r3 : 0xffffffffu;   // only a rate-0 release (never falls) saturates
    uint32_t ms = frames / 48u + 20u;
    return ms > 65535u ? 65535u : (uint16_t)ms;
}
// The pedal changes a released voice's rate from `was` to `now`: the time left
// to -48 dB goes on from where the voice is. Counted anew at every pedal change
// it never ran out, and the voices piled up, unheard one by one but not together.
static void release_rate(int i, uint16_t was, uint16_t now)
{
    uint64_t done = (uint64_t)(now_ms_g - sl[i].off_ms) * 48u * was;
    sl[i].fall = done < sl[i].fall ? sl[i].fall - (uint32_t)done : 0;
    uint32_t ms = now ? sl[i].fall / (48u * now) + 20u : 65535u;
    sl[i].off_ms = now_ms_g; sl[i].rel_ms = (uint16_t)(ms > 65535u ? 65535u : ms);
    wr_hw(slot_hw(i) + 0x0E, now);
}
static void slot_pitch(int i)                     // pitch registers from the note, the channel bend and the S&H offset
{
    uint32_t st = step_of(sl[i].pitch + chan_bend12k(sl[i].ch) + sl[i].sh_off);
    wr_hw(slot_hw(i) + 0x06, (uint16_t)st); wr_hw(slot_hw(i) + 0x07, (uint16_t)(st >> 16));
}
static void chan_update_pitch(int c);
void synth_ctl_tick(uint32_t now_ms)
{
    now_ms_g = now_ms;
    for (int i = 0; i < GS2K_SLOTS; i++) {
        // the MU frees a slot at -48 dB by stopping the chip slot (S-MU2000 6.207): stop the engine voice too (fast off), or it runs on
        // unheard (a looped drum holds its decay-2 level forever: no note-off) and a later reuse rewrites its registers under it
        if (sl[i].on == 2 && (uint32_t)(now_ms - sl[i].off_ms) >= sl[i].rel_ms) { sl[i].on = 0; wr_hw(slot_hw(i) + 0x1F, 3); }
        if (sl[i].on == 1 && sl[i].drum && sl[i].end_ms && (int32_t)(now_ms - sl[i].end_ms) >= 0) { sl[i].on = 0; wr_hw(slot_hw(i) + 0x1F, 3); }   // the hit has died away
        if (sl[i].on && sl[i].sh_ms && (int32_t)(now_ms - sl[i].sh_ms) >= 0) {   // sample & hold pitch (0x1299e2, S-MU2000 6.206): every 20 ms
            sl[i].sh_ms += 20u;
            if (--sl[i].sh_cnt == 0) {
                int32_t r = (int8_t)rnd(), cents = ((r >> 1) * sl[i].sh_depth) >> 2;
                sl[i].sh_off = cents >= 0 ? (cents * 1024) / 100 : -(((-cents) * 1024) / 100);
                sl[i].sh_cnt = sl[i].sh_period; slot_pitch(i);
            }
        }
    }
    if (now_ms / 10u != last10) {                   // the 10 ms service tick: deferred bend / bend-range updates
        last10 = now_ms / 10u;
        for (int c = 0; c < 16; c++) if (pitch_dirty[c]) { pitch_dirty[c] = 0; chan_update_pitch(c); }
    }
    for (int i = 0; i < GS2K_SLOTS; i++)                 // vibrato fade-in ramps: one depth-counter step per 20 ms, rewriting 0x12 (amp byte kept)
        if (sl[i].on == 1 && sl[i].fade_ms && (int32_t)(now_ms - sl[i].fade_ms) >= 0) {
            int c = sl[i].fade_c + sl[i].fade_step; if (c > sl[i].fade_stop) c = sl[i].fade_stop;
            sl[i].fade_c = (uint8_t)c; sl[i].depth2 = (uint8_t)(2 * c > 255 ? 255 : 2 * c);
            wr_hw(slot_hw(i) + 0x12, (uint16_t)((sl[i].da_byte << 8) | lfo_dp(sl[i].depth2, ch[sl[i].ch].mod)));
            sl[i].fade_ms = c < sl[i].fade_stop ? sl[i].fade_ms + 20u : 0;
        }
    for (int i = 0; i < 16; i++)
        if (pend[i].used && (int32_t)(now_ms - pend[i].due_ms) >= 0) {
            pend[i].used = 0;
            if (sl[pend[i].slot].on == 1 && sl[pend[i].slot].age == pend[i].age) flush_slot_regs(pend[i].slot, pend[i].hw);   // released or stolen meanwhile: dropped
        }
}
static const uint8_t *drum_nrpn(int c, int note)   // the channel's stored drum NRPNs for the note, 0 when none were ever sent
{
    for (int b = 0; b < 2; b++) if (dnrpn_ch[b] == c) return dnrpn[b][note & 127];
    return 0;
}
static uint8_t *drum_nrpn_slot(int c, int note)    // ... for writing: claims a bank (round robin) on the channel's first drum NRPN
{
    for (int b = 0; b < 2; b++) if (dnrpn_ch[b] == c) return dnrpn[b][note & 127];
    int b = dnrpn_next & 1; dnrpn_next++; dnrpn_ch[b] = (uint8_t)c;
    for (int n = 0; n < 128; n++) memcpy(dnrpn[b][n], dnrpn_default, 10);
    return dnrpn[b][note & 127];
}

// ---- note on / off ----------------------------------------------------------------
static void note_on(int c, int note, int vel)
{
    chan_t *C = &ch[c];
    if (C->drums) {
        const uint8_t *rec = drum_record(c, note);
        if (!rec) { stat_missing++; synth_ctl_last_missing = 0x80000000u | ((uint32_t)C->prog << 8) | (uint32_t)note; return; }
        // alt group / choke pairs: anything sounding in the group goes
        static const uint8_t choke[][2] = { {42, 46}, {44, 46}, {80, 81}, {86, 87}, {29, 30} };
        for (int i = 0; i < GS2K_SLOTS; i++)
            if (sl[i].on == 1 && sl[i].drum && sl[i].ch == c) {
                int go = rec[3] && sl[i].group == rec[3];
                for (unsigned k = 0; k < sizeof choke / sizeof choke[0]; k++)
                    if ((choke[k][0] == note && choke[k][1] == sl[i].note) || (choke[k][1] == note && choke[k][0] == sl[i].note)) go = 1;
                if (go) release_slot(i, 1);
            }
        // the MU2000 firmware's rhythm key-on (0x128260, TG300B mode): the record is the XG drum-setup parameter set
        zone_t z; parse_hdr(rec + 30, &z);
        if (z.backwards) z.oneshot = 1;
        // the note's drum NRPNs (S-MU2000 6.180): 14-17 / 18-19 shift the record's bytes, 1A-1E replace the setup bytes
        const uint8_t *dn = drum_nrpn(c, note);
        int b11 = rec[11], b12 = rec[12], b13 = rec[13], b14 = rec[14], b15 = rec[15], lvl = rec[2], dpan = rec[4], drev = rec[5], dcho = rec[6], coarse = 64, fine = 64;
        if (dn) {
            b11 = clamp_rate(b11 + dn[0] - 64, 127); b12 = clamp_rate(b12 + dn[1] - 64, 127); b13 = clamp_rate(b13 + dn[2] - 64, 127);
            b14 = clamp_rate(b14 + dn[3] - 64, 127); b15 = clamp_rate(b15 + dn[3] - 64, 127); coarse = dn[4]; fine = dn[5];
            if (dn[6] != 255) lvl = dn[6]; if (dn[7] != 255) dpan = dn[7]; if (dn[8] != 255) drev = dn[8]; if (dn[9] != 255) dcho = dn[9];
        }
        int32_t pitch = (coarse + (int32_t)(int8_t)rec[28] - (int32_t)rec[26]) * 1024 + floordiv(((int32_t)rec[1] - 64 + fine - 64) * 1024, 100);   // setup coarse + byte 28 - root, fine byte 1 + setup fine (cents)
        uint16_t r[4];
        int sa = (b13 & 127) == 127 ? 255 : 0;                                                       // attack 0x7f: starts at full level
        // the record bytes index the firmware's speed tables as is (attack 0x1F4DB8, decay 0x1F4E38); the chip's level_step law
        r[0] = gs2k_aeg_rate[t_SA[b13 & 127] & 127]; r[1] = gs2k_aeg_rate[t_SD[b14 & 127] & 127]; r[2] = gs2k_aeg_rate[t_SD[b15 & 127] & 127]; r[3] = gs2k_aeg_rate[t_SD[80] & 127];
        int s = alloc_slot(); slot_t *S = &sl[s];
        S->on = 1; S->ch = (uint8_t)c; S->note = (uint8_t)note; S->held = 0; S->drum = 1; S->group = rec[3]; S->rcv_off = rec[9] != 0;
        S->nid = ++nid_ctr; S->sh_ms = 0; S->sh_off = 0; S->fade_ms = 0;
        {   // when the hit is gone (-48 dB): decay 1 to 256 units, decay 2 on to 8192 if its target is that low; or the one-shot's end
            uint64_t fr = 0xffffffffull, T2 = 2ull * (127u - (rec[10] & 127u)) * 64u;
            if (r[1] && r[2] && T2 >= 8192) fr = (256ull * 256u) / r[1] + ((8192ull - 256u) * 256u) / r[2];
            if (fr != 0xffffffffull && sa != 255 && r[0]) fr += (126ull * 64u * 256u) / r[0];   // + the attack, at its unboosted rate (never short)
            uint32_t st = step_of(pitch);
            if (z.oneshot && st) { uint64_t os = (((uint64_t)z.pre + z.loop) << 24) / st; if (os < fr) fr = os; }
            S->end_ms = fr == 0xffffffffull ? 0 : now_ms_g + (uint32_t)(fr / 48u) + 20u; if (S->end_ms == 0) S->end_ms = 1;
            if (fr == 0xffffffffull) S->end_ms = 0;
        }
        S->age = ++age_ctr; S->pitch = pitch; S->da_half = 0;
        { int l0 = lvl ? lvl + 1 + (int)(int8_t)rec[29] : 0; S->l0 = (uint16_t)(l0 < 0 ? 0 : l0); }   // setup level + the record's signed byte 29 (S-MU2000 6.160)
        S->vterm = t_V[vel_curved(vel, 0, 1)];
        S->vpan = dpan ? (uint8_t)dpan : 64; S->rev_scale = (uint8_t)drev; S->cho_scale = (uint8_t)dcho; S->rel_ms = release_ms(r[3]); S->has_lfo = 0; S->r_rel = r[3]; S->r_d2 = r[2]; S->damped = 0;
        uint16_t gl, gr; pan_gains(C->pan, S->vpan, &gl, &gr);
        S->cut_a = (int32_t)T_TL(b11 & 127) - 2048; S->res_raw = (uint8_t)(b12 >> 1);
        int ri = part_res(S->res_raw, C);
        int32_t cut = cutoff_e_of(cut_clamp(S->cut_a + part_cut(C), ri));
        write_slot_regs(s, &z, pitch + chan_bend12k(c), slot_atten(S), gl, gr, slot_send_lr(S, 1), slot_send_lr(S, 0),
                        r, (uint8_t)(sa == 255 ? 0 : 126), 4, (uint8_t)(2 * (127 - (rec[10] & 127))), cut, gs2k_res_of_idx[ri], 0, 0, 0, 0, 0);   // decay1 -> -1.5 dB, decay2 -> record byte 10
        stat_notes++;
        return;
    }
    const uint8_t *v = melodic_voice(c);
    if (!v) { stat_missing++; synth_ctl_last_missing = ((uint32_t)C->msb << 16) | ((uint32_t)C->prog << 8) | (uint32_t)note; return; }
    // elements: 84-byte records after the 14-byte header; the count comes from the pack's
    // voice directory (record offset -> element count; the ROM record has no count field)
    int nel = 0; uint32_t voff = (uint32_t)(v - voices);
    for (uint32_t k = 0; k < nvoices; k++) if (rd32(vdir + 8 * k) == voff) { nel = (int)rd32(vdir + 8 * k + 4); break; }
    if (nel > 8) nel = 8;
    uint32_t pv = chan_pv(c), nid = ++nid_ctr;
    for (int e = 0; e < nel; e++) {
        const uint8_t *el = v + 14 + 84 * e;
        if (note < el[2] || note > el[3] || vel < el[4] || vel > el[5]) continue;
        uint32_t h = ((uint32_t)el[0] << 7) | el[1];
        if (h >= nheaders) continue;                                     // not packed (other bank / DRAM)
        const uint8_t *zh = zone_for(h, select_key(el, note));          // the zone is chosen by the coarse-shifted, key-followed key
        zone_t z; parse_hdr(zh + 4, &z);
        { uint32_t off = ((uint32_t)el[77] << 7) | el[78]; z.pre = z.pre > off ? z.pre - off : 0; }   // wave start offset (0x12a9c8; S-MU2000 6.93)
        int root = zh[1]; int tune = (int8_t)zh[2];
        // cents = (note - pivot) x follow + (pivot - root + coarse) x 100 + fine (0x12c1e4; S-MU2000 6.96: byte 18 pivot, byte 17 follow)
        int32_t cents = ((int32_t)note - el[18]) * t_KF[el[17] < 6 ? el[17] : 0] + ((int32_t)el[18] - root + ((int32_t)el[15] - 64)) * 100 + ((int32_t)el[16] - 64);
        int32_t pitch = (cents >= 0 ? (cents * 1024) / 100 : -(((-cents) * 1024) / 100)) + tune * 12;
        int rb[4]; eg_rates(el, note, C, rb);
        // the firmware's speed tables at 2 x the rate byte (attack 0x1F4DB8, decay 0x1F4E38, release 0x1F4EB8), the chip's level_step law
        uint16_t r[4] = { gs2k_aeg_rate[t_SA[2 * rb[0]] & 127], gs2k_aeg_rate[t_SD[2 * rb[1]] & 127], gs2k_aeg_rate[t_SD[2 * rb[2]] & 127], gs2k_aeg_rate[t_SR[2 * rb[3]] & 127] };
        int s = alloc_slot(); slot_t *S = &sl[s];
        S->on = 1; S->ch = (uint8_t)c; S->note = (uint8_t)note; S->held = 0; S->drum = 0; S->group = 0; S->rcv_off = 1;
        S->age = ++age_ctr; S->pitch = pitch; S->rev_scale = S->cho_scale = 127; S->fade_ms = 0; S->da_half = 0; S->nid = nid; S->end_ms = 0;
        S->sh_off = 0; S->sh_ms = 0;
        if (el[7] == 2 && el[12]) { S->sh_depth = el[12]; S->sh_period = (uint8_t)(0x40 - (el[9] & 63)); S->sh_cnt = 4; S->sh_ms = now_ms_g + 20u; }   // S&H pitch: first draw after 4 ticks
        // level (firmware 0x12abc8 / 0x12a404): byte 57 x voice volume (header byte 1) / 99 + 2 x level curve[note], then the part
        // volume product and the L table; velocity: byte 34 sensitivity, byte 66 curve -> V; zone attenuation: header byte 0
        { int32_t l0 = ((int32_t)el[57] * v[1]) / 99 + 2 * curve(((uint32_t)el[64] << 8) | el[65], note); S->l0 = (uint16_t)(l0 < 0 ? 0 : l0); }
        { uint32_t vt = (uint32_t)t_V[vel_curved(vel, el[34], el[66])] + zh[0]; S->vterm = (uint8_t)(vt > 255 ? 255 : vt); }
        S->rel_ms = release_ms(r[3]); S->has_lfo = (el[12] | el[13] | el[14]) != 0; S->depth2 = 0; S->r_rel = r[3]; S->r_d2 = r[2]; S->damped = 0;
        // cutoff (0x12ac98): byte 35 -> TL + 32 x cutoff curve[note] - 2048 (the FEG adds in the engine); resonance byte 33 less the
        // velocity term of byte 79 (0x12806a), >> 1; pan: byte 67 -> element pan table (15 = by note)
        S->cut_a = (int32_t)T_TL(el[35] & 127) + 32 * curve(((uint32_t)el[42] << 8) | el[43], note) - 2048;
        int rs = (int)el[79] - 64, rt = rs > 0 ? (18 * rs * (128 - vel)) >> 8 : rs < 0 ? (18 * (-rs) * vel) >> 8 : 0;
        int rraw = (int)el[33] - rt; if (rraw < 0) rraw = 0; S->res_raw = (uint8_t)rraw; int ri = part_res(rraw, C);
        int32_t cut = cutoff_e_of(cut_clamp(S->cut_a + part_cut(C), ri));
        S->vpan = el[67] == 15 ? t_EPN[note & 127] : t_EP[el[67] & 15];
        uint16_t gl, gr; pan_gains(C->pan, S->vpan, &gl, &gr);
        egx_t peg, feg; lfo_t lfo;
        // FEG (0x12887a): rates 48-51 + key scaling (46/47) + velocity scaling (45); levels 52-56 x (1 - d/256), d from byte 44
        // and the velocity curve of byte 6 (0x128adc); byte = 2 x steps (1/8 octave each). PEG (0x12bac8): rates 24-27 + key
        // (22/23) + velocity (21) scaling + (64 - part attack) >> 2 through the PEG rate table = chip speed codes; levels 28-32
        // x 75 cents >> (2 - byte 19) less the share from byte 20, in the chip's 256/oct unit (peg_byte)
        // knobs per stage (S-MU2000 6.171 / 6.205): stage 0 attack (+ (64 - cc) >> 2 on the PEG), stage 1 none, stage 2 decay, release
        int knobs[4] = { C->att, 64, C->dec, C->rel }, fr0 = 0, pr0 = 0;
        int fks = ks_rate(el[46], note, el[47]) + vel_rate(el[45], vel), pks = ks_rate(el[22], note, el[23]) + vel_rate(el[21], vel);
        for (int i = 0; i < 4; i++) {
            int fr = clamp_rate(knob_rate(el[48 + i] & 63, knobs[i], !(i == 0 && el[53] < el[52])) + fks, 63);
            int pr = clamp_rate(knob_rate(el[24 + i] & 63, knobs[i], 1) + pks + (i == 0 ? shr_floor(64 - (int)C->att, 2) : 0), 63);
            feg.r[i] = fr >= 63 ? 65535 : rate_feg(fr); peg.r[i] = pr >= 63 ? 65535 : rate_peg(pr);
            if (i == 0) { fr0 = fr; pr0 = pr; }
        }
        int fd = depth_share((int)el[44] - 64, t_VD[(el[6] ? 128 : 0) + (vel & 127)]);
        int pd = depth_share((int)el[20] - 64, vel);
        for (int i = 0; i < 5; i++) { feg.lv[i] = eg_level(el[52 + i] & 127, fd, 1, 1); peg.lv[i] = peg_byte(el[28 + i] & 127, el[19] & 3, pd); }
        if (fr0 >= 63) feg.lv[0] = feg.lv[1];                             // instant first segment: the EG starts at its first target (a knob can un-instant it)
        if (pr0 >= 63) peg.lv[0] = peg.lv[1];
        // LFO (0x127c76 / 0x129cb0 / 0x129d62): 9 speed = chip step, 10 delay (20 ms ticks), 12 pitch depth, 13 filter depth, 14 amp depth
        {   // part vibrato rate / depth / delay (bytes 21-23; 0x129d04 / 0x127d3c / 0x127cd6)
            int step = el[9] & 63, depth, ticks = gs2k_lfo_delay[el[10] & 127];
            if (C->vib_rate != 64) { int t = t_VR[C->vib_rate + 14 > 159 ? 159 : C->vib_rate + 14]; step = C->vib_rate > 64 ? (step > t ? step : t) : (step < t ? step : t); }
            { int t = t_VDT[C->vib_depth & 127]; depth = t < el[12] ? el[12] + t : 2 * t; if (depth > 127) depth = 127; }
            if (C->vib_delay != 64) { int t = t_DLT[C->vib_delay & 255]; ticks = C->vib_delay > 64 ? (ticks > t ? ticks : t) : (ticks < t ? ticks : t); }
            if (el[7] == 2) depth = 0;                                    // byte 7 = LFO waveform: 2 = sample & hold, no pitch vibrato from the chip LFO (0x127d18)
            // fade-in (0x129940, S-MU2000 6.175): after the delay the depth counter climbs from 0 toward `depth` by max(1, depth / byte 11 - 1)
            // every 20 ms (byte 11 = 0: in one step, i.e. the full depth the moment the delay ends); the ramp steps are synth_ctl_tick's
            int stepv = el[11] ? (depth / el[11] - 1 > 1 ? depth / el[11] - 1 : 1) : (depth > 1 ? depth : 1);
            int c0 = el[11] ? (stepv < depth ? stepv : depth) : depth;
            S->fade_c = (uint8_t)c0; S->fade_step = (uint8_t)stepv; S->fade_stop = (uint8_t)depth;
            S->fade_ms = (el[11] && c0 < depth) ? now_ms_g + (uint32_t)ticks * 20u + 20u : 0;
            lfo.inc = gs2k_lfo_inc[step]; lfo.depth2 = (uint8_t)(2 * c0 > 255 ? 255 : 2 * c0); lfo.dp = lfo_dp(lfo.depth2, C->mod); S->depth2 = lfo.depth2;
            lfo.da = (uint16_t)((el[14] & 127) * 128); lfo.dc = t_LC[el[13] & 15]; S->da_half = lfo.da;   // amp: half the chip's peak (256 x byte) each side
            lfo.wave = el[7] == 0 ? 2 : 0;                                // byte 7: 0 saw (chip type 0), 1 triangle, 2 S&H (triangle on the chip, pitch from the CPU)
            lfo.ph0 = el[8] == 0 ? (uint16_t)(rnd() << 8) : 0;           // byte 8 = 0: free-running LFO = random phase at key-on (S-MU2000 6.206)
            uint32_t d = (uint32_t)ticks * GS2K_LFO_TICK_FRAMES; lfo.delay = (uint16_t)(d > 65535 ? 65535 : d);
        }
        uint32_t delay_ms = el[70] & 127 ? (((441u << ((el[70] & 127) - 1)) - 82u) * 10u) / 441u : 0;   // element delay (byte 70): 441 x 2^(n-1) - 82 chip samples (S-MU2000 6.176)
        write_slot_regs(s, &z, pitch + chan_bend12k(c), slot_atten(S), gl, gr, slot_send_lr(S, 1), slot_send_lr(S, 0),
                        r, (uint8_t)(rb[0] >= 63 ? 0 : 126), (uint8_t)(2 * (127 - (el[75] & 127))), (uint8_t)(2 * (127 - (el[76] & 127))),
                        cut, gs2k_res_of_idx[ri], C->mod, &peg, &feg, &lfo, delay_ms);
        (void)pv;
    }
    stat_notes++;
}
static void note_off(int c, int note)
{
    // one note-off releases ONE note-on of that key, the oldest still keyed (MU multi key-assign: S-MU2000 6.138); all its elements
    uint32_t id = 0xffffffffu;
    for (int i = 0; i < GS2K_SLOTS; i++)
        if (sl[i].on == 1 && !sl[i].held && sl[i].ch == c && sl[i].note == note && (!sl[i].drum || sl[i].rcv_off) && sl[i].nid < id) id = sl[i].nid;
    if (id == 0xffffffffu) return;
    for (int i = 0; i < GS2K_SLOTS; i++)
        if (sl[i].on == 1 && sl[i].nid == id && sl[i].ch == c && sl[i].note == note) {
            if (ch[c].sus) sl[i].held = 1; else release_slot(i, 0);
        }
}

// ---- live channel updates -------------------------------------------------------------
static void chan_update_atten(int c) { for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c) wr_hw(slot_hw(i) + 0x08, slot_atten(&sl[i])); }
static void chan_update_pitch(int c) { for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c && !sl[i].drum) slot_pitch(i); }
static void slot_update_sends(int i) { wr_hw(slot_hw(i) + 0x0A, slot_send_lr(&sl[i], 1)); wr_hw(slot_hw(i) + 0x18, slot_send_lr(&sl[i], 0)); }
static void chan_update_pan(int c) { for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c) { uint16_t gl, gr; pan_gains(ch[c].pan, sl[i].vpan, &gl, &gr); wr_hw(slot_hw(i) + 0x09, gl); wr_hw(slot_hw(i) + 0x15, gr); slot_update_sends(i); } }
static void chan_update_sends(int c) { for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c) slot_update_sends(i); }
static void chan_update_mod(int c)                 // CC1: rewrite the pitch depth (keeping the amp depth byte); LFO-less elements get the wheel's own LFO
{
    for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c && !sl[i].drum) {
        uint16_t hw12 = (uint16_t)((sl[i].has_lfo ? 0 : 0) | lfo_dp(sl[i].depth2, ch[c].mod));   // amp depth is only held by LFO elements; see below
        if (!sl[i].has_lfo) { wr_hw(slot_hw(i) + 0x12, hw12); wr_hw(slot_hw(i) + 0x14, hw12 ? MOD_INC : 0); }
        else wr_hw(slot_hw(i) + 0x12, (uint16_t)((sl[i].da_byte << 8) | hw12));
    }
}
static void all_update_atten(void) { for (int c = 0; c < 16; c++) chan_update_atten(c); }
static void chan_update_filter(int c)
{
    for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on && sl[i].ch == c) {
        int ri = part_res(sl[i].res_raw, &ch[c]);
        int32_t e = cutoff_e_of(cut_clamp(sl[i].cut_a + part_cut(&ch[c]), ri));
        wr_hw(slot_hw(i) + 0x11, (uint16_t)(e < -32768 ? -32768 : e > 32767 ? 32767 : e));
        wr_hw(slot_hw(i) + 0x16, (uint16_t)gs2k_res_of_idx[ri]);
    }
}
static void chan_reset_offsets(chan_t *C) { C->cut_off = C->res_off = C->att = C->dec = C->rel = C->vib_rate = C->vib_depth = C->vib_delay = 64; C->nrpn_msb = C->nrpn_lsb = 127; C->last_nrpn = 0; }
static void data_entry(int c, int val)             // CC6 after RPN (bend range) or NRPN (GS part parameters, TG300B)
{
    chan_t *C = &ch[c];
    if (!C->last_nrpn) { if (C->rpn_msb == 0 && C->rpn_lsb == 0) C->bend_range = (uint8_t)val; pitch_dirty[c] = 1; return; }
    if (C->drums && C->nrpn_msb >= 0x14 && C->nrpn_msb <= 0x1E && C->nrpn_lsb < 128) {   // drum NRPNs (GS): MSB = parameter, LSB = note
        static const int8_t map[11] = { 0, 1, 2, 3, 4, 5, 6, -1, 7, 8, 9 };       // 14 15 16 17 18 19 1A 1B 1C 1D 1E
        int k = map[C->nrpn_msb - 0x14]; if (k >= 0) drum_nrpn_slot(c, C->nrpn_lsb)[k] = (uint8_t)val;
        return;
    }
    if (C->nrpn_msb == 1) {
        switch (C->nrpn_lsb) {
        case 0x08: C->vib_rate = (uint8_t)val; break;  case 0x09: C->vib_depth = (uint8_t)val; break;  case 0x0A: C->vib_delay = (uint8_t)val; break;
        case 0x20: C->cut_off = (uint8_t)val; chan_update_filter(c); break;  case 0x21: C->res_off = (uint8_t)val; chan_update_filter(c); break;
        case 0x63: C->att = (uint8_t)val; break;  case 0x64: C->dec = (uint8_t)val; break;  case 0x66: C->rel = (uint8_t)val; break;
        default: break;
        }
    }
}

// ---- effects -----------------------------------------------------------------------------
static uint32_t be16(const uint8_t *p) { return ((uint32_t)p[0] << 8) | p[1]; }
static void fx_wr(uint32_t a, uint32_t v) { wr_hw(GS2K_FX_HW + a, (uint16_t)v); }
static void fx_rows(uint32_t a, const uint16_t *v, int n) { for (int i = 0; i < n; i += 64) wr_block(GS2K_FX_HW + a + (uint32_t)i, v + i, n - i < 64 ? n - i : 64); }
static uint16_t ret_gain(uint8_t lvl)                     // the mixer's EL law relative to level 64, Q15 applied x2 by the mix program
{
    uint32_t el = meg[M2_EL + (lvl & 127)], e64 = meg[M2_EL + 64];
    uint32_t g = (16384u * g44(el + 9 > 255 ? 255 : el + 9)) / g44(e64 + 9); return (uint16_t)(g > 32767 ? 32767 : g);
}
static uint32_t rv_set(void) { return rv.F < 3 ? (uint32_t)rv.F * 8u + rv.c : 24u; }
// float32 rounding of a non-negative integer product (nearest, ties to even), as the MU2000's soft-float multiply leaves it
static uint64_t f32_round(uint64_t p)
{
    int n = 0; for (uint64_t q = p; q; q >>= 1) n++;
    if (n <= 24) return p;
    int s = n - 24; uint64_t r = p >> s, rem = p & ((1ull << s) - 1), half = 1ull << (s - 1);
    if (rem > half || (rem == half && (r & 1))) r++;
    return r << s;
}
// The MU2000 firmware's reverb-time routine (0x574ac): the 18 late-line constants of the current set and time into k[] (indices
// from the ROM's constant list). xt = MAP[t] (map 0 for room characters 0 and 5, else map 1), per line j: b = the family row's
// offset, (loop, input) = GAIN[clamp(T[xt] + b - 56)] (0 if b == 0); both taps = trunc(f32(loop * kline) / 2^15), kline =
// ceil((0x4000 - pole) / 2), pole = core constant 0x8b (signed).
static void rv_time_consts(uint16_t *k)
{
    static const uint8_t fam_row[4] = { 2, 1, 4, 1 };     // room, hall, plate, the GS reset
    uint32_t s = rv_set(); uint32_t F = rv.F < 4 ? rv.F : 3, c = F < 3 ? rv.c : 0;
    int32_t pole = (int16_t)meg_rb[meg_rb_i[s] * 152u + 0x8b];
    int32_t d = 0x4000 - pole, kline = d >= 0 ? (d + 1) / 2 : -((-d) / 2);
    uint32_t xt = meg[M2_MAPS + ((F < 3 && (c == 0 || c == 5)) ? 0u : 128u) + (rv.t & 127)];
    if (xt > 69) xt = 69;
    const uint8_t *row = meg + M2_ROWS + 6u * fam_row[F];
    for (int j = 0; j < 6; j++) {
        uint32_t b = row[j], loop = 0, inp = 0;
        if (b) {
            int32_t g = (int32_t)meg[M2_T + xt] + (int32_t)b - 56; if (g < 0) g = 0; if (g > 255) g = 255;
            loop = be16(meg + M2_GAIN + 4u * (uint32_t)g); inp = be16(meg + M2_GAIN + 4u * (uint32_t)g + 2);
        }
        int32_t tap = kline >= 0 ? (int32_t)(f32_round((uint64_t)loop * (uint32_t)kline) >> 15)
                                 : -(int32_t)(f32_round((uint64_t)loop * (uint32_t)(-kline)) >> 15);
        uint32_t i0 = be16(meg + M2_LIST + 8u * j), i1 = be16(meg + M2_LIST + 8u * j + 2), i2 = be16(meg + M2_LIST + 8u * j + 4);
        if (i0 < 152) k[i0] = (uint16_t)inp;
        if (i1 < 152) k[i1] = (uint16_t)tap;
        if (i2 < 152) k[i2] = (uint16_t)tap;
    }
}
static void rv_load(void)
{
    uint16_t k[152], o[50]; uint32_t s = rv_set();
    for (int i = 0; i < 152; i++) k[i] = meg_rb[meg_rb_i[s] * 152u + i];
    for (int j = 0; j < 3; j++) k[meg_idx[24 + j]] = meg_h[rv.start * 3u + j];
    for (int j = 0; j < 6; j++) k[meg_idx[18 + j]] = meg_lp[rv.l * 6u + j];
    rv_time_consts(k);
    for (int i = 0; i < 50; i++) o[i] = meg_ro[meg_ro_i[s] * 50u + i];
    fx_rows(0x000, k, 152); fx_rows(0x100, o, 50); fx_wr(0x150, 1);
}
static void rv_time(void) { uint16_t k[152]; rv_time_consts(k); for (int j = 0; j < 18; j++) fx_wr(meg_idx[j], k[meg_idx[j]]); }
static void rv_lpf(void) { for (int j = 0; j < 6; j++) fx_wr(meg_idx[18 + j], meg_lp[rv.l * 6u + j]); }
static void rv_preset(int start)
{
    const uint8_t *p = meg_pre + 4 * start;
    rv.F = p[0]; rv.c = p[1]; rv.l = p[2]; rv.t = p[3]; rv.start = (uint8_t)start; rv.level = 64;
}
// LFO increment for a rate register (our 48 kHz machine): round(x * 256 / (48000 / 44100)) = x * 235.2, never a tie
static uint32_t lfo_inc(uint32_t cfg)
{
    static const uint16_t dt[8] = { 0, 32, 64, 128, 256, 512, 1024, 2048 }; static const uint8_t sh[8] = { 0, 0, 1, 2, 3, 4, 5, 6 };
    uint32_t r = cfg & 0xff, sc = (r >> 5) & 7, x = ((r & 31) << sh[sc]) + dt[sc];
    return (x * 2352u + 5u) / 10u;
}
static void ch_load(void)
{
    uint16_t k[40], o[14], cfg[4];
    for (int i = 0; i < 40; i++) k[i] = meg_ck[i];
    for (int i = 0; i < 14; i++) o[i] = meg_co[i];
    for (int i = 0; i < 4; i++) cfg[i] = meg_cl[i];
    if (chs.has_fb) for (int j = 0; j < 2; j++) k[meg_idx[27 + j]] = (uint16_t)(376u * (chs.fb >> 1));     // the GS feedback law
    if (chs.dd) {
        // the GS delay law (0.1 ms steps at 44.1 kHz up to 100, then the measured tail), taps b b b+64 b+64 b+64 b+64 b b,
        // rescaled to our 48 kHz ring; the depth law min(127, 4v/3) * 1024 / 127 on the 4 depth constants
        static const uint8_t add64[8] = { 0, 0, 1, 1, 1, 1, 0, 0 };
        uint32_t b = chs.dly <= 100 ? 2u + ((chs.dly * 289013u) >> 16) : meg_dly_tail[chs.dly - 101];
        for (int j = 0; j < 8; j++) o[meg_idx[33 + j]] = (uint16_t)(((960u * (b + 64u * add64[j]) + 441u) / 882u) % MEG_NC);
        uint32_t d4 = 4u * chs.dep / 3u; if (d4 > 127) d4 = 127;
        for (int j = 0; j < 4; j++) k[meg_idx[29 + j]] = (uint16_t)(d4 * 1024u / 127u);
    }
    if (chs.has_rate) {                                   // the GS rate law: one byte x (saturating table), registers 0x400|x x x 0x8400|x
        uint32_t x = meg_rate[chs.rate < MEG_NRATE ? chs.rate : MEG_NRATE - 1];
        cfg[0] = (uint16_t)(0x400 | x); cfg[1] = (uint16_t)x; cfg[2] = (uint16_t)x; cfg[3] = (uint16_t)(0x8400 | x);
    }
    fx_rows(0x098, k, 40); fx_rows(0x132, o, 14);
    for (int c = 0; c < 4; c++) { uint32_t inc = lfo_inc(cfg[c]); fx_wr(0x140 + c, cfg[c]); fx_wr(0x144 + 2 * c, inc & 0xffff); fx_wr(0x145 + 2 * c, inc >> 16); }
}
static void ch_reset(void) { chs.dly = 80; chs.dep = 19; chs.has_fb = chs.has_rate = chs.dd = 0; }
static void fx_mix(void)
{
    fx_wr(0xC0, ret_gain(rv.level)); fx_wr(0xC1, ret_gain(chs.level));
    uint32_t c2 = chs.c2r ? 2u * ret_gain(chs.c2r) : 0; fx_wr(0xC2, c2 > 32767 ? 32767 : c2);   // unity at 64 (the returns' law)
}
static void fx_gs_reset(void)
{
    if (!meg) return;
    rv_preset(8); ch_reset(); chs.level = 64; chs.c2r = 0;
    rv_load(); ch_load(); fx_wr(0x150, 2); fx_mix();
}
static void fx_boot(void)                                 // the program and the machine constants, then the GS reset state
{
    if (!meg) return;
    for (uint32_t i = 0; i < 3 * MEG_NU; i += 63) {
        uint32_t n = 3 * MEG_NU - i < 63 ? 3 * MEG_NU - i : 63;
        wr_block(GS2K_FX_HW + 0x400 + i, meg_u + i, (int)n);
    }
    fx_wr(0x14F, MEG_NU); fx_wr(0x14E, MEG_NR); fx_wr(0x14C, MEG_SCALE & 0xffff); fx_wr(0x14D, MEG_SCALE >> 16);
    fx_gs_reset();
}
static void fx_gs(uint32_t a, uint8_t v)                  // GS system parameters 40 01 30-3F
{
    if (!meg) return;
    v &= 127;
    switch (a & 0xff) {
    case 0x30: rv_preset(v == 8 ? 8 : v & 7); rv_load(); fx_mix(); break;   // 8, no GS type: the reset's own hall (synthdef.c)
    case 0x31: if (rv.F == 3) { rv.F = meg_fam[8]; if (rv.l == 8) rv.l = 0; } rv.c = v & 7; rv_load(); break;
    case 0x32: rv.l = v & 7; rv_lpf(); break;
    case 0x33: rv.level = v; fx_mix(); break;
    case 0x34: rv.t = v; rv_time(); break;
    case 0x35: break;                                     // delay feedback: nothing on the MU2000
    case 0x38: ch_reset(); ch_load(); break;              // every chorus macro: the reset form (levels survive)
    case 0x3A: chs.level = v; fx_mix(); break;
    case 0x3B: chs.fb = v; chs.has_fb = 1; ch_load(); break;
    case 0x3C: chs.dly = v; chs.dd = 1; ch_load(); break;
    case 0x3D: chs.rate = v; chs.has_rate = 1; ch_load(); break;
    case 0x3E: chs.dep = v; chs.dd = 1; ch_load(); break;
    case 0x3F: chs.c2r = v; fx_mix(); break;
    }
}
static void gs_defaults(void)
{
    for (int c = 0; c < 16; c++) {
        chan_t *C = &ch[c]; memset(C, 0, sizeof *C);
        C->vol = 100; C->expr = 127; C->pan = 64; C->rev = 40; C->cho = 0; C->level = 100; C->bend_range = 2; C->drums = (c == 9);
        C->rpn_msb = C->rpn_lsb = 127; chan_reset_offsets(C);
    }
    master_vol = 127;
}

// ---- SysEx --------------------------------------------------------------------------------
static void sysex(const uint8_t *b, int n)
{
    if (n >= 6 && b[1] == 0x7E && b[3] == 0x09) { synth_ctl_all_off(); gs_defaults(); fx_gs_reset(); return; }       // GM reset
    if (n >= 8 && b[1] == 0x7F && b[3] == 0x04 && b[4] == 0x01) { master_vol = b[6] & 127; all_update_atten(); return; }  // master volume
    if (n < 10 || b[1] != 0x41 || b[3] != 0x42 || b[4] != 0x12) return;                                                  // Roland GS DT1
    uint32_t a = ((uint32_t)b[5] << 16) | ((uint32_t)b[6] << 8) | b[7]; const uint8_t *d = b + 8; int nd = n - 10;
    if (nd < 1) return;
    if (a == 0x40007F) { synth_ctl_all_off(); gs_defaults(); fx_gs_reset(); return; }
    if (a == 0x400004) { master_vol = d[0] & 127; all_update_atten(); return; }
    if (a >= 0x400130 && a <= 0x40013F) { for (int i = 0; i < nd && a + (uint32_t)i <= 0x40013F; i++) fx_gs(a + (uint32_t)i, d[i]); return; }
    if ((a >> 12) == 0x401 || (a >> 12) == 0x402) {
        int blk = (a >> 8) & 0xF; int c = blk == 0 ? 9 : (blk <= 9 ? blk - 1 : blk); int p = a & 0xFF; chan_t *C = &ch[c];
        switch (p) {
        case 0x00: C->msb = d[0] & 127; if (nd > 1) C->prog = d[1] & 127; break;
        case 0x15: C->drums = d[0] != 0; break;
        case 0x19: C->vol = d[0] & 127; chan_update_atten(c); break;                 // GS part level = the part volume (CC7)
        case 0x1C: C->pan = d[0] ? (d[0] & 127) : 64; chan_update_pan(c); break;
        case 0x21: C->cho = d[0] & 127; chan_update_sends(c); break;
        case 0x22: C->rev = d[0] & 127; chan_update_sends(c); break;
        default: break;
        }
    }
}

// ---- control change ---------------------------------------------------------------------
static void pedal(int c, int down)
{
    chan_t *C = &ch[c];
    if (down == C->sus) return;
    C->sus = (uint8_t)down;
    for (int i = 0; i < GS2K_SLOTS; i++) {
        if (sl[i].ch != c || sl[i].drum) continue;
        if (C->sus && sl[i].on == 2 && !sl[i].damped && sl[i].rel_ms > 10) {   // damper during a release: back to the decay-2 rate (S-MU2000 6.164)
            release_rate(i, sl[i].r_rel, sl[i].r_d2); sl[i].damped = 1;
        } else if (!C->sus && sl[i].on == 2 && sl[i].damped) {               // damper up: the voice's release rate again
            release_rate(i, sl[i].r_d2, sl[i].r_rel); sl[i].damped = 0;
        } else if (!C->sus && sl[i].on == 1 && sl[i].held) release_slot(i, 0);
    }
}
static void control(int c, int cc, int val)
{
    chan_t *C = &ch[c];
    switch (cc) {
    case 0:   C->msb = (uint8_t)val; break;
    case 32:  C->lsb = (uint8_t)val; break;
    case 7:   C->vol = (uint8_t)val; chan_update_atten(c); break;
    case 11:  C->expr = (uint8_t)val; chan_update_atten(c); break;
    case 10:  C->pan = (uint8_t)val; chan_update_pan(c); chan_update_sends(c); break;   // the send loss follows the pan position
    case 1:   C->mod = (uint8_t)val; chan_update_mod(c); break;
    case 91:  C->rev = (uint8_t)val; chan_update_sends(c); break;
    case 93:  C->cho = (uint8_t)val; chan_update_sends(c); break;
    case 71:  C->res_off = (uint8_t)val; chan_update_filter(c); break;
    case 72:  C->rel = (uint8_t)val; break;
    case 73:  C->att = (uint8_t)val; break;
    case 74:  C->cut_off = (uint8_t)val; chan_update_filter(c); break;
    case 75:  C->dec = (uint8_t)val; break;
    case 99:  C->nrpn_msb = (uint8_t)val; C->last_nrpn = 1; break;
    case 98:  C->nrpn_lsb = (uint8_t)val; C->last_nrpn = 1; break;
    case 64:
        pedal(c, val >= 64);
        break;
    case 101: C->rpn_msb = (uint8_t)val; C->last_nrpn = 0; break;
    case 100: C->rpn_lsb = (uint8_t)val; C->last_nrpn = 0; break;
    case 6:   data_entry(c, val); break;
    case 120: for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on == 1 && sl[i].ch == c) release_slot(i, 1); break;
    case 123: for (int i = 0; i < GS2K_SLOTS; i++) if (sl[i].on == 1 && sl[i].ch == c && !sl[i].drum) release_slot(i, 0); break;
    case 121: pedal(c, 0); C->vol = 100; C->expr = 127; C->bend = 0; C->pan = 64; C->mod = 0; chan_reset_offsets(C); chan_update_atten(c); chan_update_pitch(c); chan_update_pan(c); chan_update_mod(c); chan_update_filter(c); break;
    default: break;
    }
}

// ---- the byte parser ------------------------------------------------------------------------
static uint8_t st_byte, data[2], got, need, in_syx; static uint8_t syx[256]; static int syx_len;
static uint8_t datalen(uint8_t st) { return (st & 0xF0) == 0xC0 || (st & 0xF0) == 0xD0 ? 1 : 2; }
static void message(void)
{
    int c = st_byte & 0x0F;
    switch (st_byte & 0xF0) {
    case 0x90: if (data[1]) { note_on(c, data[0], data[1]); break; } /* fallthrough */
    case 0x80: note_off(c, data[0]); break;
    case 0xB0: control(c, data[0], data[1]); break;
    case 0xC0: ch[c].prog = data[0]; break;
    case 0xE0: ch[c].bend = (int16_t)(((data[1] << 7) | data[0]) - 8192); pitch_dirty[c] = 1; break;   // applied on the next 10 ms tick
    default: break;
    }
}
void synth_ctl_byte(uint8_t b)
{
    if (b >= 0xF8) return;                                                   // realtime
    if (b == 0xF0) { in_syx = 1; syx_len = 0; syx[syx_len++] = b; return; }
    if (in_syx) {
        if (syx_len < (int)sizeof syx) syx[syx_len++] = b;
        if (b == 0xF7) { in_syx = 0; sysex(syx, syx_len); }
        return;
    }
    if (b & 0x80) {
        if (b >= 0xF0) { st_byte = 0; return; }                               // other system common: ignored
        st_byte = b; got = 0; need = datalen(b); return;
    }
    if (!st_byte) return;
    data[got++] = b;
    if (got == need) { message(); got = 0; }
}

// ---- lifecycle -------------------------------------------------------------------------------
void synth_ctl_all_off(void)
{
    for (int i = 0; i < GS2K_SLOTS; i++) { if (sl[i].on) wr_hw(slot_hw(i) + 0x1F, 3); sl[i].on = 0; }
}
int synth_ctl_init(const uint8_t *ctl, uint32_t len)
{
    if (len < 0x50 || memcmp(ctl, "GS2K", 4) != 0 || (rd32(ctl + 4) != 5 && rd32(ctl + 4) != 6)) return -1;
    blob = ctl; blob_len = len;
    voices = ctl + rd32(ctl + 0x08);
    banks = ctl + rd32(ctl + 0x10); nrows = rd32(ctl + 0x14);
    headers = ctl + rd32(ctl + 0x18); nheaders = rd32(ctl + 0x1C);
    kitdir = ctl + rd32(ctl + 0x20); nkits = rd32(ctl + 0x24);
    kits = ctl + rd32(ctl + 0x28);
    kitprog = ctl + rd32(ctl + 0x30); lsbrow = ctl + rd32(ctl + 0x34);
    tbl = ctl + rd32(ctl + 0x38); t_L = tbl + 256; t_V = tbl + 385; t_VC = tbl + 513; t_PT = tbl + 1409; t_PU = tbl + 1538; t_TS = tbl + 1667;
    t_EP = tbl + 1795; t_EPN = tbl + 1811; t_FR = tbl + 2195; t_VD = tbl + 2323; t_PR = tbl + 2579; t_LD = tbl + 2707; t_LC = tbl + 2963;
    t_AT = tbl + 2995; t_RT = tbl + 3059; t_VR = tbl + 3187; t_VDT = tbl + 3347; t_DLT = tbl + 3475; t_TMOD = tbl + 3731;
    t_KF = tbl + 3859; t_PL = tbl + 3865; t_PTR = tbl + 3993; t_FT = tbl + 4122; t_SR = tbl + 4250; t_SA = tbl + 1939; t_SD = tbl + 2067;
    { const uint8_t *cv = ctl + rd32(ctl + 0x3C); ncdir = rd32(cv); cdir = cv + 8; cblob = cv + ((8 + 2 * ncdir + 3) & ~3u); }
    vdir = ctl + rd32(ctl + 0x40); nvoices = rd32(ctl + 0x44);
    meg = 0;
    if (rd32(ctl + 0x4C) >= M2_LEN && memcmp(ctl + rd32(ctl + 0x48), "MEG2", 4) == 0) meg = ctl + rd32(ctl + 0x48);   // else dry
    memset(sl, 0, sizeof sl); memset(pend, 0, sizeof pend); memset(pitch_dirty, 0, sizeof pitch_dirty); rng_x = 0; nid_ctr = 0; dnrpn_ch[0] = dnrpn_ch[1] = 255; age_ctr = 0; st_byte = 0; in_syx = 0; got = 0;
    gs_defaults();
    for (int i = 0; i < GS2K_SLOTS; i++) wr_hw(slot_hw(i) + 0x1F, 3);        // every slot off
    fx_boot();
    return 0;
}
