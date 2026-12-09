#!/usr/bin/env node
// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
//
// gs2k_pack.mjs: build the gs2k persona's data (samples.bin + ctl.bin) from
// your own MU2000 ROM dumps, with the same code the web flasher runs
// (docs/gs2kpack.js).
//
//   node tools/gs2k_pack.mjs [romdir] [outdir]
//
// romdir defaults to roms/mu2000 and must hold the six files listed in
// GS2K_ROMS; each is checked against its SHA-1. outdir defaults to
// build/data/gs2k. Both are gitignored: the output is ROM-derived.

import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { GS2K_ROMS, buildGs2kPack } from '../docs/gs2kpack.js';

const repo = join(dirname(fileURLToPath(import.meta.url)), '..');
const romdir = process.argv[2] ?? join(repo, 'roms', 'mu2000');
const outdir = process.argv[3] ?? join(repo, 'build', 'data', 'gs2k');

const files = {};
for (const r of GS2K_ROMS) {
  const d = readFileSync(join(romdir, r.name));
  const sha1 = createHash('sha1').update(d).digest('hex');
  if (sha1 !== r.sha1) {
    console.error(`${r.name}: SHA-1 ${sha1}, expected ${r.sha1} (${r.label})`);
    process.exit(1);
  }
  files[r.name] = new Uint8Array(d.buffer, d.byteOffset, d.length);
}

const { samples, ctl, info } = await buildGs2kPack(files);
mkdirSync(outdir, { recursive: true });
writeFileSync(join(outdir, 'samples.bin'), samples);
writeFileSync(join(outdir, 'ctl.bin'), ctl);
console.log(`wrote ${join(outdir, 'samples.bin')} (${samples.length} bytes) and ` +
            `${join(outdir, 'ctl.bin')} (${ctl.length} bytes): ` +
            `${info.voices} voices, ${info.elements} elements, ${info.zoneHeaders} zone headers`);
