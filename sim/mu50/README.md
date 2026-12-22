# sim/mu50

`swp00_model.cpp/.h`: MAME's SWP00 (src/devices/sound/swp00.cpp, commit
f8e4e45120768779b55cdfd682e505f26216baf3, BSD-3-Clause, Olivier Galibert)
made standalone: the MAME device glue is replaced by `mame_shim.h`, the
address map by `write()`/`read()`, the sound stream by `sample()`. The synthesis
code is unchanged.

`replay <waves 4 MB> <swp.log> <ref.raw|-> [out.raw]` plays a write log taken
with ref/mu50 (RL_SWPLOG) and compares each sample with MAME's (RL_RAW).
Checked bit-exact: 30 s of GM notes and drums, and 250 s through every
reverb, chorus and variation type (1.4 M writes, 11 M samples).

The waves are xq057c0.ic18 followed by xq058c0.ic19.

`tb_awm` (`make awm`): hdl/mu50/swp00_awm.sv, the AWM2 half (32 channels up
to the seven effect buses), against the model's buses, sample by sample.
Bit-exact: the 30 s GM test, and 480,000 samples of the stress test
(2,400 random notes on 16 parts, program and bank changes, pitch bend,
modulation, filter and sustain controllers). Frame time: 370 clocks average
there; a DPCM channel whose stream position ran far ahead (reprogrammed
without key-on) steps every byte in between, as MAME does, and one such
frame took 190,000 clocks: the output FIFO's lead has to cover that.

`tb_megc`: the effects (MEG) as microcode. hdl/mu50/mkmeg.py writes MAME's
effects code statement by statement in a small DSL and assembles it
(meg_ucode.hex for the HDL, meg_ucode.h here); `meg_interp.h` runs it.
Bit-exact against the model, the model's buses in: the GM test, the stress
test, and 240 s through every reverb and chorus type and all four variation
variants. Per sample: 465-474 instructions, 43-46 delay reads, 13-15 writes.
