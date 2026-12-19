#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_capture.py — bit-exact audio capture from the Rollin' Llama over USB.

The card streams its DAC-bound 32 kHz / 16-bit stereo frames over a vendor
bulk interface (class 0xFF) as the same packets the FPGA puts on the service
link (hdl/card/rl_audio_stream.sv):

  0xA6 audio      137 B: seq, flags, sidx (LE32), 32 frames {l,r} LE16, CRC-16
  0xA7 checkpoint  31 B: seq, flags, sidx, window hash, running hash,
                         hash frame count, overrun count, CRC-16
  0xA9 display     72 B: front-panel LCD writes (rl_disp_stream; counted, not decoded here)
  0xA8 info         9 B: (RP2040-injected, once a second) seq, persona
                         telemetry fmt (bit 7: the frames are tapped after
                         the vintage output stage), frame rate x100 LE32,
                         CRC-16 — the
                         WAV's sample rate comes from here (mk2: 33,103.45 Hz,
                         the others 32 kHz); --rate overrides it

Every packet is CRC-checked; seq gaps (USB-side loss), sidx gaps and the
overrun flag (card-side loss) are counted; every window hash is recomputed
from the received frames and compared, which proves the captured samples
bit-exact from any join point. The running hash uses audio_hash's
first-non-zero convention, so a capture started before playback also
equals the card's own telemetry hash and the sim goldens for that piece.

That holds for the unfiltered frames. With the running persona's vintage
output stage on, the stream carries the filtered signal, as the DAC does: the
hashes still prove that the capture is what the card sent, but they are not
the telemetry hash or the goldens. Such a capture is reported as FILTERED,
never as BIT-EXACT. Firmware from before the fmt bit cannot say so.
Exit status: 0 bit-exact, 1 not verified, 2 filtered.

    python3 tools/rl_capture.py out.wav [--seconds N] [--golden HEX]

Needs pyusb (pip install pyusb) and libusb (brew install libusb).
"""
import argparse
import bisect
import struct
import sys
import time
import wave

# Packets the card can hold while nobody reads — the class TX FIFO (16 KB /
# 137 B = ~120) plus the core-0 -> core-1 hand-off ring (64) — with margin:
# seq discontinuities inside the first this-many packets are the stale
# backlog joining the live stream, not loss.
JOIN_WINDOW = 256

try:
    import usb.core
    import usb.util
except ImportError:
    sys.exit("pyusb missing: pip install pyusb  (and: brew install libusb)")

VID, PID = 0x2E8A, 0x10AA
AU_LEN, CK_LEN, INFO_LEN, DISP_LEN, WIN = 137, 31, 9, 72, 1024
M64 = (1 << 64) - 1


def crc16(data):
    c = 0xFFFF
    for b in data:
        c ^= b << 8
        for _ in range(8):
            c = ((c << 1) ^ 0x1021) & 0xFFFF if c & 0x8000 else (c << 1) & 0xFFFF
    return c


def s32(v):
    return v & 0xFFFFFFFF


def fold(h, l, r, n):
    """audio_hash: rotl64(h,1) ^ ({sext32(l), sext32(r)} + n)"""
    lr = (s32(l) << 32) | s32(r)
    return (((h << 1) | (h >> 63)) & M64) ^ ((lr + n) & M64)


class Verifier:
    def __init__(self):
        self.seq = None
        self.seq_gaps = 0
        self.sidx_next = None
        self.sidx_gaps = 0
        self.overrun_pkts = 0
        self.bad_crc = 0
        self.frames = []            # (l, r) signed
        # window hash: valid only once we have seen a window start
        self.win_h, self.win_n, self.win_armed = 0, 0, False
        self.win_ok = self.win_bad = self.win_skipped = 0
        # running hash (first-non-zero convention)
        self.run_h, self.run_n, self.heard = 0, 0, False
        self.run_ok = self.run_bad = self.run_late = 0
        self.last_ck = None
        self.card_overrun = 0
        self.pkts = 0               # packets seen (join-gap forgiveness window)
        self.joined = False
        self.rate = None            # from the 0xA8 info packet (Hz, float)
        self.disp_pkts = 0          # 0xA9 front-panel packets seen
        self.disp_lines = []        # --disp: rl_displog-format lines (time_ns tick rs byte)
        self.disp_seq = None; self.disp_gaps = 0; self.disp_overrun = 0; self.disp_writes = 0
        self.disp_t = None          # unwrapped tick (the packet ts is 16-bit, 8.192 s)
        self.fmt = None
        self.post = None            # from 0xA8: True if any frame kept may be post-stage

    def _seq(self, s):
        self.pkts += 1
        if self.seq is not None and s != (self.seq + 1) & 0xFF:
            if self.pkts <= JOIN_WINDOW:
                # stale USB-FIFO backlog -> live stream. The backlog is what
                # survived a full FIFO while nobody read (orphaned small
                # checkpoints between dropped audio packets), so it can hold
                # several discontinuities: every gap inside the join window
                # restarts the capture at that point.
                self.joined = True
                self.sidx_next = None
                self.frames = []
                self.post = None
                self.run_h, self.run_n, self.heard = 0, 0, False
                # the display packets seen so far came from the same stale
                # backlog (possibly even from the previous persona)
                self.disp_lines = []; self.disp_writes = 0; self.disp_t = None; self.disp_seq = None
            else:
                self.seq_gaps += 1
            self.win_armed = False       # a hole makes the window unverifiable
        self.seq = s

    def audio(self, pk):
        self._seq(pk[1])
        if pk[2] & 1:
            self.overrun_pkts += 1
        sidx = struct.unpack_from('<I', pk, 3)[0]
        if self.sidx_next is not None and sidx != self.sidx_next:
            self.sidx_gaps += 1
            self.win_armed = False
        if sidx % WIN == 0:
            self.win_h, self.win_n, self.win_armed = 0, 0, True
        for i in range(32):
            l, r = struct.unpack_from('<hh', pk, 7 + 4 * i)
            self.frames.append((l, r))
            if self.win_armed:
                self.win_h = fold(self.win_h, l, r, self.win_n)
                self.win_n += 1
            if self.heard or l != 0 or r != 0:
                self.run_h = fold(self.run_h, l, r, self.run_n)
                self.run_n += 1
                self.heard = True
        self.sidx_next = sidx + 32

    def info(self, pk):
        self.fmt = pk[2] & 0x7F
        self.post = bool(self.post) or bool(pk[2] & 0x80)
        self.rate = struct.unpack_from('<I', pk, 3)[0] / 100.0

    def disp(self, pk):
        # [A9][seq][flags][count][ts LE16] 32 x {delta7|rs, byte} [CRC16]; ts in 125 us ticks
        self.disp_pkts += 1
        seq, flags, cnt = pk[1], pk[2], pk[3]
        gap = self.disp_seq is not None and seq != (self.disp_seq + 1) & 0xFF
        if gap:
            self.disp_gaps += 1
        self.disp_seq = seq
        if flags & 1:
            self.disp_overrun += 1
        ts = struct.unpack_from('<H', pk, 4)[0]
        # unwrap: packets arrive in order, never more than 8 s apart in practice
        t = ts if self.disp_t is None else self.disp_t + ((ts - self.disp_t) & 0xFFFF)
        self.disp_t = t
        self.disp_lines.append('# pkt seq %d count %d flags %02x ts %d%s\n'
                               % (seq, cnt, flags, ts, '  SEQ GAP' if gap else ''))
        for k in range(min(cnt, 32)):
            ctl, data = pk[6 + 2 * k], pk[7 + 2 * k]
            t += ctl >> 1
            self.disp_writes += 1
            self.disp_lines.append('%d %d %d %02x\n' % (t * 125000, t, ctl & 1, data))

    def ckpt(self, pk):
        self._seq(pk[1])
        sidx, wh, rh, hf, ov = struct.unpack_from('<IQQIH', pk, 3)
        self.card_overrun = ov
        self.last_ck = (sidx, wh, rh, hf, ov)
        if self.win_armed and self.win_n == WIN:
            if wh == self.win_h:
                self.win_ok += 1
            else:
                self.win_bad += 1
        else:
            self.win_skipped += 1
        if hf == self.run_n:
            if rh == self.run_h:
                self.run_ok += 1
            else:
                self.run_bad += 1
        elif hf > self.run_n:
            self.run_late += 1          # joined after playback began
        self.win_armed = False          # next window arms at sidx % WIN == 0


def open_card():
    # Windows has no system libusb: the libusb-package wheel (pip install
    # libusb-package) bundles the DLL; use it when present.
    backend = None
    try:
        import libusb_package
        backend = libusb_package.get_libusb1_backend()
    except ImportError:
        pass
    dev = usb.core.find(idVendor=VID, idProduct=PID, backend=backend)
    if dev is None:
        sys.exit("no Rollin' Llama on USB (is it in normal mode, not BOOTSEL?)")
    cfg = dev.get_active_configuration()
    for intf in cfg:
        if intf.bInterfaceClass == 0xFF:
            ep_in = next(e for e in intf if usb.util.endpoint_direction(e.bEndpointAddress)
                         == usb.util.ENDPOINT_IN)
            try:
                if dev.is_kernel_driver_active(intf.bInterfaceNumber):
                    dev.detach_kernel_driver(intf.bInterfaceNumber)
            except (NotImplementedError, usb.core.USBError):
                pass
            usb.util.claim_interface(dev, intf.bInterfaceNumber)
            return dev, intf, ep_in
    sys.exit("no capture interface on this card — it is switched off in the settings "
             "(enable it in the web flasher, Settings card), or the firmware predates it")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('out', help='output .wav (32 kHz, 16-bit stereo)')
    ap.add_argument('--seconds', type=float, default=0, help='stop after N s (default: Ctrl-C)')
    ap.add_argument('--golden', help='expected running hash (16 hex) for the piece played from silence')
    ap.add_argument('--rate', type=float, help='override the WAV sample rate (Hz); default from the card')
    ap.add_argument('--disp', metavar='LOG', help='write the 0xA9 front-panel writes as an rl_displog.py log (time from the 125 us ticks, mod 8.192 s)')
    a = ap.parse_args()

    dev, intf, ep_in = open_card()
    # Capture first, verify afterwards: the read loop only moves bytes, so the
    # host never falls behind the stream (per-frame hashing in Python cannot
    # keep up with 32 kHz in real time and would overflow the card's USB FIFO).
    chunks = []
    stamps = []                 # (arrival time, bytes so far): real-time rate check
    t0 = time.time()
    t0p = time.perf_counter()   # stamps use perf_counter: time.time() can tick
                                # only every ~15.6 ms on Windows
    last_report = t0
    name = dev.product or "Rollin' Llama"
    print(f"capturing from {name} — Ctrl-C to stop")
    total = 0
    try:
        while True:
            try:
                d = ep_in.read(16384, timeout=200)
                if len(d):
                    chunks.append(bytes(d)); total += len(d)
                    stamps.append((time.perf_counter(), total))
            except usb.core.USBTimeoutError:
                pass
            now = time.time()
            if now - last_report >= 1.0:
                last_report = now
                print(f"\r{now - t0:6.1f} s  {total / 1024:8.0f} KB", end='', flush=True)
            if a.seconds and now - t0 >= a.seconds:
                break
    except KeyboardInterrupt:
        pass
    finally:
        usb.util.release_interface(dev, intf.bInterfaceNumber)
    print()

    v = Verifier()
    au_end = []                 # byte offset just past each good audio packet
    buf = bytearray(b''.join(chunks))
    pos = 0
    while pos < len(buf):
        s_ = buf[pos]
        n = AU_LEN if s_ == 0xA6 else CK_LEN if s_ == 0xA7 else INFO_LEN if s_ == 0xA8 else DISP_LEN if s_ == 0xA9 else 0
        if n == 0:
            pos += 1
            continue
        if pos + n > len(buf):
            break
        pk = bytes(buf[pos:pos + n])
        if crc16(pk[:-2]) != struct.unpack_from('<H', pk, n - 2)[0]:
            v.bad_crc += 1
            pos += 1
            continue
        pos += n
        if s_ == 0xA6:
            au_end.append(pos)
        (v.audio if s_ == 0xA6 else v.ckpt if s_ == 0xA7 else v.info if s_ == 0xA8 else v.disp)(pk)

    rate = a.rate or v.rate
    if rate is None:
        print("WARNING: no rate info from the card (old firmware?) — assuming 32000 Hz; use --rate")
        rate = 32000.0
    pcm = b''.join(struct.pack('<hh', l, r) for l, r in v.frames)
    with wave.open(a.out, 'wb') as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(int(round(rate)))
        w.writeframes(pcm)
    # read the file back: the hash chain proves the frames in memory, this
    # proves the file holds exactly those frames
    with wave.open(a.out, 'rb') as w:
        back = w.readframes(w.getnframes())
        file_ok = (back == pcm and w.getframerate() == int(round(rate))
                   and w.getnchannels() == 2 and w.getsampwidth() == 2)
    import hashlib
    pcm_sha1 = hashlib.sha1(pcm).hexdigest()

    print(f"wrote {a.out}: {len(v.frames)} frames ({len(v.frames)/rate:.2f} s at {rate:g} Hz"
          f"{'' if a.rate else f', persona fmt 0x{v.fmt:02x}' if v.fmt is not None else ''})")
    print(f"  file      : {'read back identical' if file_ok else 'READ-BACK MISMATCH'}, PCM sha1 {pcm_sha1}")
    if rate != int(round(rate)):
        print(f"  note      : WAV header holds the integer rate {int(round(rate))} (true rate {rate:.2f} Hz)")
    # seq counts every FPGA packet; sidx only audio frames. A seq gap with no
    # sidx gap is a dropped checkpoint/info packet at the USB FIFO — no audio
    # lost, one window merely goes unverifiable.
    # Real-time check: frames the card delivered per second of wall clock,
    # measured after the first 5 s so the FIFO backlog at the join doesn't
    # count. A persona that keeps up delivers its nominal rate (32000, or
    # 33103.45 for the mk2); a markedly lower figure means the card itself
    # produced fewer frames than real time needs (the DAC FIFO and every
    # downstream consumer, USB audio included, then run short).
    # Counts the audio packets that arrived between the first stamp after 5 s
    # and the last one (by their byte offsets), so a backlog delivered at the
    # start does not dilute the figure. Needs at least 0.5 s between them.
    late = [(t, b) for t, b in stamps if t - t0p >= 5.0]
    if len(late) >= 2 and au_end:
        (ta, ba), (tb, bb) = late[0], late[-1]
        if tb - ta >= 0.5:
            n_au = bisect.bisect_right(au_end, bb) - bisect.bisect_right(au_end, ba)
            eff = n_au * 32 / (tb - ta)
            print(f"  real time : {eff:,.0f} frames/s delivered over {tb - ta:.1f} s of wall clock "
                  f"= {eff / rate * 100:.1f} % of the nominal {rate:g} Hz")
    lost_ck = v.seq_gaps if v.sidx_gaps == 0 else '?'
    print(f"  transport : crc errors {v.bad_crc}, USB packet gaps {v.seq_gaps}"
          f"{f' (non-audio packets only, no frames lost)' if v.seq_gaps and v.sidx_gaps == 0 else ''}")
    print(f"  card side : overrun-flagged packets {v.overrun_pkts}, overrun count {v.card_overrun}, "
          f"audio frame gaps {v.sidx_gaps}")
    print(f"  display   : {v.disp_pkts} front-panel packets (0xA9), {v.disp_writes} writes, "
          f"seq gaps {v.disp_gaps}, overrun-flagged {v.disp_overrun}" + (f" -> {a.disp}" if a.disp else ""))
    if a.disp:
        with open(a.disp, 'w') as f:
            f.writelines(v.disp_lines)
    print(f"  windows   : {v.win_ok} verified, {v.win_bad} MISMATCH, {v.win_skipped} unverifiable "
          f"(partial at the ends{', or a lost checkpoint' if v.seq_gaps else ''})")
    print(f"  running   : {v.run_ok} match, {v.run_bad} MISMATCH, {v.run_late} joined-late; "
          f"final {v.run_h:016x} over {v.run_n} frames")
    if v.run_late and not v.run_ok:
        print("  note      : joined-late = the card's running hash began before this capture "
              "(persona already played); for an absolute hash boot the persona, start "
              "capturing, then play. Window hashes above still prove every sample.")
    if v.run_n == 0:
        print("  note      : no non-silent audio in this capture (running hash never started)")
    # Bit-exact = every audio frame present, every verifiable window and running
    # checkpoint matched, file on disk identical. Lost non-audio packets don't
    # touch the samples.
    ok = (v.bad_crc == 0 and v.win_bad == 0 and v.run_bad == 0 and v.sidx_gaps == 0
          and file_ok and (v.win_ok > 0 or v.frames == []))
    if a.golden:
        g = int(a.golden, 16)
        print(f"  golden    : {'MATCH' if g == v.run_h else 'MISMATCH'} ({a.golden})")
        ok = ok and g == v.run_h
    if v.post:
        print("  stage     : the vintage output stage is on (or the tap is set behind it): these are "
              "the filtered frames, not the ones the goldens and the telemetry hash cover")
    if ok and v.post is None and not a.golden:
        print("  stage     : no info packet from the card, so it is unknown whether this is the "
              "filtered signal; capture for more than a second")
        ok = False
    if not ok:
        print("NOT VERIFIED — see above")
    elif v.post:
        print("FILTERED — complete, but after the output stage; switch the stage off for a bit-exact capture")
    else:
        print("BIT-EXACT")
    sys.exit(1 if not ok else 2 if v.post else 0)


if __name__ == '__main__':
    main()
