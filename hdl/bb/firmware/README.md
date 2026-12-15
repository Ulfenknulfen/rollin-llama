<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# BeepBlaster firmware

`BeepBlaster.hex` is the firmware of the BeepBlaster 2.0
([Ulfenknulfen/Beepblaster-1.0-2.0](https://github.com/Ulfenknulfen/Beepblaster-1.0-2.0)),
the application image both of its ATmega328P run (no bootloader: the card
starts them at address 0). It is built from the BeepBlaster sources, which
extend Daniel Lehenbauer's
[arduino-midi-sound-module](https://github.com/DLehenbauer/arduino-midi-sound-module)
(MIT License, below). The BeepBlaster's additions to it are by Patrick
Bonner; in the BeepBlaster repository they are published under CC BY-NC-SA
4.0. Both MCUs run this same image; see `hdl/bb/bb_core.sv` for the board
around them.

`../bb_fw.mem` is this file as 16-bit words for the bitstream's ROM:

    python3 tools/bb_hex2mem.py hdl/bb/firmware/BeepBlaster.hex hdl/bb/bb_fw.mem

A new firmware needs a new bitstream (build/bb/build_bb.tcl): the ROM is in
it, so the personas push nothing at boot.

The original software's license:

    MIT License

    Copyright (c) 2018 Daniel Lehenbauer

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
