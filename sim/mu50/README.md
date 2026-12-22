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
The channel state sits in distributed RAM (one write address: register
writes, key-on and the reset values run as short sequences, `busy` covers
them); yosys: about 4.1 k LUTs + 196 RAM32M, 1,056 flip-flops (before:
24.5 k LUTs, 19.7 k flip-flops in Vivado).

`tb_megc`: the effects (MEG) as microcode. hdl/mu50/mkmeg.py writes MAME's
effects code statement by statement in a small DSL and assembles it
(meg_ucode.hex for the HDL, meg_ucode.h here); `meg_interp.h` runs it.
Bit-exact against the model, the model's buses in: the GM test, the stress
test, and 240 s through every reverb and chorus type and all four variation
variants. Per sample: 465-474 instructions, 43-46 delay reads, 13-15 writes.

`tb_meg` (`make meg`): hdl/mu50/swp00_meg.sv, the microcode engine, against
the model (the model's buses in). The delay memory answers like the PSRAM:
one access at a time, 14 clocks each. A write-through cache (1 K words per
buffer, filled by writes and read misses) takes the PSRAM accesses from 56 to
18-35 per sample; mkmeg.py list-schedules each block so reads issue early.
Bit-exact: the GM test (760,000 samples) and 1,300,000 samples of fx3
(reverb, chorus and variation types of all four variants). Frame: 981 clocks
average, 1350 max (budget at 64.512 MHz: 1463).

`tb_swp` (`make swp`): hdl/mu50/swp00.sv, the whole chip as the H8 sees it
(write queues tagged by sample, hand-over AWM -> MEG, wave cache and effects
memory on one PSRAM model). Bit-exact over 300,000 samples of the stress test;
715 clocks per sample unpaced, PSRAM busy 36 %.

`tb_h8` (`make h8`): hdl/mu50/h8h_core.sv, the H8/300H core that
hdl/mu50/mkh8.py generates from MAME's h8.lst (copy in hdl/mu50/mame/, with
MAME's own h8make.py parsing it), in lockstep with a MAME trace of the MU50
(RL_H8TRACE, RL_IRQLOG, RL_IORD; the NVRAM as the run started). Internal I/O
and SWP00 reads come from MAME's log, address and cycle checked. 13,000,000
instructions (boot, then 4 M with MIDI and interrupts) match: PC, cycle
count, ER0-ER7, CCR at every instruction, every I/O read at its cycle.
6.4 clocks per instruction with a zero-wait bus.

`tb_h8io` (`make h8io`): the core with hdl/mu50/h83003_io.sv (interrupt
controller, the five 16-bit timer channels, SYSCR: MAME's code ported, its
event rules kept), every access followed by the event sync. The timers and
the controller now raise the interrupts themselves (the SCI's still come from
MAME's RL_INTLOG at their cycle); 13,000,000 instructions stay in lockstep,
every timer/controller register read equals MAME's at its cycle.
17 clocks per instruction for now (the sync runs after every access).
