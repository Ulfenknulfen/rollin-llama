// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Reference ROM-dump table: name → { size, sha1, set }. The MU2000 dumps
// (persona gs2k) come from the converter's own table in gs2kpack.js, so the
// list the converter checks and the list the page shows are the same one.
import { GS2K_ROMS } from './gs2kpack.js';
import { AWE32_ROMS } from './awe32pack.js';

// A ROM that exists in more than one version we take: sha1 is the one shown,
// alt the others.
export const isReference = (r, sha) => r.sha1 === sha || !!r.alt?.includes(sha);

export const PERSONAS = [
  { id: 'mt32',    label: 'MT-32',     version: 'v2.07',  set: 'mt32' },
  { id: 'cm32l',   label: 'CM-32L',    version: 'v1.02',  set: 'cm32l' },
  { id: 'mu50',    label: 'MU50',      version: 'v1.05',     set: 'mu50' },
  { id: 'sc55mk2', label: 'SC-55 mk2', version: 'v1.01',     set: 'sc55-mk2' },
  { id: 'gs2k',    label: 'GS2K',      version: 'MU2000 v2.01',     set: 'gs2k' },
  { id: 'FB01',    label: 'FB-01',     version: 'v2.09, v2.06', set: 'fb01' },
  { id: 'awe32',   label: 'AWE32',     version: 'EMU8000, GM + GS banks', set: 'awe32' },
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
  { set: 'mt32',     name: 'MT32_CONTROL.ROM', label: 'Control ROM',     size: 131072,  sha1: '47b52adefedaec475c925e54340e37673c11707c' },
  { set: 'mt32',     name: 'MT32_PCM.ROM', label: 'PCM ROM',         size: 524288,  sha1: 'f6b1eebc4b2d200ec6d3d21d51325d5b48c60252' },
  { set: 'cm32l',    name: 'CM32L_CONTROL.ROM', label: 'Control ROM',    size: 65536,   sha1: 'a439fbb390da38cada95a7cbb1d6ca199cd66ef8' },
  { set: 'cm32l',    name: 'CM32L_PCM.ROM', label: 'PCM ROM',        size: 1048576, sha1: '289cc298ad532b702461bfc738009d9ebe8025ea' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom1.bin', label: 'ROM 1 (CPU)',     size: 32768,   sha1: 'b91bb1d9dccffe831b7cfde7800a3fe32b2fbda6' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom_sm.bin', label: 'Sub-MCU ROM',   size: 4096,    sha1: '4d48578d811a762a8e7bfaf18989bcac70ae1ba4' },
  { set: 'sc55-mk2', name: 'sc55mk2_rom2.bin', label: 'ROM 2',     size: 524288,  sha1: '078cb5feea05e80bb9a1bb857a2163ee434fd053' },
  { set: 'sc55-mk2', name: 'sc55mk2_waverom1.bin', label: 'Wave ROM 1', size: 2097152, sha1: '96708cb21381c2fd03de4babbf7aea301c7594a6' },
  { set: 'sc55-mk2', name: 'sc55mk2_waverom2.bin', label: 'Wave ROM 2', size: 1048576, sha1: '4d91cdeaed048d653dbf846a221003c3a3f08279' },
  { set: 'mu50',     name: 'xr174c0.ic7',  label: 'Program ROM (v1.05)', size: 524288,  sha1: '9ca892920598f9fdf08544dac4c0e54e7d46ee3c' },
  { set: 'mu50',     name: 'xq057c0.ic18', label: 'Wave ROM 1',          size: 2097152, sha1: '32f653c7644d060f5a6d63a435ae3a7412386d92' },
  { set: 'mu50',     name: 'xq058c0.ic19', label: 'Wave ROM 2',          size: 2097152, sha1: 'adf68689b4842ec5bc9b0ea1bb99cf66d2dec4de' },
  { set: 'fb01',     name: 'fb01_rom.bin', label: 'Program ROM',     size: 32768,   sha1: '049c482d6c91b7e2846757dd0f5138e0d8b687f0',
    alt: ['4916469e1d40692c0a1de09fed0b95e2ceccc01e'] },                              // v2.09; v2.06
  ...GS2K_ROMS,                                      // set 'gs2k'
  ...AWE32_ROMS,                                     // set 'awe32'
];

export async function sha1hex(buf) {
  const d = await crypto.subtle.digest('SHA-1', buf);
  return [...new Uint8Array(d)].map(b => b.toString(16).padStart(2, '0')).join('');
}
