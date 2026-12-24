// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// settings_js_test.mjs — the web flasher's settings decoder (docs/settings.js)
// against the sector images unit_settings.c writes: each <name>.bin must
// decode to what its <name>.txt says the firmware reads ("flags persona
// volume valid", persona "-" for none).
//   node settings_js_test.mjs <dir>
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { decodeSettingsSector, encodeSettings, SECTOR_LEN, SLOT_LEN, SYNTH_BYTES } from '../../docs/settings.js';

const dir = process.argv[2];
if (!dir) { console.error('usage: node settings_js_test.mjs <dir>'); process.exit(2); }

let fails = 0, n = 0;
const check = (ok, msg) => { if (!ok) { fails++; console.log('FAIL: ' + msg); } };

for (const f of readdirSync(dir).filter((f) => f.endsWith('.bin')).sort()) {
  const name = f.slice(0, -4);
  const img = new Uint8Array(readFileSync(join(dir, f)));
  const [flags, persona, volume, valid] = readFileSync(join(dir, name + '.txt'), 'utf8').trim().split(/\s+/);
  check(img.length === SECTOR_LEN, `${name}: image is one sector`);
  const d = decodeSettingsSector(img);
  check(d.flags === Number(flags), `${name}: flags ${d.flags}, firmware ${flags}`);
  check(d.lastPersona === (persona === '-' ? '' : persona), `${name}: persona '${d.lastPersona}', firmware '${persona}'`);
  check(d.volume === Number(volume), `${name}: volume ${d.volume}, firmware ${volume}`);
  check(d.valid === (valid === '1'), `${name}: valid ${d.valid}, firmware ${valid}`);
  n++;
}
check(n >= 8, `found ${n} sector images in ${dir}`);

// What the flasher's save writes (erase, record in slot 0) decodes back.
const sec = new Uint8Array(SECTOR_LEN).fill(0xff);
sec.set(encodeSettings({ flags: 3, lastPersona: 'sc55mk2', volume: 99 }));
const d = decodeSettingsSector(sec);
check(d.valid && d.flags === 3 && d.lastPersona === 'sc55mk2' && d.volume === 99, 'flasher save round trip');
check(SLOT_LEN * 16 === SECTOR_LEN, 'slot geometry');
// the synth defaults survive the flasher's save
const syn = new Uint8Array(SYNTH_BYTES).fill(0xff); syn[0] = 3; syn[SYNTH_BYTES - 1] = 127;
sec.fill(0xff); sec.set(encodeSettings({ flags: 1, lastPersona: 'mt32', volume: 50, synth: syn }));
const e = decodeSettingsSector(sec);
check(e.valid && e.synth[0] === 3 && e.synth[SYNTH_BYTES - 1] === 127 && e.synth[1] === 0xff, 'synth defaults round trip');
// a v3 record (72 synth bytes, CRC at 94) still reads; the filter byte is original
{
  const r = new Uint8Array(96); const dv = new DataView(r.buffer);
  r.set([0x52, 0x4C, 0x53, 0x54]); dv.setUint32(4, 3, true); r[20] = 50;
  r.fill(0xff, 22, 94); r[22] = 7;
  let c = 0xffff; for (let i = 0; i < 94; i++) { c ^= r[i] << 8; for (let k = 0; k < 8; k++) c = c & 0x8000 ? ((c << 1) ^ 0x1021) & 0xffff : (c << 1) & 0xffff; }
  dv.setUint16(94, c, true);
  sec.fill(0xff); sec.set(r);
  const d3 = decodeSettingsSector(sec);
  check(d3.valid && d3.volume === 50 && d3.synth[0] === 7 && d3.synth[72] === 0xff, 'v3 record reads');
}

// the v4 images: family flags -> the switch of each synth (SC-55 mk1, MT-32, CM-32L, SC-55 mk2)
for (let fl = 0; fl < 4; fl++) {
  const g = decodeSettingsSector(new Uint8Array(readFileSync(join(dir, `v4_stage${fl}.bin`))));
  const mt = fl & 1 ? 1 : 0xff, sc = fl & 2 ? 1 : 0xff;
  check(g.valid && g.flags === 2 && g.synth[0] === 9 && [sc, mt, mt, sc].every((x, i) => g.synth[73 + i] === x), `v4 stage flags ${fl}`);
}

// the FB01's block: read, and written byte for byte as the firmware does
{
  const img = new Uint8Array(readFileSync(join(dir, 'fb01.bin'))), f = decodeSettingsSector(img);
  check(f.valid && f.synth[118] === 4 && f.synth[119] === 2 && f.synth[144] === 7, 'FB01 block reads');
  const enc = encodeSettings(f);
  check(enc.every((b, i) => b === img[i]), 'FB01 block: the same bytes as the firmware writes');
  const g = decodeSettingsSector(new Uint8Array(readFileSync(join(dir, 'fb01_broken.bin'))));
  check(g.valid && g.synth[118] === 4 && g.synth[119] === 0xff && g.synth[144] === 0xff, 'FB01 block broken: the rest stays');
}

// the MU50's block, alone (no FB01 block in front of it)
{
  const img = new Uint8Array(readFileSync(join(dir, 'mu50.bin'))), f = decodeSettingsSector(img);
  check(f.valid && f.volume === 80 && f.synth[145] === 70 && f.synth[160] === 5 && f.synth[119] === 0xff, 'MU50 block reads');
  const enc = encodeSettings(f);
  check(enc.every((b, i) => b === img[i]), 'MU50 block: the same bytes as the firmware writes');
}

// the AWE32's block, alone
{
  const img = new Uint8Array(readFileSync(join(dir, 'awe32.bin'))), f = decodeSettingsSector(img);
  check(f.valid && f.volume === 70 && f.synth[161] === 1 && f.synth[174] === 7 && f.synth[145] === 0xff, 'AWE32 block reads');
  const enc = encodeSettings(f);
  check(enc.every((b, i) => b === img[i]), 'AWE32 block: the same bytes as the firmware writes');
}

console.log(`settings_js_test: ${n} images, ${fails ? 'FAIL' : 'ALL PASS'}`);
process.exit(fails ? 1 : 0);
