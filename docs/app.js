// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// Web Llamero, the Rollin' Llama web flasher — connection state machine.
//
// Normal mode: the board is a USB-MIDI device ("Rollin' Llama"). The live-mode
// operations are the BOOTSEL doorbell SysEx (F0 7D 52 4C 02 F7), persona
// select and query (01, 07), volume (03, 04) and the synth defaults (08..0B);
// everything else — version read,
// firmware flash, ROM writes, settings — happens over PICOBOOT (WebUSB) once
// the board re-enumerates as RPI-RP2.
import { mu50PartAt, channelAt, DISPLAY_SYX, DisplayState, displayType, drawDisplay } from './display.js';
import { REFERENCE_ROMS, PERSONAS, ENGINE_PERSONAS, BB_BEEP_ID, OPL3_DMX_ID, sha1hex, isReference } from './roms.js';
import { parseManifest, parsePushTable, pushHash, pushedImages, hasUpper,
         imageExtents, romEraseSpans, MANIFEST_OFF, pushTableOff, FWTAB_TBL_OFF, parseFwTables,
         UPPER_BASE, FW_TABLE_HW } from './manifest.js';
import { filePlan, applyXform, applyXformFwd } from './transforms.js';
import { openPicoboot, parseUf2, flashUf2, ClaimBlockedError,
         FLASH_BASE, SECTOR, PAGE } from './picoboot.js';
import { SETTINGS_OFF, RECORD_LEN, SECTOR_LEN, FLAG_USB_VENDOR, FLAG_USB_AUDIO,
         VOLUME_MAX, decodeSettingsSector, encodeSettings } from './settings.js';
import { readBoardRev, minHwFromVerBlk, revText } from './boardrev.js';
import { hashPersona, blockErase, ledPulse, forgetStubs,
         flash4Reset, flash4Erase, flash4Write, flash4Read, flash4Hash } from './stubs.js';
import { buildGs2kPack } from './gs2kpack.js';
import { buildAwe32Pack } from './awe32pack.js';
import { zipFiles } from './zip.js';
import { SETS, SET_OFF, SET_SLOT, NAME_MAX, findOp2, buildSet, readSet, cleanName } from './opl3bank.js';
import { tr, errText, lazy, num, dec, setText, setTitle, textOf, translate, onLanguage } from './i18n.js';

const VER_BLK_OFF = 0x020300;      // RLVR: magic + fmt + ver[32] git[24] date[16] (+ min board rev, fmt 2)
const VER_BLK_LEN = 0x58;
// Firmware self-check trailer: the firmware
// carries magic + image length + CRC-32 and verifies itself at boot (red SOS
// on the LED when it fails). The same CRC-32 (zlib / IEEE) is recomputed
// here over the firmware slot, and over a UF2 before it is flashed.
const FW_SLOT = 0x020000;          // firmware slot, 128 KB from flash offset 0
const FW_MAGIC = 'RLFW-CRC32-TRLR\0';
// The firmware's second slot (fw_check.h rl_fw_ext_t): the main image, under
// its own CRC, names its offset, length and CRC-32.
const FW_EXT_MAGIC = 'RLFW-EXT-IMAGE0\0';
const FW_EXT_OFF = 0x050000, FW_EXT_SLOT = 0x040000;
const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    t[i] = c >>> 0;
  }
  return t;
})();
function crc32(bytes, crc = 0) {
  crc = ~crc;
  for (let i = 0; i < bytes.length; i++) crc = CRC_TABLE[(crc ^ bytes[i]) & 0xFF] ^ (crc >>> 8);
  return (~crc) >>> 0;
}
const hex8 = v => v.toString(16).padStart(8, '0');
// Check a firmware image (the bytes from flash offset 0). Returns
//   { state: 'none' }                       no trailer: firmware predates the check
//   { state: 'ok' | 'corrupt', len, crc, got }
function findMagic(bytes, text, len) {
  const magic = new TextEncoder().encode(text);
  outer: for (let i = 0; i + len <= bytes.length; i++) {
    if (bytes[i] !== magic[0]) continue;
    for (let k = 1; k < 16; k++) if (bytes[i + k] !== magic[k]) continue outer;
    return i;
  }
  return -1;
}
function fwCheck(bytes) {
  const off = findMagic(bytes, FW_MAGIC, 24);
  if (off < 0) return { state: 'none' };
  const dv = new DataView(bytes.buffer, bytes.byteOffset);
  const len = dv.getUint32(off + 16, true), crc = dv.getUint32(off + 20, true);
  if (!len || len > bytes.length) return { state: 'corrupt', len, crc, got: 0 };
  let got = crc32(bytes.subarray(0, off + 20));
  got = crc32(new Uint8Array(4), got);
  got = crc32(bytes.subarray(off + 24, len), got);
  return { state: got === crc ? 'ok' : 'corrupt', len, crc, got };
}
// The same with the second slot, if the image names one: getExt(off, len) gives
// its bytes (or null). len is then that of both parts; a second part that is
// missing, damaged or another build's makes the firmware corrupt, as at boot.
async function fwCheckAll(bytes, getExt) {
  const r = fwCheck(bytes);
  if (r.state !== 'ok') return r;
  const at = findMagic(bytes.subarray(0, r.len), FW_EXT_MAGIC, 28);
  if (at < 0) return r;
  const dv = new DataView(bytes.buffer, bytes.byteOffset + at + 16, 12);
  const off = dv.getUint32(0, true), len = dv.getUint32(4, true), crc = dv.getUint32(8, true);
  if (off !== FW_EXT_OFF || !len || len > FW_EXT_SLOT) return { state: 'corrupt', len, crc, got: 0 };
  const ext = await getExt(off, len);
  const got = ext ? crc32(ext) : 0;
  return got === crc && ext ? { ...r, len: r.len + len } : { state: 'corrupt', len, crc, got };
}
// The firmware image inside a parsed UF2 (the range that starts at the
// flash base), or null when the file carries no firmware.
function uf2Firmware(ranges) {
  const r = ranges.find(r => r.addr === FLASH_BASE);
  return r ? r.data.subarray(0, Math.min(r.data.length, FW_SLOT)) : null;
}
function uf2Bytes(ranges, off, len) {
  const a = FLASH_BASE + off;
  const r = ranges.find(r => r.addr <= a && a + len <= r.addr + r.data.length);
  return r ? r.data.subarray(a - r.addr, a - r.addr + len) : null;
}
// Flash regions a release UF2 never touches: the ROM data and the settings
// sector. A file that writes into either is the full recovery image, which
// wipes the user's ROM uploads and settings.
// ROM data for the "this file erases your ROMs" check: the board's own
// image extents when its manifest has been read, else the v6 map's data
// slots. Image extents, not the span between the first and the last: map v8
// keeps the gs2k bitstream (which every release UF2 writes) between ROM
// images. Uploads, verification and the stubs never use this — they go by
// the manifest records.
const ROM_DATA_OFF_V6 = 0x430000, ROM_DATA_END_V6 = 0xC30000;
function romExtents() {
  const ext = imageExtents(manifest);
  return ext.length ? ext : [[ROM_DATA_OFF_V6, ROM_DATA_END_V6]];
}
const VER_BLK_MAGIC = 0x52564c52;

const RPI_VID = 0x2e8a, RPI_BOOT_PID = 0x0003;
const DOORBELL = [0xF0, 0x7D, 0x52, 0x4C, 0x02, 0xF7];
const VOLUME_SYX = v => [0xF0, 0x7D, 0x52, 0x4C, 0x03, v & 0x7F, 0xF7];
const VOLUME_QUERY = [0xF0, 0x7D, 0x52, 0x4C, 0x04, 0xF7];   // reply: same, + vv before F7
const PERSONA_SYX = id => [0xF0, 0x7D, 0x52, 0x4C, 0x01, ...[...id].map(c => c.charCodeAt(0) & 0x7F), 0xF7];
const PERSONA_QUERY = [0xF0, 0x7D, 0x52, 0x4C, 0x07, 0xF7];   // reply: 07 <state> <name> F7, also sent unasked on every switch
const PSTATE_STARTING = 0, PSTATE_RUNNING = 1, PSTATE_FAILED = 2, PSTATE_NONE = 3;
const MIDI_NAME = "Rollin' Llama";

const $ = id => document.getElementById(id);
const setStatus = (id, msg, cls = '') => {
  const el = $(id); setText(el, msg); el.className = 'status ' + cls;
};

// ---- capability check -------------------------------------------------------
if (!('usb' in navigator) || !('requestMIDIAccess' in navigator)) {
  $('chrome-warning').classList.remove('hidden');
  $('btn-bootsel').disabled = true;
  $('btn-set-volume').disabled = true;
}

// ---- WebMIDI: the board's output port in normal mode ------------------------
// One access object for the session (the permission prompt happens once);
// null when no "Rollin' Llama" output exists, i.e. the board is unplugged or
// already in BOOTSEL.
let midiAccess = null;
// Status lines for things that normally finish in milliseconds appear only
// when they take longer than this — otherwise they flash by unreadably.
const SLOW_MS = 400;
function slowStatus(id, msg) {
  const t = setTimeout(() => setStatus(id, msg), SLOW_MS);
  return () => clearTimeout(t);
}
async function midiOut(statusId) {
  if (!midiAccess) {
    const done = slowStatus(statusId, tr(
      'Requesting MIDI access — if nothing happens, look for a permission ' +
      'icon at the right end of the address bar.'));
    try {
      midiAccess = await Promise.race([
        navigator.requestMIDIAccess({ sysex: true }),
        new Promise((_, rej) => setTimeout(() => rej(new Error(
          'no response from the permission prompt. Check the address-bar icon, ' +
          'or allow MIDI for this site under chrome://settings/content/midiDevices'
        )), 15000)),
      ]);
    } finally {
      done();
    }
  }
  return [...midiAccess.outputs.values()]
    .find(o => o.name && o.name.includes(MIDI_NAME)) || null;
}
function midiIn() {
  return midiAccess ? [...midiAccess.inputs.values()]
    .find(i => i.name && i.name.includes(MIDI_NAME)) || null : null;
}

// ---- step 1: doorbell over WebMIDI -----------------------------------------
// Once connected over PICOBOOT this button flips to "Put board in MIDI mode"
// and reboots the board back to normal operation instead.
$('btn-bootsel').addEventListener('click', async () => {
  if (picoboot) {
    if (linkBusy) {
      showError(tr('Board busy'),
        tr('<p>A read or write operation is in progress — wait for it to ' +
        'finish before leaving BOOTSEL mode.</p>'));
      return;
    }
    expectReboot = true;
    await picoboot.reboot();
    return;                 // the USB disconnect event resets the UI
  }
  try {
    const out = await midiOut('connect-status');
    if (!out) {
      // Not in normal mode — maybe already in BOOTSEL; let the user proceed.
      setStatus('connect-status',
        tr('No "{name}" MIDI device found. If the board is already in BOOTSEL mode, just press Connect.',
          { name: MIDI_NAME }));
      $('btn-connect').disabled = false;
      return;
    }
    out.send(DOORBELL);
    setStatus('connect-status',
      tr('BOOTSEL request sent — the board is re-enumerating. Press Connect ' +
      'and pick "RP2 Boot" in the browser popup.'), 'ok');
    $('btn-bootsel').disabled = true;
    $('btn-connect').disabled = false;
  } catch (e) {
    setStatus('connect-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err');
  }
});

// ---- step 2: connect over WebUSB (fresh user gesture required) --------------
let picoboot = null;
let linkBusy = false;       // a verify / upload / flash holds the PICOBOOT link
let expectReboot = false;   // deliberate reboot: don't report it as an unplug
let connecting = false;     // one connect attempt at a time: a second open()
                            // or claim while the first is pending is refused
                            // by Chrome, and the error blames the wrong thing

$('btn-connect').addEventListener('click', async () => {
  if (connecting) return;
  connecting = true;
  $('btn-connect').disabled = true;
  try {
    const dev = await navigator.usb.requestDevice({
      filters: [{ vendorId: RPI_VID, productId: RPI_BOOT_PID }],
    });
    setStatus('connect-status', tr('Connecting over PICOBOOT…'));
    picoboot = await openPicoboot(dev);
    // Before anything reads the flash: a session cut off in the middle of an
    // upper-half access could have left the flash's upper-half addressing
    // set, and every read below would then land 16 MB too high. The stub
    // clears it (and every later upper-half access clears it again when it
    // ends). forgetStubs first: the SRAM copy of whichever stub ran in an
    // earlier session is gone after a reboot. A board with the 16 MB flash
    // (rev 1.0) has no upper half and may refuse the command; that is
    // harmless there and only reported on the 32 MB part.
    forgetStubs();
    let upperErr = null;
    try { await flash4Reset(picoboot); } catch (err) { upperErr = err; }
    setStatus('connect-status', tr('Connected (BOOTSEL / PICOBOOT).'), 'ok');
    $('btn-connect').disabled = true;
    setText($('btn-bootsel'), tr('Put board in MIDI mode'));
    $('btn-bootsel').disabled = false;
    resetRomCards();
    $('firmware').classList.remove('hidden');
    $('roms').classList.remove('hidden');
    $('opl3-sets').classList.remove('hidden');
    $('settings').classList.remove('hidden');
    $('persona').classList.add('hidden');     // live controls: MIDI mode only
    $('synth').classList.add('hidden');
    $('volume').classList.add('hidden');
    // Read again when the board is back in MIDI mode: the firmware flashed
    // here may not answer the persona query.
    personaKnown = false;
    personaSupported = false;
    showPersona();
    setStatus('fw-status', '');
    setStatus('rom-status', '');
    setStatus('settings-status', '');
    await showBoardRev();
    if (upperErr) {
      console.warn('upper-flash reset on connect: ' + upperErr.message);
      if (boardRev.flash !== 'W25Q128')
        setStatus('connect-status',
          tr('Connected, but the board’s flash did not answer as expected — what ' +
          'this page reads from it may be wrong. Unplug the board, put it back ' +
          'in BOOTSEL mode and connect again.'), 'err');
    }
    await showVersion();
    await showSettings();
    renderRomTable();
  } catch (e) {
    if (e instanceof ClaimBlockedError) {
      setStatus('connect-status',
        tr('The board answered, but this computer would not hand over the ' +
        'PICOBOOT interface — see the driver note.'), 'err');
      showError(tr('Windows needs a driver for this board'), DRIVER_HELP);
    } else {
      setStatus('connect-status', tr('Connect failed: {e}', { e: errText(e) }), 'err');
    }
    $('btn-connect').disabled = false;
  } finally {
    connecting = false;
  }
});

// Shown when the interface cannot be claimed. The RP2040 bootloader, unlike
// the RP2350's, carries no MS OS descriptors, so Windows never binds WinUSB
// to its PICOBOOT interface on its own — the same reason picotool asks
// Windows users for Zadig. macOS and Linux need none of this.
const DRIVER_SHELL =
  '<span class="mono">$d = Get-PnpDevice | Where-Object { $_.InstanceId ' +
  '-like \'USB\\VID_2E8A&amp;PID_0003&amp;MI_01*\' }</span>' +
  '<span class="mono">New-ItemProperty -Path ' +
  '"HKLM:\\SYSTEM\\CurrentControlSet\\Enum\\$($d.InstanceId)\\Device ' +
  'Parameters" -Name DeviceInterfaceGUIDs -PropertyType MultiString -Value ' +
  '\'{86DFF346-1BBA-47A0-B5CA-18CBB02BEF80}\' -Force</span>';
const DRIVER_HELP = tr(
  '<p>The board is in BOOTSEL mode and answering, but Windows will not let ' +
  'the browser use its <b>PICOBOOT</b> interface. Windows attaches no driver ' +
  'to that interface by itself. This is a one-time setup, per computer.</p>' +
  '<p><b>The quick route:</b> install ' +
  '<a href="https://zadig.akeo.ie/">Zadig</a>, run it as administrator, ' +
  'tick <i>Options &rarr; List All Devices</i>, choose ' +
  '<b>RP2 Boot (Interface 1)</b> in the dropdown — interface 1, not 0, ' +
  'which is the drive — then pick <b>WinUSB</b> and install.</p>' +
  '<p><b>If Zadig fails</b> — it ships no ARM64 driver package, so it cannot ' +
  'install on ARM versions of Windows — use Device Manager instead: ' +
  'right-click <b>RP2 Boot</b>, <i>Update driver &rarr; Browse &rarr; Let me ' +
  'pick</i>, choose <i>Universal Serial Bus devices</i>, then ' +
  '<b>WinUsb Device</b>. That attaches the driver but not the device ' +
  'interface GUID an application needs, so also run these two lines in an ' +
  '<b>administrator</b> PowerShell:</p>' +
  '{shell}' +
  '<p>Then replug the board in BOOTSEL mode, close every Chrome window, and ' +
  'connect again. Flashing firmware by dragging a <code>.uf2</code> onto the ' +
  'RPI-RP2 drive needs none of this — only ROM uploads and settings go ' +
  'through PICOBOOT.</p>', { shell: DRIVER_SHELL });

// Windows-only pointer to the driver setup, so a first-time user meets it
// before a failed connect rather than after one.
{
  const plat = navigator.userAgentData?.platform ?? navigator.platform ?? '';
  if (/win/i.test(plat)) $('win-note').classList.remove('hidden');
  $('win-note').addEventListener('click', e => {      // the link itself is replaced with the language
    if (e.target.id !== 'win-help') return;
    e.preventDefault();
    showError(tr('Windows needs a driver for this board'), DRIVER_HELP);
  });
}

// Yanked cable: reset to the initial state. Any in-flight transfer also hits
// picoboot's own timeout, so whichever fires first ends the operation.
navigator.usb?.addEventListener('disconnect', e => {
  if (!picoboot || e.device !== picoboot.device) return;
  picoboot = null;
  linkBusy = false;
  $('firmware').classList.add('hidden');
  $('roms').classList.add('hidden');
  $('opl3-sets').classList.add('hidden');
  $('settings').classList.add('hidden');
  showPersonaSection();
  $('volume').classList.remove('hidden');
  $('fw-progress').classList.add('hidden');
  verifyBar.hide();
  $('btn-flash-fw').disabled = false;
  $('btn-erase-roms').disabled = true;
  $('btn-zip').disabled = true;
  setText($('btn-bootsel'), tr('Put board in BOOTSEL mode'));
  $('btn-bootsel').disabled = false;
  $('btn-connect').disabled = true;
  if (expectReboot) {
    expectReboot = false;
    setStatus('connect-status', tr('Board rebooted into normal (MIDI) mode.'), 'ok');
  } else {
    setStatus('connect-status', tr('Board disconnected — plug it back in and start over.'), 'err');
  }
});

// On revisit, a previously-granted BOOTSEL device can reconnect silently.
navigator.usb?.getDevices().then(devs => {
  const d = devs.find(d => d.vendorId === RPI_VID && d.productId === RPI_BOOT_PID);
  if (d) {
    $('btn-connect').disabled = false;
    setStatus('connect-status',
      tr('A board in BOOTSEL mode is already authorized — press Connect.'));
  }
});

// ---- version display (RLVR block, read over PICOBOOT) -----------------------
// Decode an RLVR version block (80 bytes) into display text, or null when
// the magic is absent (blank flash, pre-release image, or a UF2 without it).
function versionText(dv) {
  if (dv.byteLength < 80 || dv.getUint32(0, true) !== VER_BLK_MAGIC) return null;
  const str = (off, len) => {
    const b = new Uint8Array(dv.buffer, dv.byteOffset + off, len);
    const end = b.indexOf(0);
    return new TextDecoder().decode(b.subarray(0, end < 0 ? len : end));
  };
  const ver = str(8, 32), git = str(40, 24), date = str(64, 16);
  return `${ver || tr('unknown')}${git ? ' (' + git + ')' : ''}${date ? ' · ' + date : ''}`;
}
// The version block inside a parsed UF2, if the file carries the manifest sector.
function uf2VersionText(ranges) {
  const a = FLASH_BASE + VER_BLK_OFF;
  const r = ranges.find(r => r.addr <= a && a + 80 <= r.addr + r.data.length);
  if (!r) return null;
  const o = a - r.addr;
  return versionText(new DataView(r.data.buffer, r.data.byteOffset + o, 80));
}
let installedVersion = null;     // as shown in the Firmware card, for the confirm dialogs

// ---- board revision (JEDEC id of the boot flash, via the EXEC stub) ---------
// boardRev.rev === 0 means "unknown flash part or the stub could not run":
// no gate is applied then, matching the firmware.
let boardRev = { jedec: 0, rev: 0, flash: null, desc: null };
async function showBoardRev() {
  try {
    forgetStubs();
    boardRev = await readBoardRev(picoboot);
    // the LED pulses amber from here until the board reboots (stubs.js)
    try { await ledPulse(picoboot); } catch (e) { console.warn('LED stub: ' + e.message); }
    setText($('board-rev'), boardRev.rev
      ? lazy(() => `${revText(boardRev.rev)} (${tr(boardRev.desc)})`)
      : tr('unknown (flash id {id})', { id: boardRev.jedec.toString(16).padStart(6, '0') }));
  } catch (e) {
    boardRev = { jedec: 0, rev: 0, flash: null, desc: null };
    setText($('board-rev'), tr('not determined: {e}', { e: errText(e) }));
  }
}
// The minimum board revision a parsed UF2 asks for (its RLVR block, fmt 2), else 0.
function uf2MinHw(ranges) {
  const a = FLASH_BASE + VER_BLK_OFF;
  const r = ranges.find(r => r.addr <= a && a + VER_BLK_LEN <= r.addr + r.data.length);
  if (!r) return 0;
  return minHwFromVerBlk(new DataView(r.data.buffer, r.data.byteOffset + a - r.addr, VER_BLK_LEN));
}

let fwHasSets = false;
async function showVersion() {
  try {
    const dv = await picoboot.read(FLASH_BASE + VER_BLK_OFF, VER_BLK_LEN);
    installedVersion = versionText(dv);
    setText($('fw-version'), installedVersion ?? tr('none (blank or pre-release image)'));
  } catch (e) {
    installedVersion = null;
    setText($('fw-version'), tr('read failed: {e}', { e: errText(e) }));
  }
  // Firmware integrity: the whole slot is read back and CRC-checked the way
  // the firmware checks itself at boot.
  const el = $('fw-check');
  el.className = 'mono';
  try {
    setText(el, tr('checking…'));
    const fw = await readFlash(0, FW_SLOT);
    // the name of the first own OPL3 set: a firmware without it cannot play them
    fwHasSets = new TextDecoder('latin1').decode(fw).includes('OPL3_U1\0');
    const r = await fwCheckAll(fw, readFlash);
    if (r.state === 'ok') {
      setText(el, tr('verified ({n} bytes, CRC-32 {crc})', { n: num(r.len), crc: hex8(r.crc) }));
      el.classList.add('ok');
    } else if (r.state === 'corrupt') {
      setText(el, tr('CORRUPT — reflash the firmware (expected {want}, computed {got})', { want: hex8(r.crc), got: hex8(r.got) }));
      el.classList.add('err');
    } else setText(el, tr('not available (this firmware predates the self-check)'));
  } catch (e) {
    setText(el, tr('read failed: {e}', { e: errText(e) }));
  }
}

// ---- settings (own 4K sector, read-modify-write over PICOBOOT) -------------
// The persona name is the firmware's to write; the flasher only edits the
// interface flags and carries the name through unchanged. The firmware keeps
// a log in the sector (settings.js): read the whole sector, take the newest
// valid record; saving erases and writes slot 0, which compacts the log.
let settings = null;

async function readSettingsSector() {
  const dv = await picoboot.read(FLASH_BASE + SETTINGS_OFF, SECTOR_LEN);
  return decodeSettingsSector(new Uint8Array(dv.buffer, dv.byteOffset, dv.byteLength));
}

async function showSettings() {
  try {
    settings = await readSettingsSector();
    $('set-vendor').checked = !!(settings.flags & FLAG_USB_VENDOR);
    $('set-audio').checked = !!(settings.flags & FLAG_USB_AUDIO);
    setText($('set-volume-note'),
      tr('Stored volume: {v} — set it live from the Volume card once the board ' +
         'is back in MIDI mode; saving here keeps it.', { v: volumeLabel(settings.volume) }));
    $('btn-save-settings').disabled = false;
  } catch (e) {
    settings = null;
    $('btn-save-settings').disabled = true;
    setStatus('settings-status', tr('read failed: {e}', { e: errText(e) }), 'err');
  }
}

$('btn-save-settings').addEventListener('click', async () => {
  if (!picoboot || !settings) return;
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before saving settings.</p>'));
    return;
  }
  const flags = ($('set-vendor').checked ? FLAG_USB_VENDOR : 0) |
                ($('set-audio').checked ? FLAG_USB_AUDIO : 0);
  linkBusy = true;
  $('btn-save-settings').disabled = true;
  try {
    // Re-read first: the record may have changed since connect (it never
    // does while in BOOTSEL, but the name must be the board's, not ours).
    const cur = await readSettingsSector();
    const rec = encodeSettings({ flags, lastPersona: cur.lastPersona, volume: cur.volume, synth: cur.synth });
    const page = new Uint8Array(PAGE).fill(0xff);
    page.set(rec);
    await picoboot.erase(FLASH_BASE + SETTINGS_OFF, SECTOR);
    await picoboot.write(FLASH_BASE + SETTINGS_OFF, page);
    const back = await picoboot.read(FLASH_BASE + SETTINGS_OFF, RECORD_LEN);
    const b = new Uint8Array(back.buffer, back.byteOffset, back.byteLength);
    for (let i = 0; i < RECORD_LEN; i++)
      if (b[i] !== rec[i]) throw new Error('verify failed');
    settings = { flags, lastPersona: cur.lastPersona, volume: cur.volume, valid: true };
    setStatus('settings-status',
      tr('Saved — takes effect when the board leaves BOOTSEL mode.'), 'ok');
  } catch (err) {
    if (picoboot) setStatus('settings-status', tr('Save failed: {e}', { e: errText(err) }), 'err');
  } finally {
    linkBusy = false;
    $('btn-save-settings').disabled = !picoboot;
  }
});

// ---- persona (live, MIDI mode) ---------------------------------------------
// One button per persona; the lit one is the persona the board runs or is
// starting. The board reports its state (SysEx 07) on request and unasked
// after every switch, including button presses on the board, so the
// buttons follow the board. The section stays hidden until the first
// report, and hides again when a board answers the volume query but not
// this one: a firmware without the query never shows the section.
let personaSupported = false;       // a report came from the board in MIDI mode
let personaKnown = false;
let persona = null;                 // { state: PSTATE_*, id: manifest name }
let personaTimer = null;
// the order of the board's button (persona_select.c cycle_pref), of the
// persona buttons and of the synth defaults' tabs
const PERSONA_ORDER = ['mt32', 'cm32l', 'awe32', 'mu50', 'sc55mk2', 'gs2k', 'BB_BTS', 'FB01', 'OPL3'];
const orderOf = id => { const k = PERSONA_ORDER.indexOf(id); return k < 0 ? PERSONA_ORDER.length : k; };
const SWITCH_PERSONAS = [...PERSONAS, ...ENGINE_PERSONAS]
  .sort((a, b) => orderOf(a.id) - orderOf(b.id));
// BB_Beep is BB_BTS with Beep mode on; OPL3_DMX is the OPL3 with DMXOPL and
// OPL3_U1..U4 the OPL3 with one of the user's own sets. The BB_BTS / OPL3
// button stays lit, the control below the buttons shows the mode.
const isBeep = id => id === BB_BEEP_ID;
const BANK_IDS = ['OPL3', OPL3_DMX_ID, ...Array.from({ length: SETS }, (_, i) => `OPL3_U${i + 1}`)];
const bankOf = id => Math.max(0, BANK_IDS.findIndex(x => x.toLowerCase() === String(id).toLowerCase()));
// The OPL3's sets 1.. as the board reports them (SysEx 0E): { there, name }.
// Empty with a firmware that does not know the request: it has sets 0 and 1.
let banks = [];
const BANK_QUERY = n => [0xF0, 0x7D, 0x52, 0x4C, 0x0E, n, 0xF7];
const bankThere = n => n < 2 || !!banks[n]?.there;
const bankLabel = n => n === 0 ? 'SB16 Windows Instruments' : n === 1 ? 'DMXOPL'
  : banks[n]?.there ? banks[n].name || tr('Own set {n}', { n: n - 1 }) : tr('Own set {n} (empty)', { n: n - 1 });
const buttonId = id => isBeep(id) ? 'BB_BTS' : bankOf(id) ? 'OPL3' : id;
const personaLabel = id => isBeep(id) ? tr('BB_BTS (Beep mode)')
  : bankOf(id) ? `OPL3 (${bankLabel(bankOf(id))})`
  : SWITCH_PERSONAS.find(p => p.id === id)?.label ?? id;
const needsRoms = id => PERSONAS.some(p => p.id === id);

for (const p of SWITCH_PERSONAS) {
  const b = document.createElement('button');
  b.textContent = p.label;
  b.dataset.persona = p.id;
  b.disabled = true;
  b.addEventListener('click', () => selectPersona(p.id));
  $('persona-buttons').append(b);
}

function showPersonaSection() {
  updateLed();
  updateLcd();
  $('persona').classList.toggle('hidden', !personaSupported || !!picoboot);
  showSynthSection();
}

// ---- front-panel display (live, MIDI mode) ------------------------------------
// The board sends its copy of the running synth's display while the page asks
// for it at least every 5 s (display.js), so a closed or hidden page stops it.
// The section shows once something came: a firmware without the display
// ignores the request. A synth without a panel (GS2K, BeepBlaster, OPL3) shows
// its 16 MIDI channels instead.
const lcd = new DisplayState();
let lcdTimer = null, lcdDrawn = 0;
function lcdWanted() {
  return personaKnown && personaSupported && !picoboot && !document.hidden &&
         (persona.state === PSTATE_RUNNING || persona.state === PSTATE_STARTING) &&
         ['mt32', 'cm32l', 'sc55mk1', 'sc55mk2', 'gs2k', 'BB_BTS', 'OPL3', 'FB01', 'mu50', 'awe32'].includes(buttonId(persona.id));
}
async function lcdAsk(n) {
  try { (await midiOut('persona-status'))?.send(DISPLAY_SYX(n)); } catch (e) { /* no MIDI */ }
}
// The MU50's counters (SysEx 14: the card's last telemetry frame, fmt 0x57),
// once a second while it runs: how fast its core makes sound against the
// 44,100 frames the DAC takes, DAC frames it had nothing for, MIDI bytes the
// card lost, program fetches from PSRAM. For finding stutters and hung notes.
// The sums stay while the page is hidden (a screenshot switches windows) and
// start again with the next persona start.
let diagTimer = null, diagLast = null, diagSum = null, diagFor = null;
function updateDiag() {
  const want = lcdWanted() && buttonId(persona.id) === 'mu50';
  if (want && diagFor !== persona.state + persona.id && persona.state === PSTATE_STARTING) diagSum = null;
  if (want && !diagTimer) {
    diagLast = null;
    diagFor = persona.state + persona.id;
    diagTimer = setInterval(async () => { try { (await midiOut('persona-status'))?.send([0xF0, 0x7D, 0x52, 0x4C, 0x14, 0xF7]); } catch { /* no MIDI */ } }, 1000);
  } else if (!want && diagTimer) { clearInterval(diagTimer); diagTimer = null; $('lcd-diag').classList.add('hidden'); }
}
function onDiag(d) {
  const b = i => d[9 + 2 * i] << 4 | d[10 + 2 * i];
  const le = (i, n) => { let v = 0; for (let k = n - 1; k >= 0; k--) v = v * 256 + b(i + k); return v; };
  if (b(0) !== 0x57) return;
  // the time from the card itself: a telemetry frame every 6,144,000 clocks of
  // 64.512 MHz, in which the DAC takes exactly 4200 frames (same VCO)
  const tf = d[5] << 21 | d[6] << 14 | d[7] << 7 | d[8];
  const c = { tf, made: le(5, 4), pops: le(30, 3), drops: le(23, 2), rom: le(1, 4), ferr: b(36) };
  const l = diagLast;
  if (l && tf === l.tf) return;                // no new frame since
  diagLast = c;
  if (!l) return;
  const n = tf - l.tf, dt = n * 6144000 / 64512000;
  // the frames per telemetry frame the DAC takes, learnt (the frame comes a
  // little later than its 6,144,000 clocks: ~4224, not 4200); a gap counts
  // from 1 ms on
  diagSum ??= { gaps: 0, drops: 0, max: 0, per: 4200 };
  const popped = (c.pops - l.pops) & 0xFFFFFF;
  if (popped / n < 4300) diagSum.per = Math.max(diagSum.per, popped / n);
  const short = Math.round(diagSum.per * n - popped), missing = short > 44 ? short : 0;
  const made = (c.made - l.made) / dt * diagSum.per / 4200;
  diagSum.gaps += missing; diagSum.drops += (c.drops - l.drops) & 0xFFFF; diagSum.max = Math.max(diagSum.max, missing);
  diagSum.ferr = (diagSum.ferr ?? 0) + ((b(36) - (l.ferr ?? b(36))) & 0xFF); c.ferr = b(36);
  $('lcd-diag').textContent = tr('Core: {r} frames/s · without sound: {g} frames (longest {x}) · MIDI bytes lost: {m} · program fetches: {f}/s',
    { r: Math.round(made), g: diagSum.gaps, x: diagSum.max, m: diagSum.drops, f: Math.round((c.rom - l.rom) / dt) })
    + ' · ' + tr('link errors: {e}', { e: diagSum.ferr })
    + (d.length === 93 ? ' · ' + tr('dropped by the board: {n}', { n: d[89] << 14 | d[90] << 7 | d[91] }) : '');
  $('lcd-diag').classList.remove('hidden');
}
function updateLcd() {
  updateDiag();
  const want = lcdWanted();
  if (!want) $('display').classList.add('hidden');
  if (want && !lcdTimer) {
    lcdAsk(2);
    lcdTimer = setInterval(() => lcdAsk(1), 2000);
  } else if (!want && lcdTimer) {
    clearInterval(lcdTimer);
    lcdTimer = null;
    if (!picoboot) lcdAsk(0);
  }
}
document.addEventListener('visibilitychange', updateLcd);
window.addEventListener('resize', onLcd);
// the MIDI channels: a click on a meter or the arrow keys pick the channel shown
function lcdSelect(c) { if (lcd.type === 'midi' && c >= 0) { lcd.sel = c & 15; onLcd(); } }
// an SC-55's parts: a click on a meter picks one, again or beside the meters = the original panel
function lcdPart(p) { if (lcd.type === 'sc55' && lcd.parts) { lcd.part = p === lcd.part ? -1 : p; onLcd(); } }
$('lcd').addEventListener('click', e => {
  if (lcd.type === 'mu50') { const p = mu50PartAt(e.offsetX / $('lcd').clientWidth); if (p) mu50Part(p); return; }
  const c = channelAt(lcd, e.offsetX / $('lcd').clientWidth, e.offsetY / $('lcd').clientHeight);
  if (lcd.type === 'sc55') lcdPart(c); else lcdSelect(c);
});
$('lcd').addEventListener('keydown', e => {
  const step = { ArrowRight: 1, ArrowUp: 1, ArrowLeft: 15, ArrowDown: 15 }[e.key];
  if (lcd.type === 'sc55' && lcd.parts && (step || e.key === 'Escape')) {
    e.preventDefault();
    lcd.part = !step ? -1 : lcd.part < 0 ? (step === 1 ? 0 : 15) : lcd.part + step & 15;
    onLcd();
  }
  if (step && lcd.type === 'midi') { e.preventDefault(); lcdSelect(lcd.sel + step & 15); }
});
// The MU50: a click on a level meter picks that part (again: none), and the
// display shows what it plays where the MU50 shows its voice (display.js), from
// the programs and banks the board reads in the MIDI it passes on (SysEx 0F,
// as for the SC-55): GM's names, XG's bank LSB; bank 127 is a drum kit.
function mu50Part(p) { if (lcd.parts) { lcd.part = lcd.part === p - 1 ? -1 : p - 1; onLcd(); } }
// MT-32, CM-32L: text messages shown whole and for a while, or just as the synth does
try { lcd.clean = localStorage.getItem('lcd-clean') !== '0'; } catch { /* private window */ }
$('lcd-clean').checked = lcd.clean;
$('lcd-clean').addEventListener('change', () => {
  lcd.clean = $('lcd-clean').checked;
  try { localStorage.setItem('lcd-clean', lcd.clean ? '1' : '0'); } catch { /* private window */ }
  onLcd();
});
let lcdNoteTimer = 0;
function onLcd() {
  if (!lcdDrawn) lcdDrawn = requestAnimationFrame(now => {
    lcdDrawn = 0;
    const type = displayType(lcd.kind);
    if (!type || !lcdTimer) return;
    $('display').classList.remove('hidden');
    $('display-panel').classList.toggle('hidden', type === 'midi');
    $('lcd-clean-opt').classList.toggle('hidden', type !== 'mt32');
    clearTimeout(lcdNoteTimer);
    if (type === 'mt32' && lcd.note && lcd.note.until > Date.now()) lcdNoteTimer = setTimeout(onLcd, lcd.note.until - Date.now() + 20);
    $('display-midi').classList.toggle('hidden', type !== 'midi' || lcd.kind === 4);
    $('display-gs2k').classList.toggle('hidden', lcd.kind !== 4);
    $('lcd').className = type;
    $('lcd').tabIndex = type === 'midi' || type === 'sc55' && lcd.parts ? 0 : -1;
    $('lcd').classList.toggle('pick', type === 'sc55' && !!lcd.parts);
    $('display-parts').classList.toggle('hidden', (type !== 'sc55' && type !== 'mu50') || !lcd.parts);
    $('lcd').classList.toggle('pick', (type === 'mu50' || type === 'sc55') && !!lcd.parts);
    lcd.alt = isBeep(persona.id) || bankOf(persona.id) > 0;
    const moving = type === 'midi' && lcd.fall(now);
    drawDisplay($('lcd'), lcd);
    if (moving) onLcd();
    if (type === 'midi') { $('lcd').setAttribute('aria-label', `${tr('MIDI channel')} ${lcd.sel + 1}: ${lcd.channel(lcd.sel).name}`); return; }
    const own = type === 'sc55' && lcd.partFields(lcd.part);
    if (own) { $('lcd').setAttribute('aria-label', `${tr('Part')} ${lcd.part + 1}: ${own.name}`); return; }
    $('lcd').setAttribute('aria-label', type === 'mt32' ? lcd.cleanText() ?? lcd.text(0, 20) : type === 'mu50' ? lcd.text(0, 24) + ' ' + lcd.text(40, 24) : lcd.text(0, 3) + ' ' + lcd.text(3, 16));
  });
}

// ---- the board's LED (live, MIDI mode) ------------------------------------------
// The board reports what its LED does (status.h, SysEx 10) while this page asks
// for it, and the LED in the display section follows: colour, effect, MIDI
// flashes, the red of a start or an error. Not its brightness and off: for
// these the page's LED has a menu of its own (click it), kept in this browser.
// While a persona starts the
// board cannot report: its red blink is drawn from here. A firmware without the
// report never answers, and the LED stays hidden.
const LED_SYX = n => [0xF0, 0x7D, 0x52, 0x4C, 0x10, n, 0xF7];
let ledTimer = null, ledSeen = false, ledNow = null;
const ledView = { level: 10, off: false };         // the page's LED: brightness in tenths, off
try {
  const v = JSON.parse(localStorage.getItem('page-led'));
  if (v && v.level >= 1 && v.level <= 10) { ledView.level = Math.round(v.level); ledView.off = !!v.off; }
} catch { /* private window */ }
async function ledAsk(n) {
  try { (await midiOut('persona-status'))?.send(LED_SYX(n)); } catch (e) { /* no MIDI */ }
}
function updateLed() {
  const want = personaKnown && personaSupported && !picoboot && !document.hidden;
  if (want && !ledTimer) {
    ledAsk(2);
    ledTimer = setInterval(() => ledAsk(1), 2000);
  } else if (!want && ledTimer) {
    clearInterval(ledTimer);
    ledTimer = null;
    if (!picoboot) ledAsk(0);
  }
  if (!personaKnown) { ledSeen = false; ledNow = null; ledStop(); ledMenu(false); }
  drawLed();
}
// The board says what the LED does, once; the movement runs here, as an
// opacity animation, which costs the page nothing to draw.
const LED_ANIM = [
  { frames: [{ opacity: 1 }, { opacity: .32 }, { opacity: 1 }], duration: 3000, iterations: Infinity },             // breathe
  { frames: [[0, .65], [.2, .65], [.2, 0], [.3, 0], [.3, .65], [.5, .65], [.5, 0], [1, 0]]
      .map(([offset, opacity]) => ({ offset, opacity })), duration: 1000, iterations: Infinity },                   // double blink
  { frames: [{ opacity: 1 }, { opacity: 0 }], duration: 140, iterations: 1 },                                       // a MIDI flash
  { frames: [{ opacity: 1, offset: 0 }, { opacity: 1, offset: .5 }, { opacity: 0, offset: .5 }, { opacity: 0, offset: 1 }], duration: 500, iterations: Infinity },
];
// the OPL3 blinks its instrument set + 1 times (status.c): n x (on 200, off
// 100 ms), then 400 ms off; 2 is the double blink above
const ledBlinks = () => personaKnown && buttonId(persona.id) === 'OPL3' ? bankOf(persona.id) + 1 : 0;
function blinkAnim(n) {
  const u = 1 / (3 * n + 4), f = [];
  for (let k = 0; k < n; k++) f.push([3 * k * u, .65], [(3 * k + 2) * u, .65], [(3 * k + 2) * u, 0], [(3 * k + 3) * u, 0]);
  f.push([1, 0]);
  return { frames: f.map(([offset, opacity]) => ({ offset, opacity })), duration: 100 * (3 * n + 4), iterations: Infinity };
}
let ledAnim = null;
const ledSynth = () => SYNTHS.find(x => x.id.toLowerCase() === String(buttonId(persona.id)).toLowerCase());
const ledStop = () => { ledAnim?.cancel(); ledAnim = null; };
// The board's LED is off: it reports black and a breath. The page's LED goes
// on, with the effect and the colour the persona has without that.
const ledDark = () => (ledNow[0] & 3) === 2 && !(ledNow[2] | ledNow[3] | ledNow[4]);
function ledStep() {
  let [st, phase] = ledNow, what = st >> 2 & 3;
  if (what === 0 && ledDark() && ledSynth()?.params.find(p => p.color).blink) { what = 1; phase = 0; }
  ledMove(what, phase);
}
function ledColor() {
  const s = ledSynth(), p = s?.params.find(x => x.color);
  if ((ledNow[0] & 3) === 2) {
    if (!ledDark()) return hex7(...ledNow.slice(2));
    const v = p && (s === synthTab && synthVals || synthCache[s.kind])?.slice(p.i, p.i + 3);
    if (v?.length === 3 && v.some(x => x.set && x.value)) return hex7(...v.map(x => x.value));
  }
  return isBeep(persona.id) ? LED_BEEP : bankOf(persona.id) > 0 ? LED_BANK : p?.color ?? '#ffffff';
}
function ledMove(what, phase) {
  ledAnim?.cancel();
  const n = what === 1 ? ledBlinks() : 0;
  const a = n ? blinkAnim(n) : LED_ANIM[what];
  ledAnim = $('led').firstElementChild.animate(a.frames, { duration: a.duration, iterations: a.iterations });
  ledAnim.currentTime = what < 2 ? a.duration * phase / 128 : 0;
}
function drawLed() {
  $('led-wrap').classList.toggle('hidden', !ledSeen);
  const busy = personaKnown && persona.state === PSTATE_STARTING;
  if (busy && !$('led').classList.contains('busy')) ledStop();
  $('led').classList.toggle('busy', busy);
  if (!ledNow) return;
  // started: the board's report may have come before the end of the start, or
  // not at all, if the new persona does the same as the last one
  if (!busy && !ledAnim) ledStep();
  const red = busy || !(ledNow[0] & 3);              // a start or an error: always shown, and full
  const c = red ? '#ff2a20' : ledColor();
  $('led').classList.toggle('off', !red && ledView.off);
  const k = red ? 10 : ledView.level;
  const cc = k >= 10 ? c : '#' + [1, 3, 5].map(i => Math.round(parseInt(c.slice(i, i + 2), 16) * k / 10).toString(16).padStart(2, '0')).join('');
  if ($('led').style.getPropertyValue('--led') !== cc) $('led').style.setProperty('--led', cc);
}
function feedLed(d) {
  if ((d.length !== 11 && d.length !== 12) || d[0] !== 0xF0 || d[1] !== 0x7D || d[2] !== 0x52 || d[3] !== 0x4C || d[4] !== 0x10) return false;
  ledSeen = true;
  const was = ledNow;
  ledNow = [...d.slice(5, 10)];                      // without the user's brightness (d[10]): the board's LED only
  const other = !was || was[0] !== ledNow[0] || was.slice(2).join() !== ledNow.slice(2).join();
  if (other) drawLed();                              // not for every flash
  if (persona.state !== PSTATE_STARTING && (other || d[5] >> 2 === 2 || d[6] || !ledAnim)) ledStep();
  return true;
}
// the menu of the page's LED
function ledMenu(open) {
  $('led-menu').classList.toggle('hidden', !open);
  $('led-btn').setAttribute('aria-expanded', open ? 'true' : 'false');
}
function showLedView() {
  $('led-level').value = ledView.level;
  $('led-level').disabled = ledView.off;
  $('led-level-val').textContent = ledView.level * 10 + ' %';
  $('led-off').checked = ledView.off;
  drawLed();
}
function setLedView() {
  ledView.level = +$('led-level').value;
  ledView.off = $('led-off').checked;
  try { localStorage.setItem('page-led', JSON.stringify(ledView)); } catch { /* private window */ }
  showLedView();
}
$('led-btn').addEventListener('click', () => ledMenu($('led-menu').classList.contains('hidden')));
$('led-level').addEventListener('input', setLedView);
$('led-off').addEventListener('change', setLedView);
document.addEventListener('pointerdown', e => { if (!$('led-wrap').contains(e.target)) ledMenu(false); });
$('led-wrap').addEventListener('keydown', e => {
  if (e.key === 'Escape' && !$('led-menu').classList.contains('hidden')) { ledMenu(false); $('led-btn').focus(); }
});
document.addEventListener('visibilitychange', updateLed);

function showPersona() {
  updateLcd();
  updateLed();
  const st = personaKnown ? persona.state : null;
  for (const b of $('persona-buttons').children) {
    const lit = personaKnown && b.dataset.persona === buttonId(persona.id) &&
                (st === PSTATE_RUNNING || st === PSTATE_STARTING);
    b.classList.toggle('active', lit);
    b.setAttribute('aria-pressed', lit ? 'true' : 'false');
    // A failed persona stays clickable: selecting it again retries the boot.
    b.disabled = !personaKnown || st === PSTATE_STARTING || lit;
  }
  // Beep mode: shown while the BeepBlaster runs or starts
  const bb = personaKnown && buttonId(persona.id) === 'BB_BTS' &&
             (st === PSTATE_RUNNING || st === PSTATE_STARTING);
  $('bb-beep-opt').classList.toggle('hidden', !bb);
  $('bb-beep').checked = bb && isBeep(persona.id);
  $('bb-beep').disabled = !bb || st === PSTATE_STARTING;
  // the instrument set: shown while the OPL3 runs or starts
  const opl = personaKnown && buttonId(persona.id) === 'OPL3' &&
              (st === PSTATE_RUNNING || st === PSTATE_STARTING);
  $('opl3-bank-opt').classList.toggle('hidden', !opl);
  const sel = $('opl3-bank'), cur = opl ? bankOf(persona.id) : 0;
  sel.textContent = '';
  BANK_IDS.forEach((id, n) => { if (bankThere(n) || n === cur) sel.append(new Option(bankLabel(n), id)); });
  sel.value = BANK_IDS[cur];
  sel.disabled = !opl || st === PSTATE_STARTING;
  if (!personaKnown) return;
  const name = personaLabel(persona.id);
  if (st === PSTATE_STARTING)
    setStatus('persona-status', tr('Starting {name}…', { name }));
  else if (st === PSTATE_RUNNING)
    setStatus('persona-status', tr('{name} is running.', { name }), 'ok');
  else if (st === PSTATE_FAILED)
    setStatus('persona-status', needsRoms(persona.id)
      ? tr('{name} did not start. Its ROMs may be missing. Check them in BOOTSEL mode, or pick another persona.', { name })
      : tr('{name} did not start. Its sound engine may be missing from the installed firmware: update it, or pick another persona.', { name }), 'err');
  else
    setStatus('persona-status',
      tr('The board cannot start a persona. Put it in BOOTSEL mode and check the firmware.'), 'err');
}

$('bb-beep').addEventListener('change', e => selectPersona(e.target.checked ? BB_BEEP_ID : 'BB_BTS'));
$('opl3-bank').addEventListener('change', e => selectPersona(e.target.value));

async function selectPersona(id) {
  try {
    const out = await midiOut('persona-status');
    if (!out) {
      setStatus('persona-status',
        tr('No "{name}" MIDI device found. The board must be plugged in ' +
           'and in normal (MIDI) mode, not BOOTSEL.', { name: MIDI_NAME }), 'err');
      return;
    }
    out.send(PERSONA_SYX(id));
    persona = { state: PSTATE_STARTING, id };   // the board's own report follows
    showPersona();
    // The board sends no report when it ignores the request, for example
    // for a persona its flash does not hold. Ask again so the buttons
    // show what the board really runs.
    clearTimeout(personaTimer);
    personaTimer = setTimeout(() => out.send(PERSONA_QUERY), 2000);
  } catch (e) {
    setStatus('persona-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err');
  }
}

// ---- synth defaults (live, MIDI mode) -----------------------------------------
// The user's starting values per synth (fw/rp2040/core/synthdef.h): SysEx
// 08 <kind> <param> <set> <value> sets one (set 0 = back to the ROM's
// value; a running synth gets the reset value at once), 09 <kind> reads them
// (reply 09 <kind> <unsaved> <n> {<set> <value>} x n), 0A <kind> sets all of
// a persona back, 0B saves. Edits live in the board's RAM until 0B: only
// Save writes the flash. <kind> is the firmware's persona kind. The section
// shows once the board has answered a 09 query.
const SYNTH_SYX = (k, i, set, v) => [0xF0, 0x7D, 0x52, 0x4C, 0x08, k, i, set ? 1 : 0, v & 0x7F, 0xF7];
const SYNTH_QUERY = k => [0xF0, 0x7D, 0x52, 0x4C, 0x09, k, 0xF7];
const SYNTH_RESTORE = k => [0xF0, 0x7D, 0x52, 0x4C, 0x0A, k, 0xF7];
const SYNTH_SAVE = [0xF0, 0x7D, 0x52, 0x4C, 0x0B, 0xF7];
// The vintage output stage (design/analog-stage.md), a switch per synth that
// the board applies at once and nothing sends as MIDI. Off is the default,
// not the original's sound, so its row says Default (board: true). A firmware
// before it reports fewer parameters: the row stays hidden.
const sgn = x => (x > 0 ? '+' : '') + x;
// The board's status LED while the synth runs (synthdef.h: six parameters,
// the effect, red, green, blue as one control, the idle time, the
// brightness). screen: what the persona's own colour looks like, for the
// picker and the LED on this page, which follows all but brightness and off.
// None of it changes an error's red.
const LED_PARAMS = (i, blink, screen, { hint } = {}) => [
  { h: 'LED', i },
  { i, label: 'Without MIDI', options: ['Breathe', 'Blink', 'Off'], start: blink, board: true, live: true, hint },
  { i: i + 1, label: 'Colour', color: screen, blink, board: true, live: true,
    hint: 'The LED on the board and the one in the Display card. It flashes with every MIDI message while it breathes or blinks. Dark colours make it dimmer. The one in the Display card has its own brightness and off: click it.' },
  { i: i + 4, label: 'Back to idle after', min: 1, max: 10, start: 3, fmt: v => v + ' s', board: true, live: true,
    hint: 'Seconds after the last MIDI message until the LED breathes or blinks again.' },
  { i: i + 5, label: 'Brightness', min: 1, max: 10, start: 10, fmt: v => v * 10 + ' %', board: true, live: true },
];
const MT_PARAMS = [
  { h: 'System' },
  // 64 = 440 Hz, how the reset leaves it (the ROM writes 74, but a bug never applies it; Munt)
  { i: 0, label: 'Master tune', min: 0, max: 127, start: 64, fmt: v => (440 * 2 ** ((v - 64) / 1536)).toFixed(1) + ' Hz' },
  { i: 4, label: 'Master volume', min: 0, max: 100, start: 100 },
  { h: 'Reverb' },
  { i: 1, label: 'Reverb mode', options: ['Room', 'Hall', 'Plate', 'Tap delay'], start: 0 },
  { i: 2, label: 'Reverb time', min: 0, max: 7, start: 5, fmt: v => String(v + 1) },
  { i: 3, label: 'Reverb level', min: 0, max: 7, start: 3 },
  { h: 'Output', i: 5 },
  { i: 5, label: 'Vintage output stage', options: ['Off', 'On'], start: 0, board: true,
    hint: 'The frequency response of the original\'s DAC and analog output. Presence lift: +4 to +5 dB around 12 kHz, then a steep roll-off. Clearly audible. Analog output and USB audio alike.' },
];
const GS_PARAMS = [
  { h: 'System' },
  { i: 0, label: 'Master tune', min: 0, max: 127, start: 64, fmt: v => sgn(v - 64) + ' cent', gs2k: false },
  { i: 1, label: 'Master volume', min: 0, max: 127, start: 127 },
  { i: 2, label: 'Transpose', min: 0x28, max: 0x58, start: 0x40, fmt: v => sgn(v - 64) + ' st', gs2k: false },
  { i: 3, label: 'Master pan', min: 1, max: 127, start: 64, fmt: v => v === 64 ? 'centre' : (v < 64 ? 'L' + (64 - v) : 'R' + (v - 64)), gs2k: false },
  { h: 'Reverb' },
  { i: 4, label: 'Reverb type', options: ['Room 1', 'Room 2', 'Room 3', 'Hall 1', 'Hall 2', 'Plate', 'Delay', 'Panning delay'], start: 4 },
  { i: 5, label: 'Character', min: 0, max: 7, start: 4 },
  { i: 6, label: 'Pre-LPF', min: 0, max: 7, start: 0 },
  { i: 7, label: 'Level', min: 0, max: 127, start: 64 },
  { i: 8, label: 'Time', min: 0, max: 127, start: 64 },
  { i: 9, label: 'Delay feedback', min: 0, max: 127, start: 0 },
  { i: 18, label: 'Send, all parts', min: 0, max: 127, start: 40 },
  { h: 'Chorus' },
  { i: 10, label: 'Chorus type', options: ['Chorus 1', 'Chorus 2', 'Chorus 3', 'Chorus 4', 'Feedback chorus', 'Flanger', 'Short delay', 'Short delay (FB)'], start: 2 },
  { i: 11, label: 'Pre-LPF', min: 0, max: 7, start: 0 },
  { i: 12, label: 'Level', min: 0, max: 127, start: 64 },
  { i: 13, label: 'Feedback', min: 0, max: 127, start: 8 },
  { i: 14, label: 'Delay', min: 0, max: 127, start: 80 },
  { i: 15, label: 'Rate', min: 0, max: 127, start: 3 },
  { i: 16, label: 'Depth', min: 0, max: 127, start: 19 },
  { i: 17, label: 'Send to reverb', min: 0, max: 127, start: 0 },
  { i: 19, label: 'Send, all parts', min: 0, max: 127, start: 0 },
];
const SC55_PARAMS = [...GS_PARAMS,
  { h: 'Output', i: 20 },
  { i: 20, label: 'Vintage output stage', options: ['Off', 'On'], start: 0, board: true,
    hint: 'The frequency response of the original\'s DAC and analog output. Gentle droop: −1 dB at 8 kHz, −2 dB at 12 kHz. Subtle. Analog output and USB audio alike.' },
];
const GS2K_REVERB = {
  4: { start: -1, defText: 'Hall' },   // in the list as -1: none of the GS types, picking it is "original"
  5: { start: 0 },
  6: { start: 8, top: 8 },             // the slider goes to 8, which only "original" gives
};
// The FB01 (synthdef.c fb_par). What the setup or the voice brings along has
// no fixed original: start -1. The board sets it back itself.
const fbCent = v => sgn(+((v - 64) / 64 * 100).toFixed(1)) + ' cent';
const FB_INST = (h, i, fromSetup, hint) => [
  { h, i },
  { i, label: 'MIDI channel', min: 0, max: 15, start: fromSetup ? -1 : 0, defText: fromSetup && 'from the setup', fmt: v => String(v + 1), hint },
  { i: i + 1, label: 'Voice bank', min: 0, max: 6, start: 2, fmt: v => String(v + 1) },
  { i: i + 2, label: 'Voice', min: 0, max: 47, start: fromSetup ? -1 : 0, defText: fromSetup && 'from the setup', fmt: v => String(v + 1) },
  { i: i + 3, label: 'Octave', min: 0, max: 4, start: 2, fmt: v => sgn(v - 2) },
  { i: i + 4, label: 'Detune', min: 0, max: 127, start: fromSetup ? -1 : 64, defText: fromSetup && 'from the setup', fmt: fbCent },
  { i: i + 5, label: 'Level', min: 0, max: 127, start: 127 },
  { i: i + 6, label: 'Pan', options: ['Left', 'Centre', 'Right'], start: 1 },
];
const FB_PARAMS = [
  { h: 'System', i: 0 },
  { i: 0, label: 'Setup', options: ['Single: 8 notes', 'Mono 8: 8 channels, 1 note each', 'Dual: 2 voices layered, 4 notes', 'Split: 2 voices, split at C'], start: 0, defText: 'Single',
    hint: 'The FB-01\'s own configurations 17 to 20.' },
  { i: 1, label: 'Master tune', min: 0, max: 127, start: 64, fmt: fbCent },
  { i: 2, label: 'Master volume', min: 0, max: 127, start: 127 },
  ...FB_INST('Instrument 1', 3, false),
  { i: 10, label: 'Portamento', min: 0, max: 127, start: -1, defText: 'from the voice' },
  { i: 11, label: 'Pitch bend range', min: 0, max: 12, start: -1, defText: 'from the voice', fmt: v => v + ' st' },
  { i: 12, label: 'Playing mode', options: ['Poly', 'Mono'], start: -1, defText: 'from the voice' },
  ...FB_INST('Instrument 2', 13, true, 'Plays in every setup but Single.'),
];
// The MU50 (synthdef.c mu_par): XG parameter changes; "original" is what XG
// System On leaves, and the board sends it itself.
const MU_PARAMS = [
  { h: 'System' },
  { i: 9, label: 'Mode', options: ['XG', 'TG300B', 'C/M', 'DOC', 'PERFORM'], start: 0,
    hint: 'The MU50\'s sound module mode, set at the start and at once when you change it. XG and TG300B (its GS mode) by message, C/M (MT-32 sounds), DOC (Disk Orchestra) and PERFORM (performances) by its MODE and VALUE keys, which the board presses itself. The music can switch it again (GS Reset, XG System On; not out of C/M).' },
  { i: 0, label: 'Master tune', min: 0, max: 127, start: 64, fmt: v => sgn(v - 64) + ' cent' },
  { i: 1, label: 'Master volume', min: 0, max: 127, start: 127 },
  { i: 2, label: 'Transpose', min: 0x28, max: 0x58, start: 0x40, fmt: v => sgn(v - 64) + ' st' },
  { h: 'Reverb' },
  { i: 3, label: 'Reverb type', options: ['Off', 'Hall 1', 'Hall 2', 'Room 1', 'Room 2', 'Room 3', 'Stage 1', 'Stage 2', 'Plate'], start: 1 },
  { i: 4, label: 'Return', min: 0, max: 127, start: 64 },
  { i: 7, label: 'Send, all parts', min: 0, max: 127, start: 40 },
  { h: 'Chorus' },
  { i: 5, label: 'Chorus type', options: ['Off', 'Chorus 1', 'Chorus 2', 'Chorus 3', 'Celeste 1', 'Celeste 2', 'Celeste 3', 'Flanger 1', 'Flanger 2'], start: 1 },
  { i: 6, label: 'Return', min: 0, max: 127, start: 64 },
  { i: 8, label: 'Send, all parts', min: 0, max: 127, start: 0 },
];
// this fork: the AWE32 (synthdef.c, awe_ctl_param). The bank switch restarts
// the driver with the other table; the rest the board sets at once.
const AW_PARAMS = [
  { h: 'System' },
  { i: 0, label: 'Bank', options: ['GS (SYNTHGS.SBK)', 'GM (SYNTHGM.SBK)'], start: 0,
    hint: 'Which of the two banks of the Creative driver the AWE32 plays. Switching restarts the driver: the notes that sound stop.' },
  { i: 1, label: 'Master volume', min: 0, max: 127, start: 127 },
  { h: 'Reverb' },
  { i: 2, label: 'Reverb type', options: ['Room 1', 'Room 2', 'Room 3', 'Hall 1', 'Hall 2', 'Plate', 'Delay', 'Panning delay'], start: 4 },
  { i: 6, label: 'Send, all parts', min: 0, max: 127, start: 40 },
  { h: 'Chorus' },
  { i: 3, label: 'Chorus type', options: ['Chorus 1', 'Chorus 2', 'Chorus 3', 'Chorus 4', 'Feedback chorus', 'Flanger', 'Short delay', 'Short delay (FB)'], start: 2 },
  { i: 7, label: 'Send, all parts', min: 0, max: 127, start: 0 },
  { h: 'Equalizer' },
  { i: 4, label: 'Bass', min: 0, max: 11, start: 5 },
  { i: 5, label: 'Treble', min: 0, max: 11, start: 9 },
];
// firmware persona kinds (persona_select.h PSEL_KIND_*)
const SYNTHS = [
  { kind: 1, id: 'mt32',    label: 'MT-32',      params: [...MT_PARAMS, ...LED_PARAMS(6, 0, '#0000ff')] },
  { kind: 2, id: 'cm32l',   label: 'CM-32L',     params: [...MT_PARAMS, ...LED_PARAMS(6, 0, '#00ffff')] },
  // this fork: the MU50 in the SC-55 mk1's place
  { kind: 9, id: 'mu50',    label: 'MU50',       params: [...MU_PARAMS, ...LED_PARAMS(10, 0, '#00ff00')] },
  { kind: 10, id: 'awe32',  label: 'AWE32',      params: [...AW_PARAMS, ...LED_PARAMS(8, 0, '#ffc700')] },
  { kind: 3, id: 'sc55mk2', label: 'SC-55 mk2',  params: [...SC55_PARAMS, ...LED_PARAMS(21, 0, '#be00ff')] },
  // the GS2K's reverb resets to a hall of its own that no GS reverb type gives
  // (synth_ctl.c rv_preset(8), gs2k_meg_tables.h meg_pre: hall family,
  // character 0, pre-LPF 8, one past the GS range, time 64): shown as its values
  { kind: 4, id: 'gs2k',    label: 'GS2K',       params: [...GS_PARAMS.filter(p => p.gs2k !== false)
      .map(p => GS2K_REVERB[p.i] ? { ...p, ...GS2K_REVERB[p.i] } : p), ...LED_PARAMS(20, 0, '#ff9c00')] },
  // the switches' start values: nothing sent, no restart; used the next time the persona starts
  { kind: 5, id: 'BB_BTS',  label: 'BeepBlaster', startOnly: true,
    params: [{ h: 'Start' },
             { i: 0, label: 'Starts in', options: ['BTS mode', 'Beep mode'], start: 0 },
             ...LED_PARAMS(1, 1, '#ffff00')] },
  { kind: 8, id: 'FB01',    label: 'FB-01',      params: [...FB_PARAMS, ...LED_PARAMS(20, 1, '#721510')] },
  { kind: 7, id: 'OPL3',    label: 'OPL3',       startOnly: true,
    params: [{ h: 'Start' },
             { i: 0, label: 'Starts with', options: ['SB16 Windows Instruments', 'DMXOPL', 'Own set 1', 'Own set 2', 'Own set 3', 'Own set 4'], start: 0, defText: 'SB16', banks: true },
             { h: 'Output', i: 1 },
             // the SB16's output filter (hdl/opl3/rl_opl3_lpf.sv): live, the board switches it at once
             { i: 1, label: 'SB16 output filter', options: ['Off', 'On'], start: 1, live: true },
             ...LED_PARAMS(2, 1, '#2668ff', { hint: 'Blinking, it shows the instrument set it plays: once for SB16, twice for DMXOPL, three to six times for own sets 1 to 4.' })] },
];
// the other modes have a colour of their own. Every persona colour here is
// what the board's LED shows: its palette (status.c) through the LED's
// calibration (status.c led_mix, white = 36, 16, 8), as a screen colour
const LED_BEEP = '#ff6ef2', LED_BANK = '#4c00ff';
const ledFirst = s => s.params.find(p => p.color).i - 1;          // the LED's first parameter
const hex7 = (r, g, b) => '#' + [r, g, b].map(x => (x << 1 | x >> 6).toString(16).padStart(2, '0')).join('');
const rgb7 = hex => [1, 3, 5].map(k => parseInt(hex.slice(k, k + 2), 16) >> 1);
let synthSupported = false;
let synthTab = SYNTHS[0];
let synthVals = null;               // [{ set, value }] of synthTab, from the board
let synthUnsaved = false;           // the board's RAM differs from its flash
const synthCache = {};              // kind -> [{ set, value }], every 09 reply

function showSynthSection() {
  $('synth').classList.toggle('hidden', !synthSupported || !personaSupported || !!picoboot);
}

// in the persona buttons' order, with their names, so both rows look alike
SYNTHS.sort((a, b) => orderOf(a.id) - orderOf(b.id));
for (const s of SYNTHS) s.label = SWITCH_PERSONAS.find(p => p.id === s.id)?.label ?? s.label;
synthTab = SYNTHS[0];
for (const s of SYNTHS) {
  const b = document.createElement('button');
  b.textContent = s.label;
  b.addEventListener('click', () => { synthTab = s; synthVals = null; setStatus('synth-status', ''); renderSynth(); querySynth(); });
  $('synth-tabs').append(b);
}

async function synthSend(msg) {
  const out = await midiOut('synth-status');
  if (!out) {
    setStatus('synth-status', tr('No "{name}" MIDI device found. The board must be in normal (MIDI) mode.', { name: MIDI_NAME }), 'err');
    return null;
  }
  out.send(msg);
  return out;
}
// The original values as plain MIDI to the running synth, so "Default"
// sounds at once: what a reset leaves, as the board would set it (the
// MT-32 system area, GS DT1, CC 91 / 93 on all channels). A GS reverb or
// chorus parameter takes its block: the macro (the user's or the reset
// one), then the user's other values. vals: the synth's values after the
// change; only: a parameter index, or -1 for all. The GS2K's reverb resets
// to a hall no GS message gives: not sent, the board sets it itself
// (synthdef.c gs2k_hall).
function dt1(model, a, data) {
  const sum = a.concat(data).reduce((x, y) => x + y, 0);
  return [0xF0, 0x41, 0x10, model, 0x12, ...a, ...data, (128 - (sum & 127)) & 127, 0xF7];
}
function synthOriginalMsgs(s, vals, only) {
  const out = [], pv = i => (vals[i]?.set ? vals[i].value : null);
  const def = i => s.params.find(p => p.i === i)?.start;
  if (s.kind >= 8 && s.kind <= 10) return out;   // the FB01, the MU50 and the AWE32: the board does it
  if (s.kind === 1 || s.kind === 2) {
    const addr = [0x00, 0x01, 0x02, 0x03, 0x16];
    for (let i = 0; i < 5; i++)
      if (only < 0 || only === i) out.push(dt1(0x16, [0x10, 0x00, addr[i]], [pv(i) ?? def(i)]));
    return out;
  }
  const gs2k = s.kind === 4;
  const blkOf = i => (i >= 4 && i <= 9 ? 4 : i >= 10 && i <= 17 ? 10 : -1);
  const ob = only < 0 ? -1 : blkOf(only);
  const pick = [];
  for (let i = 0; i < 20; i++) {
    const b = blkOf(i);
    if (gs2k && [0, 2, 3].includes(i)) continue;
    if (b < 0) { if (only < 0 || only === i) pick[i] = pv(i) ?? def(i); }
    else if (only < 0 || b === ob) {
      if (gs2k && b === 4 && pv(4) === null) continue;   // the board does it
      pick[i] = i === b ? (pv(i) ?? def(i)) : pv(i);
    }
  }
  if (pick[0] != null) { const r = 1024 + (pick[0] - 64) * 10; out.push(dt1(0x42, [0x40, 0x00, 0x00], [r >> 12 & 15, r >> 8 & 15, r >> 4 & 15, r & 15])); }
  for (let i = 1; i <= 3; i++) if (pick[i] != null) out.push(dt1(0x42, [0x40, 0x00, 3 + i], [pick[i]]));
  for (let i = 4; i <= 17; i++) if (pick[i] != null) out.push(dt1(0x42, [0x40, 0x01, (i < 10 ? 0x30 + i - 4 : 0x38 + i - 10)], [pick[i]]));
  for (const i of [18, 19]) if (pick[i] != null)
    for (let c = 0; c < 16; c++) out.push([0xB0 | c, i === 18 ? 91 : 93, pick[i]]);
  return out;
}
const synthIsRunning = s => !s.startOnly && personaKnown && persona.state === PSTATE_RUNNING &&
  buttonId(persona.id).toLowerCase() === s.id.toLowerCase();
async function sendOriginals(s, vals, only) {
  if (!synthIsRunning(s)) return;
  for (const m of synthOriginalMsgs(s, vals, only)) await synthSend(m);
}

async function querySynth() { try { await synthSend(SYNTH_QUERY(synthTab.kind)); } catch (e) { /* no MIDI */ } }

// The parameter tables are English, and so is the CSV file; the page shows
// them through tr().
function renderSynth() {
  for (const b of $('synth-tabs').children) b.classList.toggle('active', b.textContent === synthTab.label);
  const box = $('synth-params');
  box.textContent = '';
  $('btn-synth-restore').disabled = !synthVals;
  $('btn-synth-export').disabled = !synthSupported;
  $('btn-synth-import').disabled = !synthSupported;
  $('btn-synth-save').disabled = !synthUnsaved;
  setText($('btn-synth-save'), synthUnsaved ? tr('Save (unsaved changes)') : tr('Save'));
  for (const p of synthTab.params) {
    if (synthVals && p.i >= synthVals.length) continue;   // not in this firmware
    if (p.h) { const h = document.createElement('h3'); h.textContent = tr(p.h); box.append(h); continue; }
    const cur = synthVals?.[p.i];
    const set = !!cur?.set;
    const lab = document.createElement('label'); lab.textContent = tr(p.label);
    let ctl;
    if (p.color) {
      ctl = document.createElement('input'); ctl.type = 'color';
    } else if (p.options) {
      ctl = document.createElement('select');
      if (p.start < 0) ctl.append(new Option(dec(tr(p.defText)), p.start));
      p.options.forEach((o, k) => {
        if (p.banks && !bankThere(k) && !(set && cur.value === k)) return;
        ctl.append(new Option(p.banks ? bankLabel(k) : tr(o), k));
      });
    } else {
      ctl = document.createElement('input'); ctl.type = 'range'; ctl.min = p.min; ctl.max = p.top ?? p.max; ctl.step = 1;
    }
    ctl.value = p.color ? (set ? hex7(...[0, 1, 2].map(k => synthVals[p.i + k].value)) : p.color) : set ? cur.value : p.start;
    ctl.disabled = !synthVals;
    // The value next to a slider (a select shows its own), and the button that
    // sets it back; with nothing set it only says so.
    const val = document.createElement('span');
    const text = v => p.options || p.color ? '' : (p.fmt ? dec(tr(p.fmt(+v))) : String(v));
    const defv = p.color ? '' : p.defText ? dec(tr(p.defText)) : p.options ? tr(p.options[p.start]) : text(p.start);
    const rst = document.createElement('button');
    const show = on => {
      val.className = on ? 'val set' : 'val';
      val.textContent = on ? text(ctl.value) : (p.options ? '' : defv);
      rst.disabled = !on;
      rst.textContent = on ? (p.color ? tr('Default') : tr('Default ({v})', { v: defv })) : p.board ? tr('Default') : tr('Original');
      rst.title = on && !p.color ? tr('Back to the original value, {v}, live', { v: defv }) : '';
    };
    show(set);
    // Set to the original value by hand: original again, as with the button.
    // Not for an effect's parameters while its type is the user's, except a
    // value only "original" gives.
    const atOriginal = () => {
      if (p.color) return ctl.value === p.color;
      if (+ctl.value !== p.start) return false;
      if (p.top) return true;
      if (!['sc55mk1', 'sc55mk2', 'gs2k'].includes(synthTab.id)) return true;
      const type = p.i > 4 && p.i <= 9 ? 4 : p.i > 10 && p.i <= 17 ? 10 : -1;
      return type < 0 || !synthVals[type]?.set;
    };
    const unsaved = () => {
      synthUnsaved = true;
      $('btn-synth-save').disabled = false; setText($('btn-synth-save'), tr('Save (unsaved changes)'));
    };
    const back = async () => {           // to original
      if (p.color) { colorWant = null; await colorBusy; }   // a colour on its way goes first
      for (let k = 0; k < (p.color ? 3 : 1); k++) synthVals[p.i + k] = { set: 0, value: 0 };
      drawLed();
      ctl.value = p.color ?? p.start;
      show(false);
      unsaved();
      try {
        for (let k = 0; k < (p.color ? 3 : 1); k++) await synthSend(SYNTH_SYX(synthTab.kind, p.i + k, 0, 0));
        await sendOriginals(synthTab, synthVals, p.i);
        setStatus('synth-status', '');
      } catch (e) { setStatus('synth-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err'); }
    };
    // One colour on its way at a time, and always the newest after it: three
    // messages per colour (the board shows it with the blue), so two sends
    // running at once mixed their parts, and a pick dropped by a time limit
    // stayed on the board until the picker closed.
    let colorWant = null, colorBusy = null;
    const sendColor = () => {
      colorWant = rgb7(ctl.value);
      colorWant.forEach((v, k) => { synthVals[p.i + k] = { set: 1, value: v }; });
      drawLed();                         // the board, its LED off, reports no colour
      colorBusy ??= (async () => {
        try {
          while (colorWant) {
            const c = colorWant; colorWant = null;
            for (let k = 0; k < 3; k++) await synthSend(SYNTH_SYX(synthTab.kind, p.i + k, 1, c[k]));
          }
        } finally { colorBusy = null; colorWant = null; }
      })();
      return colorBusy;
    };
    ctl.addEventListener('input', () => {
      show(!atOriginal());
      if (!p.color) return;                                     // live while picking
      unsaved();
      sendColor().catch(() => {});
    });
    ctl.addEventListener('change', async () => {
      if (atOriginal()) { back(); return; }
      if (p.color) {
        show(true); unsaved();
        try { await sendColor(); } catch (e) { setStatus('synth-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err'); }
        return;
      }
      synthVals[p.i] = { set: 1, value: +ctl.value };
      if (synthTab.startOnly && !p.live)
        setStatus('synth-status', tr('{name}: applies the next time it starts (power-up, or switched to from another persona).', { name: synthTab.label }), 'ok');
      show(true);
      unsaved();
      try { await synthSend(SYNTH_SYX(synthTab.kind, p.i, 1, +ctl.value)); } catch (e) { setStatus('synth-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err'); }
    });
    rst.addEventListener('click', back);
    const row = document.createElement('div'); row.className = p.options || p.color ? 'prow sel' : 'prow';
    ctl.id = `synth-ctl-${p.i}`; lab.htmlFor = ctl.id;
    row.append(lab, ctl, val, rst);
    box.append(row);
    if (p.hint) { const t = document.createElement('span'); t.className = 'tag hint'; t.textContent = tr(p.hint); box.append(t); }
  }
  if (synthTab.id === 'FB01') renderBattery(box);
}

// The FB-01's battery (fb01_bat.h): the board keeps its RAM in flash. SysEx
// 13 <op>: 0 ask, 1 save now, 2 take it out; the board answers 13 <op>
// <result> <stored>, result 0 done, 2 failed, 3 the FB-01 does not run.
const BAT_SYX = op => [0xF0, 0x7D, 0x52, 0x4C, 0x13, op, 0xF7];
let batStored = null, batMsg = '';
function renderBattery(box) {
  const h = document.createElement('h3'); h.textContent = tr('Battery'); box.append(h);
  const t = document.createElement('span'); t.className = 'tag hint';
  t.textContent = tr('The board keeps the FB-01\'s memory (its setups, voices and settings) like the original\'s battery: it stores it when you switch to another persona, and 10 seconds after SysEx went to the FB-01 once no MIDI comes. The next start begins with it. Not while the PC takes the board\'s USB audio: the flash write would interrupt it (Windows then crackles until playback restarts). Then use \u201cStore now\u201d once the music has stopped.');
  box.append(t);
  const row = document.createElement('div'); row.className = 'prow';
  const st = document.createElement('span'); st.id = 'bat-state';
  st.textContent = batStored === null ? '' : (batStored ? tr('A memory is stored.') : tr('Nothing stored: it starts as with a dead battery.')) + (batMsg ? ' ' + batMsg : '');
  const save = document.createElement('button'); save.textContent = tr('Store now');
  const out = document.createElement('button'); out.textContent = tr('Remove battery');
  save.addEventListener('click', () => synthSend(BAT_SYX(1)).catch(() => {}));
  out.addEventListener('click', () => {
    if (!confirm(tr('Forget the FB-01\'s stored memory? Its next start is as after a dead battery.'))) return;
    synthSend(BAT_SYX(2)).catch(() => {});
  });
  row.append(st, save, out); box.append(row);
  if (batStored === null) midiOut('synth-status').then(o => o?.send(BAT_SYX(0))).catch(() => {});
}

$('btn-synth-restore').addEventListener('click', async () => {
  try {
    await synthSend(SYNTH_RESTORE(synthTab.kind));
    synthVals = synthVals.map(() => ({ set: 0, value: 0 }));
    await sendOriginals(synthTab, synthVals, -1);
    synthUnsaved = true;
    renderSynth();
    setStatus('synth-status', tr('{name}: every parameter original. Save keeps it.', { name: synthTab.label }), 'ok');
  } catch (e) { setStatus('synth-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err'); }
});
// ---- presets as CSV: export what the board holds now (RAM), import into its
// RAM (Save keeps it). One row per parameter of every synth:
//   synth,index,parameter,value,meaning
// value is a number or "original"; import reads synth, index and value.
async function synthReadAll() {
  for (const s of SYNTHS) delete synthCache[s.kind];
  for (const s of SYNTHS) await synthSend(SYNTH_QUERY(s.kind));
  for (let t = 0; t < 40 && SYNTHS.some(s => !synthCache[s.kind]); t++)
    await new Promise(r => setTimeout(r, 50));
  if (SYNTHS.some(s => !synthCache[s.kind])) throw new Error('the board did not answer for every synth');
}
const csvCell = x => /[",\n]/.test(x) ? '"' + x.replace(/"/g, '""') + '"' : x;
// the parameters as the board has them: a colour is three
const csvParams = s => s.params.filter(p => !p.h).flatMap(p => p.color
  ? ['LED red', 'LED green', 'LED blue'].map((label, k) => ({ i: p.i + k, label, min: 0, max: 127 })) : [p]);
function synthMeaning(p, v) {
  if (p.options) return p.options[v] ?? '';
  return p.fmt ? p.fmt(v) : String(v);
}

$('btn-synth-export').addEventListener('click', async () => {
  try {
    await synthReadAll();
    const rows = ['synth,index,parameter,value,meaning'];
    for (const s of SYNTHS)
      for (const p of csvParams(s)) {
        const c = synthCache[s.kind][p.i];
        rows.push([s.id, p.i, p.label, c?.set ? c.value : 'original', c?.set ? synthMeaning(p, c.value) : ''].map(x => csvCell(String(x))).join(','));
      }
    const blob = new Blob([rows.join('\r\n') + '\r\n'], { type: 'text/csv' });
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = 'rollin-llama-synth-defaults.csv';
    document.body.append(a); a.click(); a.remove();
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    setStatus('synth-status', synthUnsaved
      ? tr('Exported the values the board holds now (including unsaved changes).')
      : tr('Exported the values the board holds now.'), 'ok');
  } catch (e) { setStatus('synth-status', tr('Export failed: {e}', { e: errText(e) }), 'err'); }
});

function parseCsv(text) {
  const rows = [];
  for (const line of text.split(/\r?\n/)) {
    if (!line.trim()) continue;
    const cells = []; let cur = '', q = false;
    for (let i = 0; i < line.length; i++) {
      const ch = line[i];
      if (q) { if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++; } else if (ch === '"') q = false; else cur += ch; }
      else if (ch === '"') q = true;
      else if (ch === ',' || ch === ';') { cells.push(cur); cur = ''; }
      else cur += ch;
    }
    cells.push(cur);
    rows.push(cells.map(c => c.trim()));
  }
  return rows;
}

$('btn-synth-import').addEventListener('click', () => $('synth-file').click());
$('synth-file').addEventListener('change', async e => {
  const f = e.target.files[0];
  e.target.value = '';
  if (!f) return;
  try {
    const rows = parseCsv(await f.text());
    const want = {};                 // kind -> [value | -1]
    let n = 0;
    for (const r of rows) {
      const s = SYNTHS.find(x => x.id.toLowerCase() === (r[0] || '').toLowerCase());
      if (!s) continue;              // the header, or a synth this flasher does not know
      const p = csvParams(s).find(x => x.i === Number(r[1]));
      if (!p) throw new Error(`${r[0]}: unknown parameter index ${r[1]}`);
      const raw = (r[3] || '').toLowerCase();
      let v = -1;
      if (raw !== 'original' && raw !== '') {
        v = Number(raw);
        const lo = p.options ? 0 : p.min, hi = p.options ? p.options.length - 1 : p.max;
        if (!Number.isInteger(v) || v < lo || v > hi) throw new Error(`${s.label} ${p.label}: ${r[3]} is outside ${lo}..${hi}`);
      }
      (want[s.kind] ??= [])[p.i] = v;
      n++;
    }
    if (!n) throw new Error('no synth rows found');
    // which of the synths in the file to take: all ticked to start with
    const found = SYNTHS.filter(s => want[s.kind]);
    const html = `<p>${tr('Which synths should take the values from <b>{file}</b>?', { file: escHtml(f.name) })}</p>` +
      '<ul class="found synth-pick">' + found.map(s =>
        `<li><label><input type="checkbox" data-synth-kind="${s.kind}" checked> ${escHtml(s.label)} ` +
        `<span class="dim">${(c => c === 1 ? tr('1 value') : tr('{n} values', { n: c }))(want[s.kind].filter(v => v !== undefined).length)}</span></label></li>`).join('') +
      '</ul>' + `<p class="dim">${tr('The others keep what the board holds now.')}</p>`;
    if (!await confirmDialog(tr('Import CSV'), html, tr('Import'))) {
      setStatus('synth-status', tr('Import cancelled: nothing changed.'));
      return;
    }
    const chosen = new Set([...$('confirm-msg').querySelectorAll('input[data-synth-kind]:checked')].map(x => +x.dataset.synthKind));
    for (const k of Object.keys(want)) if (!chosen.has(+k)) delete want[k];
    n = 0;
    for (const k of Object.keys(want)) n += want[k].filter(v => v !== undefined).length;
    if (!n) { setStatus('synth-status', tr('Import cancelled: nothing changed.')); return; }
    await synthReadAll();
    // per synth: only what changes; a value going back to original on the
    // running synth needs its restart, so then: all back (one restart) and
    // every set value again
    for (const s of SYNTHS) {
      const w = want[s.kind];
      if (!w) continue;
      const cur = synthCache[s.kind];
      const led = ledFirst(s);           // the LED needs none of that
      const unset = w.some((v, i) => v === -1 && cur[i]?.set && i < led);
      if (unset) {
        await synthSend(SYNTH_RESTORE(s.kind));
        await sendOriginals(s, cur.map(() => ({ set: 0, value: 0 })), -1);
        for (let i = 0; i < cur.length; i++) {
          const v = w[i] !== undefined ? w[i] : (cur[i].set ? cur[i].value : -1);
          if (v >= 0) await synthSend(SYNTH_SYX(s.kind, i, 1, v));
        }
      } else {
        for (let i = 0; i < w.length; i++)
          if (w[i] !== undefined && w[i] >= 0 && !(cur[i]?.set && cur[i].value === w[i]))
            await synthSend(SYNTH_SYX(s.kind, i, 1, w[i]));
          else if (w[i] === -1 && cur[i]?.set) await synthSend(SYNTH_SYX(s.kind, i, 0, 0));
      }
    }
    await synthReadAll();
    synthVals = synthCache[synthTab.kind].map(x => ({ ...x }));
    renderSynth();
    setStatus('synth-status', tr('Imported {n} values from {file}. Press Save to keep them on the board.', { n, file: f.name }), 'ok');
  } catch (e) { setStatus('synth-status', tr('Import failed: {e}', { e: errText(e) }), 'err'); }
});

$('btn-synth-save').addEventListener('click', async () => {
  try {
    await synthSend(SYNTH_SAVE);
    setStatus('synth-status', tr('Saved on the board.'), 'ok');
    setTimeout(querySynth, 200);       // the reply confirms: nothing unsaved
  } catch (e) { setStatus('synth-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err'); }
});
renderSynth();
onLanguage(renderSynth);

// ---- volume (live, MIDI mode) ----------------------------------------------
// 128 steps of 0.5 dB, 127 = 0 dB, 0 = mute; the board persists the last
// value itself (idle auto-save), so nothing is written from here. The
// current level is read back with the query SysEx: on load when MIDI access
// was granted earlier (no prompt then), after the first Set otherwise, and
// again whenever the board (re)appears as a MIDI device. Until a reply
// arrives the readout says so instead of guessing.
function volumeLabel(v) {
  return v === 0 ? tr('0 · mute') : dec(`${v} · ${(-0.5 * (VOLUME_MAX - v)).toFixed(1)} dB`);
}
let volumeKnown = false;
function showVolume() {
  const v = +$('vol-slider').value;
  setText($('vol-value'), volumeKnown ? volumeLabel(v) : tr('{v} (not read)', { v: volumeLabel(v) }));
}
$('vol-slider').addEventListener('input', showVolume);
showVolume();

let queryTimer = null;
let readingDone = () => {};
function onMidiMessage(e) {
  const d = e.data;
  if (feedLed(d)) return;
  if (lcd.feed(d) || lcd.feedParts(d)) { onLcd(); return; }
  if (d.length === 7 && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 &&
      d[3] === 0x4C && d[4] === 0x04 && d[6] === 0xF7) {
    clearTimeout(queryTimer);
    readingDone();
    volumeKnown = true;
    $('vol-slider').value = Math.min(d[5], VOLUME_MAX);
    showVolume();
    setStatus('volume-status', '');
  }
  if (d.length >= 7 && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 &&
      d[3] === 0x4C && d[4] === 0x07 && d[d.length - 1] === 0xF7) {
    clearTimeout(personaTimer);
    if (!personaKnown) {               // first report of this connection: which sets the OPL3 has
      banks = [];
      midiOut('persona-status').then(out => { for (let n = 1; n < BANK_IDS.length; n++) out?.send(BANK_QUERY(n)); }).catch(() => {});
    }
    personaKnown = true;
    persona = { state: d[5], id: String.fromCharCode(...d.slice(6, -1)) };
    showPersona();
    personaSupported = true;
    showPersonaSection();
    // the synth defaults: the running synth's tab, read from the board
    const s = SYNTHS.find(x => x.id.toLowerCase() === buttonId(persona.id).toLowerCase());
    if (!synthSupported || (s && s !== synthTab && persona.state === PSTATE_RUNNING)) {
      if (s) { synthTab = s; synthVals = null; renderSynth(); }
      querySynth();
    }
  }
  if ((d.length === 90 || d.length === 93) && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 && d[3] === 0x4C && d[4] === 0x14 && d[d.length - 1] === 0xF7)
    onDiag(d);
  if (d.length === 9 && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 &&
      d[3] === 0x4C && d[4] === 0x13 && d[8] === 0xF7) {
    batStored = !!d[7];
    batMsg = d[5] === 0 ? '' : d[6] === 3 ? tr('The FB-01 does not run.') : d[6] ? tr('That failed.') : d[5] === 1 ? tr('Stored.') : tr('Removed.');
    if (synthTab.id === 'FB01') renderSynth();
  }
  if (d.length >= 8 && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 &&
      d[3] === 0x4C && d[4] === 0x0E && d[d.length - 1] === 0xF7) {
    banks[d[5]] = { there: !!d[6], name: String.fromCharCode(...d.slice(7, -1)) };
    if (d[5] === BANK_IDS.length - 1) { showPersona(); if (synthTab.id === 'OPL3') renderSynth(); }
  }
  if (d.length >= 8 && d[0] === 0xF0 && d[1] === 0x7D && d[2] === 0x52 &&
      d[3] === 0x4C && d[4] === 0x09 && d[d.length - 1] === 0xF7 && d.length === 9 + 2 * d[7]) {
    const s = SYNTHS.find(x => x.kind === d[5]);
    synthSupported = true;
    synthUnsaved = !!d[6];
    showSynthSection();
    const vals = [];
    for (let i = 0; i < d[7]; i++) vals[i] = { set: d[8 + 2 * i], value: d[9 + 2 * i] };
    synthCache[d[5]] = vals;
    if (s === synthTab) synthVals = vals.map(x => ({ ...x }));
    drawLed();
    renderSynth();
  }
}
// Ask the board for its level and persona; silent when it is not in
// MIDI mode. The
// query is repeated every QUERY_MS until a reply lands — a board that has
// just (re)appeared on USB may not be draining MIDI yet, and a single lost
// query must not paint an error that the next reply wipes a moment later.
// Only after QUERY_TRIES unanswered queries is the no-answer message shown.
const QUERY_MS = 500, QUERY_TRIES = 6;
async function queryLive() {
  try {
    const out = await midiOut('volume-status');
    const inp = midiIn();
    if (!out || !inp) return;
    inp.onmidimessage = onMidiMessage;
    volumeKnown = false; personaKnown = false;
    showPersona();
    clearTimeout(queryTimer);
    readingDone();
    readingDone = slowStatus('volume-status', tr('Reading the current level…'));
    let tries = 0;
    const tick = () => {
      if (volumeKnown) {
        // The persona reply leaves in the same pass as the volume reply,
        // so a firmware that knows the query has answered by now.
        if (!personaKnown) {
          personaSupported = false;
          showPersonaSection();
        }
        return;
      }
      if (tries++ >= QUERY_TRIES) {
        readingDone();
        setStatus('volume-status',
          tr('No answer from the board — its firmware may predate the volume control.'), 'err');
        setStatus('persona-status',
          tr('No answer from the board. Check that it is plugged in and in normal (MIDI) mode.'), 'err');
        return;
      }
      out.send(VOLUME_QUERY);
      if (!personaKnown) out.send(PERSONA_QUERY);   // older firmware: no reply, section stays hidden
      queryTimer = setTimeout(tick, QUERY_MS);
    };
    tick();
  } catch (e) {
    /* no MIDI access: nothing to show until the user presses Set */
  }
}
// On load: only if the permission was granted before (no prompt on a plain
// page view); then follow device arrivals, e.g. the board leaving BOOTSEL.
let watching = false;
function watchArrivals() {
  if (watching || !midiAccess) return;
  watching = true;
  midiAccess.addEventListener('statechange', e => {
    if (e.port.type === 'input' && e.port.state === 'connected' &&
        e.port.name && e.port.name.includes(MIDI_NAME))
      setTimeout(queryLive, 300);        // let the output port appear too
  });
}
navigator.permissions?.query({ name: 'midi', sysex: true }).then(async st => {
  if (st.state !== 'granted') return;
  await queryLive();
  watchArrivals();
}).catch(() => { /* no permissions API for midi: wait for the first Set */ });

$('btn-set-volume').addEventListener('click', async () => {
  const v = Math.min(Math.max(+$('vol-slider').value, 0), VOLUME_MAX);
  $('btn-set-volume').disabled = true;
  try {
    const out = await midiOut('volume-status');
    if (!out) {
      setStatus('volume-status',
        tr('No "{name}" MIDI device found. The board must be plugged in ' +
           'and in normal (MIDI) mode, not BOOTSEL.', { name: MIDI_NAME }), 'err');
      return;
    }
    const inp = midiIn();
    if (inp) inp.onmidimessage = onMidiMessage;
    out.send(VOLUME_SYX(v));
    // First MIDI access on this page: the persona section shows once the
    // board answers this.
    if (!personaKnown) out.send(PERSONA_QUERY);
    volumeKnown = true;                 // what we just sent is the level now
    showVolume();
    setStatus('volume-status',
      tr('Volume {v} sent — the board stores it after a few idle seconds.', { v: volumeLabel(v) }), 'ok');
    watchArrivals();                    // permission is granted from here on
  } catch (e) {
    setStatus('volume-status', tr('MIDI access failed: {e}', { e: errText(e) }), 'err');
  } finally {
    $('btn-set-volume').disabled = false;
  }
});

// ---- firmware flash (M4) ----------------------------------------------------
$('btn-flash-fw').addEventListener('click', () => {
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before flashing firmware.</p>'));
    return;
  }
  $('fw-file').click();
});
$('fw-file').addEventListener('change', async e => {
  const f = e.target.files[0];
  if (!f) return;
  e.target.value = '';
  if (linkBusy) {     // an operation started while the file picker was open
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before flashing firmware.</p>'));
    return;
  }
  const bar = $('fw-progress');
  try {
    const ranges = parseUf2(await f.arrayBuffer());
    const total = ranges.reduce((a, r) => a + r.data.length, 0);
    const hits = (lo, hi) => ranges.some(r => r.addr < hi && r.addr + r.data.length > lo);
    const wipesRoms = romExtents().some(([lo, hi]) => hits(FLASH_BASE + lo, FLASH_BASE + hi));
    const wipesSettings = hits(FLASH_BASE + SETTINGS_OFF, FLASH_BASE + SETTINGS_OFF + SECTOR);
    const file = escHtml(f.name);
    // A UF2 reaches the first 16 MB only (the bootloader's 3-byte
    // addresses); refuse anything else before a single sector is erased,
    // rather than fail half way through.
    if (ranges.some(r => r.addr < FLASH_BASE || r.addr + r.data.length > FLASH_BASE + UPPER_BASE)) {
      showError(tr('This file cannot be flashed'),
        tr('<p><b>{file}</b> writes outside the part of the flash a firmware ' +
           'file can reach. Nothing was written. Use a release file.</p>', { file }));
      setStatus('fw-status', tr('Refused — the file writes outside the firmware area.'), 'err');
      return;
    }
    // Board-revision gate: an image that needs a newer board than this one
    // is refused before anything is written. Firmware v1.1.0+ images need
    // the rev 1.1 (PSRAM) board; on a rev 1.0 board they would boot mute.
    // Integrity of the firmware in the file itself: a damaged download or a
    // mis-saved UF2 is refused here rather than flashed into an SOS.
    const fwImg = uf2Firmware(ranges);
    const fileCheck = fwImg ? await fwCheckAll(fwImg, (o, n) => uf2Bytes(ranges, o, n)) : { state: 'none' };
    if (fileCheck.state === 'corrupt') {
      showError(tr('This file is damaged'),
        tr('<p>The firmware inside <b>{file}</b> fails its integrity check ' +
           '(expected CRC-32 {want}, computed {got}).</p>' +
           '<p>Nothing was written. Download the release file again.</p>',
          { file, want: hex8(fileCheck.crc), got: hex8(fileCheck.got) }));
      setStatus('fw-status', tr('Refused — the file is damaged.'), 'err');
      return;
    }
    const needHw = uf2MinHw(ranges);
    if (needHw && boardRev.rev && boardRev.rev < needHw) {
      showError(tr('This image does not fit this board'),
        tr('<p><b>{file}</b> needs board revision {need} or newer. ' +
           'This board is revision {rev} ({desc}).</p>' +
           '<p>Nothing was written. Use a release made for your board revision.</p>',
          { file, need: revText(needHw), rev: revText(boardRev.rev), desc: tr(boardRev.desc) }));
      setStatus('fw-status', tr('Refused — image needs a newer board revision.'), 'err');
      return;
    }
    const versions =
      '<table class="vers">' +
      `<tr><td>${tr('Installed now')}</td><td class="mono">${escHtml(installedVersion ?? tr('none (blank or pre-release image)'))}</td></tr>` +
      `<tr><td>${tr('In this file')}</td><td class="mono">${escHtml(uf2VersionText(ranges) ?? tr('no version block'))}</td></tr>` +
      (fileCheck.state === 'ok' ? `<tr><td>${tr('File check')}</td><td class="mono">${tr('firmware verified (CRC-32 {crc})', { crc: hex8(fileCheck.crc) })}</td></tr>` : '') +
      (needHw ? `<tr><td>${tr('Needs board')}</td><td class="mono">${escHtml(revText(needHw))}` +
                tr(' — this board: {rev}', { rev: boardRev.rev ? revText(boardRev.rev) : tr('unknown') }) +
                '</td></tr>' : '') +
      '</table>';
    let ok;
    if (wipesRoms || wipesSettings) {
      ok = await confirmDialog(tr('This is the full recovery image'),
        tr('<p><b>{file}</b> rewrites the whole flash, not just the firmware.</p>', { file }) +
        versions +
        (wipesRoms ? tr('<p><b>Every ROM you have uploaded will be erased</b> ' +
          'and has to be uploaded again afterwards.</p>') : '') +
        (wipesSettings ? tr('<p>Settings — USB interfaces, volume, the remembered ' +
          'mode — go back to their defaults.</p>') : '') +
        tr('<p>The normal update file (without <code>-full</code>) keeps ROMs ' +
           'and settings. Only use this one for a card in an unknown state.</p>'),
        tr('Flash the full image'));
    } else {
      ok = await confirmDialog(tr('Flash this firmware?'),
        tr('<p><b>{file}</b> updates the firmware and the sound ' +
           'engines. Your uploaded ROMs and your settings are kept.</p>', { file }) + versions +
        tr('<p>The board reboots when the flash has been verified.</p>'),
        tr('Flash'));
    }
    if (!ok) { setStatus('fw-status', tr('Cancelled — nothing was written.')); return; }
    setStatus('fw-status',
      tr('{file}: {n} region(s), {bytes} flash bytes', { file: f.name, n: ranges.length, bytes: num(total) }));
    bar.classList.remove('hidden');
    $('btn-flash-fw').disabled = true;
    linkBusy = true;
    await flashUf2(picoboot, ranges, (frac, label) => {
      bar.value = Math.round(frac * 100);
      setStatus('fw-status', tr('{what}… {p}%', { what: tr(label), p: Math.round(frac * 100) }));
    }, (a, n, f) => blockErase(picoboot, a, n, f));
    setStatus('fw-status', tr('Flashed and verified — rebooting the board.'), 'ok');
    expectReboot = true;
    await picoboot.reboot();
    bar.classList.add('hidden');
  } catch (err) {
    bar.classList.add('hidden');
    $('btn-flash-fw').disabled = false;
    setStatus('fw-status', tr('Flash failed: {e}', { e: errText(err) }), 'err');
  } finally {
    linkBusy = false;
  }
});

// ---- Footer: which commit this copy of the flasher is ------------------------
// build.json carries Jekyll front matter; the GitHub Pages build fills in the
// SHA of the commit it deployed (jekyll-github-metadata's build_revision) and
// the build time. A copy served from a plain checkout gets the raw file,
// which is not JSON, so the footer stays quiet there.
fetch('build.json', { cache: 'no-cache' }).then(r => r.json()).then(b => {
  const sha = /^[0-9a-f]{40}$/.test(b.rev ?? '') ? b.rev : null;
  if (!sha) return;
  const el = $('build-info');
  const a = document.createElement('a');
  a.href = `https://github.com/eivindbohler/rollin-llama/commit/${sha}`;
  a.textContent = sha.slice(0, 7);
  setTitle(a, tr('Deployed from commit {sha}', { sha }));
  const label = document.createElement('span');
  setText(label, tr('Flasher build'));
  el.append(label, ' ', a);
  if (b.built) el.append(` · ${b.built}`);
}).catch(() => {});

// ---- ROM section ------------------------------------------------------------
let manifest = null, pushTable = null, fwTables = null;

// ---- flash access, routed by half --------------------------------------------
// Offsets are flash offsets. The lower 16 MB goes through PICOBOOT and the
// bootrom-based stubs as always; the upper 16 MB (UPPER_BASE and up, map
// v8: the SC-55 mk2 waves + ROM 2 and the gs2k samples) only through the
// flash4 stub — the bootrom path would silently wrap an upper offset onto
// the firmware end of the chip. A range that straddles the boundary is
// split. Every persona-data access below goes through these four.
function byHalf(off, n) {
  if (off >= UPPER_BASE || off + n <= UPPER_BASE) return [{ off, n, upper: off >= UPPER_BASE }];
  return [{ off, n: UPPER_BASE - off, upper: false }, { off: UPPER_BASE, n: off + n - UPPER_BASE, upper: true }];
}
async function eachHalf(off, n, progress, fn) {
  let done = 0;
  for (const h of byHalf(off, n)) {
    await fn(h, f => progress && progress((done + f * h.n) / n));
    done += h.n;
  }
}

async function readFlash(off, size, progress) {
  const out = new Uint8Array(size);
  await eachHalf(off, size, progress, async (h, prog) => {
    if (h.upper) { out.set(await flash4Read(picoboot, h.off, h.n, prog), h.off - off); return; }
    const CHUNK = 4096;
    for (let o = 0; o < h.n; o += CHUNK) {
      const n = Math.min(CHUNK, h.n - o);
      const dv = await picoboot.read(FLASH_BASE + h.off + o, n);
      out.set(new Uint8Array(dv.buffer, dv.byteOffset, dv.byteLength), h.off - off + o);
      prog((o + n) / h.n);
    }
  });
  return out;
}

// Erase [off, off + count): 4 KB aligned, like both stubs require.
async function eraseFlash(off, count, progress) {
  if ((off | count) % SECTOR) throw new Error('erase range not sector aligned');
  await eachHalf(off, count, progress, (h, prog) => h.upper
    ? flash4Erase(picoboot, h.off, h.n, prog)
    : blockErase(picoboot, FLASH_BASE + h.off, h.n, prog));
}

// Program erased flash. Lower half in 4 KB PICOBOOT writes; the last one
// is padded with FF to a whole 256-byte page (the bootrom programs pages,
// and FF leaves erased flash as it is).
async function writeFlash(off, data, progress) {
  await eachHalf(off, data.length, progress, async (h, prog) => {
    const part = data.subarray(h.off - off, h.off - off + h.n);
    if (h.upper) { await flash4Write(picoboot, h.off, part, prog); return; }
    for (let o = 0; o < h.n; o += SECTOR) {
      let chunk = part.subarray(o, Math.min(o + SECTOR, h.n));
      if (chunk.length % PAGE) {
        const padded = new Uint8Array(chunk.length + PAGE - chunk.length % PAGE).fill(0xff);
        padded.set(chunk);
        chunk = padded;
      }
      await picoboot.write(FLASH_BASE + h.off + o, chunk);
      prog(Math.min(o + SECTOR, h.n) / h.n);
    }
  });
}

// The board's push hash over [{ flashOff, bytes, hwAddr }]: the quad-XIP
// hash stub when everything is in the lower half (fastest), the flash4
// stub's when any image reaches the upper half (same value, any offset).
function hashImages(images, progress) {
  return hasUpper(images) ? flash4Hash(picoboot, images, progress)
                          : hashPersona(picoboot, images, progress);
}

// Two 256-byte reads, start and middle: an erased region is FF everywhere,
// real data (even data that begins with an FF run) is not.
async function regionBlank(off, len) {
  const p0 = await readFlash(off, 256);
  const p1 = await readFlash((off + (len >> 1)) & ~0xff, 256);
  return p0.every(b => b === 0xff) && p1.every(b => b === 0xff);
}

function personaRecord(id) {
  return manifest?.personas.find(pr => pr.name === id);
}
// The RLPH entry for a persona's record, or null when the image has none.
function expectedHash(rec) {
  const pidx = manifest ? manifest.personas.indexOf(rec) : -1;
  return pushTable && pidx >= 0 && pidx < pushTable.length ? pushTable[pidx] : null;
}

// The CM-32L PCM ROM begins with the MT-32 PCM ROM: the board stores that
// half once and both personas use it, so either upload fills it. Shown on
// both rows; the CM-32L row also shows a half-filled dot when only that
// half is there (SHARED_HALF).
const ROW_NOTES = {
  'MT32_PCM.ROM':  'Also the first half of the CM-32L PCM ROM — uploading either fills it.',
  'CM32L_PCM.ROM': 'Its first half is the MT-32 PCM ROM, shared with the MT-32.',
};
const SHARED_HALF = { 'CM32L_PCM.ROM': { part: 0, sameAs: 'MT32_PCM.ROM' } };

// MU2000 (persona gs2k): its six ROM files do not map one-to-one onto what
// the board stores. The converter (gs2kpack.js) combines them into the
// sample data (the pushed image, upper half in map v8) and the control
// tables (the FW_TABLE_HW image the firmware reads in place, lower half).
// So accepted files are held in memory for the session, the pack is built
// and written once all six are here, and the persona is verified as a
// whole: the samples by the board's push hash against the RLPH entry, the
// control tables by read-back against their expected CRC-32 and length from
// the image's table-hash block (RLFT; on an older image without it: against
// the bytes built here, or non-blank and the "GS2K" magic). The converter
// also builds the effects section (MEG2, raw program-ROM slices), so the
// control tables are complete, reverb and chorus included.
const GS2K = 'gs2k';
const GS2K_MAGIC = [0x47, 0x53, 0x32, 0x4b];   // 'GS2K', ctl.bin byte 0
const gs2kFiles = new Map();     // reference name -> Uint8Array, accepted this session
let gs2kCtl = null;              // the control tables built (and written) this session
let gs2kOk = false;              // the persona verified on the board
let gs2kRetry = false;           // a full set is held but the board lacks it after a write or a check:
                                 // only then the card offers "Write to board"
const gs2kRoms = () => REFERENCE_ROMS.filter(r => r.set === GS2K);
const gs2kAllHeld = () => gs2kRoms().every(r => gs2kFiles.has(r.name));
// the AWE32's the same way (its section: below writeGs2k)
const AWE32 = 'awe32';
const AWE32_MAGIC = [0x41, 0x57, 0x45, 0x42];  // 'AWEB', the GM table's first bytes
const awe32Files = new Map();
let awe32Tab = null, awe32Ok = false, awe32Retry = false;
const awe32Roms = () => REFERENCE_ROMS.filter(r => r.set === AWE32);
const awe32AllHeld = () => awe32Roms().every(r => awe32Files.has(r.name));
let uploadsOn = false;           // mirrors setUploadsEnabled(), for the note's button

// The persona cards are static (reference table) and built once, at page
// load, so the ROMs section never appears empty or collapses between a
// (re)connect and the first verification — rebuilding them per connect made
// the section blink out while the manifest was being read.
function buildRomTable() {
  const list = $('rom-list');
  list.innerHTML = '';
  for (const p of PERSONAS) {
    const card = document.createElement('div');
    card.className = 'subcard';
    let rows = '<tr><th>ROM</th><th style="text-align:right" data-i18n>Size</th>' +
               '<th data-i18n>Reference SHA-1</th><th></th></tr>';
    for (const r of REFERENCE_ROMS.filter(r => r.set === p.set)) {
      rows +=
        `<tr><td><span class="dot" data-dot="${r.name}"></span>${r.label}` +
        (ROW_NOTES[r.name] ? `<span class="rnote" data-i18n>${ROW_NOTES[r.name]}</span>` : '') + `</td>` +
        `<td class="mono" data-num="${r.size}"></td>` +
        `<td class="mono">${[r.sha1, ...r.alt ?? []].join('<br>')}</td>` +
        `<td><button data-upload="${r.name}" disabled data-i18n>Upload…</button></td></tr>`;
    }
    card.innerHTML =
      `<div class="phead"><b>${p.label} <span class="pver">(${p.version})</span></b>` +
      `<span class="mono pstatus" data-persona-status="${p.id}"></span></div>` +
      `<table>${rows}</table>` +
      (p.id === GS2K || p.id === AWE32 ? `<div class="pnote" data-persona-note="${p.id}"></div>` : '');
    list.appendChild(card);
  }
  list.onclick = onRomListClick;
  list.querySelectorAll('[data-num]').forEach(td => setText(td, num(+td.dataset.num)));
  translate(list);
  renderGs2kNote();
  renderAwe32Note();
}
buildRomTable();
onLanguage(renderGs2kNote);
onLanguage(renderAwe32Note);

// Back to "checking…" — done the moment the section is shown on connect,
// so a reconnect never shows the previous session's dots.
function resetRomCards() {
  document.querySelectorAll('.dot').forEach(d => d.className = 'dot');
  document.querySelectorAll('[data-persona-status]').forEach(el => {
    setText(el, tr('checking…')); el.className = 'mono pstatus';
  });
}

// On connect: read the manifest, verify.
async function renderRomTable() {
  try {
    const mdv = await picoboot.read(FLASH_BASE + MANIFEST_OFF, 1024);   // up to nine records: 732 bytes
    manifest = parseManifest(mdv);
    const pdv = await picoboot.read(FLASH_BASE + pushTableOff(manifest?.version ?? 0), 128);   // up to eight entries: 72 bytes
    pushTable = parsePushTable(pdv);
    fwTables = parseFwTables(await picoboot.read(FLASH_BASE + FWTAB_TBL_OFF, 128));
  } catch (e) {
    setStatus('rom-status', tr('could not read the board’s ROM layout: {e}', { e: errText(e) }), 'err');
  }
  await readOwnSets();
  await verifyAll();
  setUploadsEnabled(true);
}

// ---- the OPL3's own instrument sets ----------------------------------------------
// Four slots behind the DMXOPL block (opl3bank.js). No release writes them.
let ownSets = null;                  // [{ state, name }] as read from the board, null = not read
async function readOwnSets() {
  ownSets = null;
  try {
    const sets = [];
    for (let i = 0; i < SETS; i++) sets.push(readSet(await readFlash(SET_OFF + i * SET_SLOT, SET_SLOT)));
    ownSets = sets;
    setStatus('opl3-sets-status', fwHasSets ? '' : tr('The installed firmware does not know own sets yet: update it to play them.'));
  } catch (e) { setStatus('opl3-sets-status', tr('read failed: {e}', { e: errText(e) }), 'err'); }
  renderOwnSets();
}
function renderOwnSets() {
  const t = $('opl3-sets-list');
  t.textContent = '';
  for (let i = 0; i < SETS; i++) {
    const set = ownSets?.[i], row = t.insertRow();
    const name = row.insertCell(), dot = document.createElement('span'), text = document.createElement('span');
    dot.className = 'dot' + (set?.state === 'ok' ? ' ok' : set?.state === 'damaged' ? ' err' : '');
    setText(text, !set ? tr('Own set {n}', { n: i + 1 }) : set.state === 'empty' ? tr('Own set {n} (empty)', { n: i + 1 })
      : set.state === 'damaged' ? tr('Own set {n} (damaged)', { n: i + 1 }) : set.name || tr('Own set {n}', { n: i + 1 }));
    name.append(dot, text);
    const acts = row.insertCell();
    const load = document.createElement('button'), del = document.createElement('button');
    setText(load, tr('Load…')); setText(del, tr('Remove'));
    load.disabled = !uploadsOn || !set;
    del.disabled = !uploadsOn || !set || set.state === 'empty';
    load.addEventListener('click', () => { $('opl3-set-file').dataset.slot = i; $('opl3-set-file').click(); });
    del.addEventListener('click', async () => {
      if (await confirmDialog(tr('Remove this set?'), tr('<p><b>{name}</b> is erased from the board.</p>', { name: escHtml(text.textContent) }), tr('Remove')))
        writeOwnSet(i, null);
    });
    acts.append(load, ' ', del);
  }
}
// blk = null: only erase
async function writeOwnSet(i, blk) {
  if (!picoboot || linkBusy) {
    showError(tr('Board busy'), tr('<p>A read or write operation is in progress. Wait for it to finish and try again.</p>'));
    return;
  }
  const off = SET_OFF + i * SET_SLOT;
  setUploadsEnabled(false);
  linkBusy = true;
  try {
    setStatus('opl3-sets-status', blk ? tr('writing…') : tr('erasing…'));
    await eraseFlash(off, SET_SLOT);
    if (blk) await writeFlash(off, blk);
    const back = await readFlash(off, SET_SLOT);
    if (back.some((b, k) => b !== (blk?.[k] ?? 0xFF))) throw new Error('the set did not read back as written');
    ownSets[i] = readSet(back);
    setStatus('opl3-sets-status', !blk ? tr('Removed.') : fwHasSets
      ? tr('{name} is on the board. Pick it in MIDI mode, with the OPL3 running.', { name: ownSets[i].name })
      : tr('{name} is on the board, but the installed firmware does not know own sets yet: update it to play them.', { name: ownSets[i].name }), 'ok');
  } catch (e) {
    if (ownSets) ownSets[i] = { state: 'damaged', name: '' };
    if (picoboot) setStatus('opl3-sets-status', tr('Writing the set failed: {e}', { e: errText(e) }), 'err');
  } finally {
    linkBusy = false;
    setUploadsEnabled(!!picoboot);
  }
}
$('opl3-set-file').addEventListener('change', async e => {
  const f = e.target.files[0], i = +e.target.dataset.slot;
  e.target.value = '';
  if (!f) return;
  try {
    const found = findOp2(new Uint8Array(await f.arrayBuffer()), f.name);
    if (!found) {
      showError(tr('No instrument set found'),
        tr('<p><b>{file}</b> holds no OPL instrument set in the DMX format. It takes a <code>.op2</code> file, or the WAD of ' +
           'Doom, Heretic, Hexen or Strife (a WAD only if it has a GENMIDI entry). Nothing was written.</p>', { file: escHtml(f.name) }));
      return;
    }
    const old = ownSets?.[i]?.state === 'ok' ? ownSets[i].name : '';
    const ok = await confirmDialog(tr('Load instrument set'),
      `<p><label>${tr('Name')} <input type="text" id="opl3-set-name" maxlength="${NAME_MAX}" value="${escHtml(found.name).replace(/"/g, '&quot;')}"></label></p>` +
      `<p class="dim">${tr('175 instruments from {file}, for own set {n}.', { file: escHtml(f.name), n: i + 1 })}</p>` +
      (old ? tr('<p>It replaces <b>{old}</b>.</p>', { old: escHtml(old) }) : ''), tr('Load'));
    if (ok) await writeOwnSet(i, buildSet(found.op2, cleanName($('opl3-set-name').value)));
  } catch (err) { setStatus('opl3-sets-status', tr('Writing the set failed: {e}', { e: errText(err) }), 'err'); }
});
onLanguage(renderOwnSets);

// Only one PICOBOOT conversation at a time: the upload buttons stay disabled
// while the verify cascade or another upload holds the link.
let batchUpload = false;     // a zip upload is running: uploadRom's own re-enable must not flicker the buttons
function setUploadsEnabled(on) {
  on = on && !batchUpload;
  uploadsOn = on;
  document.querySelectorAll('button[data-upload]')
    .forEach(b => b.disabled = !on);
  renderOwnSets();
  renderGs2kNote();              // "Write to board" is shown only while it can be used
  renderAwe32Note();
  const haveManifest = (manifest?.personas ?? []).some(p => p.images.length);
  $('btn-erase-roms').disabled = !on || !haveManifest;
  $('btn-zip').disabled = !on || !haveManifest;
}

// Overall ROM-verification progress, next to the Connect button: the
// read-back after connect takes a while and the per-persona spinners sit
// further down the page. Shown only while the cascade runs; weighted by
// bytes to read; a persona that is skipped (blank slot, no manifest entry)
// counts as done.
const verifyBar = {
  show() {
    $('verify-progress').value = 0;
    setText($('verify-label'), tr('Verifying ROMs…'));
    $('verify-wrap').classList.remove('hidden');
  },
  set(frac) {
    const pct = Math.round(100 * Math.min(Math.max(frac, 0), 1));
    $('verify-progress').value = pct;
    setText($('verify-label'), tr('Verifying ROMs… {p}%', { p: pct }));
  },
  hide() { $('verify-wrap').classList.add('hidden'); },
};
function personaBytes(id) {
  if (id === GS2K || id === AWE32) return (personaRecord(id)?.images ?? []).reduce((a, im) => a + im.bytes, 0);
  const plan = filePlan(id);
  return Object.values(plan).reduce((a, f) => a + f.parts.reduce((b, pt) => b + pt.len, 0), 0);
}

// The board stores derived per-persona images (the manifest's extents), not
// individual files, so on-board state is judged per persona: a quick blank
// probe, then an automatic full read-back against the card's own expected
// content hash — the same check the firmware runs on every boot.
async function verifyAll() {
  const t0 = performance.now();
  linkBusy = true;
  const grand = PERSONAS.reduce((a, p) => a + personaBytes(p.id), 0);
  let before = 0;
  verifyBar.show();
  try {
    for (const p of PERSONAS) {
      const mine = personaBytes(p.id);
      try {
        await verifyPersona(p.id, f => verifyBar.set((before + f * mine) / grand));
      } catch (e) {
        // Read failed (timeout / unplug): stop the cascade, mark what's left.
        document.querySelectorAll('.dot.busy').forEach(d => d.className = 'dot err');
        const el = document.querySelector(`[data-persona-status="${p.id}"]`);
        if (el) { setText(el, ''); el.className = 'mono pstatus'; }
        if (picoboot)   // disconnect handler already explains the unplug case
          setStatus('rom-status', tr('Verification aborted: {e}', { e: errText(e) }), 'err');
        return;
      }
      before += mine;
      verifyBar.set(before / grand);
    }
    console.log(`verifyAll: ${((performance.now() - t0) / 1000).toFixed(2)} s`);
  } finally {
    verifyBar.hide();          // visible only while a verification is running
    linkBusy = false;
  }
}

// How many of a persona's FILES are absent: a file counts as blank when the
// start and the middle of each of its flash parts read all FF (real ROMs can
// begin with FF runs, an erased slot is FF everywhere). Per file, not per
// image extent: the SC-55 wave ROMs share one extent, and an extent probe
// that saw two of three in place sent the whole-persona hash on a doomed
// run after every upload of the second-to-last file ("verifying" twice).
// A part no manifest image covers counts as present, so the read-back
// reports it rather than "ROMs missing". Two 256-byte reads per part.
async function blankFiles(id, rec) {
  let blank = 0;
  for (const fp of Object.values(filePlan(id, rec))) {
    let allBlank = true;
    for (const pt of fp.parts) {
      const im = rec.images.find(im => im.hwAddr === pt.hw);
      if (!im || !await regionBlank(im.flashOff + pt.off, pt.len)) { allBlank = false; break; }
    }
    if (allBlank) blank++;
  }
  return blank;
}

// `onFrac` reports 0..1 of this persona's read-back (1 when skipped).
async function verifyPersona(id, onFrac = () => {}) {
  const el = document.querySelector(`[data-persona-status="${id}"]`);
  const dot = name => document.querySelector(`[data-dot="${name}"]`);
  const p = PERSONAS.find(p => p.id === id);
  const files = REFERENCE_ROMS.filter(r => r.set === p.set);
  const rec = personaRecord(id);
  if (id === GS2K) return verifyGs2k(rec, onFrac);
  if (id === AWE32) return verifyAwe32(rec, onFrac);
  if (!rec || !rec.images.length) {
    setText(el, tr('not supported by the installed firmware'));
    el.className = 'mono pstatus err';
    files.forEach(r => dot(r.name).className = 'dot err');
    return;
  }
  // Blank probe per file (blankFiles). Every file blank = nothing uploaded
  // yet. SOME blank = a partial upload: the persona cannot hash, so skip
  // the stub and read back per file, which shows WHICH ROMs are in place
  // (a blank extent used to fail the whole persona as "missing", which
  // read as if the uploaded file had vanished).
  const blank = await blankFiles(id, rec);
  if (blank === files.length) {
    setText(el, tr('ROMs missing — upload below'));
    el.className = 'mono pstatus err';
    files.forEach(r => dot(r.name).className = 'dot err');
    return;
  }
  // Fast path: the board hashes the persona's images itself (stubs.js) and
  // the result is compared with the RLPH entry the image carries — the
  // firmware's own boot-time check, ~1 s per persona instead of a USB
  // read-back. A match proves every file at once; a mismatch (or an image
  // without the table) falls through to the file-granular read-back, which
  // says WHICH file is wrong. A persona with data in the upper half is
  // hashed by the flash4 stub (hashImages).
  const expect = expectedHash(rec);
  if (blank === 0 && expect !== null && expect !== 0n) {
    files.forEach(r => dot(r.name).className = 'dot busy');
    setText(el, tr('verifying…'));
    await new Promise(res => setTimeout(res));
    let got = null;
    try {
      got = await hashImages(pushedImages(rec), f => {
        setText(el, tr('verifying… {p}%', { p: Math.round(100 * f) }));
        onFrac(f);
      });
    } catch (e) { console.warn(`hash stub (${id}): ${e.message}; reading back instead`); }
    if (got === expect) {
      files.forEach(r => dot(r.name).className = 'dot ok');
      setText(el, ''); el.className = 'mono pstatus';
      onFrac(1);
      return;
    }
    if (got !== null) console.log(`hash stub (${id}): ${got.toString(16)} != ${expect.toString(16)}, reading back`);
  }
  // File-granular verification, strictly in page order: each ROM's own
  // backing byte ranges are read (files partition the images, so every byte
  // is still read exactly once), reconstructed and hashed — one spinner at
  // a time, one flip per ROM.
  const plan = filePlan(id, rec);
  const grand = files.reduce((a, r) =>
    a + plan[r.name].parts.reduce((b, pt) => b + pt.len, 0), 0);
  let done = 0, ok = 0;
  for (const r of files) {
    dot(r.name).className = 'dot busy';
    await new Promise(res => setTimeout(res));   // paint the spinner
    const len = plan[r.name].parts.reduce((a, pt) => a + pt.len, 0);
    const good = await readAndCheckFile(rec, r, plan[r.name], f => {
      setText(el, tr('verifying… {p}%', { p: Math.round(100 * (done + f * len) / grand) }));
      onFrac((done + f * len) / grand);
    });
    done += len;
    dot(r.name).className = 'dot ' + (good === true ? 'ok' : good === 'half' ? 'half' : 'err');
    setTitle(dot(r.name), good === 'half'
      ? tr('First half in place (shared with the MT-32 PCM ROM). Upload this ROM for the rest.') : '');
    if (good === true) ok++;
  }
  const all = ok === files.length;
  setText(el, all ? '' : tr('{n}/{all} verified', { n: ok, all: files.length }));
  el.className = 'mono pstatus ' + (all ? '' : 'err');
}

// Read one ROM's backing flash ranges, reconstruct the original file bytes
// via the inverse transform, and check size + SHA-1. `onFrac` gets 0..1 of
// this file's read progress. Returns true, false, or 'half' for a file
// whose shared part (SHARED_HALF) is in place and the rest is not.
async function readAndCheckFile(rec, r, plan, onFrac) {
  const chunks = [];
  const total = plan.parts.reduce((a, pt) => a + pt.len, 0);
  let done = 0;
  for (const pt of plan.parts) {
    const im = rec.images.find(im => im.hwAddr === pt.hw);
    if (!im || pt.off + pt.len > im.bytes) return false;
    const raw = await readFlash(im.flashOff + pt.off, pt.len,
      f => onFrac && onFrac((done + f * pt.len) / total));
    done += pt.len;
    chunks.push(applyXform(plan.xform, raw));
  }
  let data = chunks[0];
  if (chunks.length > 1) {
    data = new Uint8Array(chunks.reduce((a, c) => a + c.length, 0));
    let o = 0;
    for (const c of chunks) { data.set(c, o); o += c.length; }
  }
  if (data.length === r.size && isReference(r, await sha1hex(data))) return true;
  const sh = SHARED_HALF[r.name];
  const ref = sh && REFERENCE_ROMS.find(x => x.name === sh.sameAs);
  if (ref && chunks[sh.part]?.length === ref.size && await sha1hex(chunks[sh.part]) === ref.sha1)
    return 'half';
  return false;
}

// True when the flash already holds exactly these bytes for this part, so
// the upload can leave it alone: the CM-32L PCM ROM's first half IS the
// MT-32 PCM ROM (one copy, shared), so whichever of the two came first, the
// other writes only what is missing, and a re-upload writes nothing. A
// blank probe first (two 256-byte reads, as blankFiles), then the board
// hashes the range itself (hash stub, or the flash4 stub's in the upper
// half) against the same hash of the bytes we would write. Any doubt (stub
// error) = not in place = write it.
async function partInPlace(im, pt, bytes) {
  if (await regionBlank(im.flashOff + pt.off, pt.len)) return false;
  const hw = pt.hw + (pt.off >> 1);
  try {
    const got = await hashImages([{ flashOff: im.flashOff + pt.off, bytes: pt.len, hwAddr: hw }]);
    return got === pushHash([{ hwAddr: hw, data: bytes }]);
  } catch (e) {
    console.warn(`hash stub: ${e.message}; writing the part`);
    return false;
  }
}

// ---- upload flow ------------------------------------------------------------
// The push-hash table (RLPH) baked into the manifest describes the reference
// dumps; a different dump would fail the boot-time push check (red LED). So
// this flasher REFUSES non-reference files.
let pendingUpload = null;

function onRomListClick(e) {
  if (!picoboot) return;
  if (e.target.dataset?.gs2kWrite !== undefined) return writeGs2k();   // the GS2K ROM block's "Write to board"
  if (e.target.dataset?.awe32Write !== undefined) return writeAwe32();   // the AWE32's
  const name = e.target.dataset?.upload;
  if (!name) return;
  pendingUpload = name;
  $('rom-file').value = '';
  $('rom-file').click();
}

$('rom-file').addEventListener('change', async e => {
  const f = e.target.files[0];
  const name = pendingUpload;
  pendingUpload = null;
  if (f && name) await uploadRom(name, f);
});

const escHtml = s => String(s).replace(/[<>&]/g,
  c => ({ '<': '&lt;', '>': '&gt;', '&': '&amp;' }[c]));

function showError(title, html) {
  setText($('rom-error-title'), title);
  $('rom-error-msg').innerHTML = html;
  $('rom-error').showModal();
}

// Erase every ROM on the board: per flash half, the span of the manifest's
// image extents with the bitstreams cut out (romEraseSpans — map v8 keeps
// the gs2k bitstream between ROM images; firmware, manifest and settings
// sit below every span), the lower half through the block-erase stub, the
// upper half through the flash4 stub. Then the connect-time verification
// runs again and shows every persona as "ROMs missing". Spans start and
// end on slot boundaries, so both stubs erase in 64 KB blocks.
$('btn-erase-roms').addEventListener('click', async () => {
  if (!picoboot || linkBusy) return;
  let spans;
  try { spans = romEraseSpans(manifest); } catch (err) {
    showError(tr('Nothing was erased'), tr('<p>The ROM areas on this board could not be told apart from the rest: {e}.</p>', { e: escHtml(errText(err)) }));
    return;
  }
  const total = spans.reduce((a, [lo, hi]) => a + hi - lo, 0);
  const present = [];
  for (const p of PERSONAS) {
    const dots = REFERENCE_ROMS.filter(r => r.set === p.set)
      .map(r => document.querySelector(`[data-dot="${r.name}"]`)?.className ?? '');
    if (dots.some(c => c.includes('ok'))) present.push(p.label);
  }
  const ok = await confirmDialog(tr('Erase all ROMs?'),
    tr('<p>This erases <b>every ROM uploaded to the board</b>{which}. ' +
       'No persona will start until its ROMs are uploaded again.</p>' +
       '<p>Firmware, the sound engines and your settings are kept.</p>',
      { which: present.length ? ` (${present.map(escHtml).join(', ')})` : '' }),
    tr('Erase all ROMs'));
  if (!ok) { setStatus('rom-status', tr('Cancelled — nothing was erased.')); return; }
  setUploadsEnabled(false);
  linkBusy = true;
  document.querySelectorAll('.dot').forEach(d => d.className = 'dot busy');
  document.querySelectorAll('[data-persona-status]').forEach(el => { setText(el, tr('erasing…')); el.className = 'mono pstatus'; });
  try {
    let done = 0;
    for (const [lo, hi] of spans) {
      await eraseFlash(lo, hi - lo,
        f => setStatus('rom-status', tr('Erasing ROMs… {p}%', { p: Math.round(100 * (done + f * (hi - lo)) / total) })));
      done += hi - lo;
    }
    gs2kOk = false;
    gs2kRetry = gs2kAllHeld();
    awe32Ok = false;
    awe32Retry = awe32AllHeld();
    setStatus('rom-status', tr('All ROMs erased.'), 'ok');
  } catch (err) {
    if (picoboot)      // an unplug is already reported by the disconnect handler
      setStatus('rom-status', tr('Erase failed: {e} — the ROM area may be partly erased; upload the ROMs again.',
        { e: errText(err) }), 'err');
  } finally {
    linkBusy = false;
  }
  if (!picoboot) return;
  await verifyAll();               // re-reads the board: every persona "ROMs missing"
  setUploadsEnabled(true);
});

// ROM pack: every file in a zip (one nested zip deep) whose size equals a
// reference ROM's is hashed; SHA-1 matches are uploaded through the same
// per-file path as the Upload… buttons, in page order, after a dialog that
// lists what was found, what is already on the board and what is missing.
$('btn-zip').addEventListener('click', () => {
  if (!picoboot || linkBusy) return;
  $('zip-file').value = '';
  $('zip-file').click();
});
$('zip-file').addEventListener('change', async e => {
  const f = e.target.files[0];
  e.target.value = '';
  if (!f) return;
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before uploading ROMs.</p>'));
    return;
  }
  if (!picoboot || !manifest) {
    showError(tr('Not connected'),
      tr('<p>The board is not connected (or has no firmware yet — flash ' +
      'firmware first). Nothing was written.</p>'));
    return;
  }
  const dotOk = name => (document.querySelector(`[data-dot="${name}"]`)?.className ?? '').includes('ok');
  setUploadsEnabled(false);
  setStatus('rom-status', tr('Reading {file}…', { file: f.name }));
  const matches = new Map();       // reference name → { entry, data }
  const skipped = [];
  let scanned = 0;
  try {
    const files = await zipFiles(new Uint8Array(await f.arrayBuffer()));
    const sizes = new Set(REFERENCE_ROMS.map(r => r.size));
    for (const en of files) {
      if (en.skip) { skipped.push(`${en.name} (${errText({ message: en.skip })})`); continue; }
      if (!sizes.has(en.size)) continue;
      let data;
      try { data = await en.data(); } catch (err) { skipped.push(`${en.name} (${errText(err)})`); continue; }
      if (data.length !== en.size) continue;
      scanned++;
      setStatus('rom-status', tr('Reading {file}… {n} candidate file(s) hashed', { file: f.name, n: scanned }));
      const h = await sha1hex(data);
      for (const r of REFERENCE_ROMS)
        if (isReference(r, h) && !matches.has(r.name)) matches.set(r.name, { entry: en.name, data });
    }
  } catch (err) {
    setStatus('rom-status', '');
    setUploadsEnabled(true);
    showError(tr('Could not read the zip'), `<p><b>${escHtml(f.name)}</b>: ${escHtml(errText(err))}</p>`);
    return;
  }

  // Review: per persona, what the zip supplies, what is already verified on
  // the board (not rewritten) and what is still missing.
  const todo = [];
  let rows = '';
  for (const p of PERSONAS) {
    const refs = REFERENCE_ROMS.filter(r => r.set === p.set);
    const up = refs.filter(r => matches.has(r.name) && !dotOk(r.name));
    const have = refs.filter(r => matches.has(r.name) && dotOk(r.name));
    // MU2000 ROMs added earlier in this tab are not missing: they are held
    // for the combined write (gs2kFiles).
    const isHeld = r => gs2kFiles.has(r.name) || awe32Files.has(r.name);
    const earlier = refs.filter(r => !matches.has(r.name) && !dotOk(r.name) && isHeld(r));
    const miss = refs.filter(r => !matches.has(r.name) && !dotOk(r.name) && !isHeld(r));
    todo.push(...up.map(r => r.name));
    const names = list => list.map(r => r.label).join(', ');
    const dim = html => `<span class="dim">${html}</span>`;
    rows += `<li><b>${p.label}</b>: ` +
      (up.length ? tr('upload {roms}', { roms: names(up) }) : dim(tr('nothing to upload'))) +
      (have.length ? dim(tr(' · already on the board: {roms}', { roms: names(have) })) : '') +
      (earlier.length ? dim(tr(' · added earlier: {roms}', { roms: names(earlier) })) : '') +
      (miss.length ? dim(tr(' · not in the zip: {roms}', { roms: names(miss) })) : '') +
      (p.id === GS2K && up.length && miss.length
        ? dim(tr(' — the MU2000 ROMs are written together, once all six are here')) : '') +
      '</li>';
  }
  const skipNote = skipped.length
    ? `<p class="tag">${tr('Skipped: {files}', { files: skipped.map(escHtml).join('; ') })}</p>` : '';
  const counts = { file: escHtml(f.name), n: matches.size, all: REFERENCE_ROMS.length };
  if (!todo.length) {
    setStatus('rom-status', '');
    setUploadsEnabled(true);
    showError(matches.size ? tr('Nothing to upload') : tr('No ROMs found in the zip'),
      '<p>' + (matches.size
        ? tr('<b>{file}</b>: {n} of {all} reference ROMs matched, all of them already on the board.', counts)
        : tr('<b>{file}</b>: {n} of {all} reference ROMs matched — no file inside has a matching SHA-1.', counts)) +
      `</p><ul class="found">${rows}</ul>${skipNote}`);
    return;
  }
  const ok = await confirmDialog(
    todo.length > 1 ? tr('Upload {n} ROMs from the zip?', { n: todo.length }) : tr('Upload 1 ROM from the zip?'),
    tr('<p><b>{file}</b> holds {n} of the {all} reference ROMs ' +
       '(matched by SHA-1, file names do not matter).</p>', counts) +
    `<ul class="found">${rows}</ul>${skipNote}`,
    todo.length > 1 ? tr('Upload {n} ROMs', { n: todo.length }) : tr('Upload 1 ROM'));
  if (!ok) { setStatus('rom-status', tr('Cancelled — nothing was written.')); setUploadsEnabled(true); return; }

  batchUpload = true;
  let done = 0, failed = [], held = 0, aweHeld = 0;
  const gsTodo = todo.filter(name => REFERENCE_ROMS.find(x => x.name === name).set === GS2K);
  const aweTodo = todo.filter(name => REFERENCE_ROMS.find(x => x.name === name).set === AWE32);
  try {
    for (const name of todo) {
      if (!picoboot) break;
      const r = REFERENCE_ROMS.find(x => x.name === name);
      const p = PERSONAS.find(pp => pp.set === r.set);
      const m = matches.get(name);
      // MU2000: matched by SHA-1 above; held here and written together below
      if (r.set === GS2K) { holdGs2k(name, m.data); continue; }
      if (r.set === AWE32) { holdAwe32(name, m.data); continue; }
      setStatus('rom-status', tr('Uploading {i}/{n}: {rom}…',
        { i: done + failed.length + 1, n: todo.length - gsTodo.length - aweTodo.length, rom: `${p.label} ${r.label}` }));
      await uploadRom(name, new File([m.data], `${f.name}/${m.entry}`));
      if (dotOk(name)) done++; else failed.push(`${p.label} ${r.label}`);
    }
    if (gsTodo.length && picoboot) {
      if (!gs2kAllHeld()) held = gsTodo.length;
      else {
        setStatus('rom-status', tr('Writing the MU2000 ROMs…'));
        await writeGs2k();
        if (gs2kOk) done += gsTodo.length; else failed.push('GS2K');
      }
    }
    if (aweTodo.length && picoboot && !awe32AllHeld()) aweHeld = aweTodo.length;   // they stay held until all three are here
    else if (aweTodo.length && picoboot) {
      setStatus('rom-status', tr('Writing the AWE32 data…'));
      await writeAwe32();
      if (awe32Ok) done += aweTodo.length; else failed.push('AWE32');
    }
  } finally {
    batchUpload = false;
    setUploadsEnabled(true);
  }
  if (!picoboot) return;
  // MU2000 ROMs held until the set is complete: say what is still needed
  const heldVars = {
    n: held,
    from: done || failed.length ? '' : tr(' from {file}', { file: f.name }),
    roms: gs2kRoms().filter(r => !gs2kFiles.has(r.name)).map(r => r.label).join(', '),
  };
  const heldNote = !held ? '' : held > 1
    ? tr('{n} MU2000 ROMs{from} kept in this browser tab — still needed: {roms}.', heldVars)
    : tr('{n} MU2000 ROM{from} kept in this browser tab — still needed: {roms}.', heldVars);
  const aweNote = !aweHeld ? '' : tr('AWE32: {n} file(s) kept in this browser tab — still needed: {roms}.',
    { n: aweHeld, roms: awe32Roms().filter(r => !awe32Files.has(r.name)).map(r => r.label).join(', ') });
  const notes = [held ? heldNote : '', aweNote].filter(Boolean).join(' ');
  held += aweHeld;
  const withNote = msg => lazy(() => msg + (notes ? ' ' + notes : ''));
  if (failed.length)
    setStatus('rom-status', withNote(tr('{n}/{all} ROMs uploaded from {file}; failed: {roms}.',
      { n: done, all: todo.length - held, file: f.name, roms: failed.join(', ') })), 'err');
  else if (!done && held)
    setStatus('rom-status', notes);
  else
    setStatus('rom-status', withNote(done === 1
      ? tr('1 ROM uploaded from {file}.', { file: f.name })
      : tr('{n} ROMs uploaded from {file}.', { n: done, file: f.name })), 'ok');
});

// Modal yes/no; resolves true only on the confirming button (Esc = cancel).
function confirmDialog(title, html, okLabel) {
  const dlg = $('confirm');
  setText($('confirm-title'), title);
  $('confirm-msg').innerHTML = html;
  setText($('confirm-ok'), okLabel);
  return new Promise(res => {
    dlg.addEventListener('close', () => res(dlg.returnValue === 'ok'), { once: true });
    dlg.returnValue = '';
    dlg.showModal();
  });
}

// The refusal for a file that is not the reference dump (size or SHA-1).
async function refuseFile(file, r, p, data) {
  showError(tr('File not accepted'),
    tr('<p><b>{file}</b> is not the supported {rom} dump for {persona}. ' +
       'The board\'s boot-time integrity check is keyed to the reference dump, ' +
       'so a different one would fail to boot. Nothing was written.</p>',
      { file: escHtml(file.name), rom: r.label, persona: p.label }) +
    `<span class="mono">${tr('expected: {n} bytes, SHA-1 {sha}', { n: num(r.size), sha: [r.sha1, ...r.alt ?? []].join(' / ') })}</span>` +
    `<span class="mono">${tr('got: &nbsp;&nbsp;&nbsp;&nbsp; {n} bytes, SHA-1 {sha}',
      { n: num(data.length), sha: await sha1hex(data) })}</span>`);
}

async function uploadRom(name, file) {
  const r = REFERENCE_ROMS.find(x => x.name === name);
  const p = PERSONAS.find(pp => pp.set === r.set);
  if (p.id === GS2K) return acceptGs2k(r, p, file);
  if (p.id === AWE32) return acceptAwe32(r, p, file);
  const el = document.querySelector(`[data-persona-status="${p.id}"]`);
  const dot = document.querySelector(`[data-dot="${name}"]`);
  const say = msg => { setText(el, msg); el.className = 'mono pstatus'; };
  if (linkBusy) {     // an operation started while the file picker was open
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before uploading a ROM.</p>'));
    return;
  }
  const rec = personaRecord(p.id);
  if (!picoboot || !rec) {
    showError(tr('Not connected'),
      tr('<p>The board is not connected (or has no firmware yet — flash ' +
      'firmware first). Nothing was written.</p>'));
    return;
  }

  setUploadsEnabled(false);
  linkBusy = true;
  const prevDot = dot.className;
  let touched = false;         // true once erase begins: flash is modified
  try {
    const data = new Uint8Array(await file.arrayBuffer());
    if (data.length !== r.size || !isReference(r, await sha1hex(data))) {
      await refuseFile(file, r, p, data);
      return;
    }
    dot.className = 'dot busy';
    await new Promise(res => setTimeout(res));   // paint the spinner

    // Derive the on-board bytes and write each backing flash range — in
    // whichever flash half it lies (eraseFlash / writeFlash route it).
    const plan = filePlan(p.id, rec)[name];
    const derived = applyXformFwd(plan.xform, data);
    const total = plan.parts.reduce((a, pt) => a + pt.len, 0);
    let src = 0, done = 0;
    for (const pt of plan.parts) {
      const im = rec.images.find(im => im.hwAddr === pt.hw);
      if (!im || pt.off + pt.len > im.bytes)
        throw new Error('the installed firmware has no place for this ROM');
      const off = im.flashOff + pt.off;
      const part = derived.subarray(src, src + pt.len);
      src += pt.len;
      say(tr('checking…'));
      if (await partInPlace(im, pt, part)) { done += pt.len; continue; }
      // Block erase through a stub (stubs.js), 256K per EXEC so each ack
      // stays well under its timeout; file extents are 4K-aligned and never
      // share sectors.
      touched = true;
      say(tr('erasing… {p}%', { p: Math.round(100 * done / total) }));
      await eraseFlash(off, pt.len,
        f => say(tr('erasing… {p}%', { p: Math.round(100 * (done + f * pt.len) / total) })));
      await writeFlash(off, part,
        f => say(tr('writing… {p}%', { p: Math.round(100 * (done + f * pt.len) / total) })));
      done += pt.len;
    }

    // Verify the way the connect-time check does: the board's own push hash
    // of the whole persona against the manifest's RLPH entry (every file of
    // the persona must be in place for it to match); only a mismatch or a
    // table-less image pays for the file read-back, which pinpoints.
    say(tr('verifying…'));
    let good = false, viaHash = false;
    const expect = expectedHash(rec);
    // The whole-persona hash can only match once every file is in place;
    // with any still blank, go straight to this file's read-back (one
    // "verifying" pass, not a doomed hash followed by the read-back).
    if (expect !== null && expect !== 0n && await blankFiles(p.id, rec) === 0) {
      try {
        good = (await hashImages(pushedImages(rec),
          f => say(tr('verifying… {p}%', { p: Math.round(100 * f) })))) === expect;
        viaHash = good;        // only a MATCH proves the other files; a
                               // read-back below verifies this file alone
      } catch (e) { console.warn(`hash stub: ${e.message}; reading back instead`); }
    }
    if (!good)
      good = (await readAndCheckFile(rec, r, plan,
        f => say(tr('verifying… {p}%', { p: Math.round(100 * f) })))) === true;
    if (good && viaHash)               // the whole persona verified at once
      REFERENCE_ROMS.filter(x => x.set === p.set).forEach(x =>
        { const d = document.querySelector(`[data-dot="${x.name}"]`); if (d) d.className = 'dot ok'; });
    dot.className = 'dot ' + (good ? 'ok' : 'err');
    say('');
    if (!good)
      showError(tr('Verification failed'),
        tr('<p>The ROM was written, but reading it back did not reproduce the ' +
        'file. Try the upload again.</p>'));
  } catch (err) {
    dot.className = touched ? 'dot err' : prevDot;
    say('');
    if (picoboot)      // an unplug is already reported by the disconnect handler
      showError(tr('Upload failed'),
        `<p>${escHtml(errText(err))}</p>` +
        (touched ? tr('<p>The ROM’s flash area may be partially written — ' +
                      'upload it again before rebooting the board.</p>') : ''));
  } finally {
    linkBusy = false;
    setUploadsEnabled(true);
  }
}

// ---- MU2000 (persona gs2k): collect, combine, write, verify -----------------
// (state and the why: next to SHARED_HALF above)
const roundUpSector = n => Math.ceil(n / SECTOR) * SECTOR;

// The record's two kinds of image: the one pushed image (the samples) and
// the control tables the firmware reads in place.
function gs2kImages(rec) {
  const pushed = rec ? pushedImages(rec) : [];
  return { samples: pushed.length === 1 ? pushed[0] : null,
           ctl: rec?.images.find(im => im.hwAddr === FW_TABLE_HW) ?? null };
}

// Dots: green when the persona verifies, a ring for a ROM added in this tab
// but not on the board yet, red otherwise; state 'busy' spins all six.
function showGs2kDots(state) {
  for (const r of gs2kRoms()) {
    const d = document.querySelector(`[data-dot="${r.name}"]`);
    if (!d) continue;
    const held = state !== 'ok' && state !== 'busy' && gs2kFiles.has(r.name);
    d.className = 'dot ' + (state === 'ok' || state === 'busy' ? state : held ? 'held' : 'err');
    setTitle(d, held ? tr('Added — kept in this browser tab and written together with the ' +
                          'others once all six MU2000 ROMs are here.') : '');
  }
  renderGs2kNote();
}

// The line under the GS2K ROM block: what is still needed, or the button that
// writes a complete set that is not on the board (after an erase, or after
// a write that did not verify).
function renderGs2kNote() {
  const el = document.querySelector(`[data-persona-note="${GS2K}"]`);
  if (!el) return;
  const roms = gs2kRoms(), need = roms.filter(r => !gs2kFiles.has(r.name));
  let html = '';
  if (gs2kOk) html = '';
  else if (!need.length)
    html = gs2kRetry && uploadsOn
      ? tr('All six ROMs are here, kept in this browser tab. <button data-gs2k-write>Write to board</button>')
      : '';                        // the automatic write is starting or running
  else if (need.length === roms.length)
    html = tr('The six MU2000 ROMs are combined on this page and written to the board ' +
              'together, once all six are here.');
  else
    html = tr('{n} of {all} ROMs added — still needed: {roms}. The ones added so far are kept in ' +
              'this browser tab; all six are written together.',
      { n: roms.length - need.length, all: roms.length, roms: need.map(r => r.label).join(', ') });
  el.innerHTML = html;
}

function holdGs2k(name, data) {
  gs2kFiles.set(name, data);
  showGs2kDots(gs2kOk ? 'ok' : null);
}

// The control tables' expected CRC-32 and length (RLFT), or null on an image
// without the table.
function gs2kCtlExpect() {
  const idx = manifest ? manifest.personas.findIndex(p => p.name === GS2K) : -1;
  const e = idx >= 0 && fwTables ? fwTables[idx] : null;
  return e && e.bytes ? e : null;
}
// The control tables in place: their CRC-32 and length against RLFT (and
// `built`, the bytes built in this tab, must agree with it); on an image
// without RLFT, byte-equal to `built` when given, else non-blank and
// starting with the magic.
async function gs2kCtlInPlace(im, built = gs2kCtl, progress) {
  const exp = gs2kCtlExpect();
  if (exp) {
    // read back exactly the expected length and check its CRC: proves the
    // tables in place whether or not this page built them
    if (exp.bytes > im.bytes || (built && (built.length !== exp.bytes || crc32(built) !== exp.crc))) return false;
    return crc32(await readFlash(im.flashOff, exp.bytes, progress)) === exp.crc;
  }
  if (built) {
    if (built.length > im.bytes) return false;
    const back = await readFlash(im.flashOff, built.length, progress);
    for (let i = 0; i < built.length; i++) if (back[i] !== built[i]) return false;
    return true;
  }
  const head = await readFlash(im.flashOff, 256);
  return GS2K_MAGIC.every((c, i) => head[i] === c);
}

// Connect-time check (from verifyPersona). `onFrac` 0..1 as elsewhere.
async function verifyGs2k(rec, onFrac = () => {}) {
  const el = document.querySelector(`[data-persona-status="${GS2K}"]`);
  const show = (text, err = false) => { setText(el, text); el.className = 'mono pstatus' + (err ? ' err' : ''); };
  const { samples, ctl } = gs2kImages(rec);
  gs2kOk = false;
  if (!samples || !ctl) {
    show(tr('not supported by the installed firmware'), true);
    showGs2kDots(null); onFrac(1);
    return;
  }
  const blankS = await regionBlank(samples.flashOff, samples.bytes);
  const blankC = await regionBlank(ctl.flashOff, ctl.bytes);
  if (blankS && blankC) {
    show(tr('ROMs missing — upload below'), true);
    showGs2kDots(null); onFrac(1);
    return;
  }
  showGs2kDots('busy'); show(tr('verifying…'));
  await new Promise(res => setTimeout(res));
  const expect = expectedHash(rec);
  let good = false;
  if (!blankS && !blankC && expect !== null && expect !== 0n) {
    try {
      good = await hashImages([samples], f => {
        show(tr('verifying… {p}%', { p: Math.round(100 * f) }));
        onFrac(f * samples.bytes / (samples.bytes + ctl.bytes));
      }) === expect;
    } catch (e) { console.warn(`hash stub (${GS2K}): ${e.message}`); }
    if (good) good = await gs2kCtlInPlace(ctl);
  }
  gs2kOk = good;
  gs2kRetry = !good && gs2kAllHeld();
  showGs2kDots(good ? 'ok' : null);
  show(good ? '' : blankS || blankC ? tr('incomplete — upload below') : tr('not verified — upload below'), !good);
  onFrac(1);
}

// A file from an Upload… button: checked like every ROM, then held; the
// sixth one starts the write.
async function acceptGs2k(r, p, file) {
  if (linkBusy) {     // an operation started while the file picker was open
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before uploading a ROM.</p>'));
    return;
  }
  if (!picoboot) {
    showError(tr('Not connected'), tr('<p>The board is not connected. Nothing was written.</p>'));
    return;
  }
  const { samples, ctl } = gs2kImages(personaRecord(GS2K));
  if (!samples || !ctl) {
    showError(tr('GS2K not supported yet'),
      tr('<p>The firmware installed on this board has no GS2K persona. Flash a newer ' +
      'firmware release first, then upload the MU2000 ROMs. Nothing was written.</p>'));
    return;
  }
  setUploadsEnabled(false);
  let data;
  try {
    data = new Uint8Array(await file.arrayBuffer());
    if (data.length !== r.size || !isReference(r, await sha1hex(data))) {
      await refuseFile(file, r, p, data);
      return;
    }
  } finally {
    setUploadsEnabled(true);
  }
  holdGs2k(r.name, data);
  if (gs2kAllHeld()) await writeGs2k();
}

// True when the board's push hash over `im` equals `want`; any doubt (blank,
// stub error) = no.
async function hashInPlace(im, want, progress) {
  if (await regionBlank(im.flashOff, im.bytes)) return false;
  try { return await hashImages([im], progress) === want; }
  catch (e) { console.warn(`hash stub: ${e.message}; writing it`); return false; }
}

// All six held: build the pack, write what differs, verify the persona.
// The samples go to the pushed image (upper half: flash4 stub), skipped when
// the board's push hash of them already matches; the control tables go to
// the in-place image (lower half), skipped when they read back identical.
async function writeGs2k() {
  if (!picoboot || !gs2kAllHeld()) return;
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before writing the MU2000 ROMs.</p>'));
    return;
  }
  const el = document.querySelector(`[data-persona-status="${GS2K}"]`);
  const say = (msg, cls = '') => { setText(el, msg); el.className = 'mono pstatus' + (cls ? ' ' + cls : ''); };
  const pct = f => Math.round(100 * f);
  const rec = personaRecord(GS2K);
  const { samples: sIm, ctl: cIm } = gs2kImages(rec);
  if (!sIm || !cIm) return;
  const was = { ok: gs2kOk, text: textOf(el), cls: el.className };
  setUploadsEnabled(false);
  linkBusy = true;
  gs2kOk = false;
  gs2kRetry = false;
  showGs2kDots('busy');
  let touched = false;           // true once an erase begins
  let refused = false;           // the pre-check said this firmware expects other data: a retry cannot help
  try {
    say(tr('converting…'));
    await new Promise(res => setTimeout(res));   // paint before the converter holds the thread
    const pack = await buildGs2kPack(Object.fromEntries(gs2kFiles));
    // The board's layout and its expected hash were made for one converter
    // output; a different one (an older firmware, a newer page) is refused
    // before anything is erased.
    const want = pushHash([{ hwAddr: sIm.hwAddr, data: pack.samples }]);
    const expect = expectedHash(rec);
    const target = expect !== null && expect !== 0n ? expect : want;
    const cexp = gs2kCtlExpect();
    if (pack.samples.length !== sIm.bytes || pack.ctl.length > cIm.bytes || want !== target ||
        (cexp && (pack.ctl.length !== cexp.bytes || crc32(pack.ctl) !== cexp.crc))) {
      refused = true;
      throw new Error('The GS2K data converted from the MU2000 ROMs does not match what the firmware on ' +
                      'this board expects. Update the firmware, then try again. Nothing was written.');
    }

    say(tr('checking…'));
    if (!await hashInPlace(sIm, want, f => say(tr('checking… {p}%', { p: pct(f) })))) {
      touched = true;
      await eraseFlash(sIm.flashOff, roundUpSector(sIm.bytes), f => say(tr('erasing… {p}%', { p: pct(f) })));
      await writeFlash(sIm.flashOff, pack.samples, f => say(tr('writing… {p}%', { p: pct(f) })));
    }
    if (!await gs2kCtlInPlace(cIm, pack.ctl)) {
      touched = true;
      say(tr('writing…'));
      await eraseFlash(cIm.flashOff, roundUpSector(cIm.bytes));
      await writeFlash(cIm.flashOff, pack.ctl);
    }
    gs2kCtl = pack.ctl;          // what the board holds now: the connect-time check compares with it

    say(tr('verifying…'));
    let good = false;
    try {
      good = await hashImages([sIm], f => say(tr('verifying… {p}%', { p: pct(f) }))) === target;
    } catch (e) { console.warn(`hash stub (${GS2K}): ${e.message}`); }
    if (good) good = await gs2kCtlInPlace(cIm, pack.ctl);
    gs2kOk = good;
    gs2kRetry = !good;
    showGs2kDots(good ? 'ok' : null);
    say(good ? '' : tr('not verified — write again'), good ? '' : 'err');
    if (!good)
      showError(tr('Verification failed'),
        tr('<p>The GS2K data was written, but reading it back did not match. ' +
        'Write it again with the Write to board button under GS2K.</p>'));
  } catch (err) {
    gs2kRetry = !refused;
    if (touched) { gs2kOk = false; showGs2kDots(null); say(tr('not verified — write again'), 'err'); }
    else { gs2kOk = was.ok; if (was.ok) gs2kRetry = false; showGs2kDots(was.ok ? 'ok' : null); setText(el, was.text); el.className = was.cls; }
    if (picoboot)      // an unplug is already reported by the disconnect handler
      showError(tr('Upload failed'),
        `<p>${escHtml(errText(err))}</p>` +
        (touched ? tr('<p>The GS2K data on the board may be partly written — write it ' +
                      'again before rebooting the board.</p>') : ''));
  } finally {
    linkBusy = false;
    setUploadsEnabled(true);
    renderGs2kNote();
  }
}

// ---- AWE32 (persona awe32): collect, combine, write, verify -----------------
// As the GS2K's: its three files (the sound ROM dump and the two SoundFont
// banks of Creative's driver) do not map one-to-one onto what the board
// stores. The converter (awe32pack.js, with awesfx's AWElib as WebAssembly)
// makes the sound ROM image and the GS bank's RAM samples (both pushed into
// PSRAM) and the bank tables (the FW_TABLE_HW image the firmware reads in
// place). Accepted files are held for the session, the set is written once
// all three are here, and verified as a whole: the pushed images by the
// board's push hash against RLPH, the tables by CRC-32 against RLFT.
// (AWE32 / awe32Files / awe32Ok ...: declared next to the GS2K's, above)

function awe32Images(rec) {
  return { pushed: rec ? pushedImages(rec) : [], tab: rec?.images.find(im => im.hwAddr === FW_TABLE_HW) ?? null };
}

function showAwe32Dots(state) {
  for (const r of awe32Roms()) {
    const d = document.querySelector(`[data-dot="${r.name}"]`);
    if (!d) continue;
    const held = state !== 'ok' && state !== 'busy' && awe32Files.has(r.name);
    d.className = 'dot ' + (state === 'ok' || state === 'busy' ? state : held ? 'held' : 'err');
    setTitle(d, held ? tr('Added — kept in this browser tab and written together with the ' +
                          'others once all three AWE32 files are here.') : '');
  }
  renderAwe32Note();
}

function renderAwe32Note() {
  const el = document.querySelector(`[data-persona-note="${AWE32}"]`);
  if (!el) return;
  const roms = awe32Roms(), need = roms.filter(r => !awe32Files.has(r.name));
  let html = '';
  if (awe32Ok) html = '';
  else if (!need.length)
    html = awe32Retry && uploadsOn
      ? tr('All three AWE32 files are here, kept in this browser tab. <button data-awe32-write>Write to board</button>')
      : '';
  else if (need.length === roms.length)
    html = tr('The sound ROM and the two banks are converted on this page and written to the board ' +
              'together, once all three are here.');
  else
    html = tr('{n} of {all} AWE32 files added — still needed: {roms}. The ones added so far are kept in ' +
              'this browser tab; all three are written together.',
      { n: roms.length - need.length, all: roms.length, roms: need.map(r => r.label).join(', ') });
  el.innerHTML = html;
}

function holdAwe32(name, data) {
  awe32Files.set(name, data);
  showAwe32Dots(awe32Ok ? 'ok' : null);
}

function awe32TabExpect() {
  const idx = manifest ? manifest.personas.findIndex(p => p.name === AWE32) : -1;
  const e = idx >= 0 && fwTables ? fwTables[idx] : null;
  return e && e.bytes ? e : null;
}
async function awe32TabInPlace(im, built = awe32Tab, progress) {
  const exp = awe32TabExpect();
  if (exp) {
    if (exp.bytes > im.bytes || (built && (built.length !== exp.bytes || crc32(built) !== exp.crc))) return false;
    return crc32(await readFlash(im.flashOff, exp.bytes, progress)) === exp.crc;
  }
  if (built) {
    if (built.length > im.bytes) return false;
    const back = await readFlash(im.flashOff, built.length, progress);
    for (let i = 0; i < built.length; i++) if (back[i] !== built[i]) return false;
    return true;
  }
  const head = await readFlash(im.flashOff, 256);
  return AWE32_MAGIC.every((c, i) => head[i] === c);
}

async function verifyAwe32(rec, onFrac = () => {}) {
  const el = document.querySelector(`[data-persona-status="${AWE32}"]`);
  const show = (text, err = false) => { setText(el, text); el.className = 'mono pstatus' + (err ? ' err' : ''); };
  const { pushed, tab } = awe32Images(rec);
  awe32Ok = false;
  if (pushed.length !== 2 || !tab) {
    show(tr('not supported by the installed firmware'), true);
    showAwe32Dots(null); onFrac(1);
    return;
  }
  let blank = 0;
  for (const im of [...pushed, tab]) if (await regionBlank(im.flashOff, im.bytes)) blank++;
  if (blank === 3) {
    show(tr('ROMs missing — upload below'), true);
    showAwe32Dots(null); onFrac(1);
    return;
  }
  showAwe32Dots('busy'); show(tr('verifying…'));
  await new Promise(res => setTimeout(res));
  const expect = expectedHash(rec);
  const total = [...pushed, tab].reduce((a, im) => a + im.bytes, 0);
  let good = false;
  if (!blank && expect !== null && expect !== 0n) {
    try {
      good = await hashImages(pushed, f => {
        show(tr('verifying… {p}%', { p: Math.round(100 * f) }));
        onFrac(f * (total - tab.bytes) / total);
      }) === expect;
    } catch (e) { console.warn(`hash stub (${AWE32}): ${e.message}`); }
    if (good) good = await awe32TabInPlace(tab);
  }
  awe32Ok = good;
  awe32Retry = !good && awe32AllHeld();
  showAwe32Dots(good ? 'ok' : null);
  show(good ? '' : blank ? tr('incomplete — upload below') : tr('not verified — upload below'), !good);
  onFrac(1);
}

async function acceptAwe32(r, p, file) {
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before uploading a ROM.</p>'));
    return;
  }
  if (!picoboot) {
    showError(tr('Not connected'), tr('<p>The board is not connected. Nothing was written.</p>'));
    return;
  }
  const { pushed, tab } = awe32Images(personaRecord(AWE32));
  if (pushed.length !== 2 || !tab) {
    showError(tr('AWE32 not supported yet'),
      tr('<p>The firmware installed on this board has no AWE32 persona. Flash a newer ' +
      'firmware release first, then upload the AWE32 files. Nothing was written.</p>'));
    return;
  }
  setUploadsEnabled(false);
  let data;
  try {
    data = new Uint8Array(await file.arrayBuffer());
    if (data.length !== r.size || !isReference(r, await sha1hex(data))) {
      await refuseFile(file, r, p, data);
      return;
    }
  } finally {
    setUploadsEnabled(true);
  }
  holdAwe32(r.name, data);
  if (awe32AllHeld()) await writeAwe32();
}

// All three held: convert, write what differs, verify the persona.
async function writeAwe32() {
  if (!picoboot || !awe32AllHeld()) return;
  if (linkBusy) {
    showError(tr('Board busy'),
      tr('<p>A read or write operation is in progress — wait for it to ' +
      'finish before writing the AWE32 data.</p>'));
    return;
  }
  const el = document.querySelector(`[data-persona-status="${AWE32}"]`);
  const say = (msg, cls = '') => { setText(el, msg); el.className = 'mono pstatus' + (cls ? ' ' + cls : ''); };
  const pct = f => Math.round(100 * f);
  const rec = personaRecord(AWE32);
  const { pushed, tab } = awe32Images(rec);
  if (pushed.length !== 2 || !tab) return;
  const was = { ok: awe32Ok, text: textOf(el), cls: el.className };
  setUploadsEnabled(false);
  linkBusy = true;
  awe32Ok = false;
  awe32Retry = false;
  showAwe32Dots('busy');
  let touched = false, refused = false;
  try {
    say(tr('converting…'));
    await new Promise(res => setTimeout(res));
    const pack = await buildAwe32Pack(Object.fromEntries(awe32Files));
    // pushed images in record order: the sound ROM at hw 0, the RAM samples behind it
    const data = pushed.map(im => im.hwAddr === 0 ? pack.rom : pack.ram);
    const want = pushHash(pushed.map((im, k) => ({ hwAddr: im.hwAddr, data: data[k] })));
    const expect = expectedHash(rec);
    const target = expect !== null && expect !== 0n ? expect : want;
    const texp = awe32TabExpect();
    if (pushed.some((im, k) => data[k].length !== im.bytes) || pack.tab.length > tab.bytes || want !== target ||
        (texp && (pack.tab.length !== texp.bytes || crc32(pack.tab) !== texp.crc))) {
      refused = true;
      throw new Error('The AWE32 data converted from these files does not match what the firmware on ' +
                      'this board expects. Update the firmware, then try again. Nothing was written.');
    }
    say(tr('checking…'));
    let same = false;
    if (!await regionBlank(pushed[0].flashOff, pushed[0].bytes) && !await regionBlank(pushed[1].flashOff, pushed[1].bytes))
      try { same = await hashImages(pushed, f => say(tr('checking… {p}%', { p: pct(f) }))) === target; }
      catch (e) { console.warn(`hash stub: ${e.message}; writing it`); }
    if (!same) {
      for (let k = 0; k < pushed.length; k++) {
        touched = true;
        await eraseFlash(pushed[k].flashOff, roundUpSector(pushed[k].bytes), f => say(tr('erasing… {p}%', { p: pct(f) })));
        await writeFlash(pushed[k].flashOff, data[k], f => say(tr('writing… {p}%', { p: pct(f) })));
      }
    }
    if (!await awe32TabInPlace(tab, pack.tab)) {
      touched = true;
      say(tr('writing…'));
      await eraseFlash(tab.flashOff, roundUpSector(tab.bytes));
      await writeFlash(tab.flashOff, pack.tab);
    }
    awe32Tab = pack.tab;
    say(tr('verifying…'));
    let good = false;
    try {
      good = await hashImages(pushed, f => say(tr('verifying… {p}%', { p: pct(f) }))) === target;
    } catch (e) { console.warn(`hash stub (${AWE32}): ${e.message}`); }
    if (good) good = await awe32TabInPlace(tab, pack.tab);
    awe32Ok = good;
    awe32Retry = !good;
    showAwe32Dots(good ? 'ok' : null);
    say(good ? '' : tr('not verified — write again'), good ? '' : 'err');
    if (!good)
      showError(tr('Verification failed'),
        tr('<p>The AWE32 data was written, but reading it back did not match. ' +
        'Write it again with the Write to board button under AWE32.</p>'));
  } catch (err) {
    awe32Retry = !refused;
    if (touched) { awe32Ok = false; showAwe32Dots(null); say(tr('not verified — write again'), 'err'); }
    else { awe32Ok = was.ok; if (was.ok) awe32Retry = false; showAwe32Dots(was.ok ? 'ok' : null); setText(el, was.text); el.className = was.cls; }
    if (picoboot)
      showError(tr('Upload failed'),
        `<p>${escHtml(errText(err))}</p>` +
        (touched ? tr('<p>The AWE32 data on the board may be partly written — write it ' +
                      'again before rebooting the board.</p>') : ''));
  } finally {
    linkBusy = false;
    setUploadsEnabled(true);
    renderAwe32Note();
  }
}

showLedView();             // the menu of the page's LED, as this browser keeps it
