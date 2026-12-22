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
