// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// docs/display.js against the messages core/display.c produced
// (unit_display.c): node display_js_test.mjs <file with one SysEx per line>
import { readFileSync } from 'node:fs';
import assert from 'node:assert';
import { channelAt, channelDots, DisplayState, muPanel, twoLines } from '../../docs/display.js';
const s = new DisplayState(), seen = new Set();
const lines = readFileSync(process.argv[2], 'utf8').trim().split('\n');
for (const l of lines) {
  const d = Uint8Array.from(l.match(/../g), x => parseInt(x, 16));
  if (d[4] === 0x0F) { assert(s.feedParts(d) && !s.feed(d)); continue; }
  assert(s.feed(d) && !s.feedParts(d));
  seen.add(s.type + '|' + s.text(0, 20));
}
assert(seen.has('mt32|1 2 3 4 5 R █vol: 50'));
assert(seen.has('mt32|█ 2 3 4 5 R █vol: 50'));
assert(seen.has('mt32|Insert Buckazoid! ~?'));
// every printable character has its own picture
const f = new DisplayState(); f.kind = 1;
const pics = new Set(Array.from({ length: 95 }, (_, i) => { f.mem[0] = 0x21 + i; return [...f.glyph(0)].join(); }));
assert(pics.size === 95 && !pics.has('0,0,0,0,0,0,0,0'));
assert([...seen].some(x => x.startsWith('sc55|ALL- SOUND Canvas -')));
assert.equal(s.type, 'mt32');
// the SC-55's parts, as the last messages left them
const sc = new DisplayState();
assert.equal(sc.partFields(0), null);
const views = new Set();
for (const l of lines) {
  sc.feedParts(Uint8Array.from(l.match(/../g), x => parseInt(x, 16)));
  if (sc.parts) for (let p = 0; p < 16; p++) views.add(sc.partFields(p).text.join('|'));
}
for (const v of ['01|Acoustic GrandPno| 100|  0| 40|  0|  0|  1', '10|Standard Kit|100|  0| 40|  0|  0| 10', '03|Electric Piano 2| 64|L44| 11| 12|  0|  3',
                 '03|Flute|100|  0| 40|  0|  0|  3', '02|Strings Ensemb.1|100|  0| 40|  0| -2|  2', '04|Acoustic GrandPno| 99|  0| 40|  0|  0|Off'].map(x => x.replace('| 100', '|100').replace('Acoustic GrandPno', 'AcousticGrandPno')))
  assert(views.has(v), v + '\n' + [...views].join('\n'));
assert(![...views].some(v => v.includes('-64')));      // nothing before all parts are there
sc.kind = 3; sc.parts = new Uint8Array(133);
for (let i = 0; i < 128; i++) { sc.parts[0] = i; sc.parts[1] = 8; const f = sc.partFields(0); assert(f.text.every((x, j) => x.length <= [3, 16, 3, 3, 3, 3, 3, 3][j]), f.text.join('|')); }
assert.equal(sc.partFields(0).text[3], 'Rnd');
assert.deepEqual([[.28, .5], [.32, .5], [.99, .5], [.32, .1], [.1, .5]].map(([x, y]) => channelAt(sc, x, y)), [-1, 0, -1, -1, -1]);
// the MIDI channels: what the last messages before the SC-55 set
const g = new DisplayState(), hits = [];
for (const l of lines) {
  const d = Uint8Array.from(l.match(/../g), x => parseInt(x, 16));
  g.feed(d);
  if (g.type === 'midi') hits.push({ m: [...g.meter], c0: g.channel(0), c2: g.channel(2), c9: g.channel(9), c15: g.channel(15) });
}
assert.equal(hits[0].m.some(x => x), false);               // nothing jumps on the first picture
assert(hits.some(h => h.c9.name === 'Standard Kit' && h.c9.drums && h.c0.name === 'Acoustic Grand Piano'));
assert(hits.some(h => h.c2.name === 'Electric Piano 2' && h.c2.bank === 8 && h.c2.pan === -44 && h.c2.notes === 2 && Math.abs(h.m[2] - 64 / 127) < .001));
assert(hits.some(h => h.c15.name === 'Flute' && h.c15.notes === 128));
const last = hits.at(-1); assert(last.c0.volume === 127 && last.c0.notes === 1 && last.m[0] === 1);
// its panel: channel 1 full and held (a block with the number cut out), 2 at rest
g.kind = 5; g.mem.fill(0); g.mem[7] = 1; g.meter.fill(0); g.meter[0] = 1;
const dots = channelDots(g), at = (x, y) => dots[y * 192 + x];
assert(at(62, 14) && !at(70, 14) && at(70, 50) && at(62, 55) && !at(70, 55) && at(62, 63) && !at(70, 63));
assert.deepEqual([.1, 65 / 198, .999].map(x => channelAt(g, x)), [-1, 0, 15]);
// the GS2K's: every instrument fits two lines of 8 and has a line of its own to start with
g.kind = 4;
for (let i = 0; i < 128; i++) { g.mem[0] = i; const l = twoLines(g.channel(0).name); assert(l.length === 2 && l[0] && l.every(x => x.length <= 8), l.join('/')); }
assert.deepEqual([.01, 6 / 114, 52 / 114, .6, .999].map(x => channelAt(g, x)), [-1, 0, 15, -1, -1]);
const panel = (...state) => { g.mem.set(state); return muPanel(g); };
assert.deepEqual(panel(73, 8, 127, 64, 0, 127, 0, 1), { text: ['Flute', ''], part: '01', bank: '008', program: '074', picture: 9, volume: 8, pan: 0, reverb: 0, chorus: 8, bars: [16, ...Array(15).fill(1)] });
assert.deepEqual([0, 21, 42, 43, 63, 65, 85, 127].map(x => panel(0, 0, 0, x, 1, 17).pan), [-3, -3, -2, -1, -1, 1, 1, 3]);
assert(panel(0, 0, 16, 0x80 | 64, 1, 17).picture === 16 && muPanel(g).volume === 1 && muPanel(g).reverb === 1 && muPanel(g).chorus === 2);
assert(!s.feed(Uint8Array.of(0xF0, 0x7D, 0x52, 0x4C, 4, 100, 0xF7)));
// the meter: part 1 full, part 6 three bars, part 16 one
const m = new DisplayState();
m.kind = 0; m.mem.fill(0x20, 0, 80);
for (let i = 0; i < 4; i++) { m.mem[20 + i] = i; m.mem[60 + i] = 4 + i; }
m.mem.fill(0x10, 80, 88); m.mem.fill(0x10, 112, 120); m.mem.fill(0x10, 125, 128); m.mem[143] = 0x10;
assert.deepEqual(m.levels(), [16, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]);
// the GS2K's voices: the ROM's name and the bank that plays, once all are there
const vs = new DisplayState(), voices = new Set();
for (const l of lines) {
  const d = Uint8Array.from(l.match(/../g), x => parseInt(x, 16));
  if (d[5] !== 4) continue;
  vs.feed(d) || vs.feedParts(d);
  for (const c of [1, 2]) { const ch = vs.channel(c); voices.add(`${c} ${ch.program} ${ch.bank} ${ch.name}`); }
}
for (const x of ['1 0 0 Acoustic Grand Piano', '1 0 0 C000', '1 4 8 V004', '1 5 0 C005', '2 4 8 V004']) assert(voices.has(x), x + " / " + [...voices].join(", "));
// the MT-32's texts: shown whole for a while, then while the panel still has them
for (const kind of [1, 2]) {
  const n = new DisplayState(), shown = new Set(), now = Date.now();
  n.kind = kind; n.mem.set([...'1 2 3 4 5 R |vol:100'].map(c => c.charCodeAt(0)));
  for (const l of lines) {
    const d = Uint8Array.from(l.match(/../g), x => parseInt(x, 16));
    if (d[4] === 0x0F && d[5] === kind) { assert(n.feedParts(d)); shown.add(n.cleanText()); }
    if (n.cleanText()?.startsWith('Last')) break;      // later tests start the persona again
  }
  for (const x of [null, "  King's Quest 5    ", '** Quest Studios ** ', 'Last one            ']) assert(shown.has(x), `${kind}: ${x} / ${[...shown]}`);
  assert.equal(n.cleanText(now + 4900), 'Last one            ');
  assert.equal(n.cleanText(now + 20000), null);
  n.mem.set([...'Last one5 R |vol:100'].map(c => c.charCodeAt(0)));
  assert.equal(n.cleanText(now + 20000), 'Last one            ');
  n.clean = false; assert.equal(n.cleanText(now), null);
}
{ // what the board still has when the page opens is not shown again
  const n = new DisplayState(), l = lines.filter(l => l.startsWith('f07d524c0f01')).at(-1);
  n.kind = 1; n.feedParts(Uint8Array.from(l.match(/../g), x => parseInt(x, 16))); assert.equal(n.cleanText(), null);
}
console.log(`display_js_test: ${lines.length} messages, ALL PASS`);
