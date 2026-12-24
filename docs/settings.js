// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Persistent card settings — the firmware's settings sector, its own 4 KB
// sector. The sector is a log of 16 slots of 256 bytes (one flash page
// each): the firmware appends a record to the next empty slot and erases
// only at power-up or when the log is full (fw/rp2040/core/settings.h).
// The newest slot holding a valid record wins; a slot whose first 24 bytes
// are 0xFF is empty, any other invalid slot was torn by power loss and is
// skipped. The flasher saves by erasing the sector and writing slot 0,
// which compacts the log.
// Version 7 (143 bytes):
//   u32 magic "RLST" | u32 version (7) | u32 flags | char last_persona[8] |
//   u8 volume (0..127) | u8 pad | u8 synth[119] (the synths' defaults, the
//   start modes, the OPL3's SB16 filter and the output stages of SC-55 mk1,
//   MT-32, CM-32L and SC-55 mk2, the status LED of each persona, its
//   idle time and its brightness,
//   fw/rp2040/core/synthdef.h; 0xFF = original) | u16 CRC-16/CCITT-FALSE
//   over bytes 0..140
// Behind it, only if any of the FB01's values is set: "FB" | u8 26 | u8
//   synth[119..144] (its 20 parameters and its LED's six) | u16 CRC over
//   those 29 bytes. Older firmware and flashers read the record without it.
// Behind that (at 174), the same for the MU50: "MU" | u8 16 | u8
//   synth[145..160] (its 10 parameters and its LED's six) | u16 CRC.
// Behind that (at 195), the AWE32's: "AW" | u8 14 | u8 synth[161..174] | u16 CRC.
// Version 6 (129 bytes: 105 synth bytes, CRC at 127, no LED idle time or
// brightness), version 5 (101 bytes: 77 synth bytes, CRC at 99, no LED),
// version 4 (97 bytes: 73 synth bytes, CRC at 95, no output stages),
// version 3 (96 bytes: 72 synth bytes, CRC at 94, no filter byte), version
// 2 (24 bytes: CRC over 0..21 at offset 22, no synth bytes) and version 1
// (22 bytes, no volume; CRC over 0..19 at offset 20) are still read —
// what they lack is original, v1 volume 127 — and are rewritten as
// version 7 on save. Up to version 4 the flag bits 3 and 4 switched the
// output stages per family: read as on for both synths of it.
// A blank or unparsable sector means defaults (extra interfaces OFF, no
// remembered persona, volume 127).
export const SETTINGS_OFF = 0x021000;
export const SETTINGS_MAGIC = 0x54534c52;
export const SETTINGS_VERSION = 7;
export const FLAG_USB_VENDOR = 1 << 0;   // audio-capture (vendor) interface
export const FLAG_USB_AUDIO  = 1 << 1;   // USB audio (UAC2) interface
const FLAG_ANALOG_MT = 1 << 3;           // up to v4: vintage output stage on, MT-32/CM-32L
const FLAG_ANALOG_SC = 1 << 4;           // up to v4: the same, SC-55 mk1/mk2
// bit 2 reserved
export const DEFAULT_FLAGS = 0;          // blank sector: MIDI only
export const VOLUME_MAX = 127;           // 0 dB; 0.5 dB per step; 0 = mute
export const DEFAULT_VOLUME = VOLUME_MAX;
export const SYNTH_BYTES = 175;          // fw synthdef.h RL_SYNTH_BYTES
const STAGE_OFS = 73;                    // SYNTHDEF_STAGE_OFS: SC-55 mk1, MT-32, CM-32L, SC-55 mk2
const LED_OFS = 77;                      // SYNTHDEF_LED_OFS
const IDLE_OFS = 105;                    // SYNTHDEF_IDLE_OFS: the LED's idle times, then its brightness (v7)
const FB_OFS = 119;                      // SYNTHDEF_FB_OFS: the FB01's, behind the v7 record
const MU_OFS = 145;                      // SYNTHDEF_MU_OFS: the MU50's, behind the FB01's
const AW_OFS = 161;                      // SYNTHDEF_AW_OFS: the AWE32's, behind the MU50's
const V7_LEN = 24 + FB_OFS, FB_N = MU_OFS - FB_OFS, MU_N = AW_OFS - MU_OFS, AW_N = SYNTH_BYTES - AW_OFS;
const MU_OFF = V7_LEN + 3 + FB_N + 2;    // 174: the MU50's block
const AW_OFF = MU_OFF + 3 + MU_N + 2;    // 195: the AWE32's block
export const RECORD_LEN = AW_OFF + 3 + AW_N + 2;   // v7: 143, with the FB01's, MU50's and AWE32's blocks 214; v6 (129), v5 (101), v4 (97), v3 (96), v2 (24) and v1 (22) fit
export const SLOT_LEN = 256;             // one flash page per log slot
export const SLOTS = 16;
export const SECTOR_LEN = SLOT_LEN * SLOTS;

function crc16(bytes, n) {
  let c = 0xffff;
  for (let i = 0; i < n; i++) {
    c ^= bytes[i] << 8;
    for (let k = 0; k < 8; k++)
      c = (c & 0x8000) ? ((c << 1) ^ 0x1021) & 0xffff : (c << 1) & 0xffff;
  }
  return c;
}

export function decodeSettings(bytes) {
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const synth = new Uint8Array(SYNTH_BYTES).fill(0xff);
  const bad = { flags: DEFAULT_FLAGS, lastPersona: '', volume: DEFAULT_VOLUME, synth, valid: false };
  if (bytes.length < 24 || v.getUint32(0, true) !== SETTINGS_MAGIC) return bad;
  const ver = v.getUint32(4, true);
  let volume;
  if (ver === 1) {
    if (v.getUint16(20, true) !== crc16(bytes, 20)) return bad;
    volume = DEFAULT_VOLUME;
  } else if (ver === 2) {
    if (v.getUint16(22, true) !== crc16(bytes, 22)) return bad;
    volume = Math.min(bytes[20], VOLUME_MAX);
  } else if (ver >= 3 && ver <= SETTINGS_VERSION) {   // v3: 72 synth bytes, v4: 73, v5: 77, v6: 105, v7: 119
    const k = 22 + (ver === 3 ? 72 : ver === 4 ? STAGE_OFS : ver === 5 ? LED_OFS : ver === 6 ? IDLE_OFS : FB_OFS);
    if (bytes.length < k + 2 || v.getUint16(k, true) !== crc16(bytes, k)) return bad;
    volume = Math.min(bytes[20], VOLUME_MAX);
    synth.set(bytes.subarray(22, k));
    // the FB01's, the MU50's and the AWE32's blocks, each only if it is there and whole
    for (const [at, tag, n, to] of [[V7_LEN, [0x46, 0x42], FB_N, FB_OFS], [MU_OFF, [0x4d, 0x55], MU_N, MU_OFS], [AW_OFF, [0x41, 0x57], AW_N, AW_OFS]]) {
      const x = bytes.subarray(at, at + 5 + n);
      if (ver === 7 && x.length === 5 + n && x[0] === tag[0] && x[1] === tag[1] && x[2] === n &&
          (x[3 + n] | x[4 + n] << 8) === crc16(x, 3 + n))
        synth.set(x.subarray(3, 3 + n), to);
    }
  } else
    return bad;
  let flags = v.getUint32(8, true);
  if (ver < 5) {                         // the output stage was two flags, one per family
    if (flags & FLAG_ANALOG_MT) synth[STAGE_OFS + 1] = synth[STAGE_OFS + 2] = 1;
    if (flags & FLAG_ANALOG_SC) synth[STAGE_OFS + 0] = synth[STAGE_OFS + 3] = 1;
  }
  flags &= ~(FLAG_ANALOG_MT | FLAG_ANALOG_SC);
  const name = bytes.subarray(12, 20);
  const end = name.indexOf(0);
  return {
    flags: flags >>> 0,
    lastPersona: new TextDecoder().decode(name.subarray(0, end < 0 ? 8 : end)),
    volume,
    synth,
    valid: true,
  };
}

// The newest valid record in a settings sector image (SECTOR_LEN bytes), or
// the defaults with valid: false.
export function decodeSettingsSector(bytes) {
  let best = decodeSettings(new Uint8Array(0));
  for (let i = 0; i < SLOTS && (i + 1) * SLOT_LEN <= bytes.length; i++) {
    const rec = bytes.subarray(i * SLOT_LEN, i * SLOT_LEN + RECORD_LEN);
    if (rec.every((b) => b === 0xff)) continue;         // empty slot
    const d = decodeSettings(rec);
    if (d.valid) best = d;                               // a torn slot is skipped
  }
  return best;
}

export function encodeSettings(s) {
  const out = new Uint8Array(RECORD_LEN);
  const v = new DataView(out.buffer);
  v.setUint32(0, SETTINGS_MAGIC, true);
  v.setUint32(4, SETTINGS_VERSION, true);
  v.setUint32(8, s.flags >>> 0, true);
  out.set(new TextEncoder().encode(s.lastPersona || '').subarray(0, 7), 12);
  out[20] = Math.min(Math.max(s.volume ?? DEFAULT_VOLUME, 0), VOLUME_MAX);
  out[21] = 0;
  const syn = s.synth ?? new Uint8Array(SYNTH_BYTES).fill(0xff);   // kept from what was read
  for (let i = 0; i < FB_OFS; i++) out[22 + i] = syn[i] ?? 0xff;
  v.setUint16(22 + FB_OFS, crc16(out, 22 + FB_OFS), true);
  out.fill(0xff, V7_LEN);
  // the FB01's, the MU50's and the AWE32's blocks, each only with something in it
  for (const [at, tag, n, from] of [[V7_LEN, [0x46, 0x42], FB_N, FB_OFS], [MU_OFF, [0x4d, 0x55], MU_N, MU_OFS], [AW_OFF, [0x41, 0x57], AW_N, AW_OFS]]) {
    const x = out.subarray(at, at + 5 + n);
    for (let i = 0; i < n; i++) x[3 + i] = syn[from + i] ?? 0xff;
    if (x.subarray(3, 3 + n).some((b) => b !== 0xff)) {
      x.set([...tag, n]);
      v.setUint16(at + 3 + n, crc16(x, 3 + n), true);
    }
  }
  return out;
}
