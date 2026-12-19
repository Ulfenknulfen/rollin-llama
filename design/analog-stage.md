<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# Vintage output stage — a model of the originals' analog output path

The stage runs on the mt32, cm32l, sc55mk1 and sc55mk2 personas. It is
gated in simulation and measured on the card (see "Measurement on the
card").

## Why

The card plays the synth's samples through a PCM5102A, whose interpolation
filter is flat to the band edge. The originals were not flat:

- **SC-55 mk1 / mk2**: NEC uPD63200 resistor-string DAC, no oversampling,
  output held for one sample period; the RC poles after it sit at tens of
  kHz. In band the response is the hold's sinc: -0.9 dB at 8 kHz, -2.1 dB
  at 12 kHz, -3.4 dB at 15 kHz (32 kHz). A measurement of a real mk2
  fits the sinc model within 0.22 dB.
- **MT-32 (1st edition main board, firmware 1.xx)**: PCM54 DAC -> 4051
  demux -> per-channel sample & hold -> two cascaded second-order
  multiple-feedback low-pass stages (M5218). The stages have a resonant
  hump before the knee that more than cancels the hold's droop: +4.6 dB at
  11.7 kHz, then a cliff (-1.2 dB at 16 kHz). DC gain 3.2 (level only).
- **CM-32L (CM-64 LA board = the CM-32L main board; also the "new" MT-32
  board)**: same chain with NJM4565 stages, unity DC gain, peak +5.3 dB at
  13.1 kHz, falling more gently (+3.3 dB at 16 kHz).

So the card is slightly brighter than an SC-55 and noticeably duller than
an MT-32/CM-32L in the 10-14 kHz presence region. The stage is OFF by
default (flat, bit-exact); on, it applies the original's curve.

## Sources (all service-manual component values; nothing from any emulator)

- MT-32 Service Notes, 1st edition (Aug. 1987), main board 79377310 00
  circuit diagram: per channel, stage 1 R20 18k (in) / R18 32k (node->out)
  / R19 22k (node->inv) / C9 1500p (node->gnd) / C10 100p (inv->out);
  stage 2 R11 15k / R12 27k / R13 15k / C5 3300p / C6 100p.
- MT-32 Service Notes, 3rd edition (Oct. 1988), main board 79377310 01:
  stage 1 R27 6.8k / R25 6.8k / R26 6.8k / C14 5600p / C13 220p; stage 2
  R5 10k / R6 10k / R7 10k / C3 5600p / C2 220p. The REV S/H feeds the same
  node through 10k (R28/R32) = 0.68 of the SYN gain.
- CM-64 Service Notes (Aug. 1989), LA board 79556310 00 (silk: "CM-32L
  MAIN BOARD ASSY"): R67/R86/R64 6.8k, C83 5600p, C75 220p; R69/R61/R60
  10k, C67 5600p, C66 220p — identical to the 3rd-edition MT-32.
- MFB low-pass: H(s) = -(R2/R1) / (1 + s C2 (R2 R3/R1 + R2 + R3) +
  s^2 C1 C2 R2 R3). Sample & hold = zero-order hold at the frame rate:
  |H| *= |sinc(f/fs)|.

Cross-check only (not used): the curves derived here agree with the
numbers quoted in the Munt project's description of its own model to
0.01 dB (old) and 0.1 dB (new), and its 0.68 reverb factor is the
10k/6.8k input-resistor ratio above.

## Implementation

`tools/rl_mkanalog.py` computes each target (DC-normalised magnitude,
0..fs/2), fits two cascaded digital biquads by least squares on dB error,
quantises to Q3.15 (18-bit) and checks the QUANTISED response: max error
0.009 dB (mt32), 0.002 (cm32l), 0.001 (sc55mk1/mk2) over 20 Hz..15.7 kHz.
It generates `hdl/card/rl_analog_coef.sv` (one coefficient set per
persona, selected by the PERSONA parameter = the top's bitstream) and
the golden vectors of `sim/analog_stage/`.

`hdl/card/rl_analog_stage.sv` sits in the I2S clock domain between the
persona's frame pop and `rl_dac_gain`: s16 in, s16 out, per channel two
direct-form-I biquads on 25-bit Q18.7 data with one sequential 25x18 MAC
(one DSP48E1), 20 MACs per frame, round-half-up to Q18.7, saturate, s16
out with saturation; output 38 clocks after frame_tick (the mk2's frame is
256). The filter runs in both modes (warm at switch-on); OFF selects the
captured input, so the output timing is mode-independent and OFF is a
bit-exact bypass. Peak gain +5 dB (MT-32/CM-32L) means a full-scale tone
at 12-13 kHz saturates — as the original's analog stage would.

Register: bulk-link stolen halfword 0xFFFF04 (`rl_bulk_rx an_mode/an_tgl`,
next to volume 0xFFFF00 and PSRAM base 0xFFFF02): bit 0 stage on, bit 1
capture tap after the stage. Reset 0/0 = the pre-feature behaviour.

Capture tap: `rl_audio_stream` normally sees the pre-stage frames (every
bit-exact proof, hash and golden); with bit 1 set it sees the stage's
output instead (mt32/cm32l: same clock domain; sc55: toggle-synced back
into clk_sys). The tap bit leaves every hash and golden unchanged.

Firmware (`core/synthdef.c`, `synthdef_stage_*`): one on/off per synth, the
last parameter of its synth defaults: index 5 on the MT-32 and CM-32L, 20 on
the SC-55 mk1 and mk2 (SysEx `F0 7D 52 4C 08 <kind> <param> <set> <value>
F7`, off by default). The card's register gets the RUNNING synth's switch,
pushed after `bulk_done()` at persona boot like the volume and on every
change. With the stage on, the firmware sets the tap bit too, so the capture
stream and USB audio carry the filtered signal like the DAC; off, they stay
on the bit-exact frames. Bit 7 of the fmt byte in the 0xA8 info packet tells a
capture which of the two it gets, and `rl_capture.py` never reports the
filtered one as bit-exact. The web flasher shows the switch in each synth's tab
under "Synth defaults"; like the other values it is written to flash on Save.
Settings records up to version 4 held one flag per family (bits 3 and 4);
they read as on for both synths of the family.

For measurements, SysEx `F0 7D 52 4C 05 <mm> F7` sets whole families live
and unsaved: bit 0 = MT-32 and CM-32L on, bit 1 = both SC-55s on, bit 2 =
capture tap after the stage even with the stage off (never saved); `06` queries (reply `... 06 <mm>
F7`, a family bit is set if either synth is on).
The synths switch independently because the stage does different things. On
the MT-32/CM-32L it is a +5 dB presence peak. On the SC-55s it is a 2 dB
top-octave droop that is hard to hear.

Firmware and bitstreams must match. A bitstream without the stage forwards
0xFFFF04 as a plain write.

## Gates

- `sim/analog_stage make run PYTHON=<python with numpy+scipy>`: table and
  goldens regenerated, four persona builds, 1000 frames bypass bit-exact
  + 3094 frames bit-exact against the generator's integer model, latency
  38 clocks in both modes, CDC and tap bit.
- `sim/bulk`: test 10, register consumed, neighbours forwarded.
- `sim/rp2040 make unitsynthdef unitsettings unitpsel`: the switch per synth,
  the settings upgrade and SysEx 05/06.
- Persona tops: Verilator builds of mt32top/sc55mk1top/cm32ltop.
- Synthesis: Block RAM Tile count must NOT move; DSP48E1 +1 per persona.
- On the card: capture the same piece with the tap after and before the
  stage, and compare per-band levels with the generator's curve. On the
  SC-55 mk2, compare with a line-in recording of a real unit.

## Measurement on the card

Synthesis (-2): the stage adds one DSP48E1 per persona and no Block RAM.
The totals are 39 DSP48E1 on sc55mk1, 25 on mt32, 28 on cm32l and 44 on
sc55mk2.

Method: a piece plays from silence twice, once with the capture tap
before the stage (SysEx 05 00) and once after it (05 03), both captures
bit-exact (window hashes). The long-term spectral ratio post/pre, in
1/6-octave bands, is then compared against the model. The SC-55s played a
GS test piece (6 min / 150 s), the MT-32 and CM-32L an MT-32 test sequence
(the GS piece is all channel 1, which they ignore).

| persona | max |post/pre - model| | rms | note |
|---|---|---|---|
| sc55mk2 | 0.16 dB | 0.06 dB | 100 Hz..15.5 kHz, 369 s |
| sc55mk1 | 0.58 dB | 0.12 dB | the 0.58 is one top band; <= 0.1 to 12 kHz |
| mt32    | 0.63 dB | 0.14 dB | top band only (model cliff, 1/6-oct band); +4.4 dB at 11-12 kHz as modelled |
| cm32l   | 0.38 dB | 0.11 dB | +4.9..5.1 dB at 12-14 kHz as modelled |

Real unit: a line-in recording of a real SC-55 mk2, divided by the card's
pre-stage capture of the same piece, tracks the sinc within +-0.4 dB from 4
to 15.5 kHz. A line-in recording of the card over the same capture removes
the line-in chain's own response.

The mode is switched live in MIDI mode (SysEx 05), no reboot, no click.
Family split verified on the mk2: MT-32 bit set + tap -> 10.6 kHz tone
unchanged (stage off), SC-55 bit set + tap -> -1.53 dB (stage on).
