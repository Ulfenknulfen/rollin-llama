// SPDX-License-Identifier: GPL-2.0-or-later
// AWE32 pack builder: the awe32 persona's data from the user's own files, in
// the browser, so no Creative byte ever ships with the flasher.
//   rom  awe32.raw (the AWE-DUMP of the EMU8000's 1 MB sound ROM) without its
//        header word, the last word repeated (PSRAM halfword 0)
//   ram  the GS bank's RAM samples (PSRAM halfword 0x080000)
//   tab  the firmware's bank tables, read in place: GM (SYNTHGM.SBK) and, at
//        the next 4 KB boundary, GS (SYNTHGS.SBK), each an AWEB table without
//        its samples (fw/rp2040/core/awe_bank.h)
// The tables come from tools/awe/awe_mkbank (awesfx's AWElib) as WebAssembly;
// tools/awe/awe_images.py builds the same bytes from the native tool.
import { AWE_MKBANK_WASM } from './awe_mkbank_wasm.js';

export const AWE32_ROMS = [
  { set: 'awe32', name: 'awe32.raw',   label: 'Sound ROM (AWE-DUMP)', size: 1048576, sha1: '6ac3c1317c1acb83902397d7767763cca4de357a' },
  { set: 'awe32', name: 'SYNTHGM.SBK', label: 'GM bank',              size: 34832,   sha1: '41d5d208afdd39c0b2b2041d7835f254e7b44761' },
  { set: 'awe32', name: 'SYNTHGS.SBK', label: 'GS bank',              size: 577322,  sha1: 'a4c2b6b31395f141baa0170b84ab0d5efc535914' },
];

let wasmMod = null;
async function module() {
  if (!wasmMod) {
    const bin = Uint8Array.from(atob(AWE_MKBANK_WASM), c => c.charCodeAt(0));
    wasmMod = await WebAssembly.compile(bin);
  }
  return wasmMod;
}

// awe_mkbank in.sbk out.aweb, on a file system of two files in memory: the
// few WASI calls the C library makes (open, read, write, seek, stat, close).
async function mkbank(sbk) {
  const files = new Map([['in.sbk', sbk]]);
  const fds = new Map();                     // fd -> { name, pos, data (out file: growing array) }
  let nextFd = 4, mem, log = '';
  const args = ['awe_mkbank', 'in.sbk', 'out.aweb'].map(s => new TextEncoder().encode(s + '\0'));
  const dv = () => new DataView(mem.buffer), u8 = () => new Uint8Array(mem.buffer);
  const str = (p, n) => new TextDecoder().decode(u8().subarray(p, p + n));
  class Exit { constructor(c) { this.code = c; } }
  const size = f => f.data ? f.len : files.get(f.name).length;
  const imp = {
    args_sizes_get(c, b) { dv().setUint32(c, args.length, true); dv().setUint32(b, args.reduce((a, x) => a + x.length, 0), true); return 0; },
    args_get(av, buf) { for (const a of args) { dv().setUint32(av, buf, true); u8().set(a, buf); av += 4; buf += a.length; } return 0; },
    environ_sizes_get(c, b) { dv().setUint32(c, 0, true); dv().setUint32(b, 0, true); return 0; },
    environ_get() { return 0; },
    fd_prestat_get(fd, p) { if (fd !== 3) return 8; dv().setUint8(p, 0); dv().setUint32(p + 4, 1, true); return 0; },
    fd_prestat_dir_name(fd, p, n) { if (fd !== 3) return 8; u8()[p] = 0x2e; return 0; },
    fd_fdstat_get(fd, p) {
      if (fd > 3 && !fds.has(fd)) return 8;
      dv().setUint8(p, fd < 3 ? 2 : fd === 3 ? 3 : 4); dv().setUint16(p + 2, 0, true);
      dv().setBigUint64(p + 8, 0xFFFFFFFFFFFFFFFFn, true); dv().setBigUint64(p + 16, 0xFFFFFFFFFFFFFFFFn, true);
      return 0;
    },
    fd_fdstat_set_flags() { return 0; },
    path_open(dirfd, dflags, path, plen, oflags, rb, ri, fdflags, out) {
      let name = str(path, plen).replace(/^\.\//, '');
      if (oflags & 1) {                    // O_CREAT: the output
        fds.set(nextFd, { name, pos: 0, data: new Uint8Array(1 << 20), len: 0 });
      } else {
        if (!files.has(name)) return 44;    // ENOENT
        fds.set(nextFd, { name, pos: 0 });
      }
      dv().setUint32(out, nextFd++, true);
      return 0;
    },
    path_filestat_get(fd, fl, path, plen, p) {
      const name = str(path, plen).replace(/^\.\//, '');
      if (!files.has(name)) return 44;
      u8().fill(0, p, p + 64); dv().setUint8(p + 16, 4); dv().setBigUint64(p + 32, BigInt(files.get(name).length), true);
      return 0;
    },
    fd_filestat_get(fd, p) {
      const f = fds.get(fd); if (!f) return 8;
      u8().fill(0, p, p + 64); dv().setUint8(p + 16, 4); dv().setBigUint64(p + 32, BigInt(size(f)), true);
      return 0;
    },
    fd_read(fd, iovs, n, nread) {
      const f = fds.get(fd); if (!f || f.data) return 8;
      const src = files.get(f.name); let got = 0;
      for (let i = 0; i < n; i++) {
        const p = dv().getUint32(iovs + 8 * i, true), l = dv().getUint32(iovs + 8 * i + 4, true);
        const k = Math.max(0, Math.min(l, src.length - f.pos));
        u8().set(src.subarray(f.pos, f.pos + k), p); f.pos += k; got += k;
        if (k < l) break;
      }
      dv().setUint32(nread, got, true);
      return 0;
    },
    fd_write(fd, iovs, n, nw) {
      let put = 0;
      for (let i = 0; i < n; i++) {
        const p = dv().getUint32(iovs + 8 * i, true), l = dv().getUint32(iovs + 8 * i + 4, true);
        const b = u8().slice(p, p + l);
        if (fd === 1 || fd === 2) log += new TextDecoder().decode(b);
        else {
          const f = fds.get(fd); if (!f || !f.data) return 8;
          if (f.pos + l > f.data.length) { const g = new Uint8Array(Math.max(2 * f.data.length, f.pos + l)); g.set(f.data); f.data = g; }
          f.data.set(b, f.pos); f.pos += l; f.len = Math.max(f.len, f.pos);
        }
        put += l;
      }
      dv().setUint32(nw, put, true);
      return 0;
    },
    fd_seek(fd, off, whence, out) {
      const f = fds.get(fd); if (!f) return 8;
      const base = whence === 0 ? 0 : whence === 1 ? f.pos : size(f);
      f.pos = Number(BigInt(base) + off);
      dv().setBigUint64(out, BigInt(f.pos), true);
      return 0;
    },
    fd_close(fd) { const f = fds.get(fd); if (f?.data) files.set(f.name, f.data.slice(0, f.len)); fds.delete(fd); return 0; },
    proc_exit(c) { throw new Exit(c); },
  };
  const inst = await WebAssembly.instantiate(await module(), { wasi_snapshot_preview1: imp });
  mem = inst.exports.memory;
  let code = 0;
  try { inst.exports._start(); } catch (e) { if (e instanceof Exit) code = e.code; else throw e; }
  const out = files.get('out.aweb');
  if (code || !out) throw new Error(`awe32: bank conversion failed (${code}): ${log.trim()}`);
  return out;
}

// AWEB -> its table part, its RAM samples (awe_images.py aweb_split)
function split(b, what) {
  const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
  const magic = dv.getUint32(0, true), ver = dv.getUint32(4, true), nz = dv.getUint16(10, true);
  const ram = dv.getUint32(12, true), offZ = dv.getUint32(20, true), offR = dv.getUint32(24, true);
  if (magic !== 0x42455741 || ver !== 1 || offR !== offZ + 72 * nz || b.length !== offR + 2 * ram)
    throw new Error(`awe32: ${what} is not an AWEB table`);
  return [b.subarray(0, offR), b.subarray(offR)];
}

export async function buildAwe32Pack(files) {
  const f = {};
  for (const r of AWE32_ROMS) { if (!files[r.name]) throw new Error(`awe32: missing ${r.name}`); f[r.name] = new Uint8Array(files[r.name]); }
  const raw = f['awe32.raw'];
  const rom = new Uint8Array(raw.length);
  rom.set(raw.subarray(2)); rom.set(raw.subarray(raw.length - 2), raw.length - 2);
  const [gm, gmRam] = split(await mkbank(f['SYNTHGM.SBK']), 'the GM bank');
  const [gs, ram] = split(await mkbank(f['SYNTHGS.SBK']), 'the GS bank');
  if (gmRam.length) throw new Error('awe32: the GM bank carries RAM samples');
  const tab = new Uint8Array(Math.ceil(gm.length / 4096) * 4096 + gs.length);
  tab.set(gm); tab.set(gs, tab.length - gs.length);
  return { rom, ram: ram.slice(), tab };
}
