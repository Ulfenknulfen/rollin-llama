// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// pc_probe.mjs: runs the firmware in rp2040js and prints the program counter
// every 500 ms for 3 s, to find where a boot hangs. Look the addresses up
// with arm-none-eabi-addr2line against the matching .elf.
//
//   node pc_probe.mjs [path/to/rl_tierb.uf2]
// =============================================================================
import { readFileSync } from 'fs';
import { bootromB1 } from './bootrom.mjs';
import { Simulator } from 'rp2040js';
const sim = new Simulator(); const rp = sim.rp2040;
rp.loadBootrom(bootromB1);
const uf2 = readFileSync(process.argv[2] ?? '../../fw/rp2040/tierb/build/rl_tierb.uf2');
for (let o = 0; o + 512 <= uf2.length; o += 512) {
  if (uf2.readUInt32LE(o) !== 0x0a324655) continue;
  rp.flash.set(uf2.subarray(o + 32, o + 32 + uf2.readUInt32LE(o + 16)), uf2.readUInt32LE(o + 12) - 0x10000000);
}
rp.core.VTOR = 0x10000100;       // boot2 does this on real silicon
rp.core.SP = rp.flashView.getUint32(0x100, true);
rp.core.PC = rp.flashView.getUint32(0x104, true) & ~1;
rp.logger = { warn() {}, error() {}, info() {}, debug() {} };
sim.execute();
let n = 0;
const iv = setInterval(() => {
  console.log('PC=0x' + rp.core.PC.toString(16));
  if (++n >= 6) { sim.stop(); clearInterval(iv); process.exit(0); }
}, 500);
