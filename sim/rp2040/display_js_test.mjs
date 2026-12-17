// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// docs/display.js against the messages core/display.c produced
// (unit_display.c): node display_js_test.mjs <file with one SysEx per line>
import { readFileSync } from 'node:fs';
import assert from 'node:assert';
import { DisplayState } from '../../docs/display.js';
const s = new DisplayState(), seen = new Set();
const lines = readFileSync(process.argv[2], 'utf8').trim().split('\n');
for (const l of lines) {
  assert(s.feed(Uint8Array.from(l.match(/../g), x => parseInt(x, 16))));
  seen.add(s.type + '|' + s.text(0, 20));
}
assert(seen.has('mt32|1 2 3 4 5 R █vol: 50'));
assert(seen.has('mt32|█ 2 3 4 5 R █vol: 50'));
assert([...seen].some(x => x.startsWith('sc55|ALL- SOUND Canvas -')));
assert.equal(s.type, 'mt32');
assert(!s.feed(Uint8Array.of(0xF0, 0x7D, 0x52, 0x4C, 4, 100, 0xF7)));
// the meter: part 1 full, part 6 three bars, part 16 one
const m = new DisplayState();
m.kind = 0; m.mem.fill(0x20, 0, 80);
for (let i = 0; i < 4; i++) { m.mem[20 + i] = i; m.mem[60 + i] = 4 + i; }
m.mem.fill(0x10, 80, 88); m.mem.fill(0x10, 112, 120); m.mem.fill(0x10, 125, 128); m.mem[143] = 0x10;
assert.deepEqual(m.levels(), [16, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
console.log(`display_js_test: ${lines.length} messages, ALL PASS`);
