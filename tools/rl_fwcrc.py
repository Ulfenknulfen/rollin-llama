#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_fwcrc.py — patch (or check) the firmware self-check trailer.

The RP2040 firmware carries an rl_fw_trailer_t in .rodata (fw/rp2040/core/
fw_check.h): 16-byte magic, u32 image length, u32 CRC-32. The source leaves
len and crc zero; this script, run POST_BUILD on the linked ELF before the
Pico SDK derives .bin/.uf2 from it, fills them in:

    len = size of the flash image (objcopy -O binary of the ELF, which is
          exactly [__flash_binary_start, __flash_binary_end))
    crc = zlib.crc32 over that image with the trailer's crc field as zero

The ELF is patched in place by locating the trailer bytes (unique) in the
file, so no section bookkeeping is needed. The firmware recomputes the same
CRC from XIP at boot; the web flasher and rl_mkflash check it too.

    rl_fwcrc.py --objcopy arm-none-eabi-objcopy rl_tierb.elf    # patch
    rl_fwcrc.py --check rl_tierb.bin                            # verify a .bin
"""
import argparse, struct, subprocess, sys, tempfile, zlib, os

MAGIC = b"RLFW-CRC32-TRLR\0"
TRAILER = 24                     # magic[16] + u32 len + u32 crc


def find_trailer_or_none(blob):
    """Offset of the trailer in blob, or None when the magic is absent."""
    i = blob.find(MAGIC)
    return None if i < 0 else i


def find_trailer(blob, name):
    """Offset of the trailer in blob; the magic must occur exactly once."""
    i = find_trailer_or_none(blob)
    if i is None:
        sys.exit(f"rl_fwcrc: no trailer magic in {name}")
    if blob.find(MAGIC, i + 1) >= 0:
        sys.exit(f"rl_fwcrc: trailer magic occurs more than once in {name}")
    return i


def image_crc(img, toff):
    """CRC-32 over img with the trailer's crc field (at toff+20) read as 0."""
    c = zlib.crc32(img[:toff + 20])
    c = zlib.crc32(b"\0\0\0\0", c)
    return zlib.crc32(img[toff + 24:], c) & 0xFFFFFFFF


def check_bin(img, name):
    """Verify a firmware image or a whole firmware slot (img may run past the
    image: the trailer's len says where it ends)."""
    toff = find_trailer(img, name)
    tlen, tcrc = struct.unpack_from('<II', img, toff + 16)
    if tlen == 0 or tlen > len(img) or toff + 24 > tlen:
        print(f"{name}: trailer len {tlen} invalid for {len(img)} bytes: MISMATCH")
        return False
    got = image_crc(img[:tlen], toff)
    ok = tcrc == got
    print(f"{name}: image {tlen} bytes, trailer crc {tcrc:08x}, computed {got:08x}: "
          f"{'OK' if ok else 'MISMATCH'}")
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('file', help='ELF to patch, or .bin to --check')
    ap.add_argument('--objcopy', default='arm-none-eabi-objcopy')
    ap.add_argument('--check', action='store_true', help='verify a flash image (.bin) instead of patching')
    a = ap.parse_args()

    if a.check:
        sys.exit(0 if check_bin(open(a.file, 'rb').read(), a.file) else 1)

    elf = bytearray(open(a.file, 'rb').read())
    with tempfile.TemporaryDirectory() as td:
        binp = os.path.join(td, 'img.bin')
        subprocess.run([a.objcopy, '-O', 'binary', a.file, binp], check=True)
        img = bytearray(open(binp, 'rb').read())
    toff = find_trailer(img, 'flash image')
    cur_len, cur_crc = struct.unpack_from('<II', img, toff + 16)
    if cur_len or cur_crc:
        # already patched (re-run of the post-build step): recompute from zero
        struct.pack_into('<II', img, toff + 16, 0, 0)
    struct.pack_into('<I', img, toff + 16, len(img))
    crc = image_crc(img, toff)
    struct.pack_into('<I', img, toff + 20, crc)

    # patch the ELF: the trailer bytes (magic + current len/crc) are unique
    old = MAGIC + struct.pack('<II', cur_len, cur_crc)
    eoff = elf.find(old)
    if eoff < 0 or elf.find(old, eoff + 1) >= 0:
        sys.exit("rl_fwcrc: trailer not found exactly once in the ELF")
    elf[eoff:eoff + TRAILER] = img[toff:toff + TRAILER]
    open(a.file, 'wb').write(elf)
    print(f"rl_fwcrc: {a.file}: image {len(img)} bytes, crc {crc:08x}")


if __name__ == '__main__':
    main()
