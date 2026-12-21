<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# hdl/fb01: the FB01 persona, a Yamaha FB-01

`rl_fb01.sv` is the machine around its original 32 KB program ROM: Z80, 16 KB
RAM, uPD71051 USART, HD44780 LCD, YM2164. It shares the BeepBlaster's bitstream
(`hdl/card/rl_top_bb.sv`, select value `0x0004`). The RP2040 pushes the ROM into
block RAM at every start and passes MIDI through unchanged. The memory map comes
from MAME's `src/mame/yamaha/fb01.cpp`.

| File | |
|---|---|
| `rl_fb01.sv` | memory, I/O, USART, LCD, clocks |
| `fb_cpu.sv` | bus strobes and clock enable around TV80 |
| `rl_fb01_src.sv`, `fb_fir.mem` | 62.5 kHz to 48 kHz (`tools/fb01_mkfir.py`) |

Different from the original: the panel keys are never pressed, the RAM has no
battery: the RP2040 reads it out (`fb_ram_dump.sv`) and keeps it in flash, and
pushes it back before the next start (zero if it has none); MIDI OUT goes
nowhere, the LCD is never busy.

With both Yamaha ROMs it boots, shows its name, plays in tune and follows program
changes, volume and voice stealing (simulated, `make -C sim/fb01 core ROM=...`).
It takes MIDI only 3.4 s after its start: until then it shows "FB-01 ready !!!",
and what came meanwhile it drops. The board waits for that (`persona.c`).

## ikaopm/: YM2164

[IKAOPM](https://github.com/ika-musume/IKAOPM) by Sehyeon Kim (Raki), commit
`08a5b40ed14418319287df450f7d4a523ddeed5e`, BSD 2-Clause (`ikaopm/LICENSE`).

Added, parameter `OPP = 1` for the YM2164: timer B at half the rate, the test
register at 09 instead of 01, the TL ramp (registers 00-07, TL bit 7).

Corrected against Nuked-OPM, for both chips:

- envelope rates that overflow 63 still attack at once
- the attack curve is `level += ~level * weight / 16`
- the envelope rate is taken once per tick for all 32 operators, and the step
  pattern uses the counter's two lowest bits
- no attack step in the key-on sample itself
- all four operators of a key-on start in the same sample
- the parallel output drops the same mantissa bits as the DAC for negative values

## tv80/: Z80

[TV80](https://github.com/hutch31/tv80), commit
`66a131c38d05ef58b3d8c4f1507a72e6e4aa5d65`, MIT (`tv80/LICENSE`), unchanged.

## Tests, in sim/fb01

    make core      the whole FB-01 with the test program
    make refs      clone the references for the next two
    make opm z80   the YM2164 against Nuked-OPM, the Z80 against superzazu/z80
    make core ROM=<32 KB ROM>    boot a real ROM, print the LCD, write out.s16

`make -C sim/bbtop run` has it in the card top.
