// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Reference ROM-dump table: name → { size, sha1, set }. The MU2000 dumps
// (persona gs2k) come from the converter's own table in gs2kpack.js, so the
// list the converter checks and the list the page shows are the same one.
import { GS2K_ROMS } from './gs2kpack.js';

// A ROM that exists in more than one version we take: sha1 is the one shown,
// alt the others.
export const isReference = (r, sha) => r.sha1 === sha || !!r.alt?.includes(sha);

export const PERSONAS = [
  { id: 'mt32',    label: 'MT-32',     version: 'v1.07',  set: 'mt32' },
  { id: 'cm32l',   label: 'CM-32L',    version: 'v1.02',  set: 'cm32l' },
  { id: 'sc55mk1', label: 'SC-55 mk1', version: 'v1.21',     set: 'sc55-mk1' },
  { id: 'sc55mk2', label: 'SC-55 mk2', version: 'v1.01',     set: 'sc55-mk2' },
  { id: 'gs2k',    label: 'GS2K',      version: 'MU2000 v2.01',     set: 'gs2k' },
  { id: 'FB01',    label: 'FB-01',     version: 'v2.09, v2.06', set: 'fb01' },
];

// Personas with nothing to upload: the BeepBlaster 2.0 runs its own firmware,
// which is in the bitstream, and the OPL3's instruments are in the RP2040
// firmware. They only get a switch button.
// The BeepBlaster is one persona, BB_BTS; its Beep mode (the board's mode
// jumper) is a switch: the board reports BB_Beep while it is on and starts in
// it when that name is selected.
export const BB_BEEP_ID = 'BB_Beep';
// The OPL3's second instrument bank, DMXOPL, is a switch of the OPL3 too: the
// board reports OPL3_DMX while it plays and switches live when it is selected
// by name (its instruments are a block in flash that every release UF2 writes).
export const OPL3_DMX_ID = 'OPL3_DMX';
export const ENGINE_PERSONAS = [
  { id: 'BB_BTS',  label: 'BB_BTS',  version: 'BeepBlaster 2.0 (Beep mode: a switch)' },
  { id: 'OPL3',    label: 'OPL3',    version: 'Yamaha YMF262, GM as the Windows 9x SB16 FM driver (DMXOPL: a switch)' },
];

export const REFERENCE_ROMS = [
  { set: 'mt32',     name: 'MT32_CONTROL.ROM', label: 'Control ROM',     size: 65536,   sha1: 'b083518fffb7f66b03c23b7eb4f868e62dc5a987' },
  { set: 'mt32',     name: 'MT32_PCM.ROM', label: 'PCM ROM',         size: 524288,  sha1: 'f6b1eebc4b2d200ec6d3d21d51325d5b48c60252' },
  { set: 'cm32l',    name: 'CM32L_CONTROL.ROM', label: 'Control ROM',    size: 65536,   sha1: 'a439fbb390da38cada95a7cbb1d6ca199cd66ef8' },
  { set: 'cm32l',    name: 'CM32L_PCM.ROM', label: 'PCM ROM',        size: 1048576, sha1: '289cc298ad532b702461bfc738009d9ebe8025ea' },
  { set: 'sc55-mk1', name: 'sc55mk1_rom1.bin', label: 'ROM 1 (CPU)',     size: 32768,   sha1: 'dd01ec54027751c2f2f2e47bbb7a0bf3d1ca8ae2' },
  { set: 'sc55-mk1', name: 'sc55mk1_rom2.bin', label: 'ROM 2',     size: 262144,  sha1: '9c17f85e784dc1549ac1f98d457b353393331f6b' },
  { set: 'sc55-mk1', name: 'sc55mk1_waverom1.bin', label: 'Wave ROM 1', size: 1048576, sha1: '8cc3c0d7ec0993df81d4ca1970e01a4b0d8d3775' },
  { set: 'sc55-mk1', name: 'sc55mk1_waverom2.bin', label: 'Wave ROM 2', size: 1048576, sha1: '80e6eb130c18c09955551563f78906163c55cc11' },
  { set: 'sc55-mk1', name: 'sc55mk1_waverom3.bin', label: 'Wave ROM 3', size: 1048576, sha1: '7454b817778179806f3f9d1985b3a2ef67ace76f' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom1.bin', label: 'ROM 1 (CPU)',     size: 32768,   sha1: 'b91bb1d9dccffe831b7cfde7800a3fe32b2fbda6' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom_sm.bin', label: 'Sub-MCU ROM',   size: 4096,    sha1: '4d48578d811a762a8e7bfaf18989bcac70ae1ba4' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom2.bin', label: 'ROM 2',     size: 524288,  sha1: '078cb5feea05e80bb9a1bb857a2163ee434fd053' },
  { set: 'sc55-mk2', name: 'sc55mk2_waverom1.bin', label: 'Wave ROM 1', size: 2097152, sha1: '96708cb21381c2fd03de4babbf7aea301c7594a6' },
  { set: 'sc55-mk2', name: 'sc55mk2_waverom2.bin', label: 'Wave ROM 2', size: 1048576, sha1: '4d91cdeaed048d653dbf846a221003c3a3f08279' },
  { set: 'fb01',     name: 'fb01_rom.bin', label: 'Program ROM',     size: 32768,   sha1: '049c482d6c91b7e2846757dd0f5138e0d8b687f0',
    alt: ['4916469e1d40692c0a1de09fed0b95e2ceccc01e'] },                              // v2.09; v2.06
  ...GS2K_ROMS,                                      // set 'gs2k'
];

export async function sha1hex(buf) {
  const d = await crypto.subtle.digest('SHA-1', buf);
  return [...new Uint8Array(d)].map(b => b.toString(16).padStart(2, '0')).join('');
}
