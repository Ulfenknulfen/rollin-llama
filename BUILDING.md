<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# Building Rollin' Llama

This file covers everything needed to build and test the card from source:
the simulations, the six FPGA bitstreams, the RP2040 firmware, the release
images and the DOS utility. To flash a board with a published release, use
the web flasher instead (see the README).

## Tools

| Tool | Version used | Needed for |
|---|---|---|
| Verilator | 5.048 | all simulations |
| Python 3 | 3.15 | the generators, the ROM staging and the image builder |
| numpy, scipy, pyusb | see below | `sim/analog_stage`, `tools/rl_mkanalog.py` and `tools/rl_capture.py` |
| Node.js | 22 | `make gs2k-pack` and `sim/rp2040js` |
| A host C compiler | any | the firmware unit tests in `sim/rp2040` |
| pico-sdk | 2.1.1 | the RP2040 firmware |
| arm-none-eabi-gcc | xPack 14.2.1-1.1 | the RP2040 firmware and the flasher stubs |
| CMake | 3.13 or later | the RP2040 firmware |
| nasm | 3.01 | `dos/ROLLIN.COM` |
| Vivado | 2025.2 | the bitstreams, the gate-level netlists, and the Xilinx cell models for the gate-level sims |

The Python packages go in a virtual environment, because Homebrew's Python
and the Python of Debian and Ubuntu refuse `pip install` outside one.
`make venv` creates `.venv` and installs `requirements.txt` into it.
`tools/test.sh` puts `.venv/bin` first on the PATH when `.venv` exists. To
run the tools by hand, activate it first with `. .venv/bin/activate`. pyusb
also needs libusb, from Homebrew or the distribution. On Windows,
`requirements.txt` also installs libusb-package, which bundles the libusb
DLL, and sounddevice and soundfile for `tools/rl_uac2_record.py`.

Use the xPack toolchain for the firmware. The Homebrew `arm-none-eabi-gcc`
has no newlib, and the pico-sdk link fails with a missing `nosys.specs`.

## Getting the source

The LA32 and reverb chips of the MT-32 and CM-32L personas come from
[mt32-hdl](https://github.com/eivindbohler/mt32-hdl). The H8/532 CPU, the
PCM chip and the SC-55 mk2 sub-MCU come from
[sc55-hdl](https://github.com/eivindbohler/sc55-hdl). This repository holds
both as git submodules under `ext/`, each pinned to a commit:

| Path | Repository | Used by |
|---|---|---|
| `ext/mt32-hdl` | mt32-hdl | the `mt32` and `cm32l` bitstreams, `sim/mt32top`, `sim/cm32ltop` |
| `ext/sc55-hdl` | sc55-hdl | the `sc55mk1` and `sc55mk2` bitstreams, `sim/sc55mk1top`, `sim/sc55mk2`, `sim/rp2040` and others |

Clone with the submodules:

    git clone --recurse-submodules https://github.com/eivindbohler/rollin-llama.git

In a clone made without that flag, fetch them afterwards:

    git submodule update --init

A plain `git pull` does not move the submodules. Run
`git submodule update` after a pull that changes their pinned commits.

The files under `hdl/` that wrap the submodule modules are thin shims. They
rename ports and adapt the interfaces to the card. They are not copies of
the chip RTL.

To build against another checkout of either repository, for example while
changing it, point the build at that checkout:

| Build | mt32-hdl | sc55-hdl |
|---|---|---|
| Vivado TCLs | `RL_MT32_RTL=/path/to/mt32-hdl` in the environment | `RL_SC55_RTL=/path/to/sc55-hdl` in the environment |
| Simulation Makefiles | `make MT32_RTL=/path/to/mt32-hdl/rtl` | `make SC55_RTL=/path/to/sc55-hdl/rtl` |

## Repository layout

| Path | Content |
|---|---|
| `hdl/card/` | The card tops, one per persona, and the shared blocks: the PSRAM controller, the bulk link, the UART, the audio and display streams, the DAC gain, the output stage, the clock generator. |
| `hdl/mcs96/` | The Intel 8095 (MCS-96) CPU of the MT-32 and CM-32L. |
| `hdl/mt32/` | The MT-32 and CM-32L shims around the mt32-hdl modules, and the wave fetch. |
| `hdl/h8532/`, `hdl/pcm/`, `hdl/sc55/`, `hdl/sm37450/` | The SC-55 shims around the sc55-hdl modules, and the SC-55 board logic. |
| `hdl/gs2k/` | The GS2K sample engine and its effects DSP. |
| `fw/rp2040/core/` | The firmware modules, written to build both for the RP2040 and on a host. |
| `fw/rp2040/tierb/` | The RP2040 build: `main.c`, the USB stack, the PIO programs and the CMake project. |
| `sim/` | The Verilator test benches. Each directory has its own Makefile. |
| `build/` | The Vivado TCL scripts, one directory per persona. |
| `board/` | The XDC pin and timing constraints. |
| `tools/` | The generators, the ROM staging, the image builder `rl_mkflash.py`, the GS2K pack builder and the capture tool `rl_capture.py`. |
| `design/` | Design notes on the analog output stage and the PSRAM. |
| `docs/` | Web Llamero, the web flasher, served by GitHub Pages. |
| `windows/` | `WebLlamero.exe`, the web flasher as a Windows program. |
| `dos/` | `ROLLIN.COM` and its source. |
| `ext/` | The two submodules. |

Some sources are generated. Change the generator and run it, and never edit
the output by hand:

| Output | Generator |
|---|---|
| `hdl/mcs96/mcs96_decode_pkg.sv` | `sim/mcs96/hdlgen/gen_decode.py`, from `sim/mcs96/isa/mcs96_isa.tsv` |
| `hdl/card/rl_vol_rom.sv` | `tools/rl_mkvol.py` |
| `hdl/card/rl_analog_coef.sv` | `tools/rl_mkanalog.py --write` |
| `hdl/gs2k/tables/*.hex` | `tools/gs2k_mktables.py` |
| `fw/rp2040/core/resample_coef.h` | `tools/rl_mkresample.py` |
| `fw/rp2040/core/gs2k_tables.h` | `tools/gs2k_mkctltables.py` |
| `sim/scenes/*.evt` | `sim/scenes/gen_scenes.py` |

## ROMs

The repository contains no ROM data, and neither do the bitstreams or the
UF2 files. The firmware pushes the ROMs to the FPGA at boot. The
simulations that run original firmware need the dumps on disk.

Put the dumps under `roms/`, which git ignores, with these names:

| File | Size | SHA-1 |
|---|---|---|
| `roms/mt32/MT32_CONTROL.ROM` | 64 KiB | `b083518fffb7f66b03c23b7eb4f868e62dc5a987` |
| `roms/mt32/MT32_PCM.ROM` | 512 KiB | `f6b1eebc4b2d200ec6d3d21d51325d5b48c60252` |
| `roms/cm32l/CM32L_CONTROL.ROM` | 64 KiB | `a439fbb390da38cada95a7cbb1d6ca199cd66ef8` |
| `roms/cm32l/CM32L_PCM.ROM` | 1 MiB | `289cc298ad532b702461bfc738009d9ebe8025ea` |
| `roms/sc55-mk1/sc55mk1_rom1.bin` | 32 KiB | `dd01ec54027751c2f2f2e47bbb7a0bf3d1ca8ae2` |
| `roms/sc55-mk1/sc55mk1_rom2.bin` | 256 KiB | `9c17f85e784dc1549ac1f98d457b353393331f6b` |
| `roms/sc55-mk1/sc55mk1_waverom1.bin` | 1 MiB | `8cc3c0d7ec0993df81d4ca1970e01a4b0d8d3775` |
| `roms/sc55-mk1/sc55mk1_waverom2.bin` | 1 MiB | `80e6eb130c18c09955551563f78906163c55cc11` |
| `roms/sc55-mk1/sc55mk1_waverom3.bin` | 1 MiB | `7454b817778179806f3f9d1985b3a2ef67ace76f` |
| `roms/sc55-mk2/sc55mk2_rom1.bin` | 32 KiB | `b91bb1d9dccffe831b7cfde7800a3fe32b2fbda6` |
| `roms/sc55-mk2/sc55mk2_rom2.bin` | 512 KiB | `078cb5feea05e80bb9a1bb857a2163ee434fd053` |
| `roms/sc55-mk2/sc55mk2_rom_sm.bin` | 4 KiB | `4d48578d811a762a8e7bfaf18989bcac70ae1ba4` |
| `roms/sc55-mk2/sc55mk2_waverom1.bin` | 2 MiB | `96708cb21381c2fd03de4babbf7aea301c7594a6` |
| `roms/sc55-mk2/sc55mk2_waverom2.bin` | 1 MiB | `4d91cdeaed048d653dbf846a221003c3a3f08279` |
| `roms/fb01/fb01_rom.bin` (v2.09; v2.06 is `4916469e1d40692c0a1de09fed0b95e2ceccc01e`) | 32 KiB | `049c482d6c91b7e2846757dd0f5138e0d8b687f0` |
| `roms/mu2000/mu2000-v2.01-h.bin` | 2 MiB | `00d008b6a2536a71681ce2f4fd1a5853406f82f2` |
| `roms/mu2000/mu2000-v2.01-l.bin` | 2 MiB | `fd8fe6a5cbba028d847453c004cb2dcf9ba02013` |
| `roms/mu2000/xv364a0.ic49` | 8 MiB | `e7098246b33c3cf22ed8cc15ed6383f8a06d17e9` |
| `roms/mu2000/xv365a0.ic50` | 8 MiB | `d45a2e85859e05046f3ede8317a9bb0b88898116` |
| `roms/mu2000/xw848a0.ic53` | 8 MiB | `9e8b55c2cbac3f69cc0b17aeaf02053145bfaeda` |
| `roms/mu2000/xw849a0.ic54` | 8 MiB | `7670d672e24d6388fa92799175f35869a140c451` |

`tools/rl_roms.py` holds the same table. Every script that reads a dump
checks it there, and prints a warning on a mismatch. Keep the two tables in
sync.

The simulation Makefiles build their own ROM-derived files with their
`data` targets. Two other steps write ROM-derived files under `build/data/`,
which git also ignores:

    python3 tools/rl_stage_roms.py       # the SC-55 CPU ROMs as hex, for sim/sc55mk2 and the mk2 song runs in sim/funcsim
    make gs2k-pack                       # the GS2K samples and control data, for make release

`make gs2k-pack` runs the same converter as the web flasher, under Node.

## Local inputs that are not in the repository

Some tests need inputs that this repository does not carry. Put them in
these places, which git ignores. `make clean` leaves them alone.

| Path | Content | Needed by |
|---|---|---|
| `roms/` | The ROM dumps, see above. | every test that runs original firmware, `make release` |
| `sim/mcs96/isa/ref/` | Intel's 8X9X manuals and datasheet. `sim/mcs96/isa/NOTES.md` lists them. | reading the ISA notes; no test reads them |
| `sim/funcsim/<CELL>.v` | 13 Xilinx cell models. `make -C sim/funcsim cells` copies them from a Vivado install and edits them for Verilator. | `sim/funcsim` |

## The test pieces

The SC-55 tests play MIDI packs that the repository carries. A pack is a
list of 8-byte records, each a MIDI byte and the CPU instruction count at
which the card receives it. `tools/rl_mid2pack.py` makes one from a MIDI
file.

| Pack | Content |
|---|---|
| `sim/synth/ref_data/chord/midi.bin` | piece 0, a three-note piano chord |
| `sim/synth/ref_data/multi/midi.bin` | piece 1, three parts with their own programs, two drum notes and a reverb send |
| `sim/synth/ref_data/bend/midi.bin` | piece 2, one note under seven pitch bends |
| `sim/synth/ref_data/filt/midi.bin` | piece 3, one note under a CC74 cutoff sweep |
| `sim/synth/ref_data/poly/midi.bin` | piece 4, 28 notes |
| `sim/synth/ref_data/suite/midi.bin` | piece 5, about 90 s on nine channels (eight melodic channels and drums) with program changes, controllers, bends and tempo changes; its last event is at 103.6 s pack time |
| `sim/sc55mk2/midi_mk2.mem` | the SC-55 mk2 test piece, multi (352 bytes) |

`tools/rl_suite.py` writes the suite piece as a MIDI file, and with `--pack`
as its pack:

    python3 tools/rl_suite.py suite.mid --pack sim/synth/ref_data/suite/midi.bin

The expected hashes belong to these packs. Chord, multi, bend, filt and
the mk2 pack have hashes from recorded traces. The poly and suite hashes are
regression baselines from the current RTL. A changed pack fails its gate
until you record a new hash. Other pieces you put under `sim/synth` stay
out of git.

## Simulations

`tools/test.sh` runs the tests below in tiers, several at a time, and skips
a test whose tools or ROMs are missing. `make test` runs the same script.
[CONTRIBUTING.md](CONTRIBUTING.md) describes the tiers and which tests a
change needs, and `tools/test.sh --list` names every test. This section
gives the commands behind the tests, to run one by hand.

Each directory under `sim/` has a Makefile. `make -C sim/<dir> run` builds
and runs it, unless the table below says otherwise. A run prints PASS or
FAIL and exits non-zero on a failure.

### Tests without ROMs

These need no ROMs and no local inputs:

| Command | Tests |
|---|---|
| `make -C sim/audio_stream run` | the audio capture stream |
| `make -C sim/bulk run` | the bulk link from the RP2040 |
| `make -C sim/dac_gain run` | the DAC gain stage |
| `make -C sim/disp_stream run` | the display stream |
| `make -C sim/mt32_outbuf run` | the buffer behind the LA32 chip: late samples |
| `make -C sim/midi_ovf run` | MIDI overflow in the CPU, the UART FIFO and the MIDI queue |
| `make -C sim/psram run` | the PSRAM controller against a PSRAM model |
| `make -C sim/sm_romfill run` | the sub-MCU ROM fill |
| `make -C sim/uart run` | the MIDI UART |
| `make -C sim/wcache run` | the wave cache |
| `make -C sim/wav i2s` | the I2S transmitter, looped back through the WAV recorder and compared bit for bit |
| `make -C sim/mcs96/pacer run` | the 8095 cycle pacer |
| `make -C sim/mcs96/sfr run` | the 8095 special function registers |
| `make -C sim/rp2040 unit unitstatus unitpsel unitlink unitsettings unitresample unitvol unitfwcrc unitopl3 unitopl3set unitdisplay` | the firmware modules, compiled for the host (`unitopl3set` and `unitdisplay` also need Node.js) |
| `python3 sim/mcs96/isa/check_isa.py` | the 8095 instruction table |
| `make -C sim/analog_stage run` | the vintage output stage, see below |
| `make -C sim/bb core` | the BeepBlaster core (two AVR MCUs, the board's output network) on `phrase.mid` in both modes; its output must equal the model in `tools/bb_mkfir.py` bit for bit |
| `make -C sim/bbtop run` | the BeepBlaster / OPL3 card top in all three modes: boot, MIDI over the service UART (OPL3: register writes over the bulk link, the frame time, no FIFO underruns), FIFO order, I2S pins, telemetry, the output hash |
| `python3 tools/rl_ds_check.py` | the BeepBlaster and OPL3 entries of `build/v8-data-sector.hex` against `rl_mkflash.py` |
| `make -C sim/rp2040 unitopl3` | the OPL3 GM driver (`fw/rp2040/core/opl3_ctl.c`) against a register file: pitch against a real SB16, levels, pan, voice stealing, sustain, drums, resets |

`make -C sim/bb lockstep` runs the BeepBlaster MCU (`hdl/bb/bb_mcu.sv`)
against simavr, one instruction at a time, for 80 million instructions on
each of four MIDI streams. It needs a built
[simavr](https://github.com/buserror/simavr) checkout in `SIMAVR`
(`make -C $SIMAVR/simavr libsimavr`, with libelf) and mido for the MIDI
file. simavr is the instruction-set reference only: its timers and its
USART are switched off, and the MCU's own peripherals (Timer/Counter2,
the USART receiver) follow the ATmega328P datasheet.

### The output stage fit

`tools/rl_mkanalog.py` fits the vintage output stage filters with numpy and
scipy, and prints a report. With `--write` it also rewrites
`hdl/card/rl_analog_coef.sv`. The fit depends on the
numpy and scipy versions. Python 3.15 with numpy 2.5.5 and scipy 1.18.1
gives different coefficients from the committed ones. The committed file is
the reference, and the bitstreams are built from it.

`make -C sim/analog_stage run` writes the expected output from the
coefficients in the committed file and simulates the filter against it. It
needs numpy, and does not depend on the numpy version.
`make -C sim/analog_stage table` refits and compares the fit with the
committed file. With other numpy or scipy versions it fails. Do not commit a
new `rl_analog_coef.sv` from such a fit unless the filters are meant to
change.

### Tests with ROMs

| Command | Tests | Needs |
|---|---|---|
| `make -C sim/mt32top data build gate` | the MT-32 card top, running the control ROM | `roms/mt32` |
| `make -C sim/cm32ltop data build gate` | the CM-32L card top | `roms/cm32l` |
| `make -C sim/sc55mk2 data run` | the SC-55 mk2 core with the multi piece, about 2 min | `roms/sc55-mk2` |
| `make -C sim/sc55mk2 data run_card` | the SC-55 mk2 card top, about 1 hour | `roms/sc55-mk2` |
| `make -C sim/sc55mk1 -j5 run` | the SC-55 mk1 core with the five short pieces; `run-suite` plays the suite piece, about 8 min | `roms/sc55-mk1` |
| `make -C sim/sc55mk1top data run` | the SC-55 mk1 card top, about 37 min | `roms/sc55-mk1` |
| `make -C sim/live data run` | the SC-55 mk1 card top in live mode: a tune over the MIDI pin, 10 s of WAV off the I2S pins, about 35 min | `roms/sc55-mk1` |
| `make -C sim/wav data run` | the SC-55 mk1 card top in demo mode: the first 10 s of the suite piece as a WAV, about 90 min | `roms/sc55-mk1` |
| `make -C sim/rp2040 -j4 run` | the firmware against the Verilated card tops, through the real pins, about 47 min. The `solo` scenario alone takes 45 min | `roms/sc55-mk1` |
| `make -C sim/gs2ktop run run-base` | the GS2K card top, playing `song.sched`. `run` then keys one note twice on the same slot and checks that the second voice starts like the first; `retrigger` runs that check alone | `roms/mu2000`, then `make gs2k-pack` |

The `mt32top` and `cm32ltop` Makefiles have three more gates. `sweep` shifts
the boot push against the CPU's tick divider and checks that the output hash
stays the same. `twice` runs the same piece twice and compares the hashes.
`live` checks that audio flows on the live MIDI path.

### Rendering your own MIDI file

`sim/live` plays a MIDI file through the SC-55 mk1 card top on the live MIDI
path and writes the output to `sc55mk1_song.wav`:

    make -C sim/live song-data song MID=/path/to/file.mid

`song-data` converts the file with `tools/rl_mid2pack.py`. Without `MID=`,
it takes a test piece: `PIECE=suite` is the default. The pack starts with a
GS reset and a 15 s settle gap, which the WAV leaves out. The WAV ends 4 s
after the last event, and the render stops at 600 s.

The sim takes about 2.3 minutes per second of simulated time on one core.
The chord piece takes 43 minutes, and the suite about 4 hours. Keep the
MIDI files and the WAVs out of git unless you hold the rights to them.

`sim/gs2ktop` runs the GS2K card top with the sample pack from
`make gs2k-pack` in the PSRAM models. `tools/gs2k_simmem.py` converts
`samples.bin` to the models' preload file. The register writes come from the
firmware's voice control, `fw/rp2040/core/synth_ctl.c`, which
`sim/rp2040/host_synth_ctl.c` runs on the host over `sim/gs2ktop/song.sched`
with the pack's `ctl.bin`. The test bench sends the writes over the bulk-link
pins at their times and hashes the first 100 ms of output. `run-base` places
the pack at the persona's resident-map PSRAM base. The recorded hash is a
regression baseline from the current RTL, not output recorded from an MU2000.
If a change to the engine, the effects or `synth_ctl.c` changes the hash,
`make -C sim/gs2ktop listen` writes `gs2k.wav` to listen to before you record
a new one.

### Gate-level simulation

`sim/funcsim` runs the netlist that each bitstream build writes next to the
bitstream, `<persona>_card_funcsim.v`. Copy the netlists into `sim/funcsim`,
or let the `fetch` targets copy them with `scp` from `SYNTH`, a host and
path you set.

Most cell models in `sim/funcsim` are this project's own. The other 13 are
Xilinx code, which the repository does not carry. Copy them from a Vivado
install once:

    make -C sim/funcsim cells UNISIMS=/tools/Xilinx/2025.2/Vivado/data/verilog/src/unisims

Without `UNISIMS`, the target uses `$XILINX_VIVADO`, which Vivado's
`settings64.sh` sets. The script stops if a cell differs from the 2025.2
version that its edits were written for.

| Command | Tests | Time | Needs |
|---|---|---|---|
| `make -C sim/funcsim mt32` | the MT-32 netlist plays piece 4; the hash must equal the RTL golden | about 35 min | `make -C sim/mt32top data` |
| `make -C sim/funcsim cm32l` | the same for the CM-32L | about 45 min | `make -C sim/cm32ltop data` |
| `make -C sim/funcsim boot-sc55mk1` | the SC-55 netlist boots and streams audio | about 2 min | `make -C sim/sc55mk1top data` |
| `make -C sim/funcsim song-mk2 MID=song.mid SECONDS=2` | a MIDI file through the SC-55 mk2 netlist to a WAV; `song-mk2-rtl` renders the same from the RTL for a sample-by-sample comparison | about 1.5 h for 2 s | `make -C sim/sc55mk2 data` |

`song-mk1`, `song-mt32` and `song-cm32l` do the same for the other
personas. The sims run on one core, so run them in parallel.

### Firmware in an RP2040 emulator

`sim/rp2040js` runs the built firmware in the rp2040js emulator. It checks
the bulk link's PIO waveform. Build the firmware first, then:

    cd sim/rp2040js
    npm install
    npm run smoke

`sim/rp2040js/midi_smoke.mjs` checks USB MIDI enumeration and MIDI
forwarding to the FPGA UART, but it does not pass with the current
firmware. The firmware runs USB on the RP2040's second core, and rp2040js
emulates only the first. `sim/rp2040js/README.md` has the details.

`sim/rp2040js/bootrom.mjs` is the Raspberry Pi RP2040 B1 bootrom under the
BSD 3-clause license.

## Bitstreams

Vivado builds one bitstream per persona. Each TCL finds the repository from
its own path, so run it from an empty directory anywhere:

    mkdir -p run/mt32 && cd run/mt32
    vivado -mode batch -source /path/to/rollin-llama/build/mt32/build_mt32.tcl

| Persona | Script | Output |
|---|---|---|
| `mt32` | `build/mt32/build_mt32.tcl` | `mt32_card.bit` |
| `cm32l` | `build/cm32l/build_cm32l.tcl` | `cm32l_card.bit` |
| `sc55mk1` | `build/sc55mk1/build_sc55mk1.tcl` | `sc55mk1_card.bit` |
| `sc55mk2` | `build/sc55mk2/build_sc55mk2.tcl` | `sc55mk2_card.bit` |
| `gs2k` | `build/gs2k/build_gs2k.tcl` | `gs2k_card.bit` |
| `BB_BTS`, `OPL3` | `build/bb/build_bb.tcl` | `bb_card.bit` (one bitstream, both personas) |

The part is `xc7s50csga324-2`, the FPGA on rev 1.1 boards. The bitstreams
are compressed. Each run also writes timing and utilization reports and a
`*_funcsim.v` netlist. The log prints the worst setup slack on a line
ending in `_WNS`. The script does not stop when timing fails, so check that
line.

Two arguments after `-tclargs` change the build. Neither is for release:

- `instr` adds performance counters to the telemetry, in a different
  telemetry format from the release build.
- `missdelay=N`, with `instr`, adds N clocks to each PSRAM miss, to measure
  how much latency a persona tolerates.

Each run also writes `<persona>_card.src`, a stamp with the commit it built
from, whether the tree had uncommitted changes, the `-tclargs`, any RTL
override, and the CRC-32 of the bitstream. Untracked files do not count as
changes. Build all six from the same commit as the firmware, and copy each
`.bit` with its `.src` into one directory for the image builder. The default
is `build/card/release-bits`.

## RP2040 firmware

    export PICO_SDK_PATH=~/pico-sdk                   # 2.1.1
    export PICO_TOOLCHAIN_PATH=~/toolchains/xpack-arm-none-eabi-gcc-14.2.1-1.1/bin
    cd fw/rp2040/tierb && mkdir -p build && cd build
    cmake .. -DCMAKE_BUILD_TYPE=Release
    make -j8

This writes `rl_tierb.bin` and `rl_tierb.uf2`. The firmware has two slots: 128 KB at
offset 0 and, for the persona drivers, 256 KB at 0x050000 (`flash_ext.ld` lists
the files). Both files hold both parts. The build patches a length
and a CRC-32 into the image, which the firmware checks at every power-up.
`rl_bulk_test.uf2` is a test image for `sim/rp2040js`.

A firmware UF2 alone does not make a working board. The image builder below
combines the firmware with the bitstreams and the flash layout records.

Two diagnostic options replace the audio on the USB audio input, so never
release them. `-DRL_UAC2_TEST_COUNTER=ON` sends a sample counter (left) and
packet and index numbers (right), which shows frames the host drops.
`-DRL_UAC2_TEST_STATS=ON` implies it and also marks zero-padded frames and
puts the delivery state into the first frames of each packet: ring level,
feed packets, link CRC errors and junk bytes, ring overruns, missed USB
frames, main-loop timing and the GS2K starvation counters. Record them
bit-exact with `tools/rl_uac2_record.py --diag` (below); its docstring lists
the slots.

## Images and releases

`make help` in the repository root lists the targets.

`make uf2` builds the two public files without any ROM data:

    make uf2 BITS=build/card/release-bits

It reads the firmware from `fw/rp2040/tierb/build/rl_tierb.bin`, the six
bitstreams from `BITS`, and the flash layout records from
`build/v8-data-sector.hex`. It writes, under `build/card/`:

- `rollin-llama-<version>.uf2`, the update file. It keeps the ROMs and the
  settings.
- `rollin-llama-<version>-full.uf2`, the recovery file. It rewrites the
  lower 16 MB of the flash.
- `rollin-llama-<version>-nodata.img`, the 32 MB image both UF2 files come
  from. It has no ROM data.

`<version>` is the output of `git describe`.

`make release` builds the same two files plus a 32 MB image of the whole
flash, with the ROMs, for an external flash programmer. It needs the ROMs, the GS2K pack, and the
staged data of `sim/mt32top`, `sim/cm32ltop` and `sim/sc55mk1top`. The
`sim/sc55mk1top` data also holds the test packs, which the image builder
strips. It refuses to run unless HEAD is a clean release tag.
`tools/rl_bits_check.py` then checks the bitstream stamps. It refuses a
bitstream built from another commit, from a tree with uncommitted changes,
with `-tclargs` or with an RTL override, and a stamp whose CRC-32 does not
match the `.bit` beside it. It checks the image with
`tools/rl_manifest_check.py`, and fails if the flash layout records no
longer match `build/v8-data-sector.hex`. The 32 MB image contains ROM data:
never publish it. `FULL_ONLY=1` builds only the recovery file, for a release
that changes the flash layout.

## Flashing

- A `.uf2` file: put the board in BOOTSEL mode, so it comes up as the
  RPI-RP2 drive, and copy the file onto it. Or use the web flasher.
- The ROMs: use the web flasher. They live in the upper 16 MB of the flash,
  which a `.uf2` cannot reach.
- The 32 MB image: an external flash programmer, or SWD with a debug probe.

## Tools for the card and the sims

`tools/rl_capture.py` records the card's audio over USB into a WAV and
checks every sample against the card's audio hashes. It needs pyusb and
libusb, and the capture interface switched on in the web flasher's Settings
card. `--seconds` sets the length, `--golden` compares the running hash
with a known value, and `--disp` also writes the front-panel writes as a
log. With the vintage output stage on it reports `FILTERED` instead of
`BIT-EXACT`, because the stream then carries the filtered signal:

    python3 tools/rl_capture.py out.wav --seconds 30 --disp disp.log

`tools/rl_uac2_record.py` records the card's USB audio input bit-exact on
Windows: WASAPI exclusive mode, past the Windows mixer, level control and
effects, which can change samples and insert silence of their own. It needs
sounddevice and soundfile. `--diag` checks the counters of a diagnostic
build (above) and reports lost, repeated and zero-padded packets:

    python tools/rl_uac2_record.py out.flac --seconds 60 --diag

`tools/rl_displog.py` summarises a front-panel write log: the write rate,
the gaps, the bursts and the refresh period. `--text` replays the SC-55's
LCD, and `--text --sed1200` shows the MT-32's display data bytes as text.
The logs come from `rl_capture.py --disp` or from the `displog` targets of
`sim/sc55mk1top`, `sim/sc55mk2` and `sim/mt32top`:

    make -C sim/sc55mk1top data displog
    python3 tools/rl_displog.py sim/sc55mk1top/disp_sc55mk1.log --text

`tools/mid2sched.py` converts a MIDI file to the schedule format of
`sim/gs2ktop/song.sched`, one line per MIDI message with its time in
milliseconds. `--until-ms` stops at a time, and `--stats` prints a summary:

    python3 tools/mid2sched.py song.mid song.sched --until-ms 20000

## The web flasher

`docs/` is a static page with no build step. Serve the directory over HTTP
on localhost, because WebUSB needs a secure context:

    python3 -m http.server -d docs 8000

The page is in English and German. The English texts stand in `index.html`
and `app.js`, the German ones in `docs/i18n.js`, keyed by the English text. A
text without a translation shows in English. After changing a text, run
`node tools/flasher_i18n_check.mjs`: it lists missing and leftover
translations.

The machine code the flasher runs on the RP2040 is in `docs/stub`.
`make -C docs/stub` builds it and prints the hex for `docs/stubs.js` and
`docs/boardrev.js`. `make -C docs/stub check` also tests the hash code on
the host.

`windows/build.sh` packs the page into `windows/WebLlamero.exe`. It needs Go
1.22 or later and `x86_64-w64-mingw32-windres` (Debian and Ubuntu:
`binutils-mingw-w64-x86-64`).

## The DOS utility

    make dos

This assembles `dos/rollin.asm` with nasm into `dos/ROLLIN.COM`.

## Cleaning up

`make clean` removes every build output: the simulation objects and staged
data, `build/data`, `build/card`, the firmware build directory, logs and
`__pycache__`. It does not touch `roms/`, the local inputs listed above or
the submodules.
