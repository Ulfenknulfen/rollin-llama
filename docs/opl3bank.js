// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// The user's own OPL3 instrument sets: a GENMIDI set (a .op2 file, or the
// GENMIDI lump of a Doom engine WAD) becomes the flash block the firmware's
// second OPL3 driver plays (fw/rp2040/core/opl3_dmx.c). The layout and the
// tables are those of tools/opl3_mkdmx.py, which makes the DMXOPL block; the
// text behind the payload is the set's name.
export const SET_OFF = 0xF32000;           // RL_FLASH_OPL3_DMX_OFF + one slot: right behind DMXOPL
export const SET_SLOT = 0x2000;
export const SETS = 4;                     // RL_FLASH_OPL3_USER_N
export const NAME_MAX = 16;
const MAGIC = 0x58444C52, HDR = 0x20, INSTR = 175, PREC = 25, REC = 36;
const PAYLOAD = 24 + 64 + 128 + INSTR * PREC;

const CRC = Uint32Array.from({ length: 256 }, (_, i) => {
  for (let k = 0; k < 8; k++) i = i & 1 ? 0xEDB88320 ^ (i >>> 1) : i >>> 1;
  return i;
});
function crc32(b) {
  let c = 0xFFFFFFFF;
  for (const x of b) c = CRC[(c ^ x) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}
const ascii = (b, o, n) => String.fromCharCode(...b.subarray(o, o + n)).split('\0')[0];

// A name the firmware can send and show: printable ASCII, no comma.
export const cleanName = s => s.normalize('NFKD').replace(/[^\x20-\x7e]|,/g, '').trim().slice(0, NAME_MAX).trim() || 'Set';

// The GENMIDI set inside a file -> { op2, name }, or null. A WAD's last
// GENMIDI lump counts, as in the games.
const WAD_NAMES = { DOOM: 'Doom', DOOMU: 'Doom', DOOM1: 'Doom', DOOM2: 'Doom II', TNT: 'TNT Evilution', PLUTONIA: 'Plutonia',
                    HERETIC: 'Heretic', HERETIC1: 'Heretic', HEXEN: 'Hexen', STRIFE1: 'Strife', CHEX: 'Chex Quest' };
export function findOp2(bytes, fileName) {
  const base = fileName.replace(/^.*[\\/]/, '').replace(/\.[^.]*$/, '');
  if (isOp2(bytes)) return { op2: bytes, name: cleanName(base) };
  if (bytes.length < 12 || !['IWAD', 'PWAD'].includes(ascii(bytes, 0, 4))) return null;
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const n = dv.getUint32(4, true), dir = dv.getUint32(8, true);
  if (dir + 16 * n > bytes.length) return null;
  for (let i = n - 1; i >= 0; i--) {
    const e = dir + 16 * i;
    if (ascii(bytes, e + 8, 8).toUpperCase() !== 'GENMIDI') continue;
    const off = dv.getUint32(e, true), len = dv.getUint32(e + 4, true);
    const lump = bytes.subarray(off, off + len);
    return isOp2(lump) ? { op2: lump, name: WAD_NAMES[base.toUpperCase()] ?? cleanName(base) } : null;
  }
  return null;
}
const isOp2 = b => b.length >= 8 + INSTR * REC && ascii(b, 0, 8) === '#OPL_II#';

// -> Uint8Array, at most SET_SLOT bytes
export function buildSet(op2, name) {
  const blk = new Uint8Array(HDR + PAYLOAD + NAME_MAX + 1), dv = new DataView(blk.buffer);
  let o = HDR;
  for (let s = 0; s < 12; s++, o += 2) dv.setUint16(o, Math.round(440 * 2 ** ((s - 69) / 12) * 2 ** 20 / 48000 * 64), true);
  for (let f = 0; f < 32; f++, o += 2) dv.setUint16(o, Math.round(2 ** (f / 384) * 32768), true);
  for (let x = 0; x < 128; x++) blk[o++] = x ? Math.round(-40 * Math.log10(x / 127) / 0.75) : 63 * 4;
  const src = new DataView(op2.buffer, op2.byteOffset, op2.byteLength);
  for (let i = 0; i < INSTR; i++) {
    const r = 8 + i * REC;
    blk[o++] = op2[r] & 7; blk[o++] = op2[r + 2]; blk[o++] = op2[r + 3];
    for (const v of [r + 4, r + 20]) {
      const b = k => op2[v + k];
      blk.set([b(0), b(1), b(2), (b(4) & 0xC0) | (b(5) & 0x3F), b(7), b(8), b(9), (b(11) & 0xC0) | (b(12) & 0x3F),
               (b(3) & 7) | (b(10) & 7) << 4, b(6) & 15, Math.min(127, Math.max(-128, src.getInt16(v + 14, true)))], o);
      o += 11;
    }
  }
  blk.set(new TextEncoder().encode(cleanName(name)), o);
  [MAGIC, 1, INSTR, PAYLOAD, crc32(blk.subarray(HDR, HDR + PAYLOAD))].forEach((v, k) => dv.setUint32(4 * k, v, true));
  return blk;
}

// What a slot holds: { state: 'empty' | 'damaged' | 'ok', name }
export function readSet(b) {
  const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
  if (b.subarray(0, HDR).every(x => x === 0xFF)) return { state: 'empty', name: '' };
  if (dv.getUint32(0, true) !== MAGIC || dv.getUint32(4, true) !== 1 || dv.getUint32(8, true) !== INSTR ||
      dv.getUint32(12, true) !== PAYLOAD || dv.getUint32(16, true) !== crc32(b.subarray(HDR, HDR + PAYLOAD)))
    return { state: 'damaged', name: '' };
  return { state: 'ok', name: ascii(b, HDR + PAYLOAD, NAME_MAX).replace(/[^\x20-\x7e]|,.*/g, '') };
}
