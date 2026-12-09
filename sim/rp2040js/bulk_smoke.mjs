// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// bulk_smoke.mjs: bulk-link waveform check. rl_bulk_test.uf2 runs the
// firmware's PIO program (fw/rp2040/tierb/bulk_link.pio) on GP8-13 in
// rp2040js.
//
// Reconstructs the frame the way rl_bulk_rx does (sample BL_D0..3 on each
// BL_CLK rising edge while CS is low) and verifies:
//   1. frame content: [A5][12][34][56] + the known payload bytes
//   2. CS framing (no clocks outside CS-low)
//   3. the bulk SM's CLKDIV is the integer divider 2 (160 MHz clk_sys to
//      the 80 MHz PIO clock, hal_bulk_init)
//
// Nibble rate and the inter-halfword gap are static properties of the PIO
// program (2 cycles per nibble, BL_GAP_DELAY) at a fixed divider. rp2040js
// batches PIO execution, so edge timestamps cannot measure them. The
// sim/rp2040 tests run the same pacing against the Verilated card, and the
// FPGA's telemetry bulk-error counter checks it on hardware.
//
//   node bulk_smoke.mjs        # expects fw/rp2040/tierb/build/rl_bulk_test.uf2
// =============================================================================
import { readFileSync } from 'fs';
import { bootromB1 } from './bootrom.mjs';
import { Simulator, GPIOPinState } from 'rp2040js';

const uf2Path = process.argv[2] ?? '../../fw/rp2040/tierb/build/rl_bulk_test.uf2';
const EXPECT = [0xA5, 0x12, 0x34, 0x56,
                0x11, 0x22, 0x33, 0x44, 0xAA, 0x55, 0xDE, 0xAD, 0xBE, 0xEF];

const sim = new Simulator();
const rp2040 = sim.rp2040;
rp2040.loadBootrom(bootromB1);
const uf2 = readFileSync(uf2Path);
for (let o = 0; o + 512 <= uf2.length; o += 512) {
  if (uf2.readUInt32LE(o) !== 0x0a324655) continue;
  rp2040.flash.set(uf2.subarray(o + 32, o + 32 + uf2.readUInt32LE(o + 16)), uf2.readUInt32LE(o + 12) - 0x10000000);
}
rp2040.core.VTOR = 0x10000100;
rp2040.core.SP = rp2040.flashView.getUint32(0x100, true);
rp2040.core.PC = rp2040.flashView.getUint32(0x104, true) & ~1;
rp2040.logger = { warn() {}, error() {}, info() {}, debug() {} };

const hi = (s) => s === GPIOPinState.High;
let cs = true;                          // idle high
const d = [false, false, false, false];
const nibbles = [];                     // {v, t} t in core cycles
let clocksOutsideCS = 0;

for (let i = 0; i < 4; i++)
  rp2040.gpio[8 + i].addListener((s) => { d[i] = hi(s); });
rp2040.gpio[13].addListener((s) => { cs = hi(s); });
rp2040.gpio[12].addListener((s) => {
  if (!hi(s)) return;                   // rising edges only
  if (cs) { clocksOutsideCS++; return; }
  nibbles.push({ v: (d[3] ? 8 : 0) | (d[2] ? 4 : 0) | (d[1] ? 2 : 0) | (d[0] ? 1 : 0),
                 t: rp2040.core.cycles });
});

sim.execute();
setTimeout(() => {
  sim.stop();
  const bytes = [];
  for (let i = 0; i + 1 < nibbles.length; i += 2)
    bytes.push((nibbles[i].v << 4) | nibbles[i + 1].v);
  console.log(`nibbles: ${nibbles.length}, clocks outside CS: ${clocksOutsideCS}`);
  console.log('frame:   ', bytes.map((b) => b.toString(16).padStart(2, '0')).join(' '));
  console.log('expected:', EXPECT.map((b) => b.toString(16).padStart(2, '0')).join(' '));

  let pass = bytes.length === EXPECT.length && EXPECT.every((b, i) => bytes[i] === b)
             && clocksOutsideCS === 0;

  // CLKDIV: SM1 of PIO0 (hal_cfg_init claims SM0 first), 16.8 fixed point;
  // the firmware runs clk_sys at 160 MHz and divides by 2 to 80 MHz
  const clkdiv = rp2040.readUint32(0x50200000 + 0x0e0) >>> 0;
  console.log(`SM1 CLKDIV = 0x${clkdiv.toString(16)} (want 0x20000 = /2, no dither)`);
  if (clkdiv !== 0x00020000) { console.log('FAIL: clkdiv'); pass = false; }

  console.log(pass ? '*** RP2040JS-BULK-SMOKE PASS ***' : '*** RP2040JS-BULK-SMOKE FAIL ***');
  process.exit(pass ? 0 : 1);
}, 4000);
