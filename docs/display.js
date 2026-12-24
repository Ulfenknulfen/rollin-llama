// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// The running persona's front-panel display, or the 16 MIDI channels of a
// persona without a panel (GS2K, BeepBlaster, OPL3). The board keeps a copy and
// sends what changes over USB-MIDI while the page asks (fw/rp2040/core/display.h
// has the messages and the layout of the state). This module puts the state
// together and draws it on a canvas.
export const DISPLAY_SYX = n => [0xF0, 0x7D, 0x52, 0x4C, 0x0C, n, 0xF7];   // 2 = everything, 1 = go on, 0 = stop
export const DISPLAY_BYTES = 147;
export const TEXT_MS = 5000;             // how long a text message stays at least
const CG = 80, ON = 144;
// persona kinds (persona_select.h PSEL_KIND_*)
import { MU50_CELLS, MU50_ICONS, MU50_W, MU50_H } from './mu50lcd.js';
export const displayType = kind => ({ 0: 'sc55', 3: 'sc55', 1: 'mt32', 2: 'mt32', 4: 'midi', 5: 'midi', 7: 'midi', 8: 'fb01', 9: 'mu50', 10: 'midi' })[kind] ?? null;

export class DisplayState {
  constructor() { this.kind = -1; this.mem = new Uint8Array(DISPLAY_BYTES); this.meter = Array(16).fill(0); this.peak = Array(16).fill(0);
    this.time = 0; this.hit = null; this.sel = 0; this.alt = false;     // alt: Beep mode, DMXOPL
    this.voices = null;                                                 // GS2K: bank and ROM name of each channel's voice (SysEx 0F)
    this.clean = true; this.note = null; this.noteSeen = -1;            // MT-32: see cleanText
    this.parts = null; this.part = -1; }   // SC-55: its parts (SysEx 0F), the one picked, -1 = the panel as it is
  // SysEx 0F: the parts of an SC-55, the voices of the GS2K
  feedParts(d) {
    if (d.length < 16 || d[0] !== 0xF0 || d[1] !== 0x7D || d[2] !== 0x52 || d[3] !== 0x4C ||
        d[4] !== 0x0F || d[d.length - 1] !== 0xF7 || (d.length - 8) % 8 || !['sc55', 'mt32', 'mu50'].includes(displayType(d[5])) && d[5] !== 4) return false;
    if (displayType(d[5]) === 'mt32') return this.feedText(d);
    const size = d[5] === 4 ? 182 : 133;
    if (d[5] !== this.partsKind) { this.partsKind = d[5]; this.parts = this.voices = null; this.partsBuf = new Uint8Array(size); }
    for (let i = 7, o = d[6] * 7; i < d.length - 1; i += 8, o += 7)
      for (let j = 0; j < 7 && o + j < size; j++) this.partsBuf[o + j] = d[i + 1 + j] | ((d[i] >> j & 1) << 7);
    if (d[6] * 7 + (d.length - 8) / 8 * 7 >= size) this[d[5] === 4 ? 'voices' : 'parts'] = this.partsBuf;     // shown once all are there
    return true;
  }
  // SysEx 0F of the MT-32 and CM-32L: the last text message, whole. The one the
  // board still has from before the page asked is not news.
  feedText(d) {
    if (d[6] !== 0 || d.length < 40) return true;
    const b = [];
    for (let i = 7; i < 39; i += 8) b.push(...d.slice(i + 1, i + 8));
    const news = this.noteKind === d[5] && this.noteSeen >= 0 && b[0] !== this.noteSeen;
    this.noteKind = d[5]; this.noteSeen = b[0];
    if (news) this.note = b[1] ? { text: String.fromCharCode(...b.slice(2, 22)), until: Date.now() + TEXT_MS } : null;
    else if (!b[0]) this.note = null;                // the synth started again
    return true;
  }
  // The text to show instead of the panel's own, or null: for TEXT_MS whatever
  // the synth makes of it, then as long as the panel still shows it, without the
  // characters the CM-32L's ROM leaves behind a short one.
  cleanText(now = Date.now()) {
    if (!this.clean || !this.note || this.type !== 'mt32' || this.kind !== this.noteKind) return null;
    const { text, until } = this.note;
    return now < until || this.text(0, 20).startsWith(text.trimEnd()) ? text : null;
  }
  // One SysEx message. True when it was a display message.
  feed(d) {
    if (d.length < 16 || d[0] !== 0xF0 || d[1] !== 0x7D || d[2] !== 0x52 || d[3] !== 0x4C ||
        d[4] !== 0x0D || d[d.length - 1] !== 0xF7 || (d.length - 8) % 8) return false;
    if (d[5] !== this.kind) { this.kind = d[5]; this.part = -1; this.meter.fill(0); this.peak.fill(0); this.hit = null; this.mem.fill(0); this.mem.fill(0x20, 0, CG); }
    for (let i = 7, o = d[6] * 7; i < d.length - 1; i += 8, o += 7)
      for (let j = 0; j < 7 && o + j < DISPLAY_BYTES; j++)
        this.mem[o + j] = d[i + 1 + j] | ((d[i] >> j & 1) << 7);
    if (this.type === 'midi') {          // a flipped bit 7: a new note, the meter jumps
      const now = Array.from({ length: 16 }, (_, c) => this.mem[8 * c + 6] >> 7);
      if (this.hit) now.forEach((h, c) => {
        if (h === this.hit[c]) return;
        this.meter[c] = Math.max(this.meter[c], (this.mem[8 * c + 6] & 127) / 127);
        this.peak[c] = Math.max(this.peak[c], this.meter[c]);
      });
      // the first time only once the last block is there
      if (this.hit || d[6] * 7 + (d.length - 8) / 8 * 7 >= DISPLAY_BYTES) this.hit = now;
    }
    return true;
  }
  // MIDI channel 0..15 (display.h, "State of the channels")
  channel(c) {
    const [program, bank, volume, pan, reverb, chorus, , notes] = this.mem.subarray(8 * c, 8 * c + 8);
    const drums = pan > 127, kit = this.kind === 4 && KITS[program];
    const v = this.kind === 4 && !drums && this.voices?.subarray(11 * c, 11 * c + 11), rom = v && v[1] ? String.fromCharCode(...v.subarray(1)).trim() : '';
    return { program, bank: rom ? v[0] : bank, volume, pan: (pan & 127) - 64, reverb, chorus, notes, drums,
             name: rom ? rom : drums ? (kit ? kit + ' Kit' : 'Drums') : GM[program & 127] };
  }
  // what the SC-55's fields say for part p (0..15); null = the board sends no parts
  partFields(p) {
    if (!this.parts || p < 0) return null;
    const [program, bank, volume, pan, reverb, chorus, key, rx] = this.parts.subarray(8 * p, 8 * p + 8);
    const drums = pan > 127, x = (pan & 127) - 64, n3 = v => String(v).padStart(3), sign = (v, a, b) => v ? (v < 0 ? a : b) + Math.abs(v) : '0';
    const name = drums ? (KITS[program] ? KITS[program] + ' Kit' : 'Drums') : GM[program & 127], short = twoLines(name);
    return { program, bank, drums, name, text: [String(p + 1).padStart(2, '0'), name.length <= 16 ? name : short.join(' ').length <= 16 ? short.join(' ') : short.join(''),
             n3(volume), x === -64 ? 'Rnd' : sign(x, 'L', 'R').padStart(3), n3(reverb), n3(chorus), sign(key - 64, '-', '+').padStart(3), rx > 15 ? 'Off' : String(rx + 1).padStart(3)] };
  }
  // The meters fall by themselves, slowly while notes are held, and the peak
  // marks behind them. True while
  // one still moves.
  fall(ms) {
    const dt = Math.min(100, ms - this.time); this.time = ms;
    this.meter = this.meter.map((v, c) => v < .01 ? 0 : v * Math.exp(-dt / (this.mem[8 * c + 7] ? 900 : 180)));
    this.peak = this.peak.map((v, c) => Math.max(this.meter[c], v - dt / 2500));
    return this.peak.some(v => v > 0);
  }
  get on() { return !!this.mem[ON]; }
  get type() { return displayType(this.kind); }
  // the 8 rows (5 bits, bit 4 left) of the character at a display RAM address
  glyph(at) {
    const c = this.mem[at];
    if (this.type === 'mt32') {
      if (c >= 4) return fontRows(c);
      const g = this.mem.subarray(CG + 8 * c, CG + 8 * c + 8);
      // user characters the page never got: the block of a playing part, or the bar
      return g.some(x => x) ? g : c === 1 ? BLOCK : BAR;
    }
    return c >= 16 ? fontRows(c) : this.mem.subarray(CG + 8 * (c & 7), CG + 8 * (c & 7) + 8);
  }
  // for screen readers and tests: the text, a block for user characters
  text(at, n) {
    return Array.from(this.mem.subarray(at, at + n), c => c < 16 ? '█' : c < 0x7F ? String.fromCharCode(c) : ' ').join('');
  }
  // SC-55 level meter: 16 parts, 0..16 bars each
  levels() {
    const out = [];
    for (let part = 0; part < 16; part++) {
      const cell = Math.floor(part / 5), bit = 0x10 >> (part % 5);
      let n = 0;
      for (const base of [20, 60]) n += [...this.glyph(base + cell)].filter(r => r & bit).length;
      out.push(n);
    }
    return out;
  }
}

// ---- General MIDI ------------------------------------------------------------------
const GM = ('Acoustic Grand Piano|Bright Acoustic Piano|Electric Grand Piano|Honky-tonk Piano|Electric Piano 1|Electric Piano 2|Harpsichord|Clavinet|' +
  'Celesta|Glockenspiel|Music Box|Vibraphone|Marimba|Xylophone|Tubular Bells|Dulcimer|' +
  'Drawbar Organ|Percussive Organ|Rock Organ|Church Organ|Reed Organ|Accordion|Harmonica|Tango Accordion|' +
  'Nylon Guitar|Steel Guitar|Jazz Guitar|Clean Guitar|Muted Guitar|Overdriven Guitar|Distortion Guitar|Guitar Harmonics|' +
  'Acoustic Bass|Fingered Bass|Picked Bass|Fretless Bass|Slap Bass 1|Slap Bass 2|Synth Bass 1|Synth Bass 2|' +
  'Violin|Viola|Cello|Contrabass|Tremolo Strings|Pizzicato Strings|Orchestral Harp|Timpani|' +
  'String Ensemble 1|String Ensemble 2|Synth Strings 1|Synth Strings 2|Choir Aahs|Voice Oohs|Synth Voice|Orchestra Hit|' +
  'Trumpet|Trombone|Tuba|Muted Trumpet|French Horn|Brass Section|Synth Brass 1|Synth Brass 2|' +
  'Soprano Sax|Alto Sax|Tenor Sax|Baritone Sax|Oboe|English Horn|Bassoon|Clarinet|' +
  'Piccolo|Flute|Recorder|Pan Flute|Blown Bottle|Shakuhachi|Whistle|Ocarina|' +
  'Square Lead|Sawtooth Lead|Calliope Lead|Chiff Lead|Charang Lead|Voice Lead|Fifths Lead|Bass + Lead|' +
  'New Age Pad|Warm Pad|Polysynth Pad|Choir Pad|Bowed Pad|Metallic Pad|Halo Pad|Sweep Pad|' +
  'Rain FX|Soundtrack FX|Crystal FX|Atmosphere FX|Brightness FX|Goblins FX|Echoes FX|Sci-fi FX|' +
  'Sitar|Banjo|Shamisen|Koto|Kalimba|Bagpipe|Fiddle|Shanai|' +
  'Tinkle Bell|Agogo|Steel Drums|Woodblock|Taiko Drum|Melodic Tom|Synth Drum|Reverse Cymbal|' +
  'Guitar Fret Noise|Breath Noise|Seashore|Bird Tweet|Telephone Ring|Helicopter|Applause|Gunshot').split('|');
const KITS = { 0: 'Standard', 8: 'Room', 16: 'Power', 24: 'Electronic', 25: 'TR-808', 32: 'Jazz', 40: 'Brush', 48: 'Orchestra', 56: 'SFX' };

// ---- the character set: 5 x 7 ASCII from 0x20 on, 7 rows of 2 hex digits each ------
const BLOCK = Uint8Array.of(31, 31, 31, 31, 31, 31, 31, 0), BAR = Uint8Array.of(4, 4, 4, 4, 4, 4, 4, 4);
const EMPTY = new Uint8Array(8);
const FONT = (
  '00000000000000 04040404000004 0a0a0a00000000 0a0a1f0a1f0a0a 040f140e051e04 18190204081303 0c12140815120d 0c040800000000 ' +
  '02040808080402 08040202020408 0004150e150400 0004041f040400 000000000c0408 0000001f000000 00000000000c0c 00010204081000 ' +
  '0e11131519110e 040c040404040e 0e11010204081f 1f02040201110e 02060a121f0202 1f101e0101110e 0608101e11110e 1f010204080808 ' +
  '0e11110e11110e 0e11110f01020c 000c0c000c0c00 000c0c000c0408 02040810080402 00001f001f0000 08040201020408 0e110102040004 ' +
  '0e11010d15150e 0e1111111f1111 1e11111e11111e 0e11101010110e 1c12111111121c 1f10101e10101f 1f10101e101010 0e11101711110f ' +
  '1111111f111111 0e04040404040e 0702020202120c 11121418141211 1010101010101f 111b1515111111 11111915131111 0e11111111110e ' +
  '1e11111e101010 0e11111115120d 1e11111e141211 0f10100e01011e 1f040404040404 1111111111110e 11111111110a04 1111111515150a ' +
  '11110a040a1111 1111110a040404 1f01020408101f 0e08080808080e 110a1f041f0404 0e02020202020e 040a1100000000 0000000000001f ' +
  '08040200000000 00000e010f110f 1010161911111e 00000e1010110e 01010d1311110f 00000e111f100e 0609081c080808 000f11110f010e ' +
  '10101619111111 04000c0404040e 0200060202120c 10101214181412 0c04040404040e 00001a15151111 00001619111111 00000e1111110e ' +
  '00001e111e1010 00000d130f0101 00001619101010 00000e100e011e 08081c08080906 0000111111130d 00001111110a04 0000111115150a ' +
  '0000110a040a11 000011110f010e 00001f0204081f 02040408040402 04040404040404 08040402040408 0004021f020400 0004081f080400'
).split(' ').map(g => Uint8Array.from({ length: 8 }, (_, r) => r < 7 ? parseInt(g.substr(2 * r, 2), 16) : 0));
const fontRows = c => c === 0xFF ? BLOCK : FONT[c - 0x20] ?? EMPTY;

// ---- drawing ------------------------------------------------------------------------
// Layouts in LCD dots; a character cell is 5 x 7 with one dot between cells.
const SC55 = {
  w: 176, h: 83, bg: '#e08a1e', lit: '#2a1503', unlit: 'rgba(60, 25, 0, .07)', label: 'rgba(42, 21, 3, .75)',
  // [x, y, display RAM address, characters, label]
  fields: [[6, 9, 0, 3, 'PART'], [48, 9, 3, 16, 'INSTRUMENT'],
           [6, 27, 40, 3, 'LEVEL'], [29, 27, 43, 3, 'PAN'],
           [6, 45, 49, 3, 'REVERB'], [29, 45, 46, 3, 'CHORUS'],
           [6, 63, 52, 3, 'K SHIFT'], [29, 63, 55, 3, 'MIDI CH']],
};
const SC55M = { x: 52, y: 24, w: 7.4, h: 3.1 };     // its level meter
const MT32 = { w: 132, h: 19, bg: '#9ccc3c', lit: '#13220a', unlit: 'rgba(20, 40, 0, .07)', fields: [[6, 6, 0, 20, null]] };
// the FB-01's 1 x 16 are the two lines of a 2 x 8 controller
const FB01 = { w: 108, h: 19, bg: '#7d1010', lit: '#ffb09a', unlit: 'rgba(255, 150, 130, .06)', fields: [[6, 6, 0, 8, null], [54, 6, 40, 8, null]] };
// the MU50: its own glass (mu50lcd.js), dark on yellow-green like the original's backlit panel
const MU50 = { bg: '#a9c64e', lit: '#18220c', unlit: 'rgba(24, 34, 12, .07)', frame: '#cdc9bf', ink: '#26262a' };
const OFF = { fb01: '#3a0c0c', sc55: '#4a3216', mt32: '#39451f', mu50: '#3c4a1c' };

export function drawDisplay(canvas, s) {
  if (s.type === 'mu50') return drawMu50(canvas, s);
  if (s.type === 'midi') return s.kind === 4 ? drawMu(canvas, s) : drawChannels(canvas, s);
  const type = s.type, L = type === 'mt32' ? MT32 : type === 'fb01' ? FB01 : SC55;
  // whole device pixels per dot, at least as many as the page shows
  const k = Math.max(2, Math.ceil((canvas.clientWidth || 2 * L.w) * (globalThis.devicePixelRatio || 1) / L.w));
  if (canvas.width !== L.w * k || canvas.height !== L.h * k) { canvas.width = L.w * k; canvas.height = L.h * k; }
  const g = canvas.getContext('2d');
  g.fillStyle = s.on ? L.bg : OFF[type]; g.fillRect(0, 0, canvas.width, canvas.height);
  const gap = Math.max(1, Math.round(k / 7));
  const dot = (x, y, lit, w = 1, h = 1) => {
    g.fillStyle = lit ? L.lit : L.unlit;
    g.fillRect(x * k, y * k, w * k - gap, h * k - gap);
  };
  const mine = type === 'sc55' ? s.partFields(s.part) : null, clean = s.cleanText();
  L.fields.forEach(([x, y, at, n, label], f) => {
    if (mine && f === 1) label = `${mine.drums ? 'DRUM SET' : 'INSTRUMENT'} ${String(mine.program + 1).padStart(3, '0')}${mine.bank && !mine.drums ? `   BANK ${mine.bank}` : ''}`;
    if (label) {
      g.fillStyle = L.label; g.font = `600 ${3.6 * k}px system-ui, sans-serif`; g.textBaseline = 'alphabetic';
      g.fillText(label, x * k, (y - 1.6) * k);
    }
    for (let c = 0; c < n; c++) {
      const rows = mine ? fontRows(mine.text[f].charCodeAt(c) || 32) : clean ? fontRows(clean.charCodeAt(at + c)) : s.glyph(at + c);
      for (let r = 0; r < (type === 'mt32' ? 8 : 7); r++)
        for (let b = 0; b < 5; b++) if (r < 7 || rows[r] & (16 >> b)) dot(x + c * 6 + b, y + r, s.on && rows[r] & (16 >> b));
    }
  });
  if (type !== 'sc55') return;
  // the level meter: the parts' columns sit in the characters at 20 and 60,
  // five to a character, 8 rows each
  const { x: X, y: Y, w: W, h: H } = SC55M;
  for (let part = 0; part < 16; part++) {
    const cell = Math.floor(part / 5), bit = 16 >> (part % 5);
    for (let half = 0; half < 2; half++) {
      const rows = s.glyph((half ? 60 : 20) + cell);
      for (let r = 0; r < 8; r++) dot(X + part * W, Y + (half * 8 + r) * H, s.on && rows[r] & bit, W - 1, H - .6);
    }
    const own = mine && part === s.part;
    if (own) { g.fillStyle = L.lit; g.fillRect((X + part * W - .4) * k, (Y + 16 * H + .5) * k, (W - .4) * k, 4.5 * k); }
    g.fillStyle = own ? L.bg : L.label; g.font = `600 ${3.6 * k}px system-ui, sans-serif`; g.textAlign = 'center';
    g.fillText(String(part + 1), (X + part * W + (W - 1) / 2) * k, (Y + 16 * H + 4) * k);
    g.textAlign = 'left';
  }
}

// ---- the MU50 -------------------------------------------------------------------------
// The HD44780's cells 0..23 of each line, each where the glass has it: the big
// dot matrix (cells 0..16), the small fields and the symbols. A cell's dots and
// symbols light from its character like any other.
const MU50_LEGEND = [
  // [cell, row, bit, text, x, y, align]: legends that light with a dot
  ...Array.from({ length: 17 }, (_, c) => {
    const [x0, , dx, , w] = MU50_CELLS[c], a = c ? String(2 * c - 1) : 'A1', b = c ? String(2 * c) : 'A2', bit = c < 9 ? 3 : 4;
    return [[23, bit, 0, a, x0, 33.8, 'left'], [23, bit, 0, b, x0 + 4 * dx + w, 33.8, 'right']];
  }).flat(),
  [23, 0, 0, 'BANK', 28.3, 37.4, 'left'], [23, 0, 0, 'PGM#', 72, 37.4, 'left'],
  [23, 5, 0, 'BANK', 117.4, 37.4, 'left'], [23, 5, 0, 'PGM#', 161.4, 37.4, 'left'],
];
// the labels printed below the glass: what each field at the bottom shows (x: its middle)
const MU50_PANEL = [['PART', 15], ['MIDI', 42], ['BANK/PGM#', 74.2], ['VOL', 98.3], ['EXP', 112.4], ['PAN', 126.8],
  ['REV', 141.6], ['CHO', 156.3], ['VAR', 171], ['KEY', 187]];
// The MU50's level meters are characters of its LCD's B04 font, two bars of
// two dots per cell: 0x80..0xCF stand from the bottom (left 0..8 rows x right
// 0..8, 0x80 = right 1), 0xD0..0xFF hang from the top (0..6 x 0..6).
function mu50Bars(c) {
  const up = c < 0xD0, n = up ? 9 : 7, k = c - (up ? 0x80 : 0xD0) + 1, l = Math.floor(k / n), r = k % n;
  return Array.from({ length: 8 }, (_, row) => {
    const h = up ? 7 - row : row;               // rows from the bar's foot
    return (h < l ? 0x18 : 0) | (h < r ? 0x03 : 0);
  });
}
// The MU50: the part under a click at fx (0..1 of the canvas width) on its
// level meters, 1..16, or 0 (cells 1..8 of the top row hold parts 1..16, two each)
export function mu50PartAt(fx) {
  const x = fx * (MU50_W + 3 + 27) - 3;
  for (let c = 1; c <= 8; c++) {
    const [x0, , dx, , w] = MU50_CELLS[c], x1 = x0 + 4 * dx + w;
    if (x >= x0 - 0.5 && x <= x1 + 0.5) return 2 * c - 1 + (x > (x0 + x1) / 2 ? 1 : 0);
  }
  return 0;
}
function drawMu50(canvas, s) {
  // a part picked (a click on its meter): its instrument where the MU50 shows
  // the voice, as its own PART buttons would: the name in the big cells 9..16,
  // bank LSB.program at 49..55, the part at 17-18, its MIDI channel at 58-59
  const mine = {};
  const f = s.part >= 0 && s.parts ? s.partFields(s.part) : null;
  if (f) {
    const put = (at, t) => [...t].forEach((ch, i) => { mine[at + i] = ch.charCodeAt(0); });
    const w = f.name.split(' '), last = w.length > 1 ? w[w.length - 1].slice(0, 3) : '';
    const nm = f.name.length <= 8 ? f.name : last ? w.slice(0, -1).join('').slice(0, 7 - last.length) + ' ' + last : f.name.slice(0, 8);
    const p3 = v => String(v).padStart(3, '0'), d2 = v => String(v).padStart(2, '0');
    put(9, nm.padEnd(8)); put(17, d2(s.part + 1));
    put(49, `${p3(s.parts[8 * s.part + 6])}.${p3(f.program + 1)}`); put(58, d2((s.parts[8 * s.part + 7] & 15) + 1));
  }
  // ...and its settings on the glass's own gauges: VOL (cell 0x13, the left
  // stack, bottom up), PAN (seven rays of cell 0x3f, left to right), REV and
  // CHO (its fans, smallest arc first); EXP and VAR the board does not follow:
  // dark. KEY stays the MU50's own.
  const ico = {};
  if (f) {
    const q = 8 * s.part, bars = v => Math.round(v * 8 / 127);
    for (let r = 0; r < 8; r++) {
      ico[`19.${r}.4`] = 7 - r < bars(s.parts[q + 2]);
      ico[`19.${r}.0`] = false;
      ico[`63.${r}.3`] = 7 - r < bars(s.parts[q + 4]);
      ico[`63.${r}.2`] = 7 - r < bars(s.parts[q + 5]);
      ico[`63.${r}.1`] = false;
    }
    const pan = s.parts[q + 3] & 127, ray = 4 - Math.max(-3, Math.min(3, Math.round((pan - 64) / 64 * 3)));
    for (let r = 1; r < 8; r++) ico[`63.${r}.0`] = r === ray;
  }
  const glyph = cell => { const c = mine[cell] ?? s.mem[cell]; return c >= 0x80 ? mu50Bars(c) : mine[cell] !== undefined ? fontRows(c) : s.glyph(cell); };
  // the glass, and around it the frame with the panel's printed labels
  const L = 3, T = 3, R = 27, B = 9, W = MU50_W + L + R, H = MU50_H + T + B;
  const k = Math.max(2, (canvas.clientWidth || 2 * W) * (globalThis.devicePixelRatio || 1) / W);
  if (canvas.width !== Math.round(W * k) || canvas.height !== Math.round(H * k)) { canvas.width = Math.round(W * k); canvas.height = Math.round(H * k); }
  const g = canvas.getContext('2d');
  g.fillStyle = MU50.frame; g.fillRect(0, 0, canvas.width, canvas.height);
  g.save(); g.scale(k, k);
  g.fillStyle = MU50.ink; g.font = '600 3.2px system-ui, sans-serif'; g.textBaseline = 'alphabetic';
  g.textAlign = 'center';
  for (const [text, x] of MU50_PANEL) g.fillText(text, L + x, T + MU50_H + 5.6);
  g.textAlign = 'left'; g.font = '600 2.9px system-ui, sans-serif';
  ['XG', 'TG300B', 'C/M', 'PERFORM'].forEach((text, i) => g.fillText(text, L + MU50_W + 2, T + 41 + 5 * i));
  g.translate(L, T);
  g.fillStyle = s.on ? MU50.bg : OFF.mu50; g.fillRect(-1, -1, MU50_W + 2, MU50_H + 2);
  // a cell's render position is its display RAM index (line 1 at 40)
  const lit = (cell, row, bit) => s.on && (ico[`${cell}.${row}.${bit}`] ?? (glyph(cell)[row] >> bit & 1));
  for (const [c, [x0, y0, dx, dy, w, h]] of Object.entries(MU50_CELLS)) {
    const rows = glyph(+c);
    for (let r = 0; r < 8; r++)
      for (let b = 0; b < 5; b++) {
        g.fillStyle = s.on && rows[r] >> b & 1 ? MU50.lit : MU50.unlit;
        g.fillRect(x0 + (4 - b) * dx, y0 + r * dy, w, h);
      }
  }
  for (const [c, r, b, t, v] of MU50_ICONS) {
    g.fillStyle = lit(c, r, b) ? MU50.lit : MU50.unlit;
    if (t === 'r') { g.fillRect(v[0], v[1], v[2] - v[0], v[3] - v[1]); continue; }
    g.beginPath(); g.moveTo(v[0], v[1]);
    for (let i = 2; i < v.length; i += 2) g.lineTo(v[i], v[i + 1]);
    g.closePath(); g.fill('evenodd');
  }
  g.font = '600 2.7px system-ui, sans-serif'; g.textBaseline = 'alphabetic';
  for (const [c, r, b, text, x, y, align] of MU50_LEGEND) {
    g.fillStyle = lit(c, r, b) ? MU50.lit : MU50.unlit; g.textAlign = align; g.fillText(text, x, y);
  }
  // the MIC / LINE boxes: their text cut out of the lit box
  g.font = '600 2.9px system-ui, sans-serif'; g.textAlign = 'center';
  [[1, 'MIC', 38.1], [2, 'LINE', 42.4]].forEach(([r, text, y]) => { g.fillStyle = lit(23, r, 0) ? MU50.bg : 'rgba(0, 0, 0, 0)'; g.fillText(text, 10.26, y); });
  g.restore();
}

// ---- the MIDI channels ----------------------------------------------------------------
// A dot-matrix panel of our own for the personas without one: channel and
// instrument on top, the selected channel's settings on the left, all 16
// levels on the right. A channel's number turns into a block while it holds
// notes. The colors follow the persona's LED.
const DOTS = { w: 192, h: 64 }, METER = { x: 62, y: 14, step: 8, segs: 13 }, PAD = 3;
const LOOK = {
  bts:  { bg: '#15130a', lit: '#ffd83a', unlit: 'rgba(255, 216, 58, .07)' },
  beep: { bg: '#170f16', lit: '#ff9de2', unlit: 'rgba(255, 157, 226, .07)' },
  opl3: { bg: '#1c43c8', lit: '#f1f6ff', unlit: 'rgba(255, 255, 255, .07)' },
  dmx:  { bg: '#5a2bb0', lit: '#f6f0ff', unlit: 'rgba(255, 255, 255, .07)' },
};
const TINY = '75557 26227 71747 71717 55711 74717 74757 71111 75757 75717'.split(' ');   // 3 x 5 digits

// the panel as dots, 0 or 1, row by row; the meters as they are in s
export function channelDots(s) {
  const on = new Uint8Array(DOTS.w * DOTS.h), c = s.sel, ch = s.channel(c);
  const set = (x, y, v = 1) => { if (x >= 0 && x < DOTS.w && y >= 0 && y < DOTS.h) on[y * DOTS.w + x] = v; };
  const box = (x, y, w, h, v = 1) => { for (let j = 0; j < h; j++) for (let i = 0; i < w; i++) set(x + i, y + j, v); };
  const text = (str, x, y) => [...str].forEach((a, n) => fontRows(a.charCodeAt(0)).forEach((row, j) => {
    for (let b = 0; b < 5; b++) if (row & (16 >> b)) set(x + 6 * n + b, y + j);
  }));
  text(String(c + 1).padStart(2), 2, 2);
  text(ch.name, 20, 2);
  box(0, 11, DOTS.w, 1);
  const pan = ch.pan ? (ch.pan < 0 ? 'L' : 'R') + Math.abs(ch.pan) : 'C';
  const rows = [['VOL', ch.volume], ['PAN', pan], ['NOTE', ch.notes]];
  rows.forEach(([name, v], i) => {
    const y = 15 + i * 18;
    text(name, 2, y); text(String(v).padStart(3), 34, y);
  });
  for (let n = 0; n < 16; n++) {
    const x = METER.x + n * METER.step, bottom = METER.y + 3 * METER.segs - 1;
    const bars = Math.max(1, Math.round(s.meter[n] * METER.segs)), top = Math.round(s.peak[n] * METER.segs);
    for (let b = 0; b < bars; b++) box(x, bottom - 3 * b - 2, 7, 2);
    if (top > bars) box(x, bottom - 3 * (top - 1) - 2, 7, 1);
    const held = s.channel(n).notes > 0, ten = n > 8, v = held ? 0 : 1;
    if (held) box(x, 55, 7, 7);
    // a 1 is one dot wide everywhere, there is no room for more in 10 to 16
    if (n === 0) box(x + 3, 56, 1, 5, v);
    else if (n === 10) { box(x + 2, 56, 1, 5, v); box(x + 4, 56, 1, 5, v); }
    else {
      if (ten) box(x + 1, 56, 1, 5, v);
      [...TINY[(n + 1) % 10]].forEach((row, j) => {
        for (let b = 0; b < 3; b++) if (row & (4 >> b)) set(x + (ten ? 3 : 2) + b, 56 + j, v);
      });
    }
    if (n === c) box(x, 63, 7, 1);
  }
  return on;
}
// the channel (SC-55: the part) under a point of the canvas, given as 0..1 across and down; -1 = none
export function channelAt(s, x, y = .5) {
  if (s.type === 'sc55') {
    const n = Math.floor((x * SC55.w - SC55M.x) / SC55M.w);
    return y * SC55.h >= SC55M.y - 2 && n >= 0 && n < 16 ? n : -1;
  }
  if (s.kind === 4) {
    const n = Math.floor((x * MU.w - MU.x + .5) / MU.step);
    return n >= 0 && n < 16 ? n : -1;
  }
  const n = Math.floor((x * (DOTS.w + 2 * PAD) - PAD - METER.x + .5) / METER.step);
  return n >= 0 ? Math.min(n, 15) : -1;
}

let grid = null;                         // the unlit panel, drawn once per size and color
function drawChannels(canvas, s) {
  const look = LOOK[s.kind === 7 ? (s.alt ? 'dmx' : 'opl3') : s.alt ? 'beep' : 'bts'];
  const k = Math.max(2, Math.ceil((canvas.clientWidth || 2 * DOTS.w) * (globalThis.devicePixelRatio || 1) / (DOTS.w + 2 * PAD)));
  const W = (DOTS.w + 2 * PAD) * k, H = (DOTS.h + 2 * PAD) * k, gap = Math.max(1, Math.round(k / 6));
  if (canvas.width !== W || canvas.height !== H) { canvas.width = W; canvas.height = H; }
  const dots = (g, test) => {
    for (let y = 0, i = 0; y < DOTS.h; y++) for (let x = 0; x < DOTS.w; x++, i++)
      if (test(i)) g.fillRect((x + PAD) * k, (y + PAD) * k, k - gap, k - gap);
  };
  if (!grid || grid.look !== look || grid.c.width !== W) {
    grid = { look, c: document.createElement('canvas') };
    grid.c.width = W; grid.c.height = H;
    const g = grid.c.getContext('2d');
    g.fillStyle = look.bg; g.fillRect(0, 0, W, H);
    g.fillStyle = look.unlit; dots(g, () => true);
  }
  const g = canvas.getContext('2d'), on = channelDots(s);
  g.drawImage(grid.c, 0, 0);
  g.fillStyle = look.lit; dots(g, i => on[i]);
}

// ---- the GS2K: after the MU2000's display -------------------------------------------------
// The GS2K plays the MU2000's samples, so its panel follows that synth's display:
// the levels and 2 x 8 characters on top; part, bank, program, a picture of the
// instrument, volume, pan and the two sends below. No Yamaha firmware runs here:
// all of it is made from the state of the channels, pictures and names are our own.
// Measures in dots of the top matrix.
const MU = { w: 114, h: 44, bg: '#9ccc2e', lit: '#101a06', unlit: 'rgba(20, 40, 0, .07)', label: 'rgba(16, 26, 6, .8)',
             x: 5, y: 3, step: 3, rows: 16, text: 59 };
// names that do not fit two lines of 8
const SHORT = Object.fromEntries(('Acoustic Grand Piano=Acoustic/GrandPno|Bright Acoustic Piano=Bright/AcousPno|Electric Grand Piano=Electric/GrandPno|' +
  'Honky-tonk Piano=Honky-/tonk Pno|Harpsichord=Harpsi-/chord|Glockenspiel=Glocken-/spiel|Vibraphone=Vibra-/phone|Xylophone=Xylo-/phone|' +
  'Percussive Organ=Percuss./Organ|Accordion=Accord./|Harmonica=Harmo-/nica|Tango Accordion=Tango/Accord.|Overdriven Guitar=Overdrv./Guitar|' +
  'Distortion Guitar=Distort./Guitar|Guitar Harmonics=Guitar/Harmonic|Contrabass=Contra-/bass|Pizzicato Strings=Pizzic./Strings|' +
  'Orchestral Harp=Orchest./Harp|String Ensemble 1=Strings/Ensemb.1|String Ensemble 2=Strings/Ensemb.2|Synth Strings 1=Synth/Strings1|' +
  'Synth Strings 2=Synth/Strings2|Orchestra Hit=Orchest./Hit|Shakuhachi=Shaku-/hachi|Polysynth Pad=PolySyn./Pad|Soundtrack FX=Sound-/track FX|' +
  'Atmosphere FX=Atmos-/phere FX|Brightness FX=Bright-/ness FX|Woodblock=Wood-/block|Guitar Fret Noise=GtrFret/Noise|' +
  'Telephone Ring=Tele-/phone|Helicopter=Heli-/copter').split('|').map(x => x.split('=')));
export function twoLines(name) {
  if (SHORT[name]) return SHORT[name].split('/');
  const w = name.split(' ');
  for (let i = w.length; i; i--) {
    const l = [w.slice(0, i).join(' '), w.slice(i).join(' ')];
    if (l.every(x => x.length <= 8)) return l;
  }
  return [name.slice(0, 8), name.slice(8, 16)];
}
// one 16 x 16 picture per General MIDI family, then the drums; 4 hex digits a row
const PICTURES = (
  '00007ffc400640057ffd40054005ffffb6dbb6dbb6db92499249ffff20042004 ' +
  '00030006000800100020604060800000db00db60db6cdb6cdb6cdb60db000000 ' +
  '018001800db00db06db66db66db66db66db62524ffff8001bffdaa55bffdffff ' +
  '0006000f001c0030006000c031807f80f700e380e3c0f7c07f807f803f000000 ' +
  '00030006000c00180030406060c071903fb03ff07fe077c07f807f003c000000 ' +
  '0004000c081a08321c6236c4238437081e083f106d904ca06da03f401e400080 ' +
  '0000318c7bde7bde318c00007bdeffffffffffff6fde679e678c630c00000000 ' +
  '00002a002a032a072a0fffffffff2a0f7fe75523552055207fe03fc000000000 ' +
  '001c00360062006000c000d001a00180c340e380768077003e003c0018000000 ' +
  '0006000f001e0038006800e0016003c006800f0016003c006800700060000000 ' +
  '000000008102c183a14291228912850a830681020000ffffaaabaaab8001ffff ' +
  '00000f0030c040208011000a000400000f0030c040208011000a000400000000 ' +
  '01000100210813900ba007c01ff0fffe1ff007c00ba013902108010001000000 ' +
  '03c00c30100810083ffc249429243ffc1ff80ff003c0018003c00ff01ff80000 ' +
  '00000ff0300c40026006581a47e2518a4a5244224a52518a6006300c0ff00000 ' +
  '0100030807040f22ff12ff12ff12ff12ff120f22070403080100000000000000 ' +
  '7e7e181818187bde7bde7bde1bd81fec303427944fcc4fcc4fcc279430344fca'
).split(' ');
// what the panel shows for the selected channel
export function muPanel(s) {
  const ch = s.channel(s.sel), steps = v => v && Math.min(8, Math.floor((v - 1) / 16) + 1);
  return { text: twoLines(ch.name), part: String(s.sel + 1).padStart(2, '0'), bank: String(ch.bank).padStart(3, '0'),
           program: String(ch.program + 1).padStart(3, '0'), picture: ch.drums ? 16 : ch.program >> 3,
           volume: Math.round(ch.volume / 16), pan: Math.sign(ch.pan) * Math.ceil(Math.abs(ch.pan) / 21.34),
           reverb: steps(ch.reverb), chorus: steps(ch.chorus),
           bars: s.meter.map(v => Math.max(1, Math.round(v * MU.rows))) };
}
function drawMu(canvas, s) {
  const k = Math.max(3, Math.ceil((canvas.clientWidth || 4 * MU.w) * (globalThis.devicePixelRatio || 1) / MU.w));
  if (canvas.width !== MU.w * k || canvas.height !== MU.h * k) { canvas.width = MU.w * k; canvas.height = MU.h * k; }
  const g = canvas.getContext('2d'), p = muPanel(s), gap = Math.max(1, Math.round(k / 7)), lit = new Path2D(), unlit = new Path2D();
  g.fillStyle = MU.bg; g.fillRect(0, 0, canvas.width, canvas.height);
  const dot = (x, y, on, d = 1, dy = d) => (on ? lit : unlit).rect(Math.round(x * k), Math.round(y * k),
    Math.round((x + d) * k) - Math.round(x * k) - gap, Math.round((y + dy) * k) - Math.round(y * k) - gap);
  const chars = (str, n, x, y, d = 1) => {
    for (let c = 0; c < n; c++) {
      const rows = fontRows(str.charCodeAt(c) || 32);
      for (let r = 0; r < 8; r++) for (let b = 0; b < 5; b++) dot(x + (6 * c + b) * d, y + r * d, rows[r] & (16 >> b), d);
    }
  };
  const label = (str, x, y, size = 2.3, color = MU.label) => {
    g.fillStyle = color; g.font = `600 ${size * k}px system-ui, sans-serif`; g.textAlign = 'center'; g.textBaseline = 'alphabetic';
    g.fillText(str, x * k, y * k);
  };
  // the levels: two columns of dots to a channel
  for (let n = 0; n < 16; n++) {
    const x = MU.x + n * MU.step;
    for (let r = 0; r < MU.rows; r++) for (let b = 0; b < 2; b++) dot(x + b, MU.y + MU.rows - 1 - r, r < p.bars[n]);
    if (n === s.sel) { g.fillStyle = MU.lit; g.fillRect((x - .5) * k, (MU.y + MU.rows + .4) * k, 3 * k - gap, 2.9 * k); }
    label(String(n + 1), x + .95, MU.y + MU.rows + 2.65, 2.1, n === s.sel ? MU.bg : MU.lit);
  }
  p.text.forEach((l, i) => chars(l, 8, MU.text, MU.y + 8 * i));
  // the lower half
  const Y = 27, D = .9, B = 41.5;
  chars(p.part, 2, 5, Y + 2, D); label('PART', 10, B);
  chars(p.bank, 3, 19, Y + 2, D); label('BANK', 27, B);
  chars(p.program, 3, 38, Y + 2, D); label('PGM#', 46, B);
  for (let r = 0; r < 16; r++) {
    const row = parseInt(PICTURES[p.picture].substr(4 * r, 4), 16);
    for (let b = 0; b < 16; b++) dot(57 + b * .7, Y + r * .7, row & (0x8000 >> b), .7);
  }
  for (let r = 0; r < 8; r++) dot(73, Y + 9.6 - r * 1.35, r < p.volume, 5, 1);
  label('VOL', 75.4, B);
  // strokes: seven pan marks around a ring, eight arcs for each send
  const arc = (x, y, r, a, b, on, w) => {
    g.beginPath(); g.arc(x * k, y * k, r * k, a, b); g.lineWidth = w * k; g.strokeStyle = on ? MU.lit : MU.unlit; g.stroke();
  };
  const px = 86, py = Y + 6, up = -Math.PI / 2;
  arc(px, py, 5.2, up - 2.35, up + 2.35, true, .35);
  for (let i = -3; i <= 3; i++) {
    const a = up + i * .68;
    g.beginPath(); g.moveTo((px + 1.4 * Math.cos(a)) * k, (py + 1.4 * Math.sin(a)) * k);
    g.lineTo((px + 4.2 * Math.cos(a)) * k, (py + 4.2 * Math.sin(a)) * k);
    g.lineWidth = .75 * k; g.strokeStyle = i === p.pan ? MU.lit : MU.unlit; g.stroke();
  }
  label('PAN', px, B);
  for (const [x, v, name] of [[97, p.reverb, 'REV'], [107, p.chorus, 'CHO']]) {
    for (let i = 0; i < 8; i++) arc(x, Y + 12, 1.6 + i * 1.35, up - .42, up + .42, i < v, .8);
    label(name, x, B);
  }
  g.fillStyle = MU.unlit; g.fill(unlit);
  g.fillStyle = MU.lit; g.fill(lit);
}
