<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
# JV-880 simulation

`hdl/jv880` is the Roland JV-880 persona: ext/sc55-hdl's H8/532 and PCM
engine with the JV-880's deltas from Nuked-SC55 (`mcu_jv880`).

## Against Nuked-SC55 (`tb_jv880.cpp`, synth_top_jv880)

The reference is Nuked-SC55 by nukeykt (master), built headless: a driver in
place of its SDL main loop that posts MIDI by output frame, logs the CPU cycle
of every MIDI byte (`NK_MIDILOG`), writes the PCM's sample words (`NK_RAW`),
loads and saves the NVRAM and presses keys by frame. Its interpolation table is
set back to the values ext/sc55-hdl implements (Nuked commit 9c98ab9 changed
two entries after the bundle was written).

Checked:

- 7 s from power-on with the factory NVRAM: boot, notes on parts 1-4 and the
  rhythm part, a program change. Every sample is equal, and so is the CPU's
  cycle count at the end (133,643,532).
- 'Factory preset' from an empty NVRAM (Utility, nine dial steps, Enter,
  Enter): the NVRAM afterwards is byte for byte Nuked's.

The JV-880 does not set itself up from an empty NVRAM: it shows "Internal RAM
read error" and stays silent until 'Factory preset' runs.

## The card core (`tb_jv880_core.cpp`, jv880_core)

jv880_core against a flag-protocol memory model, in live mode as the card runs
it: rom1 and the NVRAM through the boot windows, waves and rom2 preloaded, the
DAC-rate consumer, MIDI on the ext port. Checked: turbo boot to the serial
receiver in 3 s, then exactly 32,000 frames a second with the notes playing;
the battery read-out returns all 512 packets of both halves, equal to the
NVRAM; 'Factory preset' through the panel-key window from an empty NVRAM gives
Nuked's factory image.
