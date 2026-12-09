// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// midi_smoke.mjs: runs the production firmware binary (fw/rp2040/tierb,
// TinyUSB USB-MIDI to the uart1 link at 4.096 Mbaud) in rp2040js.
//
// Host side mirrors the package's USBCDC enumeration flow, but hunts for the
// MIDIStreaming interface: reset -> SET_ADDRESS -> GET_DESCRIPTOR(config) ->
// SET_CONFIGURATION -> stream USB-MIDI 4-byte events on the bulk OUT endpoint.
// PASS = the exact raw MIDI bytes appear on uart1 TX (GP4, the FPGA link).
// After the USB stream, DIN-jack bytes with running status go into uart0 RX
// (GP17, the jack); the firmware's 3-source merger must send them with an
// explicit status byte per message. The flash holds no manifest, so no
// persona boots and the firmware goes straight to the USB loop.
//
// This check does not pass with the current firmware: USB runs on core 1,
// and rp2040js emulates core 0 only, with no inter-core FIFO, so core 0
// waits forever in multicore_launch_core1(). See README.md.
//
//   node midi_smoke.mjs ../../fw/rp2040/tierb/build/rl_tierb.uf2
// =============================================================================
import { readFileSync } from 'fs';
import { bootromB1 } from './bootrom.mjs';
import {
  RP2040, Simulator,
  DataDirection, DescriptorType, SetupRecipient, SetupType,
  createSetupPacket, getDescriptorPacket, setDeviceAddressPacket,
  setDeviceConfigurationPacket,
} from 'rp2040js';

const uf2Path = process.argv[2] ?? '../../fw/rp2040/tierb/build/rl_tierb.uf2';

// ---- load UF2 into flash ----------------------------------------------------
function loadUF2(path, rp2040) {
  const uf2 = readFileSync(path);
  let blocks = 0;
  for (let off = 0; off + 512 <= uf2.length; off += 512) {
    if (uf2.readUInt32LE(off) !== 0x0a324655) continue;      // "UF2\n"
    const target = uf2.readUInt32LE(off + 12);
    const size = uf2.readUInt32LE(off + 16);
    const flashOff = target - 0x10000000;
    if (flashOff < 0 || flashOff + size > rp2040.flash.length) continue;
    rp2040.flash.set(uf2.subarray(off + 32, off + 32 + size), flashOff);
    blocks++;
  }
  return blocks;
}

const sim = new Simulator();
const rp2040 = sim.rp2040;
// bootrom FIRST — loadBootrom() resets the chip and blank-fills flash
rp2040.loadBootrom(bootromB1);
console.log(`loaded ${loadUF2(uf2Path, rp2040)} UF2 blocks`);
rp2040.core.VTOR = 0x10000100;   // boot2 does this on real silicon
rp2040.core.SP = rp2040.flashView.getUint32(0x100, true);
rp2040.core.PC = rp2040.flashView.getUint32(0x104, true) & ~1;

// ---- observe uart1 TX (GP4 -> FPGA_UART_RX, per the card pinout) ------------
const uartBytes = [];
rp2040.uart[1].onByte = (b) => uartBytes.push(b);

// ---- USB-MIDI host ----------------------------------------------------------
const MIDI_EVENTS = [
  [0x09, 0x90, 60, 100],
  [0x09, 0x90, 64, 100],
  [0x09, 0x90, 67, 100],
  [0x0c, 0xc0, 19, 0],
  [0x08, 0x80, 60, 0],
];
// The jack stream uses running status: one 0x91, three note pairs.
const JACK_BYTES = [0x91, 45, 96, 47, 97, 49, 98];
const JACK_EXPECT = [0x91, 45, 96, 0x91, 47, 97, 0x91, 49, 98];
const EXPECT = [...MIDI_EVENTS.flatMap((e) => e.slice(1, e[0] === 0x0c ? 3 : 4)),
                ...JACK_EXPECT];

const usb = rp2040.usbCtrl;
let descriptorsSize = null;
const descriptors = [];
let outEp = -1, inEp = -1;
let configured = false;
const txQueue = [];

function findMidiEndpoints(desc) {
  let inMidi = false;
  const r = { in: -1, out: -1 };
  for (let i = 0; i < desc.length && desc[i] >= 2; i += desc[i]) {
    const type = desc[i + 1];
    if (type === DescriptorType.Interface && desc[i] === 9)
      inMidi = desc[i + 5] === 0x01 && desc[i + 6] === 0x03;   // AUDIO/MIDISTREAMING
    if (inMidi && type === DescriptorType.Endpoint) {
      const addr = desc[i + 2];
      if ((desc[i + 3] & 0x3) === 2) {                          // bulk
        if (addr & 0x80) r.in = addr & 0xf; else r.out = addr & 0xf;
      }
    }
  }
  return r;
}

usb.onUSBEnabled = () => usb.resetDevice();
usb.onResetReceived = () => usb.sendSetupPacket(setDeviceAddressPacket(1));
usb.onEndpointWrite = (endpoint, buffer) => {
  if (endpoint === 0 && buffer.length === 0) {
    if (descriptorsSize == null)
      usb.sendSetupPacket(getDescriptorPacket(DescriptorType.Configration, 9));
    else if (!configured) {
      configured = true;
      console.log(`enumerated: MIDI bulk out=EP${outEp} in=EP${inEp} — streaming events`);
      for (const e of MIDI_EVENTS) txQueue.push(...e);
      // after the USB burst has time to drain, feed the DIN jack (uart0 RX)
      setTimeout(() => {
        for (const b of JACK_BYTES) rp2040.uart[0].feedByte(b);
      }, 1500);
    }
  } else if (endpoint === 0 && buffer.length > 1) {
    if (buffer.length === 9 && buffer[1] === DescriptorType.Configration && descriptorsSize == null) {
      descriptorsSize = (buffer[3] << 8) | buffer[2];
      usb.sendSetupPacket(getDescriptorPacket(DescriptorType.Configration, descriptorsSize));
    } else if (descriptorsSize != null && descriptors.length < descriptorsSize) {
      descriptors.push(...buffer);
      if (descriptors.length >= descriptorsSize) {
        ({ in: inEp, out: outEp } = findMidiEndpoints(descriptors));
        if (outEp < 0) { console.log('FAIL: no MIDIStreaming bulk OUT endpoint'); process.exit(1); }
        usb.sendSetupPacket(setDeviceConfigurationPacket(1));
      }
    }
  }
};
usb.onEndpointRead = (endpoint, size) => {
  if (endpoint === outEp) {
    const n = Math.min(size, txQueue.length);
    usb.endpointReadDone(endpoint, new Uint8Array(txQueue.splice(0, n)));
  }
};

// ---- run + verdict ----------------------------------------------------------
sim.execute();
const t0 = Date.now();
const poll = setInterval(() => {
  const done = uartBytes.length >= EXPECT.length;
  if (done || Date.now() - t0 > 20000) {
    clearInterval(poll);
    sim.stop();
    console.log(`uart1 rx (${uartBytes.length}):`, uartBytes.map((b) => b.toString(16)).join(' '));
    console.log(`expected (${EXPECT.length}):    `, EXPECT.map((b) => b.toString(16)).join(' '));
    const pass = done && EXPECT.every((b, i) => uartBytes[i] === b);
    console.log(pass ? '*** RP2040JS-MIDI-SMOKE PASS ***' : '*** RP2040JS-MIDI-SMOKE FAIL ***');
    process.exit(pass ? 0 : 1);
  }
}, 200);
