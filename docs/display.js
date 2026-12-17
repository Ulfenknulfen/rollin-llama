// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// The running persona's front-panel display, or the 16 MIDI channels of a
// persona without a panel (GS2K, BeepBlaster, OPL3). The board keeps a copy and
// sends what changes over USB-MIDI while the page asks (fw/rp2040/core/display.h
// has the messages and the layout of the state). This module puts the state
// together and draws it on a canvas.
export const DISPLAY_SYX = n => [0xF0, 0x7D, 0x52, 0x4C, 0x0C, n, 0xF7];   // 2 = everything, 1 = go on, 0 = stop
export const DISPLAY_BYTES = 147;
const CG = 80, ON = 144;
// persona kinds (persona_select.h PSEL_KIND_*)
export const displayType = kind => ({ 0: 'sc55', 3: 'sc55', 1: 'mt32', 2: 'mt32', 4: 'midi', 5: 'midi', 7: 'midi' })[kind] ?? null;

export class DisplayState {
  constructor() { this.kind = -1; this.mem = new Uint8Array(DISPLAY_BYTES); this.meter = Array(16).fill(0); this.peak = Array(16).fill(0);
    this.time = 0; this.hit = null; this.sel = 0; this.alt = false; }   // alt: Beep mode, DMXOPL
  // One SysEx message. True when it was a display message.
  feed(d) {
    if (d.length < 16 || d[0] !== 0xF0 || d[1] !== 0x7D || d[2] !== 0x52 || d[3] !== 0x4C ||
        d[4] !== 0x0D || d[d.length - 1] !== 0xF7 || (d.length - 8) % 8) return false;
    if (d[5] !== this.kind) { this.kind = d[5]; this.meter.fill(0); this.peak.fill(0); this.hit = null; this.mem.fill(0); this.mem.fill(0x20, 0, CG); }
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
    return { program, bank, volume, pan: (pan & 127) - 64, reverb, chorus, notes, drums,
             name: drums ? (kit ? kit + ' Kit' : 'Drums') : GM[program & 127] };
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
const MT32 = { w: 132, h: 19, bg: '#9ccc3c', lit: '#13220a', unlit: 'rgba(20, 40, 0, .07)', fields: [[6, 6, 0, 20, null]] };
const OFF = { sc55: '#4a3216', mt32: '#39451f' };

export function drawDisplay(canvas, s) {
  if (s.type === 'midi') return drawChannels(canvas, s);
  const type = s.type, L = type === 'mt32' ? MT32 : SC55;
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
  for (const [x, y, at, n, label] of L.fields) {
    if (label) {
      g.fillStyle = L.label; g.font = `600 ${3.6 * k}px system-ui, sans-serif`; g.textBaseline = 'alphabetic';
      g.fillText(label, x * k, (y - 1.6) * k);
    }
    for (let c = 0; c < n; c++) {
      const rows = s.glyph(at + c);
      for (let r = 0; r < (type === 'mt32' ? 8 : 7); r++)
        for (let b = 0; b < 5; b++) if (r < 7 || rows[r] & (16 >> b)) dot(x + c * 6 + b, y + r, s.on && rows[r] & (16 >> b));
    }
  }
  if (type !== 'sc55') return;
  // the level meter: the parts' columns sit in the characters at 20 and 60,
  // five to a character, 8 rows each
  const X = 52, Y = 24, W = 7.4, H = 3.1;
  for (let part = 0; part < 16; part++) {
    const cell = Math.floor(part / 5), bit = 16 >> (part % 5);
    for (let half = 0; half < 2; half++) {
      const rows = s.glyph((half ? 60 : 20) + cell);
      for (let r = 0; r < 8; r++) dot(X + part * W, Y + (half * 8 + r) * H, s.on && rows[r] & bit, W - 1, H - .6);
    }
    g.fillStyle = L.label; g.font = `600 ${3.6 * k}px system-ui, sans-serif`; g.textAlign = 'center';
    g.fillText(String(part + 1), (X + part * W + (W - 1) / 2) * k, (Y + 16 * H + 4) * k);
    g.textAlign = 'left';
  }
}

// ---- the MIDI channels ----------------------------------------------------------------
// A dot-matrix panel of our own for the personas without one: channel and
// instrument on top, the selected channel's settings on the left, all 16
// levels on the right. A channel's number turns into a block while it holds
// notes. The colors follow the persona's LED.
const DOTS = { w: 192, h: 64 }, METER = { x: 62, y: 14, step: 8, segs: 13 }, PAD = 3;
const LOOK = {
  gs2k: { bg: '#e0a526', lit: '#2b1a02', unlit: 'rgba(60, 35, 0, .08)' },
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
  if (s.kind === 4 && ch.bank && !ch.drums) text(('B' + ch.bank).padStart(4), 166, 2);
  box(0, 11, DOTS.w, 1);
  const pan = ch.pan ? (ch.pan < 0 ? 'L' : 'R') + Math.abs(ch.pan) : 'C';
  const rows = [['VOL', ch.volume], ['PAN', pan], ...(s.kind === 4 ? [['REV', ch.reverb], ['CHO', ch.chorus]] : []), ['NOTE', ch.notes]];
  rows.forEach(([name, v], i) => {
    const y = 15 + i * (rows.length > 3 ? 10 : 18);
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
// the channel under a point of the canvas, given as 0..1 across; -1 = none
export function channelAt(x) {
  const n = Math.floor((x * (DOTS.w + 2 * PAD) - PAD - METER.x + .5) / METER.step);
  return n >= 0 ? Math.min(n, 15) : -1;
}

let grid = null;                         // the unlit panel, drawn once per size and color
function drawChannels(canvas, s) {
  const look = LOOK[s.kind === 4 ? 'gs2k' : s.kind === 7 ? (s.alt ? 'dmx' : 'opl3') : s.alt ? 'beep' : 'bts'];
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
