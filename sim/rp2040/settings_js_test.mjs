// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// settings_js_test.mjs — the web flasher's settings decoder (docs/settings.js)
// against the sector images unit_settings.c writes: each <name>.bin must
// decode to what its <name>.txt says the firmware reads ("flags persona
// volume valid", persona "-" for none).
//   node settings_js_test.mjs <dir>
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { decodeSettingsSector, encodeSettings, SECTOR_LEN, SLOT_LEN } from '../../docs/settings.js';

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

console.log(`settings_js_test: ${n} images, ${fails ? 'FAIL' : 'ALL PASS'}`);
process.exit(fails ? 1 : 0);
