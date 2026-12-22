# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_roms.py — the reference ROM-dump table, and the check every stager runs.

One entry per file the tools consume, keyed by its roms/-relative path:
(byte size, sha1). These identify the dumps everything was developed and
verified against, the sim goldens and the flash-image content hashes
included. verify() WARNS loudly on any other dump rather than dying, so an
intentional experiment with a different revision stays possible; nothing is
promised about one. Keep this table and the ROM table in BUILDING.md in sync.
"""
import hashlib
import pathlib
import sys

REFERENCE = {
    "mt32/MT32_CONTROL.ROM":          (65536,   "b083518fffb7f66b03c23b7eb4f868e62dc5a987"),
    "mt32/MT32_PCM.ROM":              (524288,  "f6b1eebc4b2d200ec6d3d21d51325d5b48c60252"),
    "cm32l/CM32L_CONTROL.ROM":        (65536,   "a439fbb390da38cada95a7cbb1d6ca199cd66ef8"),
    "cm32l/CM32L_PCM.ROM":            (1048576, "289cc298ad532b702461bfc738009d9ebe8025ea"),
    "sc55-mk1/sc55mk1_rom1.bin":      (32768,   "dd01ec54027751c2f2f2e47bbb7a0bf3d1ca8ae2"),
    "sc55-mk1/sc55mk1_rom2.bin":      (262144,  "9c17f85e784dc1549ac1f98d457b353393331f6b"),
    "sc55-mk1/sc55mk1_waverom1.bin":  (1048576, "8cc3c0d7ec0993df81d4ca1970e01a4b0d8d3775"),
    "sc55-mk1/sc55mk1_waverom2.bin":  (1048576, "80e6eb130c18c09955551563f78906163c55cc11"),
    "sc55-mk1/sc55mk1_waverom3.bin":  (1048576, "7454b817778179806f3f9d1985b3a2ef67ace76f"),
    "sc55-mk2/sc55mk2_rom1.bin":      (32768,   "b91bb1d9dccffe831b7cfde7800a3fe32b2fbda6"),
    "sc55-mk2/sc55mk2_rom2.bin":      (524288,  "078cb5feea05e80bb9a1bb857a2163ee434fd053"),
    "sc55-mk2/sc55mk2_rom_sm.bin":    (4096,    "4d48578d811a762a8e7bfaf18989bcac70ae1ba4"),
    "sc55-mk2/sc55mk2_waverom1.bin":  (2097152, "96708cb21381c2fd03de4babbf7aea301c7594a6"),
    "sc55-mk2/sc55mk2_waverom2.bin":  (1048576, "4d91cdeaed048d653dbf846a221003c3a3f08279"),
    # v2.09; v2.06 (4916469e1d40692c0a1de09fed0b95e2ceccc01e) works as well
    "fb01/fb01_rom.bin":              (32768,   "049c482d6c91b7e2846757dd0f5138e0d8b687f0"),
    # jv880: Roland JV-880 v1.0.1 (rom2 v1.0.0, 282116e8e8471053cf159d22675931592b7f7c8f, is not taken:
    # the data-sector hashes are made from v1.0.1)
    "jv880/jv880_rom1.bin":           (32768,   "6c1b59905b361ac3c4803d39589406bc3e1d0647"),
    "jv880/jv880_rom2.bin":           (262144,  "38ec496f16dfa02d35f934cf32d8302aaf5f236e"),
    "jv880/jv880_waverom1.bin":       (2097152, "37e28498351fb502f6d43398d288a026c02b446d"),
    "jv880/jv880_waverom2.bin":       (2097152, "963ce75b6668dab377d3a2fd895630a745491be5"),
    # gs2k: the Yamaha MU2000 v2.01 program ROM halves + the four wave ROMs (the flasher's converter input;
    # docs/gs2kpack.js GS2K_ROMS)
    "mu2000/mu2000-v2.01-h.bin":      (2097152, "00d008b6a2536a71681ce2f4fd1a5853406f82f2"),
    "mu2000/mu2000-v2.01-l.bin":      (2097152, "fd8fe6a5cbba028d847453c004cb2dcf9ba02013"),
    "mu2000/xv364a0.ic49":            (8388608, "e7098246b33c3cf22ed8cc15ed6383f8a06d17e9"),
    "mu2000/xv365a0.ic50":            (8388608, "d45a2e85859e05046f3ede8317a9bb0b88898116"),
    "mu2000/xw848a0.ic53":            (8388608, "9e8b55c2cbac3f69cc0b17aeaf02053145bfaeda"),
    "mu2000/xw849a0.ic54":            (8388608, "7670d672e24d6388fa92799175f35869a140c451"),
}


def verify(path):
    """Warn on stderr when `path` is not the reference dump; return the bytes.

    Keyed by the file's last two path components, so any roms/ root works.
    Unknown names (not in the table) pass silently — the caller knows what
    it opened.
    """
    p = pathlib.Path(path)
    data = p.read_bytes()
    key = f"{p.parent.name}/{p.name}"
    ref = REFERENCE.get(key)
    if ref is None:
        return data
    size, sha = ref
    got = hashlib.sha1(data).hexdigest()
    if len(data) != size or got != sha:
        print(f"WARNING: {p}: {len(data)} bytes sha1 {got}\n"
              f"         is NOT the reference dump ({size} bytes sha1 {sha}).\n"
              f"         Nothing here has been verified against this dump; "
              f"the recorded golden\n"
              f"         hashes and image content checks do not apply to it.",
              file=sys.stderr)
    return data
