# SPDX-License-Identifier: GPL-2.0-or-later
"""awe_images.py: the AWE32 persona's three flash images, from the user's files.

  rom  awe32.raw (the 1 MB AWE-DUMP of the EMU8000's sound ROM) without its
       first word, the last word repeated: the ROM's word n at byte 2n, as
       hdl/awe32/awe32_card.sv reads it from PSRAM halfword 0. The original
       file is the image with the header word 0x1234 in front, the last word
       dropped (docs/transforms.js 'awerom').
  tab  the firmware's bank tables, read in place (FW_TABLE_HW): the GM bank
       (SYNTHGM.SBK) then, at the next 4 KB boundary, the GS bank
       (SYNTHGS.SBK), each an AWEB table (fw/rp2040/core/awe_bank.h) without
       its sample data
  ram  the GS bank's RAM samples (EMU8000 0x200000 on), PSRAM halfword 0x080000

The AWEB tables come from tools/awe/awe_mkbank (awesfx's AWElib), natively or
as docs/awe_mkbank.wasm; both give the same bytes.
"""
import struct
import sys

ROM_BYTES = 0x100000
HDR = struct.Struct('<IIHHIIIII')       # awe_bank_hdr, 32 bytes
AWEB_MAGIC = 0x42455741
ZONE = 72


def rom_image(raw):
    if len(raw) != ROM_BYTES or raw[:2] != b'\x34\x12' or raw[6:10] != b'M1MG':
        sys.exit("awe32.raw: not the 1 MB AWE-DUMP of the AWE32 sound ROM")
    return raw[2:] + raw[-2:]


def rom_original(img):
    return b'\x34\x12' + img[:-2]


def aweb_split(b, what):
    magic, ver, n_pre, n_zone, ram_words, off_pre, off_zone, off_ram, _ = HDR.unpack_from(b, 0)
    if magic != AWEB_MAGIC or ver != 1 or off_ram != off_zone + n_zone * ZONE or len(b) != off_ram + 2 * ram_words:
        sys.exit(f"{what}: not an AWEB bank table (tools/awe/awe_mkbank)")
    return b[:off_ram], b[off_ram:]


def images(raw, gm_aweb, gs_aweb):
    gm, gm_ram = aweb_split(gm_aweb, 'GM bank')
    gs, gs_ram = aweb_split(gs_aweb, 'GS bank')
    if gm_ram:
        sys.exit("GM bank: carries RAM samples; the table holds the GS bank's only")
    tab = gm + b'\0' * (-len(gm) % 4096) + gs
    return rom_image(raw), tab, gs_ram


if __name__ == '__main__':
    if len(sys.argv) != 5:
        sys.exit("usage: awe_images.py awe32.raw gm.aweb gs.aweb outdir")
    import os
    r, t, m = images(*(open(p, 'rb').read() for p in sys.argv[1:4]))
    for n, d in (('rom.bin', r), ('tab.bin', t), ('ram.bin', m)):
        open(os.path.join(sys.argv[4], n), 'wb').write(d)
        print(f"{n}: {len(d):,} bytes")
