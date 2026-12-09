// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// gdb_probe.mjs: loads the firmware into rp2040js and starts a GDB server on
// port 3334 with the core halted. Attach with
// arm-none-eabi-gdb rl_tierb.elf -ex 'target remote :3334'.
//
//   node gdb_probe.mjs [path/to/rl_tierb.uf2]
// =============================================================================
import { readFileSync } from 'fs';
import { bootromB1 } from './bootrom.mjs';
import { Simulator } from 'rp2040js';
import { GDBTCPServer } from './node_modules/rp2040js/dist/esm/gdb/gdb-tcp-server.js';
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
new GDBTCPServer(sim, 3334);
console.log('gdb server on :3334 (sim stopped, waiting for gdb)');
