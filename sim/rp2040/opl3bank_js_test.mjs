// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// docs/opl3bank.js: a made-up GENMIDI set, alone and inside a WAD, becomes the
// block the firmware takes. Writes the block for unit_opl3dmx:
//   node opl3bank_js_test.mjs <block.bin> [<GENMIDI.op2> <its tools/opl3_mkdmx.py block>]
import { readFileSync, writeFileSync } from 'node:fs';
import assert from 'node:assert';
import { SET_OFF, SET_SLOT, buildSet, readSet, findOp2, cleanName } from '../../docs/opl3bank.js';
const enc = s => new TextEncoder().encode(s);
let seed = 1; const rnd = () => (seed = seed * 1103515245 + 12345 & 0x7fffffff) >> 16 & 255;
const op2 = new Uint8Array(8 + 175 * 68); op2.set(enc('#OPL_II#'));
for (let i = 0; i < 175; i++) {
  const r = 8 + 36 * i;
  for (let k = 0; k < 36; k++) op2[r + k] = rnd();
  op2[r] = (i & 4) | (i >= 128 ? 1 : 0); op2[r + 3] = 35 + i % 47;
}
op2[8 + 18] = 0xF4; op2[8 + 19] = 0xFF;              // instrument 0, voice 1: an octave down
op2[8 + 36 + 18] = 0x10; op2[8 + 36 + 19] = 0x27;    // 1: out of range, clamped
const b = buildSet(op2, 'Test, Set');
assert(b.length <= SET_SLOT && SET_OFF % 4096 === 0);
assert.deepEqual(readSet(b), { state: 'ok', name: 'Test Set' });
const P = 32 + 216;
assert.equal(b[P + 13], 0xF4); assert.equal(b[P + 25 + 13], 127);
assert.equal(readSet(new Uint8Array(SET_SLOT).fill(255)).state, 'empty');
const bad = b.slice(); bad[500] ^= 1; assert.equal(readSet(bad).state, 'damaged');
// a WAD with two GENMIDI lumps: the last one counts
const lumps = [['PLAYPAL', new Uint8Array(5)], ['GENMIDI', op2.map((x, i) => i < 8 ? x : 0)], ['GENMIDI', op2], ['ENDOOM', new Uint8Array(3)]];
const wad = new Uint8Array(12 + lumps.reduce((a, l) => a + l[1].length + 16, 0)), dv = new DataView(wad.buffer);
wad.set(enc('IWAD')); dv.setUint32(4, lumps.length, true);
let o = 12; const dir = wad.length - 16 * lumps.length; dv.setUint32(8, dir, true);
lumps.forEach(([n, d], i) => { wad.set(d, o); dv.setUint32(dir + 16 * i, o, true); dv.setUint32(dir + 16 * i + 4, d.length, true); wad.set(enc(n), dir + 16 * i + 8); o += d.length; });
const w = findOp2(wad, 'C:\\games\\doom2.wad');
assert.equal(w.name, 'Doom II'); assert.deepEqual(buildSet(w.op2, 'Test, Set'), b);
assert.equal(findOp2(op2, 'my set.op2').name, 'my set');
assert.equal(findOp2(wad.subarray(0, 100), 'cut.wad'), null);
assert.equal(findOp2(enc('hello'), 'x.op2'), null);
assert.equal(findOp2(new Uint8Array(0), 'x'), null);
assert.equal(cleanName('Größe, ein sehr langer Name'), 'Groe ein sehr la'); assert.equal(cleanName('✓'), 'Set');
writeFileSync(process.argv[2], b);
if (process.argv[4]) {
  const py = readFileSync(process.argv[4]), js = buildSet(readFileSync(process.argv[3]), 'x');
  assert.deepEqual([...js.subarray(0, 32 + 4591)], [...py.subarray(0, 32 + 4591)]);
  console.log('same block as tools/opl3_mkdmx.py');
}
console.log('opl3bank_js_test: ALL PASS');
