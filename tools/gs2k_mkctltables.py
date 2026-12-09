#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""gs2k_mkctltables.py — the gs2k control laws as integer tables, emitted as
fw/rp2040/core/gs2k_tables.h. Formula-derived only (the ROM-derived laws —
pan, cutoff byte map — travel in the GS pack's ctl.bin).

Laws:
  rate_reg(r)      EG rate byte 0..63 -> 1/256 units per 48 kHz frame over the 16384-unit range,
                   T63 = 3.5 ms full sweep, x2 per 4 steps down (chip speed = 2 x rate)
  rate_half        chip speed byte 0..127 (drum records) -> the same, rate = speed / 2
  peg_rate(s)      SWP30 pitch-EG speed code -> 1/256 units per ctl tick (the chip's level_step law, 16 codes down)
  gm2_att(v)       40 log10(v/127) in 1/1024-octave units (6 dB = 1024) — the GS2K master volume only
  e_of_a(a)        SWP30 filter parameter (11 bits: 3-bit octave, 8-bit mantissa; MAME swp30 p1 =
                   (0x101 + m) << e, f = p1/65536) -> cutoff exponent, 1/1024 oct above 20 Hz, at the -3 dB point of the
                   chip's own Chamberlin recurrence (the nominal 2 sin(pi fc/fs) law is far too dark above 2 kHz)
  res_of_idx(i)    SWP30 filter_b index 0..31 (p2 = i + 4, damping (16 - (p2 & 7)) << (4 - (p2 >> 3)) / 128)
                   -> the engine's resonance field r 0..15 (damping 1.414 x 2^(-r/4), nearest)
  ATT_UNIT         the firmware's level unit (0.75 dB: 2 chip 4.4 steps) in engine attenuation units = 128
  exp2_12k         2^(f/12288) Q1.30 over f = 8i, i = 0..1536 (interpolated on the low 3 bits)
  chorus tables    GS chorus parameter bytes -> delay samples, depth (10.6), LFO increment, feedback, level
The level / velocity / cutoff / pan / send tables themselves are the MU2000's (ROM) and travel in
the GS pack's ctl.bin (docs/gs2kpack.js builds it), never here.
"""
import math, os, sys
FS = 48000; T63 = 0.0035; SILENT = 16384; E_MAX = 8726; E_BYP = 9920
def rate_reg(r):
    t = T63 * 2 ** ((63 - r) / 4)
    return max(1, min(65535, int(round(16384 * 256 / (t * FS)))))
def gm2_att(v): return SILENT if v <= 0 else min(SILENT, int(round(-40 * math.log10(v / 127) * 1024 / 6)))
ATT_UNIT = 128
# Fixed output trim added to every slot's attenuation (engine units, 1024 = 6 dB): 1616 = -9.47 dB.
# Measured through the card's USB audio tap (EBU R128, two game soundtracks): without the trim gs2k
# sits 9-10 dB above the SC-55 mk1/mk2 on the same material and its peaks hit full scale. The sends
# are taken after the slot attenuation, so dry and wet move together.
OUT_TRIM = 1616
CUT_ANCHOR = 0                                     # MAME's law as is: S-MU2000 kept it and matched an MU2000EX to ~0.6 dB per third-octave band
                                                   # (no octave offset: a +1.17 oct offset seen in one recording came from a register error, not the chip)
def chip_lp_db(f, d, w):
    """|H| in dB of the SWP30's integer Chamberlin low-pass (MAME swp30.cpp filter_block::step: h = x - l - d b; b += f h; l += f b, the
    NEW b) at normalised frequency w (rad/sample): H = f^2 z^-1 / ((1 - z^-1)^2 + f d z^-1 (1 - z^-1) + f^2 z^-1). With f = 1 (a = 0x7ff)
    the recurrence degenerates to a pure delay: the chip's "fully open" IS flat to Nyquist, which an MU2000 recording confirmed"""
    z1 = complex(math.cos(w), -math.sin(w))
    den = (1 - z1) ** 2 + f * d * z1 * (1 - z1) + f * f * z1
    return 20 * math.log10(abs(f * f * z1 / den) + 1e-12)
def chip_damping(idx): return ((16 - ((idx + 4) & 7)) << (4 - ((idx + 4) >> 3))) / 128.0
def e_of_a(a):
    """SWP30 filter_1_a parameter (0..0x7ff) -> engine cutoff exponent, the chip's nominal law: f = p1 / 65536, p1 = (0x101 + m) << e,
    fc = asin(f / 2) x 44100 / pi; e = 1024 log2(fc / 20). Exact because the engine now runs the chip's own recurrence at 48 kHz with
    f' = 2 sin(pi fc / 48000). a = 0 = the chip's filter off -> E_BYP"""
    if a <= 0: return E_BYP
    ee, m = (a >> 8) & 7, a & 0xff
    fc = math.asin(min(1.0, ((0x101 + m) << ee) / 65536.0 / 2)) * 44100 / math.pi
    return max(0, min(E_MAX, int(round(1024 * math.log2(fc / 20))) + CUT_ANCHOR))
def lp_f3(f, fs):
    """-3 dB frequency of the Chamberlin low-pass with coefficient f, damping 1, at sample rate fs (None if above 0.49 fs)"""
    if chip_lp_db(f, 1.0, 2 * math.pi * 0.49) > -3.0: return None
    lo, hi = 1.0, 0.49 * fs
    for _ in range(40):
        mid = math.sqrt(lo * hi)
        if chip_lp_db(f, 1.0, 2 * math.pi * mid / fs) > -3.0: lo = mid
        else: hi = mid
    return math.sqrt(lo * hi)
def res_of_idx(i): return i & 31                    # the engine's damping table IS the chip's (32 steps, pass 6c)
EXP2_12K = [int(round(2 ** (8 * i / 12288) * 2 ** 30)) for i in range(1537)]
def exp2_12k(x):
    """2^(x/12288) as (mantissa Q1.30 in [2^30, 2^31), octave): integer, interpolated"""
    oct = x // 12288; f = x - oct * 12288; i = f >> 3; r = f & 7
    m0, m1 = EXP2_12K[i], EXP2_12K[i + 1]
    return m0 + (((m1 - m0) * r) >> 3), oct
STEP_K = 60211                                     # round(44100/48000 * 2^16)
def step_of(p12k):
    """pitch in 1/12288 octave (1/1024 semitone) relative to the root -> 8.24 step"""
    m, oct = exp2_12k(p12k)
    sh = 22 - oct
    v = (m * STEP_K) >> sh if sh >= 0 else (m * STEP_K) << (-sh)
    return min(0xffffffff, v)
def rt_scaled(rt_samples, time):
    """RT60 samples x 2^((time-64)/24), integer"""
    m, oct = exp2_12k((time - 64) * 512)
    v = rt_samples * m
    return (v >> 30 << oct) if oct >= 0 else (v >> (30 - oct))
# element LFO (SWP30 per-channel LFO, MAME swp30.cpp): speed byte 0..63 -> chip step byte >> 1 (0..31),
# f = 44100 x step / 2^18; our 16-bit phase per 48 kHz frame. Pitch depth: chip fine mode = (depth x 0x400) >> 11
# units peak = depth / 2; amplitude: the chip's unipolar (state x amp) >> 5 taken as a bipolar swing of half.
def lfo_inc(step): return int(round(44100.0 * (step & 63) / 262144.0 * 65536 / FS))   # element byte 9 is the chip step as is (0x129d3c)
def lfo_delay_ticks(d): return ((3 * d) >> 2) + 3 if d else 0                            # element byte 10 -> 20 ms ticks (0x127cc0)
# amplitude: the chip's amp LFO is UNIPOLAR attenuation (triangle from the bottom = no attenuation): peak = (0xffe x 2 x byte) >> 5
# = 256 x byte envelope units, and the chip's envelope unit (4.10: 1024 per 6 dB) IS the engine's. The engine's LFO is bipolar, so
# the CPU adds half the peak to the slot attenuation and gives the LFO the other half (register byte = half >> LFO_DA_SHIFT);
# the engine's amp tap takes the triangle a quarter period late (-1 at key-on), so the sum starts at zero attenuation (S-MU2000 38).
def lfo_da_half(amd): return (amd & 127) * 128
LFO_DA_SHIFT = 6
CTRL_DIV = 32                                      # PEG/FEG tick every 32 frames: their rates are x32 per tick
def rate_ctl(r): return min(65535, rate_reg(r) * CTRL_DIV)
FEG_STEP = 128                                     # FEG level byte step = 32 chip cutoff units = 1/8 octave (firmware 0x12897e: (byte - 64) << 7, >> 2 into the filter)
SERVICE_MS = 10.0                                  # the MU2000's per-voice envelope/LFO service: the 2.5 ms kernel tick walks 32 of the 128 voices per
                                                   # tick (0x129844), so one voice is serviced every 10 ms
FEG_DIV = 480                                      # the engine's FEG ticks on the global 10 ms grid, the MU2000's service: rates = the FR table as is (whole units)
# PEG (the SWP30's hardware pitch EG, slot 0x10 target / 0x0b speed; S-MU2000 doc/upstream.md 13, measured on an MU2000EX): the firmware
# converts (level - 64) x 75 cents (>> 2, >> 1, x1, << 1 by element byte 19) through a 256-per-octave table into 0x10, and the chip ADDS
# that value to the 1024-per-octave pitch — so one level step is 16 engine units (1/1024 oct) at code 2: 4 / 8 / 16 / 32 by code.
# The register holds the level as a signed byte x 2^PEG_SHIFT (+-2 octaves, 18.75-cent resolution).
PEG_SHIFT = 4
def peg_units(lv, code): return ((lv - 64) * 16) >> (2 - code) if code < 3 else (lv - 64) * 32
# PEG rate: the chip steps its pitch EG every 44.1 kHz sample by level_step(speed - 16) — the amplitude EG's increment table 16 codes
# lower (MAME swp30.cpp level_step, S-MU2000's signed extension: 8 codes = x2). Mean increment per sample, then per 32-frame ctl tick x 256.
def chip_mean_step(L):
    if L >= 0x78: return 127.0
    k0, k1 = L >> 3, L & 7
    if L >= 0x48:
        k0 -= 9; a = (4 << k0) - 1; b = (2 << k0) - 1
        return b + (a - b) * bin([0x00, 0x20, 0x44, 0xa2, 0x55, 0x75, 0xee, 0xfe][k1]).count('1') / 8.0
    if L >= 0x40: return 0.5 + bin([0x00, 0x01, 0x22, 0xa8, 0x55, 0xab, 0x77, 0xfd][k1]).count('1') / 16.0
    return (8 + k1) / 16.0 / 2 ** (8 - k0)
def aeg_rate(speed):
    """chip envelope speed code 0..127 (the firmware's attack / decay / release tables: 0x1F4DB8 / 0x1F4E38 / 0x1F4EB8) -> the engine's
    AEG rate, 1/256 units per 48 kHz frame: the chip's level_step mean per 44.1 kHz sample (pass 6c: the T63 / x2-per-4-steps law
    ran fast releases about twice too slow)"""
    return max(1, min(65535, int(round(256 * 44100.0 / FS * chip_mean_step(speed)))))
def peg_rate(speed):
    """chip speed code 0..127 (slot 0x0b bits 14-8, from the firmware's PR table) -> 1/256 engine units per ctl tick; 127 = instant"""
    if speed >= 127: return 65535
    return max(1, min(65535, int(round(256 * CTRL_DIV * 44100.0 / FS * chip_mean_step(speed - 16)))))
LFO_TICK_FRAMES = 960                              # the LFO delay / fade state machine runs every other service = 20 ms = 960 frames
MW_PMOD = 10                                       # part byte 32 (XG multipart 0x20 "MW LFO PMod depth") default: mod wheel -> TMOD[(10 x CC1) >> 7]

def main(out):
    L = []
    def tab(name, t, vals, fmt='%d'):
        L.append(f"static const {t} {name}[{len(vals)}] = {{" + ','.join(fmt % v for v in vals) + "};")
    L.append("// SPDX-License-Identifier: GPL-2.0-or-later\n// Copyright (C) 2026 Eivind B\u00f8hler")
    L.append("// GENERATED by tools/gs2k_mkctltables.py — do not edit (formula-derived, nothing from any ROM)")
    L.append("#ifndef GS2K_TABLES_H\n#define GS2K_TABLES_H\n#include <stdint.h>")
    L.append(f"#define GS2K_SILENT {SILENT}\n#define GS2K_E_MAX {E_MAX}\n#define GS2K_E_BYP {E_BYP}\n#define GS2K_STEP_K {STEP_K}")
    tab('gs2k_rate', 'uint16_t', [rate_reg(r) for r in range(64)])
    tab('gs2k_rate_half', 'uint16_t', [rate_reg(min(63, k / 2)) for k in range(128)])      # index = chip speed byte (drum records)
    tab('gs2k_rate_ctl', 'uint16_t', [rate_ctl(r) for r in range(64)])
    tab('gs2k_lfo_inc', 'uint16_t', [lfo_inc(v) for v in range(64)])
    L.append(f"#define GS2K_MW_PMOD {MW_PMOD}")
    L.append(f"#define GS2K_LFO_TICK_FRAMES {LFO_TICK_FRAMES}\n#define GS2K_PEG_SHIFT {PEG_SHIFT}\n#define GS2K_FEG_STEP {FEG_STEP}\n#define GS2K_FEG_DIV {FEG_DIV}\n#define GS2K_LFO_DA_SHIFT {LFO_DA_SHIFT}")
    tab('gs2k_peg_rate', 'uint16_t', [peg_rate(v) for v in range(128)])
    tab('gs2k_aeg_rate', 'uint16_t', [aeg_rate(v) for v in range(128)])
    tab('gs2k_lfo_delay', 'uint8_t', [lfo_delay_ticks(d) for d in range(128)])
    tab('gs2k_gm2_att', 'uint16_t', [gm2_att(v) for v in range(128)])
    L.append(f"#define GS2K_ATT_UNIT {ATT_UNIT}")
    L.append(f"#define GS2K_OUT_TRIM {OUT_TRIM}")
    tab('gs2k_e_of_a', 'uint16_t', [e_of_a(a) for a in range(2048)])
    tab('gs2k_res_of_idx', 'uint8_t', [res_of_idx(i) for i in range(32)])
    tab('gs2k_exp2_12k', 'uint32_t', EXP2_12K, '%uu')
    L.append("#endif")
    open(out, 'w', encoding='utf-8').write('\n'.join(L) + '\n')
    print("wrote", out)
if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'fw', 'rp2040', 'core', 'gs2k_tables.h'))
