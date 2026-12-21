// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Checks the web flasher's German texts (docs/i18n.js) against the English
// ones in docs/index.html and the modules: every text has a translation with
// the same {placeholders} and HTML tags, and no translation is left over from
// a text that changed. --keys lists the English texts. No dependencies:
//   node tools/flasher_i18n_check.mjs
import { readFileSync } from 'node:fs';
const read = f => readFileSync(new URL('../docs/' + f, import.meta.url), 'utf8');
// i18n.js touches the page when it is imported: an empty one is enough here
globalThis.document = { documentElement: { lang: 'en', classList: { remove() {} } },
                        querySelectorAll: () => [] };
const { DE, DE_ERRORS, errText, setLanguage } = await import('../docs/i18n.js');

const norm = s => s.replace(/\s+/g, ' ').trim();
const STR = String.raw`'(?:[^'\\\n]|\\.)*'`;
const CAT = `${STR}(?:\\s*\\+\\s*${STR})*`;
const literal = s => [...s.matchAll(new RegExp(STR, 'g'))].map(m => new Function('return ' + m[0])()).join('');
const keys = new Set();

const html = read('index.html');
for (const m of html.matchAll(/<(\w+)\b[^>]*\sdata-i18n(?=[\s>])[^>]*>([\s\S]*?)<\/\1>/g)) keys.add(norm(m[2]));
for (const m of html.matchAll(/\btitle="([^"]*)"[^>]*\sdata-i18n-title/g)) keys.add(m[1].replace('&amp;', '&'));

const app = read('app.js');
const calls = [...app.matchAll(new RegExp(`\\btr\\(\\s*(${CAT})`, 'g'))];
for (const m of calls) keys.add(literal(m[1]));
for (const m of app.matchAll(/<(\w+)\b[^>\n]*\sdata-i18n>([^<$]+)<\/\1>/g)) keys.add(norm(m[2]));
// texts that reach tr() or translate() through a table
const part = (from, to) => app.slice(app.indexOf(from), app.indexOf(to, app.indexOf(from)));
const params = part('const LED_PARAMS', '// firmware persona kinds') + part('const SYNTHS =', 'let synthSupported');
for (const m of params.matchAll(new RegExp(`\\b(?:h|label|hint|defText): (?:fromSetup && )?(${STR})`, 'g'))) keys.add(literal(m[1]));
for (const m of params.matchAll(/options: \[([^\]]*)\]/g))
  for (const s of m[1].matchAll(new RegExp(STR, 'g'))) keys.add(literal(s[0]));
for (const m of part('const ROW_NOTES', '};').matchAll(new RegExp(`:\\s+(${STR})`, 'g'))) keys.add(literal(m[1]));
for (const m of read('picoboot.js').matchAll(/progress\([^\n]*, ('\w+')\)/g)) keys.add(literal(m[1]));
for (const m of read('boardrev.js').matchAll(/desc: ('[^']*')/g)) keys.add(literal(m[1]));
for (const m of params.matchAll(new RegExp(`FB_INST\\((${STR})`, 'g'))) keys.add(literal(m[1]));
keys.add('Plays in every setup but Single.');
keys.add('centre');
// product names: the same in every language
for (const n of ['MT-32', 'CM-32L', 'SC-55 mk1', 'SC-55 mk2', 'GS2K', 'BeepBlaster', 'OPL3', 'DMXOPL', 'FB-01', 'SB16',
                 'SB16 Windows Instruments']) keys.delete(n);

if (process.argv.includes('--keys')) { console.log([...keys].map(k => JSON.stringify(k)).join('\n')); process.exit(); }

let bad = 0;
const fail = (what, k) => { bad++; console.log(`${what}: ${JSON.stringify(k)}`); };
const marks = s => [...s.matchAll(/\{\w+\}|<\/?\w+[^>]*>/g)].map(m => m[0]).sort().join(' ');
for (const k of keys) {
  if (!Object.hasOwn(DE, k)) fail('no German text', k);
  else if (marks(k) !== marks(DE[k])) fail('placeholders or tags differ', k);
}
for (const k of Object.keys(DE)) if (!keys.has(k)) fail('not used any more', k);
for (const [k, v] of Object.entries(DE_ERRORS)) if (marks(k) !== marks(v)) fail('placeholders differ', k);

// every message the modules throw is known to errText()
setLanguage('de');
const INTERNAL = /^(gs2k: |u16 |u32 |erase range|hash stub: )/;     // bugs in the page itself: English
for (const f of ['app.js', 'picoboot.js', 'boardrev.js', 'stubs.js', 'zip.js', 'manifest.js'])
  for (const m of read(f).matchAll(/new Error\(\s*(`[^`]*`|'(?:[^'\\\n]|\\.)*'(?:\s*\+\s*'(?:[^'\\\n]|\\.)*')*)/g)) {
    const en = m[1][0] === '`' ? m[1].slice(1, -1).replace(/\$\{(?:[^{}]|\{[^{}]*\})*\}/g, '7') : literal(m[1]);
    if (!INTERNAL.test(en) && String(errText({ message: en })) === en) fail(`${f}: error without German text`, en);
  }
console.log(bad ? `${bad} problem(s)` : `ok: ${keys.size} texts, ${Object.keys(DE_ERRORS).length} error messages`);
process.exit(bad ? 1 : 0);
