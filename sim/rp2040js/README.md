<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# Firmware binaries in rp2040js

Runs the pico-sdk UF2s from fw/rp2040/tierb in the rp2040js emulator.
bulk_smoke.mjs checks the bulk-link PIO waveform from rl_bulk_test.uf2.

    npm install
    npm run smoke        # bulk_smoke (rl_bulk_test.uf2)

midi_smoke.mjs checks TinyUSB USB-MIDI enumeration, event streaming on the
bulk endpoint, and raw MIDI forwarding to the FPGA link on uart1 (GP4/GP5,
4.096 Mbaud), including DIN-jack input on uart0 RX. It does not pass with
the current firmware, and `npm run smoke` leaves it out. The firmware runs
USB on core 1 (fw/rp2040/tierb/usb_core1.c). rp2040js emulates core 0 only
and has no inter-core FIFO, so core 0 waits forever in
multicore_launch_core1() and USB never enumerates. sim/rp2040 tests the
same MIDI routing in fw/rp2040/core against the Verilated card.

Build the firmware first:

    export PICO_SDK_PATH=~/pico-sdk            # 2.1.1
    export PICO_TOOLCHAIN_PATH=~/toolchains/xpack-arm-none-eabi-gcc-14.2.1-1.1/bin
    cd fw/rp2040/tierb && mkdir -p build && cd build
    cmake .. -DCMAKE_BUILD_TYPE=Release && make -j8

Debug helpers, both taking an optional UF2 path (default rl_tierb.uf2):

- `node pc_probe.mjs` prints the program counter every 500 ms for 3 s, to
  find where a boot hangs.
- `node gdb_probe.mjs` starts a GDB server on port 3334 with the core
  halted: `arm-none-eabi-gdb rl_tierb.elf -ex 'target remote :3334'`.

Gotchas encoded in midi_smoke.mjs:
- loadBootrom() RESETS the chip and blank-fills flash: bootrom first, UF2 after.
- core.VTOR must be set to 0x10000100 before jumping to the app vector table.
  boot2 does this on real silicon; skipping it makes the SDK's RAM vector
  table copy read bootrom garbage (IRQ installs then hard-assert or wild-jump).
- bootrom.mjs is the B1 bootrom from wokwi/rp2040js's demo folder (BSD-3
  pico-bootrom build). The SDK runtime calls ROM functions.
