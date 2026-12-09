#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_suite.py — write the "suite" test piece as a Standard MIDI File.

suite is the long SC-55 test piece: about 90 s of original music on eight
melodic channels plus drums. It changes programs, drum sets and tempo
mid-song, uses sustain, pitch bend, modulation, an RPN and an NRPN, two GS
SysEx messages and volume ramps, and its densest bars ask for more notes
than the SC-55 has voices. The music is generated here so that the pack in
sim/synth/ref_data/suite can be rebuilt from source:

  python3 tools/rl_suite.py suite.mid --pack sim/synth/ref_data/suite/midi.bin

--pack converts with rl_mid2pack.py's defaults (GS reset at step 0, song at
15 s) and checks that the pack fits the mk1 core's slot 5: at most 17482
records (sc55mk1_core EV_CNT) with the last event by 106 s, so the decay
is still inside the hashed 7138494 frames (EXP_FRAMES, 111.5 s at
64000 frames/s).

usage: rl_suite.py out.mid [--pack out.bin]
"""
import argparse
import os
import struct
import sys

DIV = 480                        # ticks per quarter note
BAR = 4 * DIV
PICKUP = 2 * DIV                 # setup messages first, music one bar-half later

SLOT5_RECORDS = 17482            # sc55mk1_core EV_CNT[5]
LAST_EVENT_MS = 106000.0         # pack time; EXP_FRAMES[5] ends at ~111500 ms

# channels (0-based); 9 is the GS drum part
BASS, KEYS, PAD, LEAD, ARP, COUNTER, BRASS, CHOIR, DRUMS = 0, 1, 2, 3, 4, 5, 6, 7, 9

# drum notes (GM map)
KICK, SNARE, CLAP, CHAT, OHAT, CRASH, RIDE = 36, 38, 39, 42, 46, 49, 51
TOM_HI, TOM_MID, TOM_LO, TOM_FLOOR = 50, 47, 45, 41

MINOR, MAJOR, DOM7 = (0, 3, 7), (0, 4, 7), (0, 4, 7, 10)


def chord(name):
    """'Dm', 'Bb', 'A7', 'F#m' -> (root pitch class, intervals)."""
    pcs = dict(C=0, D=2, E=4, F=5, G=7, A=9, B=11)
    root = pcs[name[0]]
    rest = name[1:]
    if rest.startswith("#"):
        root, rest = root + 1, rest[1:]
    elif rest.startswith("b"):
        root, rest = root - 1, rest[1:]
    shape = {"": MAJOR, "m": MINOR, "7": DOM7}[rest]
    return root % 12, shape


def voicing(name, low, count):
    """count chord tones stacked upward from the first one at or above low."""
    root, shape = chord(name)
    tones = []
    n = low
    while len(tones) < count:
        if (n - root) % 12 in shape:
            tones.append(n)
        n += 1
    return tones


def bass_note(name, octave_c=36):
    root, _ = chord(name)
    n = octave_c + root
    return n if n >= 33 else n + 12


class Song:
    def __init__(self):
        self.ev = {}             # track -> [(tick, order, bytes)]
        self.tempo = []          # (tick, bpm)

    def put(self, trk, tick, data, order=1):
        self.ev.setdefault(trk, []).append((int(tick), order, bytes(data)))

    def cc(self, ch, tick, num, val):
        self.put(ch + 1, tick, (0xB0 | ch, num, val))

    def prog(self, ch, tick, p):
        self.put(ch + 1, tick, (0xC0 | ch, p))

    def bend(self, ch, tick, val):
        self.put(ch + 1, tick, (0xE0 | ch, val & 0x7F, val >> 7))

    def note(self, ch, tick, dur, n, vel):
        # note-offs sort before note-ons at the same tick (order 0)
        self.put(ch + 1, tick, (0x90 | ch, n, vel))
        self.put(ch + 1, tick + dur, (0x80 | ch, n, 0x40), order=0)

    def sysex_gs(self, tick, addr, data):
        body = bytes(addr) + bytes(data)
        csum = (128 - sum(body) % 128) % 128
        payload = bytes((0x41, 0x10, 0x42, 0x12)) + body + bytes((csum, 0xF7))
        self.put(0, tick, b"\xF0" + vlq(len(payload)) + payload, order=2)

    def set_tempo(self, tick, bpm):
        self.tempo.append((int(tick), bpm))

    def smf(self):
        out = bytearray(b"MThd" + struct.pack(">IHHH", 6, 1, 1 + 16, DIV))
        meta = [(t, 0, b"\xFF\x51\x03" + struct.pack(">I", round(60e6 / bpm))[1:])
                for t, bpm in self.tempo]
        for trk in range(17):
            evs = sorted(self.ev.get(trk, []) + (meta if trk == 0 else []),
                         key=lambda e: (e[0], e[1]))
            body, last = bytearray(), 0
            for tick, _order, data in evs:
                body += vlq(tick - last) + data
                last = tick
            body += vlq(0) + b"\xFF\x2F\x00"
            out += b"MTrk" + struct.pack(">I", len(body)) + body
        return bytes(out)


def vlq(v):
    b = [v & 0x7F]
    v >>= 7
    while v:
        b.append(0x80 | (v & 0x7F))
        v >>= 7
    return bytes(reversed(b))


# ---------------------------------------------------------------------------
# The form. One chord per bar; the bridge and the climax move to E minor.
# ---------------------------------------------------------------------------
VERSE = ["Dm", "Bb", "F", "C"]
CHORUS = ["Bb", "C", "Dm", "Dm", "Gm", "C", "F", "A7"]
BRIDGE = ["Em", "C", "G", "D", "Am", "B7"]
CLIMAX = ["Em", "C", "G", "D", "Em", "C", "G", "D"]
OUTRO = ["Am", "B7", "C", "B7"]

SECTIONS = [                     # (name, chords, bpm)
    ("intro", VERSE[:2], 120),
    ("verse", VERSE + VERSE, 120),
    ("chorus", CHORUS, 120),
    ("verse2", VERSE, 120),
    ("bridge", BRIDGE, 100),
    ("climax", CLIMAX, 128),
    ("outro", OUTRO, 116),
    ("end", ["Em"], 84),
]

# lead lines: (beat, length in beats, note) per bar
CHORUS_LEAD = [
    [(0, 1, 77), (1, .5, 74), (1.5, .5, 77), (2, 2, 82)],
    [(0, 1.5, 81), (1.5, .5, 79), (2, 1, 76), (3, 1, 72)],
    [(0, 3, 74), (3, 1, 77)],
    [(0, .5, 76), (.5, .5, 77), (1, .5, 76), (1.5, .5, 74), (2, 2, 69)],
    [(0, 1, 79), (1, 1, 82), (2, 1, 86), (3, .5, 84), (3.5, .5, 82)],
    [(0, 2, 81), (2, 1, 79), (3, 1, 76)],
    [(0, 1.5, 77), (1.5, .5, 79), (2, 2, 81)],
    [(0, 2, 85), (2, 1, 88), (3, 1, 81)],
]
VERSE2_LEAD = [
    [(0, 1, 74), (1, 1, 76), (2, 2, 77)],
    [(0, 2, 74), (2, 2, 70)],
    [(0, 1, 72), (1, 1, 74), (2, 1, 72), (3, 1, 69)],
    [(0, 4, 67)],
]
VERSE2_COUNTER = [
    [(0, 2, 69), (2, 2, 65)],
    [(0, 2, 62), (2, 2, 65)],
    [(0, 2, 72), (2, 2, 69)],
    [(0, 4, 67)],
]
BRIDGE_LEAD = [                  # trumpet; every note slides up into pitch
    [(0, 4, 71)],
    [(0, 2, 72), (2, 2, 76)],
    [(0, 4, 74)],
    [(0, 2, 78), (2, 2, 81)],
    [(0, 4, 76)],
    [(0, 2, 75), (2, 2, 78)],
]
CLIMAX_LEAD = [
    [(0, 1, 83), (1, .5, 79), (1.5, .5, 83), (2, 2, 88)],
    [(0, 1, 88), (1, .5, 86), (1.5, .5, 84), (2, 2, 79)],
    [(0, 1.5, 86), (1.5, .5, 83), (2, 1, 79), (3, 1, 83)],
    [(0, 3, 81), (3, 1, 78)],
    [(0, 1, 83), (1, .5, 79), (1.5, .5, 83), (2, 2, 88)],
    [(0, 1, 88), (1, .5, 86), (1.5, .5, 84), (2, 1, 79), (3, 1, 76)],
    [(0, 1.5, 79), (1.5, .5, 81), (2, 1, 83), (3, 1, 86)],
    [(0, 1, 81), (1, 1, 86), (2, 2, 90)],
]
CLIMAX_COUNTER = [
    [(0, 2, 67), (2, 2, 71)],
    [(0, 2, 72), (2, 2, 67)],
    [(0, 2, 71), (2, 2, 74)],
    [(0, 2, 69), (2, 2, 66)],
]


def build():
    s = Song()
    q = DIV

    # ---- setup at tick 0 -------------------------------------------------
    s.set_tempo(0, 120)
    s.sysex_gs(0, (0x40, 0x01, 0x30), (0x04,))    # reverb macro: Hall 2
    s.sysex_gs(0, (0x40, 0x01, 0x38), (0x02,))    # chorus macro: Chorus 3
    setup = [  # ch, program, volume, pan, reverb, chorus
        (BASS, 33, 100, 64, 20, 0),
        (KEYS, 0, 92, 50, 50, 20),
        (PAD, 89, 70, 78, 80, 60),
        (LEAD, 80, 88, 64, 60, 30),
        (ARP, 46, 76, 92, 70, 10),
        (COUNTER, 40, 80, 38, 70, 20),
        (BRASS, 61, 84, 70, 50, 10),
        (CHOIR, 52, 76, 58, 90, 40),
        (DRUMS, 0, 100, 64, 40, 0),
    ]
    for ch, p, vol, pan, rev, cho in setup:
        s.cc(ch, 0, 0, 0)                  # bank select MSB
        s.prog(ch, 0, p)
        s.cc(ch, 0, 7, vol)
        s.cc(ch, 0, 10, pan)
        s.cc(ch, 0, 91, rev)
        s.cc(ch, 0, 93, cho)
    # lead pitch-bend range: 4 semitones (RPN 0)
    for num, val in ((101, 0), (100, 0), (6, 4), (38, 0), (101, 127), (100, 127)):
        s.cc(LEAD, 0, num, val)

    # ---- walk the form ---------------------------------------------------
    tick = PICKUP
    bar_no = 0
    for name, chords, bpm in SECTIONS:
        if name == "outro":
            # ritardando: a tempo change on every beat of the section
            for k in range(4 * len(chords)):
                s.set_tempo(tick + k * q, bpm - 2 * k)
        else:
            s.set_tempo(tick, bpm)
        sec_start = tick

        # section-start changes
        if name == "verse2":
            s.prog(KEYS, tick - 1, 4)          # piano -> electric piano 1
            s.prog(LEAD, tick - 1, 73)         # square lead -> flute
        if name == "bridge":
            s.prog(KEYS, tick - 1, 48)         # strings
            s.prog(LEAD, tick - 1, 56)         # trumpet
            s.prog(DRUMS, tick - 1, 40)        # brush kit
            # NRPN: vibrato rate +16 on the lead (GS NRPN 01 08)
            for num, val in ((99, 1), (98, 8), (6, 80), (101, 127), (100, 127)):
                s.cc(LEAD, tick - 1, num, val)
        if name == "climax":
            s.prog(LEAD, tick - 1, 81)         # saw lead
            s.prog(DRUMS, tick - 1, 16)        # power kit
            s.prog(ARP, tick - 1, 11)          # vibraphone
            s.cc(LEAD, tick - 1, 1, 0)
        if name == "outro":
            s.prog(DRUMS, tick - 1, 0)

        for i, ch_name in enumerate(chords):
            t = sec_start + i * BAR
            last_bar = (i == len(chords) - 1)
            bass = bass_note(ch_name)

            # pad: whole-note chord, expression swell in the intro
            if name in ("intro", "verse", "chorus", "verse2", "climax", "outro"):
                for n in voicing(ch_name, 57, 4):
                    s.note(PAD, t, BAR - 10, n, 72)
                if name == "intro":
                    for k in range(8):
                        s.cc(PAD, t + k * q // 2, 11, 60 + k * 8)

            # arpeggio: 8ths over two octaves, 16ths in the climax
            if name in ("intro", "verse", "verse2", "climax"):
                tones = voicing(ch_name, 62, 6)
                pattern = tones + tones[-2:0:-1]
                step = q // 4 if name == "climax" else q // 2
                for k in range(BAR // step):
                    if name == "climax" and k % 4 == 3:
                        continue
                    s.note(ARP, t + k * step, step - 20, pattern[k % len(pattern)],
                           84 if k % 4 == 0 else 64)

            # keys: half-note chords with a pedal per bar (piano, EP),
            # whole notes when the channel plays strings
            if name in ("verse", "chorus", "verse2"):
                s.cc(KEYS, t, 64, 0)
                s.cc(KEYS, t + 10, 64, 127)
                for half in (0, 2):
                    for n in voicing(ch_name, 52, 5):
                        s.note(KEYS, t + half * q, 2 * q - 30, n, 80 if half == 0 else 68)
            elif name in ("bridge", "climax", "outro"):
                if i == 0 and name == "bridge":
                    s.cc(KEYS, t - 1, 64, 0)
                for n in voicing(ch_name, 48, 4) + [voicing(ch_name, 72, 1)[0]]:
                    s.note(KEYS, t, BAR - 10, n, 78)

            # bass
            if name in ("verse", "verse2", "chorus"):
                for k, off in enumerate((0, 0, 12, 0, 7, 0, 12, 10)):
                    s.note(BASS, t + k * q // 2, q // 2 - 40, bass + off,
                           100 if k % 2 == 0 else 80)
            elif name == "bridge":
                s.note(BASS, t, 3 * q, bass, 96)
                s.note(BASS, t + 3 * q, q - 20, bass + 7, 80)
            elif name == "climax":
                for k in range(8):
                    s.note(BASS, t + k * q // 2, q // 2 - 30,
                           bass + (12 if k in (3, 7) else 0), 110 if k % 2 == 0 else 90)
            elif name in ("outro", "end"):
                s.note(BASS, t, BAR - 20 if name == "outro" else 3 * BAR // 2, bass, 96)

            # lead lines
            lines = {"chorus": (LEAD, CHORUS_LEAD), "verse2": (LEAD, VERSE2_LEAD),
                     "bridge": (LEAD, BRIDGE_LEAD), "climax": (LEAD, CLIMAX_LEAD)}
            if name in lines:
                ch, line = lines[name]
                for beat, dur, n in line[i % len(line)]:
                    nt = t + round(beat * q)
                    if name == "bridge":
                        # slide up a whole tone into each note
                        for k in range(9):
                            s.bend(ch, nt + k * q // 16, 4096 + k * 512)
                        s.bend(ch, nt + 9 * q // 16, 8192)
                        # modulation swells on the long notes
                        if dur >= 4:
                            for k in range(6):
                                s.cc(ch, nt + q + k * q // 2, 1, k * 20)
                            s.cc(ch, nt + round(dur * q) - 20, 1, 0)
                    s.note(ch, nt, round(dur * q) - 24, n, 96)

            # counter melody
            if name == "verse2":
                for beat, dur, n in VERSE2_COUNTER[i]:
                    s.note(COUNTER, t + round(beat * q), round(dur * q) - 20, n, 70)
            elif name == "climax":
                for beat, dur, n in CLIMAX_COUNTER[i % 4]:
                    s.note(COUNTER, t + round(beat * q), round(dur * q) - 20, n, 84)

            # brass stabs on the offbeats
            if name in ("chorus", "climax"):
                for beat in (1.5, 3.5) if name == "chorus" else (0.5, 1.5, 3, 3.5):
                    for n in voicing(ch_name, 60, 3):
                        s.note(BRASS, t + round(beat * q), q // 4, n, 92)

            # choir
            if name in ("bridge", "climax", "outro"):
                for n in voicing(ch_name, 60, 3):
                    s.note(CHOIR, t, BAR - 10, n, 74)

            # drums
            def hit(beat, n, v, d=q // 8):
                s.note(DRUMS, t + round(beat * q), d, n, v)

            if name in ("verse", "verse2"):
                for b in (0, 2):
                    hit(b, KICK, 100)
                for b in (1, 3):
                    hit(b, SNARE, 96)
                for k in range(8):
                    hit(k / 2, CHAT, 80 if k % 2 == 0 else 56)
            elif name == "chorus":
                for b in (0, 1.5, 2, 3.5 if i % 2 else 2.75):
                    hit(b, KICK, 108)
                for b in (1, 3):
                    hit(b, SNARE, 104)
                    hit(b, CLAP, 70)
                for k in range(8):
                    hit(k / 2, OHAT if k == 7 else CHAT, 86 if k % 2 == 0 else 60)
                if i % 4 == 0:
                    hit(0, CRASH, 110, q)
            elif name == "bridge":
                hit(0, KICK, 90)
                hit(2, SNARE, 84)
                for b in range(4):
                    hit(b, RIDE, 70)
                if last_bar:
                    for k, n in enumerate((TOM_HI, TOM_HI, TOM_MID, TOM_MID,
                                           TOM_LO, TOM_LO, TOM_FLOOR, TOM_FLOOR)):
                        hit(2 + k / 4, n, 80 + 4 * k)
            elif name == "climax":
                for b in (0, 0.75, 2, 2.5):
                    hit(b, KICK, 116)
                for b in (1, 3):
                    hit(b, SNARE, 112)
                for k in range(8):
                    hit(k / 2, OHAT if k % 2 else CHAT, 88 if k % 2 == 0 else 72)
                if i % 2 == 0:
                    hit(0, CRASH, 116, q)
                if last_bar:
                    for k in range(8):
                        hit(2 + k / 4, SNARE, 70 + 6 * k)
            elif name == "outro":
                hit(0, KICK, 84)
                for b in range(4):
                    hit(b, RIDE, 64)
            elif name == "end":
                hit(0, KICK, 110)
                hit(0, CRASH, 116, BAR)

        if name == "end":
            # final chord, then everything fades out over the bar
            for n in voicing("Em", 52, 6):
                s.note(KEYS, tick, 3 * BAR // 2, n, 88)
            for n in voicing("Em", 64, 3):
                s.note(CHOIR, tick, 3 * BAR // 2, n, 80)
            for n in voicing("Em", 57, 4):
                s.note(PAD, tick, 3 * BAR // 2, n, 76)
            s.note(LEAD, tick, 3 * BAR // 2, 83, 90)
            for k in range(12):
                for ch, _p, vol, *_ in setup:
                    s.cc(ch, tick + q + k * q // 2, 7, vol * (11 - k) // 11)
            tick += 3 * BAR // 2
            for ch, *_ in setup:
                s.cc(ch, tick + q // 2, 64, 0)
                s.cc(ch, tick + q // 2, 123, 0)
            tick += q
        else:
            tick += len(chords) * BAR
        bar_no += len(chords)
    return s


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("mid")
    ap.add_argument("--pack", help="also write the midi.bin pack and check it fits slot 5")
    a = ap.parse_args()

    smf = build().smf()
    with open(a.mid, "wb") as f:
        f.write(smf)

    if a.pack:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        from rl_mid2pack import GS_RESET, STEPS_PER_MS, smf_to_msgs
        msgs = smf_to_msgs(a.mid)
        recs = [(0, b) for b in GS_RESET]
        for ms, data in msgs:
            step = round((ms + 15000.0) * STEPS_PER_MS)
            recs.extend((step, b) for b in data)
        blob = b"".join(struct.pack("<IB3x", step, b) for step, b in recs)
        last_ms = msgs[-1][0] + 15000.0
        print(f"{len(msgs)} messages, {len(recs)} records ({len(blob)} bytes), "
              f"last event at {last_ms / 1000:.1f} s pack time")
        if len(recs) > SLOT5_RECORDS:
            sys.exit(f"too many records for slot 5: {len(recs)} > {SLOT5_RECORDS}")
        if last_ms > LAST_EVENT_MS:
            sys.exit(f"last event at {last_ms:.0f} ms, after {LAST_EVENT_MS:.0f} ms")
        os.makedirs(os.path.dirname(os.path.abspath(a.pack)), exist_ok=True)
        with open(a.pack, "wb") as f:
            f.write(blob)


if __name__ == "__main__":
    main()
