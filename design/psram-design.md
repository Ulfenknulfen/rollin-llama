<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# PSRAM memory design

The card's synth memory is two AP Memory APS6404L-SQN chips (64 Mbit,
1.8 V, quad-SPI) run as one 16 MB memory of 32-bit words. Chip 0 holds the
even halfword ([15:0]) of every word and chip 1 the odd one ([31:16]), each
at chip byte address `word x 2`, high byte first. A 32-bit read drives both
chips with the same command and takes 4 data clocks. A 16-bit read or write
touches one chip.

Two chips give the capacity to keep every persona's data resident at once
(15,017 KiB of the 16,384 with all five ROM sets, see "Resident map") and halve
the data clocks of a 32-bit read.

## Pins and board

Pins are in `board/rl_sc55_common.xdc` (sc55mk1, sc55mk2, gs2k) and
`board/rl_mt32_sync.xdc` (mt32, cm32l). Bank 34 runs at 1.8 V, LVCMOS18,
slew FAST, drive 8.

| Signal | Chip 0 | Chip 1 |
|---|---|---|
| CE# | K2 | P1 |
| SCLK | M2 | U1 |
| SIO0..3 | N1, K1, L1, M1 | T1, P2, R1, U2 |

The design needs a pull-up on each CE# to the PSRAM rail. It keeps the
chips deselected while the FPGA reconfigures, which is what lets the memory
keep its contents across a persona switch.

## Controller: `hdl/card/rl_psram_ctrl.sv`

The controller and PHY run on `clk_ps`. It accepts four request kinds over
a 2-phase toggle from the bridge:

| Kind | Command | Pad clocks |
|---|---|---|
| RD16 | EBh (QPI read) | 2 cmd + 6 addr + 6 wait + 4 data |
| RD32 | EBh on both chips | same, plus 4 per extra word of a burst (`req_blen`, up to 15) |
| WR16 | 38h (QPI write) | 2 cmd + 6 addr + 4 data |
| WRB | 38h on both chips | 4 per 32-bit word, for as many words as the bridge streams |

A burst write (WRB) stops the pad clock while the next word is not ready.
It closes on the bridge's `wb_end`, at the chip's 1 KB page end, or when the
CE#-low budget runs out (`WB_BUDGET_CLKS` = 640 clocks: 5.2 us at
122.88 MHz, 6.5 us at 98.304 MHz, inside the datasheet's 8 us tCEM). The
callers keep RD32 bursts aligned, so they never cross a page.

Start-up waits tPU (`INIT_WAIT_CLKS`, 20000 clocks on the card), sends a
QPI-framed F5h, then SPI 35h. A chip still in QPI mode from the previous
persona leaves QPI on the F5h. A chip in SPI mode sees two stray bits and
drops them. The controller sends no reset (66h, 99h) unless `INIT_RESET` is
set, because the datasheet does not promise that a reset keeps the array.

The pad clock is `clk_ps` inverted through a gated ODDR, so data launched on
a `clk_ps` rising edge is centred on the chip's sampling edge. The SIO
drivers turn on when CE# falls, a cycle before the first nibble, so the
output-enable path is never single-cycle. `CPH_CLKS` = 3 keeps CE# high for
tCPH (18 ns) between frames.

## Bridge: `hdl/card/rl_psram_bridge.sv`

The bridge is the personas' memory port, on `clk_sys`. It has three ports:

- The CPU port uses the request/flag protocol on a 25-bit halfword address.
  Writes are posted: `write_flag` pulses when the operands are latched.
- The wave port takes a level request and answers with `gnt`, then
  `rvalid` with the addressed halfword and the whole 32-bit word.
- The burst read port is the gs2k sample cache's. It takes a 64-byte
  aligned address and `blen` extra words, and returns 1 + `blen` words
  through a 32-word FIFO.

A pending wave read beats a waiting CPU operation, at most `WVB_PRI_MAX`
times in a row. A burst read goes after a wave read and before a CPU
operation, with the same cap.

Write combining builds the boot fill's burst writes. A posted write to an
even halfword completes to the client at once and is held. The write to the
next halfword makes a 32-bit word, which goes into an open WRB frame. The
frame closes before any read, a write that is not the frame's next word, a
base change, or 32 quiet clocks (`WB_IDLE_CLKS`). The bridge flushes a held
halfword before it dispatches a read, so ordering is kept.

`base` (7 bits, from `rl_bulk_rx`) is added to address[22:16] of the CPU,
wave and burst ports at request capture, carry dropped. Everything after
the capture works on physical addresses.

The PSRAM refreshes itself: `enable_refresh` is ignored and `refresh_mode`
is constant 0.

## Clocks and read capture

`clk_ps` is an integer multiple of `clk_sys` from the same MMCM
(`hdl/card/rl_clkgen.sv`), so the bridge to controller toggles are
synchronous, STA-timed paths. `clk_ps_cap` is `clk_ps` again at
`PS_CAP_PHASE_DEG`. It clocks the read-capture IOB flops, which are then
re-registered into `clk_ps`. `RD_LAT` is the whole-cycle part of the pad
round trip.

| Persona | clk_sys | clk_ps | Ratio | Capture phase | RD_LAT |
|---|---|---|---|---|---|
| sc55mk1, sc55mk2, gs2k | 40.96 MHz | 122.88 MHz | 3x | 75 deg | 3 |
| mt32, cm32l | 49.152 MHz | 98.304 MHz | 2x | 22.5 deg | 3 |

3x on the LA personas would be 147 MHz, above the chip's 144 MHz limit.

The chip drives a nibble from tACLK (5.5 ns max) after a falling pad edge
until tKOH (1.5 ns) after the next one. The XDC constrains the capture path
with a setup multicycle of 2 and no hold multicycle. A new nibble arrives
every cycle, so the hold check must stay on the edge before the setup edge.
A `-hold 1` multicycle on that path hides real hold failures.

## Memory map

Bulk-link and PSRAM addresses are halfword addresses. Each persona sees its
own raw map from 0. `rl_bulk_rx` consumes four registers and never forwards
them to the core:

| Address | Register |
|---|---|
| 0xFFFF00 | volume |
| 0xFFFF02 | PSRAM base, `ps_base[6:0]` in 64 K-halfword (128 KB) units, reset 0 |
| 0xFFFF04 | vintage output stage mode |
| 0xFFFF06 | piece select: [2:0] piece, [3] demo, [4] live; reset 0x10 (live) |

The tops decode 0x700000 and up as BRAM windows before the bridge, so those
writes never reach PSRAM.

| Persona | PSRAM contents (raw halfword address) | BRAM windows |
|---|---|---|
| mt32 | PCM ROM, bit-permuted, 512 KB at 0x000000 | control ROM at 0x700000 |
| cm32l | PCM ROM, bit-permuted, 1 MB at 0x000000 | control ROM at 0x700000 |
| sc55mk1 | wave ROM, 3 MB at 0x000000; rom2 at 0x180000 (`ROM2_BASE_W`) | rom1 at 0x700000 |
| sc55mk2 | waverom1, waverom2, then rom2, 3.5 MB from 0x000000 (rom2 at 0x180000) | rom1 at 0x700000, rom_sm at 0x710000 |
| gs2k | the GS sample pack from 0x000000 | none (the firmware keeps the control tables) |

The sims also load test data the release image leaves out: the mt32 and
cm32l event slots at 0x200000 and the sc55 MIDI pieces at 0x200000
(`MIDI_BASE`). gs2k forwards writes from 0x800000 up to its voice registers
and effects window (`hdl/card/gs2k_core.sv`).

## Resident map

All five personas' PSRAM data stay in the 16 MB at once.
`rl_mkflash.py resident_map` places them in manifest order, packed from 0
in base units. A persona whose image matches an earlier persona's image
(same flash bytes, same raw address) takes that persona's base. The CM-32L
PCM's lower half is the MT-32 PCM, so mt32 and cm32l share base 0 and those
512 KB exist once. Any other overlap, and anything past 16 MB, makes
`rl_mkflash.py` exit with an error. With all five ROM sets the placement is:

| Persona | Base register | KiB |
|---|---|---|
| mt32 | 0x00 | 0 .. 512 |
| cm32l | 0x00 | 0 .. 1,024 |
| sc55mk1 | 0x08 | 1,024 .. 4,352 |
| sc55mk2 | 0x22 | 4,352 .. 7,936 |
| gs2k | 0x3E | 7,936 .. about 15,017 |

`rl_manifest_check.py` prints this layout for any image. The RLRM block
(manifest sector, 0x020400) holds each persona's base, extent and two
expected push hashes. The RLSH block (0x020500) holds a third.

The firmware (`fw/rp2040/core/persona.c`) fills the memory one of three
ways:

- A cold fill runs on the first boot after the RP2040 comes up. It sends
  every persona's base register and PSRAM images through the booting
  persona's bitstream, skipping an image already sent to the same physical
  address (`fill_dup`). It then sends the booting persona's base and BRAM
  images, and checks the push hash against `hash_cold`.
- A warm switch sends only the base register and BRAM images, and checks
  against `hash_warm`. A miss clears the resident flags and the boot retries
  once, cold.
- A solo fill sends one persona's base, its own PSRAM images, the base
  again and its BRAM images, checked against `hash_solo`. The firmware
  falls back to solo fills when ROM data is missing (an all-FF probe of a
  PSRAM image) or when a full fill's hash misses. A card with only some ROM
  sets can then still boot the personas it has ROMs for.

`rl_mkflash.py` computes all three hashes the way `rl_bulk_rx` accumulates
them. The base register halfwords are payload halfwords, so the hashes
include them.

## Persona switch

Changing the interface clock between personas needs nothing from the chip.
It has no PLL or DLL, every command is self-timed from CE#, and the limits
are tCLK (144 MHz maximum) and tCEM. The controller's start-up assumes nothing
about the chip's mode, and it does not reset the chip, so the contents
survive the switch.

## Timing and latency

`make -C sim/psram run` reports these at the shipping capture timing,
identical at both pad-delay corners:

| | 3x (122.88 MHz) | 2x (98.304 MHz) |
|---|---|---|
| Wave read latency, idle CPU port | 9 clk_sys average, 13 max | 13 average, 17 max |
| Back-to-back posted CPU writes | 13.6 clk_sys each | 15.6 each |
| Sequential fill through write combining | 7.6 clk_sys per halfword | 7.6 per halfword |

## Simulation

- `sim/psram/rl_sim_psram.sv` is a behavioural APS6404L written from the
  datasheet. It models SPI and QPI modes, EBh, 38h, F5h, 35h, the reset
  pair and the 1 KB page wrap. It checks tCLK, tCSP, tCHD, tCPH, tCEM,
  setup and hold of driven data, unknown commands and writes that end on a
  half byte, and counts errors and resets. `INIT_FILE` preloads one half
  (`HALF`) of a 32-bit-word image, the `sdram_init.mem` files the
  `tools/*_mkmem.py` scripts and `tools/rl_mk2_simmem.py` write.
  `START_QPI` starts the model in QPI mode.
- `sim/psram/rl_sim_psram_pads.sv` adds output and input pad delays
  (`D_OUT`, `D_IN`). The card-top sims use it with 1.9 and 0.65 ns. With
  zero-delay pads the 122.88 MHz capture edge falls inside the chip's
  invalid window.
- `make -C sim/psram run` runs the burst-read test at both corners, then
  the bridge test at 3x and 2x at both corners and a warm start (chips
  already in QPI with data). The bridge test covers single and burst
  accesses, write combining (page crossing, link-paced, odd start and
  length, idle flush) and the base register. `make -C sim/psram sweep`
  maps capture phase, `RD_LAT` and corner at 122.88, 98.304 and 81.92 MHz.
- The card-top sims (`sim/mt32top`, `sim/cm32ltop`, `sim/sc55mk1top`,
  `sim/sc55mk2`, `sim/gs2ktop`), `sim/live`, `sim/wav` and the gate-level
  sims in `sim/funcsim` run two `rl_sim_psram_pads` behind the real top.
- `sim/rp2040` runs the firmware against `rl_top_sc55mk1`: `make resident` (cold
  fill, warm switch, a corrupted warm hash refused and retried cold),
  `make residentshared` (two personas sharing an image at one base, the
  mt32 and cm32l case) and `make solo`.
- `make -C sim/funcsim song-mk2-rtl-base` pushes the mk2 ROM image to blank
  chips at a non-zero base and checks that the song renders
  sample-identical to the base-0 render.
