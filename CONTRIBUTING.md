# Contributing

Bug reports, fixes and new tests are welcome. Open an issue first for a large
change, such as a new persona or a change to the flash map, so we can agree on
the approach before you write the code.

The HDL of the MT-32 and CM-32L synthesizer chips lives in
[mt32-hdl](https://github.com/eivindbohler/mt32-hdl), and the HDL of the SC-55
chips in [sc55-hdl](https://github.com/eivindbohler/sc55-hdl). Both are
submodules under `ext/`. A change to a chip goes to that repository first,
with its own tests. This repository then moves the submodule to the new
commit.

## Setup

[BUILDING.md](BUILDING.md) lists the tools and their versions. The tests need
at least these:

- Verilator 5.048, `make`, a C++17 compiler and Python 3. Other Verilator 5
  versions work, but the recorded results come from 5.048.
- The Python packages in `requirements.txt`. `make venv` installs them into
  `.venv`, which `tools/test.sh` uses.
- pico-sdk 2.1.1 and the xPack `arm-none-eabi-gcc`, for the firmware tests.
  Set `PICO_SDK_PATH` and `PICO_TOOLCHAIN_PATH` as BUILDING.md describes.
- Node.js and npm, for the rp2040js emulator test and the GS2K pack.

Clone with the submodules:

```sh
git clone --recurse-submodules https://github.com/eivindbohler/rollin-llama.git
```

The `roms` tier needs the ROM dumps under `roms/`, with the names and digests
in BUILDING.md. The recorded hashes hold only for those dumps, so
`tools/test.sh` checks the SHA-1 of every ROM a test reads and stops when one
differs. Copy the files into `roms/`: git ignores the directory, but not a
symlink named `roms`. Never commit a ROM dump or a file made from one.
`.gitignore` covers `roms/`, `build/data/` and the staged sim data.

## Running the tests

`tools/test.sh` runs the tests in four tiers. `make test` runs the same
script.

| Tier | What it runs | Time |
| --- | --- | --- |
| `quick` | the unit sims, the firmware unit tests and build, the rp2040js emulator test, the flasher stubs, and the mt32-hdl and sc55-hdl suites without ROMs. No ROMs needed. | about 4 min on 18 cores |
| `roms` | the card tops running the original firmware, each against its recorded audio hash, and the two submodule suites with the ROMs | about 65 min on 18 cores. The sc55mk2 card top alone takes an hour, `fw-sim` 47 min and `sc55mk1top` 37 min. |
| `long` | the boot-phase sweeps, the long WAV renders and the gate-level sims of the netlists | several hours |
| `fpga` | all six bitstreams, built with Vivado 2025.2, with a timing check | about 8 min with 5 builds at a time on 24 threads |

```sh
tools/test.sh                  # the quick tier
tools/test.sh quick roms       # two tiers
tools/test.sh mt32top 'sim-*'  # tests by name or pattern
tools/test.sh --list           # every test, and what each one lacks here
make test TESTS="quick roms" JOBS=8
```

The script prints a line for each test as it finishes, and exits with status 1
if a test fails. A test whose tools or ROMs are missing is skipped, and its
line says what is missing. Each test writes `build/test/logs/<test>.log`.

### The fpga tier

The fpga tier builds the bitstreams in `build/test/fpga/run/<persona>` and
copies each `.bit` with its `.src` stamp to `build/test/fpga/bits`. It fails a
persona when Vivado fails or misses a timing constraint, and prints the worst
setup, hold and pulse width slack.

Vivado runs on Linux and Windows only. To build on another machine over ssh,
set `VIVADO_HOST`. The script copies the working tree there, with the
uncommitted changes and `.git`, and never the ignored files such as `roms/`.

```sh
VIVADO_HOST=user@buildhost \
VIVADO_SETTINGS=/tools/Xilinx/2025.2/Vivado/settings64.sh \
FPGA_JOBS=5 tools/test.sh fpga
```

The build runs under `nohup`, so a dropped connection does not stop it.
`tools/test.sh --help` lists the other settings. A build peaks at about
4 GB of RAM, so set `FPGA_JOBS` to suit the machine.

`build/fpga-baseline.txt` holds the slack and the LUT, register and block RAM
counts of each persona from the last recorded build. The fpga tier prints the
change from it, and a WARN line when the setup slack fell by more than 0.2 ns
or a count grew by more than 2%. A warning does not fail the run. Vivado gives
the same result for the same sources, so any change comes from the change
under test. The baseline only applies to Vivado 2025.2.

When a change moves the numbers on purpose, record a new baseline and commit
it with the change:

```sh
FPGA_RECORD=1 VIVADO_HOST=user@buildhost tools/test.sh fpga
```

The script writes the file only when every build passes. Say in the pull
request why the numbers moved.

## Which tests to run

Run the `quick` tier before every pull request. Add these for the parts you
changed:

| You changed | Also run |
| --- | --- |
| `hdl/` used by a persona | `roms` for that persona, such as `tools/test.sh mt32top`, and `fpga` |
| `hdl/card/`, the parts all personas share | `roms` and `fpga` |
| `fw/rp2040/` | `fw-sim` |
| `tools/`, the image and UF2 builders | `make uf2` with a set of bitstreams |
| `docs/` | `flasher-stubs` and `flasher-i18n`, part of `quick` |
| a submodule | see below |

Run the `long` tier for a change that moves timing at the clock edges, such as
a clock-domain crossing, a reset change or a new constraint. The gate-level
sims need the netlists that the fpga tier writes, such as
`build/test/fpga/run/mt32/mt32_card_funcsim.v`. Copy them into `sim/funcsim`,
and stage the Xilinx cell models as [BUILDING.md](BUILDING.md) describes.

### Testing a submodule change

Each submodule has `tools/test.sh` and a CONTRIBUTING.md. To test a change in
a separate checkout of mt32-hdl or sc55-hdl against this repository, point
`MT32_RTL` or `SC55_RTL` at its `rtl/` directory:

```sh
MT32_RTL=~/src/mt32-hdl/rtl tools/test.sh quick roms
SC55_RTL=~/src/sc55-hdl/rtl tools/test.sh quick roms
```

The sims and the local fpga build then use that checkout, and the
`mt32-hdl` and `sc55-hdl` tests run its suite. A remote fpga build refuses
these overrides. It builds from the commits checked out in `ext/`.

## Changing a recorded hash

The card tops compare a hash of their audio output with a recorded value. A
change that alters the audio on purpose also changes the hash. To record a new
one:

1. Listen to the new output. `make -C sim/gs2ktop listen` writes `gs2k.wav`,
   and `sim/wav` and `sim/live` write WAV files for the SC-55 mk1.
2. Run the `record` target where the Makefile has one, such as
   `make -C sim/mt32top record`. It prints the hash without the check.
3. Put the new value where the old one is: in the test bench, such as
   `EXP_HASH` in `sim/mt32top/tb_rl_top_mt32.sv`, or in the Makefile, such as
   `GS2K_HASH` in `sim/gs2ktop/Makefile`.
4. In the pull request, say why the output changed and how you checked the
   new output.

A hash that changes without an intended change to the audio is a bug.

## Pull requests

- Run the tiers from the table above, and paste the summary lines of
  `tools/test.sh` into the pull request.
- Say which tests you could not run, such as the `roms` tier without the
  ROMs.
- Keep one change per pull request. A submodule move goes in its own commit.
- Write commit messages in the imperative mood, with a short first line.
- New files carry the SPDX line `GPL-2.0-or-later` and a copyright line. By
  contributing, you license your change under GPL-2.0-or-later.
