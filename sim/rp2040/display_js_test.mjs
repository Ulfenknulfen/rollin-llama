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
// the MIDI channels: what the last messages before the SC-55 set
const g = new DisplayState(), hits = [];
for (const l of lines) {
  const d = Uint8Array.from(l.match(/../g), x => parseInt(x, 16));
  g.feed(d);
  if (g.type === 'midi') hits.push({ m: [...g.meter], c0: g.channel(0), c2: g.channel(2), c9: g.channel(9), c15: g.channel(15) });
}
assert.equal(hits[0].m.some(x => x), false);               // nothing jumps on the first picture
assert(hits.some(h => h.c9.name === 'Standard Kit' && h.c9.drums && h.c0.name === 'Acoustic Grand Piano'));
assert(hits.some(h => h.c2.name === 'Electric Piano 2 · 8' && h.c2.pan === -44 && h.c2.notes === 2 && Math.abs(h.m[2] - 64 / 127) < .001));
assert(hits.some(h => h.c15.name === 'Flute' && h.c15.notes === 128));
const last = hits.at(-1); assert(last.c0.volume === 127 && last.c0.notes === 1 && last.m[0] === 1);
assert(!s.feed(Uint8Array.of(0xF0, 0x7D, 0x52, 0x4C, 4, 100, 0xF7)));
// the meter: part 1 full, part 6 three bars, part 16 one
const m = new DisplayState();
m.kind = 0; m.mem.fill(0x20, 0, 80);
for (let i = 0; i < 4; i++) { m.mem[20 + i] = i; m.mem[60 + i] = 4 + i; }
m.mem.fill(0x10, 80, 88); m.mem.fill(0x10, 112, 120); m.mem.fill(0x10, 125, 128); m.mem[143] = 0x10;
assert.deepEqual(m.levels(), [16, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
console.log(`display_js_test: ${lines.length} messages, ALL PASS`);
