# MU50 reference (MAME)

The MU50 persona is checked against MAME's `mu50` driver (H8/3003 + SWP00).
`mame-mu50-ref.patch` applies to MAME commit
f8e4e45120768779b55cdfd682e505f26216baf3 and adds, all switched by environment
variables (nothing changes without them):

- `RL_MIDI=file`: MIDI bytes into SCI1 at 31250 baud, lines `ms b0 b1 ...`
  (hex), from machine time `ms` on. The firmware listens from about 5 s.
- `RL_SWPLOG=file`: every CPU write to the SWP00 (0x400000..0x4007ff), 7 bytes
  each: sample index (LE32, samples generated so far), register (LE16), data.
- `RL_RAW=file`: the SWP00's native 44.1 kHz output, LE32 pairs L/R, the
  18-bit value before MAME's resampling.
- `RL_IOLOG=1`: counts of the H8's internal I/O register accesses, at exit.
- `RL_SWPRD=1`: counts of the CPU's reads of SWP00 registers, at exit (the
  v1.05 program reads only the state register, 0x001).
- Effects memory: min/max offsets and accesses per sample of each delay
  buffer, at exit (`RLSPAN`).

Build (two cores, about 25 minutes the first time):

    git apply mame-mu50-ref.patch
    make SUBTARGET=mu SOURCES=src/mame/yamaha/ymmu50.cpp NOWERROR=1 \
         OPTIMIZE=2 SYMBOLS=0 NO_USE_PORTAUDIO=1 NO_USE_PIPEWIRE=1 USE_QTDEBUG=0 -j2

Run:

    RL_MIDI=notes.txt RL_RAW=out.raw RL_SWPLOG=swp.log SDL_VIDEODRIVER=dummy \
      ./mu mu50 -rompath roms -video none -sound none -nothrottle \
      -seconds_to_run 20 -skip_gameinfo

ROMs (roms/mu50, roms/mulcd): xr174c0.ic7 (v1.05), xq057c0.ic18,
xq058c0.ic19; mulcd.svg, hd44780u_b04.bin.

Measured with every reverb, chorus and variation type: delay offsets up to
55,073 (reverb), 30,516 (chorus), 62,194 (variation); MAME's rings are 128 K,
32 K and 128 K words. Internal I/O the v1.05 program uses: ITU channels 0-4,
SCI0 and SCI1, ports 4/6/9/A/B/C, A/D, bus and interrupt controller; no DMA.
- `RL_H8TRACE=file`, `RL_H8TRACE_N`, `RL_H8TRACE_SKIP`: per instruction start
  PC, total cycles, ER0-ER7, CCR (48 bytes); `RL_IRQLOG=file`: the instruction
  count and vector of every interrupt taken; `RL_IORD=file`: every read of
  internal I/O (0xffff00..) and the SWP00 with its cycle. `RL_H8COUNT=1`:
  executions per instruction handler, at exit.
- `RL_INTLOG=file`: every internal_interrupt / clear_interrupt of the
  interrupt controller (cycle, vector, set).
- `RL_RXLOG=file`: every write of a serial receive line (do_rx_w):
  now_as_cycles, total_cycles, id | state << 8 (20 bytes). The bench replays
  these as time-slice boundaries (sim/mu50 tb_h8io, last argument).
- `RL_SWPCYC=file`: every SWP00 write with the CPU's total_cycles and the
  stream's sample count (u64 cycles, u32 count, u32 address): the count is
  floor(cycles * 1e11 / 22675736961451) + 1 for every write of a run.
- `RL_LCDDET=1`: the HD44780's busy flag counted in CPU cycles
  (ceil(n * 10 MHz / 270 kHz) for n LCD clocks) instead of by a MAME timer,
  so status reads are deterministic; hdl/mu50/mu50_board.sv does the same.
