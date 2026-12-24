#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
"""rl_mkflash.py: build the Rollin' Llama flash image and the release UF2s.

The image is the 32 MB boot flash (W25Q256 class) of a rev 1.1 card in the v8
map, with nine personas: mt32, cm32l, mu50 (in place of the sc55mk1), sc55mk2, gs2k, BB_BTS, OPL3,
FB01 and awe32. The last three are one bitstream (rl_top_bb: the BeepBlaster 2.0,
hdl/bb, an OPL3, hdl/opl3, and a Yamaha FB-01, hdl/fb01): their records point at the same slot and differ in the
select value. The BeepBlaster's Beep mode has no record: the firmware sets its
select bit (persona_select.h PSEL_SEL_BEEP).

  lower 16 MB: read at boot, at a persona switch, or in place through XIP
    0x000000  firmware                     128 KB
    0x020000  manifest sector                4 KB  records + hash tables + version block
    0x021000  settings record                      written by the firmware, never here
    0x030000  mt32 control ROM             128 KB  (MT-32 2.07; the mt32 bitstream slot, free
                                                   since the MT-32 runs on the cm32l bitstream)
    0x050000  firmware, part 2             256 KB  the persona drivers (fw/rp2040/tierb/flash_ext.ld)
    0x1F0000  cm32l bitstream             1.75 MB
    0x3B0000  mu50 bitstream              1.75 MB  (was the sc55mk1's)
    0x570000  sc55mk2 bitstream           1.75 MB
    0x730000  mt32 data                    576 KB  PCM lower half (the 1.07 control ROM was here)
    0x7C0000  cm32l data                   576 KB  PCM upper half + control ROM
    0x850000  mu50 program ROM             512 KB
    0x8D0000  awe32 bitstream             1.75 MB  (the rest of the old sc55mk1 data slot)
    0xA90000  awe32 sound ROM                1 MB  (awe32.raw, the header word off)
    0xB98000  fb01 program ROM              32 KB
    0xBA0000  gs2k bitstream              1.75 MB
    0xD60000  gs2k control tables          224 KB  read by the firmware in place
    0xD98000  bb bitstream                1.53 MB  BB_BTS, OPL3 and FB01
    0xF20000  sc55mk2 rom1 (32 KB) and rom_sm (4 KB at 0xF28000)
    0xF30000  OPL3 DMXOPL bank               8 KB  read by the firmware in place
    0xF32000  OPL3 user banks            4 x 8 KB  written by the web flasher, never here
    0xF40000  FB-01 / MU50 battery RAM             written by the board, never here
    0xF60000  awe32 GS RAM samples         484 KB  (SYNTHGS.SBK's samples)
    0xFD9000  awe32 bank tables            156 KB  GM + GS, read by the firmware in place
  upper 16 MB: read once per power-up with 4-byte-address commands
    0x1000000 sc55mk2 wave ROMs + rom2     3.5 MB
    0x1380000 gs2k samples                   8 MB
    0x1B80000 mu50 waves                     4 MB

The manifest ("RLFL", version 8, nine 80-byte records) holds the absolute
offset and length of every bitstream and data image, so the firmware knows
only the manifest address. Bitstreams are stored as raw configuration bytes
(the .bit header stripped). The firmware refuses any other codec
(fw/rp2040/core/fpga_config.c). The cm32l PCM's lower 512 KB is the mt32 PCM:
the tool checks the bytes match and points the cm32l record into the mt32
slot. Past the records, the manifest sector holds the version block (RLVR),
the resident PSRAM map (RLRM), the solo-fill hashes (RLSH), the gs2k
control-table CRC (RLFT) and the expected push hashes (RLPH, at 0x020700 from
version 6 on: seven or eight records run past its old place at 0x020200).

BB_BTS and OPL3 carry no data images (the BeepBlaster firmware is in
the bitstream, the OPL3's instruments in the RP2040 firmware): they push
nothing, take no PSRAM, and add nothing to the cold fill, not even a base
write (persona.c does the same). The OPL3's second bank, DMXOPL
(build/opl3-dmxopl.bin, tools/opl3_mkdmx.py, MIT License), is a fixed block
at 0xF30000 outside the manifest that the firmware checks itself; both builds
place it and every UF2 carries it.

FB01 has one image, its 32 KB program ROM for a block RAM window. The ROM exists
in two versions, so no hash of it goes into the tables (all 0): the firmware
makes the expected hash from the flash (persona.c own_hash). It takes no PSRAM
and adds nothing to the cold fill. --fb01-rom is optional.

Two builds:

  with ROMs     --fw, the five --<bitstream>-bit files and the ROM-derived data
                inputs. Writes the 32 MB .img and, with --emit-data-sector,
                the data-sector file for the build without ROMs.
  without ROMs  --fw, the five --<bitstream>-bit files and --data-sector. Takes
                the data records and hash tables from the data-sector file.

Either build writes --uf2-release (firmware, manifest sector and bitstreams)
and --uf2-full (the same, with the rest of the lower 16 MB written blank). A
UF2 carries no ROM data and cannot reach the upper 16 MB.
"""
import argparse
import os
import struct
import sys
import zlib

LOWER_SIZE     = 0x1000000           # the lower 16 MB: all a UF2 can address
FLASH_SIZE     = 0x2000000           # the whole 32 MB image
FW_OFF         = 0x000000
FW_SLOT        = 0x020000            # 128 KB
FW_EXT_OFF     = 0x050000            # the firmware's second slot (tierb/flash_ext.ld)
FW_EXT_SLOT    = 0x040000            # 256 KB
MANIFEST_OFF   = 0x020000            # 4 KB manifest sector
PUSH_TBL_OFF   = 0x020700            # "RLPH": expected push hash per persona (v6, v7; 0x020200 in v4/v5)
PUSH_TBL_MAGIC = 0x48504C52
VER_BLK_OFF    = 0x020300            # "RLVR": release version block
VER_BLK_MAGIC  = 0x52564C52
RES_TBL_OFF    = 0x020400            # "RLRM": resident map, per-persona PSRAM
RES_TBL_MAGIC  = 0x4D524C52          # base + the two fill hashes (see resident_map)
RES_TBL_FMT    = 3                   # 2: the cold fill sends a shared image once; 3: + volatile personas
SOLO_TBL_OFF   = 0x020500            # "RLSH": per persona the hash of its solo fill
SOLO_TBL_MAGIC = 0x48534C52
FWTAB_TBL_OFF  = 0x020600            # "RLFT": per persona CRC-32 + length of its
FWTAB_TBL_MAGIC = 0x54464C52         # firmware-table image (the gs2k control tables)
MIN_HW         = (1, 1)              # minimum board revision, in the RLVR block

BIT_SLOT         = 0x1C0000          # 1.75 MB per bitstream
MT32_BIT_OFF     = 0x030000          # the old mt32 bitstream slot: now its control ROM
MT32_CTL_OFF     = 0x030000          # MT-32 2.07: 128 KB, pushed to the cm32l bitstream's window
MT32_CTL_SLOT    = 0x020000
CM32L_BIT_OFF    = 0x1F0000
SC55MK1_BIT_OFF  = 0x3B0000
MK2_BIT_OFF      = 0x570000
GS2K_BIT_OFF     = 0xBA0000
BB_BIT_OFF       = 0xD98000          # BB_BTS + OPL3 + FB01: one bitstream
BB_BIT_SLOT      = 0x188000          # 1,605,632 bytes, up to the sc55mk2 rom1 at 0xF20000
MT32_DATA_OFF    = 0x730000
CM32L_DATA_OFF   = 0x7C0000
DATA_SLOT        = 0x090000          # mt32 / cm32l data: 512 KB PCM + 64 KB control ROM
SC55MK1_DATA_OFF = 0x850000
SC55MK1_DATA_SLOT = 0x348000
SC55MK1_ROM1_OFF = 0xB90000          # 32 KB, the end of the sc55mk1 data slot
# mu50 (in the sc55mk1's manifest record, bitstream slot and PSRAM base; the
# sc55mk1 data slot is free but for its first 512 KB): the waves in the upper
# 16 MB after the gs2k samples, the program ROM at the old sc55mk1 data slot,
# the battery RAM (written by the board) in the lower gap after the FB-01's
MU50_PROG_OFF    = 0x850000          # 512 KB, PSRAM hw 0x200000
MU50_PROG_HW     = 0x200000
MU50_UPPER_OFF   = 0x1B80000         # xq057c0 + xq058c0: 4 MB, PSRAM hw 0
MU50_UPPER_SLOT  = 0x400000
MU50_PSRAM_BASE  = 0x080000          # the sc55mk1's base: the MU50 runs into the sc55mk2's and further
MU50_EXTENT_HW   = 0x2D0000          # + the MEG delay memory the card zeroes (hdl/mu50/mu50_card.sv)
FMT_MU50         = 0x57
GS2K_CTL_OFF     = 0xD60000
GS2K_CTL_SLOT    = 0x038000          # 224 KB (the tables are 217 KB); was 512 KB before the bb slot
FB01_ROM_OFF     = 0xB98000          # 32 KB, up to the gs2k bitstream
FB01_ROM_SLOT    = 0x008000
MK2_ROM1_OFF     = 0xF20000          # 32 KB
MK2_ROMSM_OFF    = 0xF28000          # 4 KB, slot ends at 0xF30000
MK2_ROM_SLOT     = 0x008000
OPL3_DMX_OFF     = 0xF30000          # the OPL3's DMXOPL bank (fw opl3_dmx.h), after the mk2 ROMs
OPL3_DMX_SLOT    = 0x002000
OPL3_DMX_MAGIC   = 0x58444C52        # 'RLDX'
MK2_UPPER_OFF    = 0x1000000         # sc55mk2 wave ROMs + rom2
MK2_UPPER_SLOT   = 0x380000
GS2K_SAMPLES_OFF = 0x1380000
GS2K_SAMPLES_SLOT = 0x800000
# awe32 (the ninth record): bitstream and sound ROM in the old sc55mk1 data
# slot behind the MU50's program ROM, the GS bank's RAM samples and the bank
# tables in the lower gap behind the MU50's battery (all lower 16 MB).
# tools/awe/awe_images.py makes the three images.
AWE32_BIT_OFF    = 0x8D0000          # 1.75 MB
AWE32_ROM_OFF    = 0xA90000          # 1 MB, PSRAM hw 0
AWE32_ROM_SLOT   = 0x100000
AWE32_RAM_OFF    = 0xF60000          # GS RAM samples, PSRAM hw 0x080000
AWE32_RAM_SLOT   = 0x079000
AWE32_RAM_HW     = 0x080000
AWE32_TAB_OFF    = 0xFD9000          # GM + GS bank tables, read in place
AWE32_TAB_SLOT   = 0x027000          # up to the 16 MB line
AWE32_PSRAM_BASE = 0x100000          # volatile: between cm32l and sc55mk2, over only the (volatile) mu50
AWE32_EXTENT_HW  = 0x0C0000          # ROM + RAM (hdl/awe32/awe32_card.sv)
FMT_AWE32        = 0x41

MAGIC          = 0x4C464C52          # "RLFL"
MANIFEST_VER   = 8                   # up to nine records (7: eight, 6: seven), RLPH at 0x020700 (5: five, at 0x020200)
CODEC_STORED   = 0                   # RL_CODEC_STORED, the only codec the firmware takes
REC_OFF, REC_LEN = 12, 80            # manifest header, record stride
PERSONAS       = ('mt32', 'cm32l', 'mu50', 'sc55mk2', 'gs2k', 'BB_BTS', 'OPL3', 'FB01', 'awe32')   # manifest order
# The MT-32 (2.07) runs on the CM-32L's bitstream: rl_top_cm32l takes a 128 KB
# control ROM as the MT-32 (banking, MT-32 reverb, the knob turned up).
BITSTREAMS     = ('cm32l', 'mu50', 'sc55mk2', 'gs2k', 'bb', 'awe32')   # the --<name>-bit files
BIT_OF         = dict(mt32='cm32l', cm32l='cm32l', mu50='mu50', sc55mk2='sc55mk2', gs2k='gs2k',
                      BB_BTS='bb', OPL3='bb', FB01='bb', awe32='awe32')   # persona -> its bitstream
# Volatile personas (RLRM fmt 3, bit 31 of the extent): their PSRAM data does
# not fit next to the others' and overlaps another persona's. The firmware
# never cold-fills while one exists (every persona fills solo, once per
# power-up), and a fill of either drops the other from the resident set.
VOLATILE       = {'mu50': MU50_PSRAM_BASE, 'awe32': AWE32_PSRAM_BASE}
EXTENT_MIN     = {'mu50': MU50_EXTENT_HW, 'awe32': AWE32_EXTENT_HW}   # PSRAM a persona uses past its images
SEL_BB_BTS     = 0x0000              # rl_top_bb: sel[0] = the BeepBlaster's mode jumper, set by the firmware
SEL_OPL3       = 0x0002              # rl_top_bb: sel[1] = the OPL3
SEL_FB01       = 0x0004              # rl_top_bb: sel[2] = the FB-01

# Card halfword addresses (rl_bulk_rx.sv and the persona tops)
BASE_REG_HW    = 0xFFFF02            # rl_bulk_rx's PSRAM base register,
BASE_UNIT_HW   = 0x10000             # in 64 K-halfword (128 KB) units
SEL_REG_HW     = 0xFFFF06            # rl_bulk_rx's select register: [2:0] piece,
SEL_LIVE       = 0x0010              # [3] demo, [4] live MIDI; reset value live
PSRAM_HW       = 0x800000            # 16 MB = 8 M halfwords
BRAM_WINDOW_HW = 0x700000            # >= this: BRAM windows, not PSRAM
CTL_WINDOW_HW  = 0x700000            # mt32 / cm32l control ROM
ROM1_WINDOW_HW = 0x700000            # sc55mk1 / sc55mk2 CPU ROM (rom1)
ROMSM_WINDOW_HW = 0x710000           # sc55mk2 sub-MCU ROM (rom_sm)
FW_TABLE_HW    = 0xFF0000            # an image the firmware reads itself, never pushed
SEL_HW_GS2K    = 0xBFFFFF            # gs2k has no select register: gs2k_core acks and drops
                                     # a write with address bit 23 set
PIECE_HW       = 0x200000            # the sim images' test-piece segment, stripped here
PCM_HALF_B     = 0x80000             # 512 KB in bytes: the shared PCM half
PCM_HALF_HW    = PCM_HALF_B // 2     # ... and in halfwords

# Telemetry format ids of the production bitstreams (the fmt byte each
# rl_top_<persona>.sv sends). The firmware waits for this byte after a switch.
FMT_MT32, FMT_CM32L, FMT_SC55MK1, FMT_MK2, FMT_GS2K, FMT_BB = 0x33, 0x34, 0x51, 0x52, 0x60, 0x70


def read_bit(path):
    """Return raw config data: .bit gets its header stripped, .bin passes through."""
    d = open(path, 'rb').read()
    if not path.endswith('.bit'):
        return d
    # .bit: u16 len + that many bytes, u16 (=1), then keyed sections
    # 'a'..'d' (u16 length + payload), 'e' (u32 length + bitstream data)
    p = 0
    n = struct.unpack('>H', d[p:p+2])[0]; p += 2 + n
    p += 2
    while p < len(d):
        key = d[p:p+1]; p += 1
        if key == b'e':
            n = struct.unpack('>I', d[p:p+4])[0]; p += 4
            return d[p:p+n]
        n = struct.unpack('>H', d[p:p+2])[0]; p += 2 + n
    sys.exit(f"{path}: no 'e' section found")


def read_word_mem(path):
    """A sim PSRAM image (one 32-bit hex word per line) as little-endian bytes."""
    out = bytearray()
    for line in open(path):
        line = line.split('//')[0].strip()
        if not line:
            continue
        out += struct.pack('<I', int(line, 16))
    return bytes(out)


def mem_segments(data, max_segs=3, gap=256 * 1024):
    """Non-blank ranges of a sim PSRAM image as (hw_addr, bytes) segments.

    The image is sparse: the ROMs and the test pieces sit megabytes apart.
    Ranges closer than `gap` coalesce. More than max_segs ranges is an error."""
    def blank(b):
        return b == 0x00 or b == 0xFF      # the mkmem tools fill unused space with FF
    segs = []
    n = len(data)
    i = 0
    while i < n:
        if not blank(data[i]):
            j = i + 1
            last_nz = i
            while j < n:
                if not blank(data[j]):
                    last_nz = j
                elif j - last_nz >= gap:
                    break
                j += 1
            # Align outward to 4 KB. Bytes at the edges of a ROM that happen
            # to read 00 or FF are still ROM data and must be pushed.
            start = i & ~0xFFF
            end = min((last_nz + 0x1000) & ~0xFFF, n)
            segs.append((start, bytes(data[start:end])))
            i = j
        else:
            i += 1
    if len(segs) > max_segs:
        sys.exit(f"PSRAM image has {len(segs)} segments (> {max_segs}); raise gap?")
    return [(off // 2, blob) for off, blob in segs]   # byte off -> halfword addr


def mk2_unscramble(src):
    """Descramble an sc55mk2 wave ROM: the board permutes its address and data
    lines. Ported from unscramble() in sim/sc55mk2/tb_sc55mk2.cpp. The sim is
    the reference; if the two disagree, the sim is right."""
    aa = (2, 0, 3, 4, 1, 9, 13, 10, 18, 17, 6, 15, 11, 16, 8, 5, 12, 7, 14, 19)
    dd = (2, 0, 4, 5, 7, 6, 3, 1)
    out = bytearray(len(src))
    for i in range(len(src)):
        addr = i & ~0xFFFFF
        for j in range(20):
            if i & (1 << j):
                addr |= 1 << aa[j]
        s, d = src[addr], 0
        for j in range(8):
            if s & (1 << dd[j]):
                d |= 1 << j
        out[i] = d
    return bytes(out)


def mk2_images(romdir):
    """The sc55mk2 PSRAM contents as one contiguous image at halfword 0.

    The map (sc55mk2_core.sv, tb_sc55mk2.cpp): descrambled waverom1 at hw 0,
    descrambled waverom2 at hw 0x100000, rom2 at hw 0x180000, with no gaps."""
    from rl_roms import verify
    def slurp(n):
        return verify(os.path.join(romdir, n))
    w1 = mk2_unscramble(slurp('sc55mk2_waverom1.bin'))
    w2 = mk2_unscramble(slurp('sc55mk2_waverom2.bin'))
    r2 = slurp('sc55mk2_rom2.bin')
    for nm, b, want in (('waverom1', w1, 0x200000), ('waverom2', w2, 0x100000),
                        ('rom2', r2, 0x80000)):
        if len(b) != want:
            sys.exit(f"mk2 {nm}: {len(b)} bytes, expected {want}")
    # FNV-1a of the descrambled bytes, as the C unscramble() in tb_sc55mk2.cpp
    # produces them. A wrong permutation boots and plays silence, so check it.
    # If a ROM revision changes these, take the new values from the sim.
    for nm, b, want in (('waverom1', w1, 0xe315011abfae3d3d),
                        ('waverom2', w2, 0xc919f9e817af98a6)):
        h = 1469598103934665603
        for x in b:
            h = ((h ^ x) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
        if h != want:
            sys.exit(f"mk2 {nm}: descrambled fnv1a {h:016x}, expected {want:016x} "
                     "(the unscramble tables or the ROM changed)")
    return [(0x000000, w1 + w2 + r2)]


def mu50_images(romdir):
    """The MU50's data: (waves for PSRAM hw 0, program ROM for hw 0x200000),
    both as the files are (hdl/mu50/mu50_card.sv)."""
    from rl_roms import verify
    def slurp(n):
        return verify(os.path.join(romdir, n))
    w = bytes(slurp('xq057c0.ic18')) + bytes(slurp('xq058c0.ic19'))
    p = bytes(slurp('xr174c0.ic7'))
    for nm, b, want in (('waves', w, 0x400000), ('program', p, 0x80000)):
        if len(b) != want:
            sys.exit(f"mu50 {nm}: {len(b)} bytes, expected {want}")
    return w, p


def push_hash(images, chunk=1024):
    """The hash rl_bulk_rx accumulates over a persona's push, computed here.

    Mirrors the HDL (hdl/card/rl_bulk_rx.sv):

        h = rotl64(h,1) ^ (((addr << 16) | (hi << 8) | lo) + seq)

    addr is the receiver's running 24-bit halfword address, lo/hi are the two
    payload bytes in wire order (low byte first), and seq is wr_cnt before the
    increment, global across every image and wrapping at 16 bits.

    The address restarts from the frame header on every chunk because
    persona.c re-anchors per chunk, so this walks the images the same way the
    firmware pushes them. The value covers the last completed frame, which is
    what telemetry reports and what the firmware reads before it sends DONE.
    The select register write comes after that, so the hash does not depend
    on the select value."""
    h = 0
    seq = 0
    for hw_addr, blob in images:
        for off in range(0, len(blob), chunk):
            addr = hw_addr + off // 2
            part = blob[off:off + chunk]
            for j in range(0, len(part) - 1, 2):
                v = ((addr << 16) | (part[j + 1] << 8) | part[j]) + seq
                h = (((h << 1) | (h >> 63)) & 0xFFFFFFFFFFFFFFFF) ^ (v & 0xFFFFFFFFFFFFFFFF)
                addr = (addr + 1) & 0xFFFFFF
                seq = (seq + 1) & 0xFFFF
    return h


def write_fwtab(img, persona_imgs):
    """RLFT: per persona (manifest order) zlib-CRC-32 and length of its FW_TABLE_HW image, (0, 0) if none.
    The flasher checks the gs2k control tables against it at connect and before writing; the firmware
    checks them once per power-up before starting gs2k."""
    ents = []
    for imgs in persona_imgs:
        t = [(o, ln) for o, ln, hw in imgs if hw == FW_TABLE_HW]
        ents.append((zlib.crc32(bytes(img[t[0][0]:t[0][0] + t[0][1]])) & 0xFFFFFFFF, t[0][1]) if t else (0, 0))
    tbl = struct.pack('<IIII', FWTAB_TBL_MAGIC, 1, len(ents), 0) + b''.join(struct.pack('<II', c, ln) for c, ln in ents)
    img[FWTAB_TBL_OFF:FWTAB_TBL_OFF + len(tbl)] = tbl
    print(f"  {'table hashes':14s} @0x{FWTAB_TBL_OFF:06X}  {len(tbl):>9,} bytes: " +
          ', '.join(f"#{i} crc {c:08x} len {ln:,}" for i, (c, ln) in enumerate(ents) if ln))


def resident_map(personas, img):
    """The resident map (design/psram-design.md): every persona's PSRAM-bound
    data stays in the 16 MB across switches, each persona at its own BASE
    (64 K-halfword units; rl_psram_bridge adds it to every address, at fill
    and run time alike). Returns [(base_hw, extent_hw, hash_cold, hash_warm)]
    in manifest order, from [(name, imgs, sel_hw)] with imgs = [(off, len, hw)].

    Placement: personas in manifest order, packed from 0 in base units. The
    extent is the highest PSRAM halfword a persona's images reach, rounded up
    to the unit. A persona carrying an image identical to an earlier
    persona's (same flash bytes, same raw address: the CM-32L PCM's lower
    half is the MT-32 PCM, stored once in flash) takes that persona's base,
    so the shared bytes exist once in PSRAM as well. Every other overlap of
    placed ranges is refused, as is a select address in PSRAM (base + sel_hw)
    inside any placed range, and anything past the 16 MB. The 0xFFFF06
    register never writes PSRAM.

    Hashes, exactly what rl_bulk_rx accumulates (push_hash): the firmware's
    cold fill (first boot after an RP2040 reset, persona P) sends, in manifest
    order, every persona's [base register, PSRAM images], skipping an image
    already sent to the same physical address from the same flash bytes
    (persona.c fill_dup), then P's [base register, BRAM images]. A warm
    switch to P sends only the latter, after the FPGA reconfiguration has
    zeroed the receiver. The register halfwords are payload halfwords like
    any other (counted and hashed, consumed at the drain), so both hashes
    include them."""
    def is_psram(hw): return hw < BRAM_WINDOW_HW
    ext = {}
    for name, imgs, _ in personas:
        top = max((hw + ln // 2 for _, ln, hw in imgs if is_psram(hw)), default=0)
        ext[name] = (max(top, EXTENT_MIN.get(name, 0)) + BASE_UNIT_HW - 1) // BASE_UNIT_HW * BASE_UNIT_HW
    base = {}
    nxt = 0
    for k, (name, imgs, _) in enumerate(personas):
        mine = {(o, ln, hw) for o, ln, hw in imgs if is_psram(hw)}
        if not mine:                            # no PSRAM data (BB_BTS, OPL3): base 0, no space
            base[name] = 0
            continue
        if name in VOLATILE:                    # a fixed base, allowed to overlap (RLRM fmt 3)
            base[name] = VOLATILE[name]
            if base[name] + ext[name] > PSRAM_HW:
                sys.exit(f"resident map: volatile {name} runs past the 16 MB")
            continue
        share = next((pn for pn, pimgs, _ in personas[:k]
                      if mine & {(o, ln, hw) for o, ln, hw in pimgs if is_psram(hw)}), None)
        base[name] = base[share] if share is not None else nxt
        nxt = max(nxt, base[name] + ext[name])
    if nxt > PSRAM_HW:
        sys.exit(f"resident map: {nxt:#x} halfwords of PSRAM needed, {PSRAM_HW:#x} available")
    placed = [(base[n] + hw, base[n] + hw + ln // 2, n, o) for n, imgs, _ in personas
              for o, ln, hw in imgs if is_psram(hw) and n not in VOLATILE]
    for i, (lo, hi, n, o) in enumerate(placed):
        for lo2, hi2, n2, o2 in placed[i + 1:]:
            if lo < hi2 and lo2 < hi and (lo, hi, o) != (lo2, hi2, o2):
                sys.exit(f"resident map: {n} [{lo:#x},{hi:#x}) overlaps {n2} [{lo2:#x},{hi2:#x})")
    for name, _, sel in personas:
        if not is_psram(sel): continue          # the select register (or an ignored address): no PSRAM write
        s_phys = (base[name] + sel) % PSRAM_HW
        for lo, hi, owner, _ in placed:
            if lo <= s_phys < hi:
                sys.exit(f"resident map: {name}'s select scratch {s_phys:#x} lands in {owner}'s data")
    def reg(b): return (BASE_REG_HW, bytes([(b // BASE_UNIT_HW) & 0xFF, 0]))
    sent = set()                                # (flash off, len, physical hw): the cold-fill dedup
    def psram_seq(name, imgs):
        if not any(is_psram(hw) for _, _, hw in imgs):
            return []                           # nothing to fill, not even the base write
        seq = [reg(base[name])]
        for o, ln, hw in imgs:
            key = (o, ln, (base[name] + hw) % PSRAM_HW)
            if is_psram(hw) and key not in sent:
                sent.add(key)
                seq.append((hw, bytes(img[o:o + ln])))
        return seq
    def bram_seq(name, imgs):
        return [reg(base[name])] + [(hw, bytes(img[o:o + ln])) for o, ln, hw in imgs if not is_psram(hw)]
    # the cold fill leaves the volatile personas out (the firmware does not
    # cold-fill at all while one exists: these values are for a map without)
    fill = [x for name, imgs, _ in personas if name not in VOLATILE for x in psram_seq(name, imgs)]
    out = []
    for name, imgs, _ in personas:
        out.append((base[name], ext[name] | (0x80000000 if name in VOLATILE else 0),
                    0 if name in VOLATILE else push_hash(fill + bram_seq(name, imgs)),
                    push_hash(bram_seq(name, imgs))))
    return out


def solo_hashes(personas, res, img):
    """RLSH: per persona (manifest order) the hash of a solo fill, the one the
    firmware falls back to when the full cold fill cannot match (persona.c):
    the persona's base register, its own PSRAM images (no dedup: it sends
    the shared MT-32 / CM-32L PCM half itself), its base register again,
    its BRAM images. It covers only that persona's own ROM data, so a persona
    boots from its own ROMs whatever the other data slots hold. personas as
    for resident_map, res its return value."""
    out = []
    for (name, imgs, _), r in zip(personas, res):
        reg = (BASE_REG_HW, bytes([(r[0] // BASE_UNIT_HW) & 0xFF, 0]))
        seq = [reg] + [(hw, bytes(img[o:o + ln])) for o, ln, hw in imgs if hw < BRAM_WINDOW_HW] \
            + [reg] + [(hw, bytes(img[o:o + ln])) for o, ln, hw in imgs
                       if hw >= BRAM_WINDOW_HW and hw != FW_TABLE_HW]
        out.append(push_hash(seq))
    return out


def write_solo(img, hashes):
    tbl = struct.pack('<IIII', SOLO_TBL_MAGIC, 1, len(hashes), 0) + b''.join(struct.pack('<Q', h) for h in hashes)
    assert SOLO_TBL_OFF + len(tbl) <= FWTAB_TBL_OFF
    img[SOLO_TBL_OFF:SOLO_TBL_OFF + len(tbl)] = tbl
    print(f"  {'solo hashes':14s} @0x{SOLO_TBL_OFF:06X}  {len(tbl):>9,} bytes ({len(hashes)} personas)")


def read_byte_mem(path):
    out = bytearray()
    for line in open(path):
        line = line.split('//')[0].strip()
        if line:
            out.append(int(line, 16))
    return bytes(out)


def write_version_block(a, img):
    """RLVR @0x020300 (in the manifest sector).

    magic, fmt 2, version[32], git[24], date[16], then the minimum board
    revision (u8 major, u8 minor, 6 reserved) at +0x50. The web flasher reads
    it over PICOBOOT to show what a card runs. The firmware (main.c) and the
    web flasher compare the board revision against the boot flash's JEDEC id
    and refuse an image the board cannot run."""
    import subprocess, datetime
    here = os.path.dirname(os.path.abspath(__file__))
    ver = a.version
    if ver is None:
        try:
            ver = subprocess.run(['git', 'describe', '--tags', '--always', '--dirty'],
                                 capture_output=True, text=True, cwd=here).stdout.strip() or 'unknown'
        except Exception:
            ver = 'unknown'
    try:
        git_sha = subprocess.run(['git', 'rev-parse', '--short=12', 'HEAD'],
                                 capture_output=True, text=True, cwd=here).stdout.strip()
    except Exception:
        git_sha = ''
    build_date = datetime.date.today().isoformat()
    hw_major, hw_minor = MIN_HW
    vblk = struct.pack('<II', VER_BLK_MAGIC, 2)
    vblk += ver.encode()[:31].ljust(32, b'\0')
    vblk += git_sha.encode()[:23].ljust(24, b'\0')
    vblk += build_date.encode()[:15].ljust(16, b'\0')
    vblk += struct.pack('<BB6x', hw_major, hw_minor)
    assert len(vblk) == 0x58
    img[VER_BLK_OFF:VER_BLK_OFF + len(vblk)] = vblk
    print(f"  {'version blk':14s} @0x{VER_BLK_OFF:06X}  {ver} {git_sha} {build_date}  min hw rev {hw_major}.{hw_minor}")


def write_uf2_file(path, ranges, src):
    """Write the 4 KB sectors of src that ranges cover as a UF2.

    Every sector the file touches is covered whole. The boot ROM's
    drag-and-drop writer (the RPI-RP2 disk) mishandles a partly covered
    sector (erratum RP2040-E14), while picotool and PICOBOOT do not, so a
    sparse UF2 would flash correctly from the web flasher and corrupt from a
    file manager. A sector that is entirely FF is left out unless its range
    has force set; force makes sure a stale sector is overwritten."""
    FAMILY = 0xE48BFF56          # RP2040
    SECTOR = 0x1000
    blank = b'\xFF' * 256
    keep = set()                 # 4K sectors this file must carry
    for start, end, force in ranges:
        if start % SECTOR or end % SECTOR:
            sys.exit(f"{path}: range {start:#x}..{end:#x} is not 4K "
                     f"aligned, so sector padding would pull in "
                     f"neighbouring data")
        for off in range(start, end, 256):
            if force or bytes(src[off:off+256]) != blank:
                keep.add(off & ~(SECTOR - 1))
    addrs = [sec + off for sec in sorted(keep)
             for off in range(0, SECTOR, 256)]
    if len(addrs) != 16 * len(keep):
        sys.exit(f"{path}: partial 4K sector in UF2 block list")
    blocks = []
    for i, off in enumerate(addrs):
        blocks.append(struct.pack('<IIIIIIII', 0x0A324655, 0x9E5D5157,
                                  0x00002000, 0x10000000 + off, 256,
                                  i, len(addrs), FAMILY)
                      + bytes(src[off:off+256]) + b'\x00' * (476 - 256)
                      + struct.pack('<I', 0x0AB16F30))
    open(path, 'wb').write(b''.join(blocks))
    print(f"wrote {path} ({len(blocks)*512:,} bytes, "
          f"{len(blocks)} blocks = {len(blocks)*256:,} flash bytes)")


# ---- the build without ROMs (--data-sector) ----------------------------------
# The manifest sector is the only part of a release UF2 that depends on the ROM
# data: each persona record lists the flash offset, length and PSRAM address of
# its data images, and the push, resident, solo and firmware-table hash tables
# follow from the placed bytes. None of it is ROM content. With the canonical
# ROMs (rl_roms.py) these values are fixed, so a build without ROMs takes them
# from a data-sector file written by a ROM build (--emit-data-sector), and fills
# in what depends on the build: the bitstream lengths and the version block.

def data_sector_of(img):
    """The manifest sector with its build-dependent fields cleared."""
    sec = bytearray(img[MANIFEST_OFF:MANIFEST_OFF + 0x1000])
    n = struct.unpack_from('<I', sec, 8)[0]
    for i in range(n):
        struct.pack_into('<I', sec, REC_OFF + i * REC_LEN + 12, 0)    # bit_len
    v = VER_BLK_OFF - MANIFEST_OFF
    sec[v:v + 0x58] = b'\xFF' * 0x58
    return bytes(sec)


def write_data_sector(path, img):
    sec = data_sector_of(img)
    with open(path, 'w') as f:
        f.write('# SPDX-License-Identifier: GPL-2.0-or-later\n'
                '# Copyright (C) 2026 Eivind Bøhler\n'
                '#\n'
                '# The v8 manifest sector (flash 0x020000, 4 KB) of a build from the\n'
                '# canonical ROMs, with the bitstream lengths and the version block\n'
                '# cleared. It holds offsets, lengths and hashes of the ROM-derived\n'
                '# data images, no ROM bytes. tools/rl_mkflash.py --data-sector reads\n'
                '# it to build the release UF2s without ROMs; `make release` rewrites\n'
                '# it and fails if it changed. Lines are "offset: bytes"; omitted\n'
                '# lines are FF.\n')
        for off in range(0, len(sec), 32):
            row = sec[off:off + 32]
            if row != b'\xFF' * 32:
                f.write(f'{off:03x}: {row.hex()}\n')
    print(f"wrote {path}")


def read_data_sector(path):
    sec = bytearray(b'\xFF' * 0x1000)
    for line in open(path):
        line = line.split('#')[0].strip()
        if line:
            off, hx = line.split(':')
            row = bytes.fromhex(hx.strip())
            off = int(off, 16)
            sec[off:off + len(row)] = row
    return sec


BIT_SLOTS = dict(mt32=CM32L_BIT_OFF, cm32l=CM32L_BIT_OFF, mu50=SC55MK1_BIT_OFF,
                 sc55mk2=MK2_BIT_OFF, gs2k=GS2K_BIT_OFF, BB_BTS=BB_BIT_OFF,
                 OPL3=BB_BIT_OFF, FB01=BB_BIT_OFF, awe32=AWE32_BIT_OFF)


def place_firmware(a, place):
    fw = open(a.fw, 'rb').read()
    # The firmware verifies itself at boot (fw/rp2040/core/fw_check.h): without
    # the trailer the build patches in, the card would come up SOS-red.
    from rl_fwcrc import check_bin, check_ext, ext_info, find_trailer
    if not (check_bin(fw, a.fw) and check_ext(fw, a.fw)):
        sys.exit("firmware self-check trailer missing or wrong: rebuild (the "
                 "POST_BUILD step in fw/rp2040/tierb/CMakeLists.txt patches it)")
    n, = struct.unpack_from('<I', fw, find_trailer(fw, a.fw) + 16)
    place(FW_OFF, fw[:n], 'firmware', FW_SLOT)
    x = ext_info(fw)                     # the second slot; the .bin's gap before it is no data
    if x:
        place(FW_EXT_OFF, fw[x[0]:x[0] + x[1]], 'firmware part 2', FW_EXT_SLOT)


def place_opl3_dmx(a, place):
    blk = open(a.opl3_dmx, 'rb').read()
    magic, fmt, n, plen, crc = struct.unpack_from('<5I', blk, 0)
    if magic != OPL3_DMX_MAGIC or fmt != 1 or len(blk) < 0x20 + plen or zlib.crc32(blk[0x20:0x20 + plen]) != crc:
        sys.exit(f"{a.opl3_dmx}: not an OPL3 bank block (tools/opl3_mkdmx.py)")
    place(OPL3_DMX_OFF, blk, 'OPL3 DMXOPL', OPL3_DMX_SLOT)


def awe32_place(a, place):
    """The awe32 data (tools/awe/awe_images.py) into the image -> its image list."""
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'awe'))
    from awe_images import images as awe_images
    from rl_roms import verify as verify_rom
    raw = bytes(verify_rom(a.awe32_rom))
    rom, tab, ram = awe_images(raw, open(a.awe32_gm, 'rb').read(), open(a.awe32_gs, 'rb').read())
    place(AWE32_ROM_OFF, rom, 'awe32 sound ROM', AWE32_ROM_SLOT)
    place(AWE32_RAM_OFF, ram, 'awe32 GS RAM', AWE32_RAM_SLOT)
    place(AWE32_TAB_OFF, tab, 'awe32 tables', AWE32_TAB_SLOT)
    return [(AWE32_ROM_OFF, len(rom), 0), (AWE32_RAM_OFF, len(ram), AWE32_RAM_HW), (AWE32_TAB_OFF, len(tab), FW_TABLE_HW)]


def awe32_add(sec, img, imgs, bit_len):
    """A v7 data sector (eight records) -> v8 with the awe32 record and its
    hash-table entries appended. Every other entry stays as it is: awe32 is
    volatile (RLRM fmt 3) at a base above all the others' data, so no other
    persona's fill or hash changes."""
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    assert n == 8 and ver == 7
    r = REC_OFF + n * REC_LEN
    b = b'awe32'.ljust(8, b'\0') + struct.pack('<III', AWE32_BIT_OFF, bit_len, len(imgs))
    for i in range(4):
        b += struct.pack('<III', *(imgs[i] if i < len(imgs) else (0, 0, 0)))
    b += struct.pack('<IHBBI', SEL_REG_HW, SEL_LIVE, FMT_AWE32, CODEC_STORED, 0)
    assert len(b) == REC_LEN and r + REC_LEN <= VER_BLK_OFF - MANIFEST_OFF
    sec[r:r + REC_LEN] = b
    struct.pack_into('<II', sec, 4, MANIFEST_VER, n + 1)
    pushed = [(hw, bytes(img[o:o + ln])) for o, ln, hw in imgs if hw != FW_TABLE_HW]
    reg = (BASE_REG_HW, bytes([(AWE32_PSRAM_BASE // BASE_UNIT_HW) & 0xFF, 0]))
    def grow(off, ent, magic_want, hdr):     # append one entry to a table, bump its count
        o = off - MANIFEST_OFF
        cnt_at = o + (4 if hdr == 8 else 8)
        if struct.unpack_from('<I', sec, o)[0] != magic_want or struct.unpack_from('<I', sec, cnt_at)[0] != n:
            sys.exit(f"data sector: table at {off:#x} is not the eight-persona one")
        sec[o + hdr + n * len(ent):o + hdr + (n + 1) * len(ent)] = ent
        struct.pack_into('<I', sec, cnt_at, n + 1)
    grow(PUSH_TBL_OFF, struct.pack('<Q', push_hash(pushed)), PUSH_TBL_MAGIC, 8)
    # the others' placed ranges (non-volatile) must stay clear of awe32's
    o = RES_TBL_OFF - MANIFEST_OFF
    for k in range(n):
        base, ext = struct.unpack_from('<II', sec, o + 16 + 24 * k)
        if not ext & 0x80000000 and base < AWE32_PSRAM_BASE + AWE32_EXTENT_HW and AWE32_PSRAM_BASE < base + ext:
            sys.exit(f"resident map: record {k} [{base:#x},{base + ext:#x}) overlaps awe32's PSRAM")
    grow(RES_TBL_OFF, struct.pack('<IIQQ', AWE32_PSRAM_BASE, AWE32_EXTENT_HW | 0x80000000, 0, push_hash([reg])),
         RES_TBL_MAGIC, 16)
    grow(SOLO_TBL_OFF, struct.pack('<Q', push_hash([reg] + pushed + [reg])), SOLO_TBL_MAGIC, 16)
    t = [(o_, ln) for o_, ln, hw in imgs if hw == FW_TABLE_HW][0]
    grow(FWTAB_TBL_OFF, struct.pack('<II', zlib.crc32(bytes(img[t[0]:t[0] + t[1]])) & 0xFFFFFFFF, t[1]), FWTAB_TBL_MAGIC, 16)
    print(f"  {'awe32 record':14s} added: push {push_hash(pushed):016x}, PSRAM base {AWE32_PSRAM_BASE:#x} (volatile)")


def build_romfree(a, img, place):
    """--data-sector: the release UF2s from firmware + bitstreams alone."""
    sec = read_data_sector(a.data_sector)
    magic, ver, n = struct.unpack_from('<III', sec, 0)
    awe = None
    if a.awe32_rom:                      # the awe32 data, only to make the record when the sector
        awe = awe32_place(a, place)      # predates awe32: no UF2 ever carries it (emit_uf2s)
    if magic == MAGIC and ver == 7 and n == 8:
        if not awe:
            sys.exit(f"{a.data_sector}: an eight-persona (v7) sector: --awe32-rom/-gm/-gs add the awe32 record")
        awe32_add(sec, img, awe, 0)
        magic, ver, n = struct.unpack_from('<III', sec, 0)
    elif a.emit_data_sector:
        sys.exit('--data-sector: --emit-data-sector needs a build with ROMs (or the v7 -> v8 step)')
    if magic != MAGIC or ver != MANIFEST_VER or n != len(PERSONAS):
        sys.exit(f"{a.data_sector}: not a v8 {len(PERSONAS)}-persona (manifest v{MANIFEST_VER}) sector")
    place_firmware(a, place)
    place_opl3_dmx(a, place)
    for i in range(n):
        r = REC_OFF + i * REC_LEN
        name = bytes(sec[r:r + 8]).rstrip(b'\0').decode()
        bit_off, bit_len = struct.unpack_from('<II', sec, r + 8)
        codec, bit_raw = sec[r + 75], struct.unpack_from('<I', sec, r + 76)[0]
        if BIT_SLOTS.get(name) != bit_off or bit_len or codec != CODEC_STORED or bit_raw:
            sys.exit(f"{a.data_sector}: record {i} ({name}) does not match the v8 map")
        bit = read_bit(getattr(a, BIT_OF[name] + '_bit'))
        place(bit_off, bit, f'{name} bitstream', BB_BIT_SLOT if BIT_OF[name] == 'bb' else BIT_SLOT)
        struct.pack_into('<I', sec, r + 12, len(bit))
    img[MANIFEST_OFF:MANIFEST_OFF + 0x1000] = sec
    print(f"  {f'manifest v{MANIFEST_VER}':14s} @0x{MANIFEST_OFF:06X}  data records from {a.data_sector}")
    if a.emit_data_sector:
        write_data_sector(a.emit_data_sector, img)
    write_version_block(a, img)
    open(a.out, 'wb').write(img)
    print(f"wrote {a.out} ({len(img):,} bytes, no ROM data)")
    emit_uf2s(a, img)


def main():
    ap = argparse.ArgumentParser(
        description='Build the v8 flash image (32 MB) and the release UF2s. '
                    'See the module docstring for the map.')
    ap.add_argument('--fw', required=True, help='RP2040 firmware .bin (fw/rp2040/tierb build)')
    for p in BITSTREAMS:
        ap.add_argument(f'--{p}-bit', required=True,
                        help=f'{p}_card.bit (header stripped here) or a raw .bin' +
                             (' (BB_BTS, OPL3 and FB01)' if p == 'bb' else ''))
    ap.add_argument('--mt32-sdram', help='sim/mt32top/sdram_init.mem, the sim PSRAM image (the permuted PCM ROM)')
    ap.add_argument('--mt32-ctl', help='sim/mt32top/ctl.mem, the control ROM')
    ap.add_argument('--cm32l-sdram', help='sim/cm32ltop/sdram_init.mem, the sim PSRAM image')
    ap.add_argument('--cm32l-ctl', help='sim/cm32ltop/ctl.mem')
    ap.add_argument('--mu50-roms', help='dir with xr174c0.ic7, xq057c0.ic18, xq058c0.ic19 (MAME mu50 v1.05)')
    ap.add_argument('--sc55mk2-roms', help='dir with sc55mk2_waverom{1,2}.bin, sc55mk2_rom2.bin, '
                                           'sc55mk2_rom1.bin and sc55mk2_rom_sm.bin')
    ap.add_argument('--gs2k-pack', help='GS2K pack dir: samples.bin + ctl.bin (make gs2k-pack)')
    ap.add_argument('--fb01-rom', help='the 32 KB FB-01 program ROM (optional: without it the slot stays blank)')
    ap.add_argument('--awe32-rom', help='awe32.raw, the AWE32 sound ROM (AWE-DUMP, 1 MB)')
    ap.add_argument('--awe32-gm', help='the GM bank table: tools/awe/awe_mkbank SYNTHGM.SBK gm.aweb')
    ap.add_argument('--awe32-gs', help='the GS bank table: tools/awe/awe_mkbank SYNTHGS.SBK gs.aweb')
    fmt = lambda s: int(s, 0)
    ap.add_argument('--mt32-fmt', type=fmt, default=FMT_CM32L,
                    help='mt32 telemetry format id (default 0x34: the cm32l bitstream; 0x36 for a build with -tclargs instr)')
    ap.add_argument('--cm32l-fmt', type=fmt, default=FMT_CM32L,
                    help='cm32l telemetry format id (default 0x34; 0x36 for a build with -tclargs instr)')
    ap.add_argument('--sc55mk2-fmt', type=fmt, default=FMT_MK2,
                    help='sc55mk2 telemetry format id (default 0x52; 0x54 for a build with -tclargs instr)')
    ap.add_argument('--opl3-dmx', default=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'build', 'opl3-dmxopl.bin'),
                    help='the OPL3 DMXOPL bank block (default build/opl3-dmxopl.bin, tools/opl3_mkdmx.py)')
    ap.add_argument('-o', '--out', required=True, help='the 32 MB .img')
    ap.add_argument('--version', default=None,
                    help='release version string for the RLVR block (default: '
                         'git describe --tags --always --dirty)')
    ap.add_argument('--uf2-release', help='update UF2: firmware, manifest sector and the '
                                          'five bitstream slots; keeps ROM data and settings')
    ap.add_argument('--uf2-full', help='recovery UF2: the --uf2-release payload with every '
                                       'other sector of the lower 16 MB written blank, which '
                                       'wipes ROM data and settings')
    ap.add_argument('--data-sector',
                    help='build WITHOUT ROMs: take the data records and hash tables '
                         'from this manifest sector file (build/v8-data-sector.hex) '
                         'and place only the firmware and the five bitstreams')
    ap.add_argument('--emit-data-sector',
                    help='write the manifest sector of this ROM build as a data-sector '
                         'file for --data-sector (bitstream lengths and version block '
                         'cleared)')
    a = ap.parse_args()

    img = bytearray(b'\xFF' * FLASH_SIZE)

    def place(off, data, what, limit):
        if len(data) > limit:
            sys.exit(f"{what}: {len(data)} bytes exceeds slot {limit}")
        img[off:off+len(data)] = data
        print(f"  {what:14s} @0x{off:06X}  {len(data):>9,} bytes")
        return len(data)

    if a.data_sector:
        return build_romfree(a, img, place)
    for need in ('mt32_sdram', 'mt32_ctl', 'cm32l_sdram', 'cm32l_ctl', 'mu50_roms',
                 'sc55mk2_roms', 'gs2k_pack', 'awe32_rom', 'awe32_gm', 'awe32_gs'):
        if getattr(a, need) is None:
            sys.exit(f"--{need.replace('_', '-')} is required (or --data-sector for a build without ROMs)")

    place_firmware(a, place)
    place_opl3_dmx(a, place)

    bits = {b: read_bit(getattr(a, b + '_bit')) for b in BITSTREAMS}
    place(SC55MK1_BIT_OFF, bits['mu50'], 'mu50 bitstream', BIT_SLOT)
    place(CM32L_BIT_OFF, bits['cm32l'], 'cm32l bitstream', BIT_SLOT)

    def place_segs(base, limit, segs, what):
        entries = []
        off = base
        for k, (hw, blob) in enumerate(segs):
            if off + len(blob) > base + limit:
                sys.exit(f"{what}: segments exceed slot")
            place(off, blob, f'{what} seg{k}', base + limit - off)
            entries.append((off, len(blob), hw))
            off += (len(blob) + 0xFFF) & ~0xFFF     # 4K-align next segment
        return entries, off

    def rom_only(segs, what):
        """Drop the test-piece segment (always at PIECE_HW): the image carries ROMs only."""
        kept = [(hw, blob) for hw, blob in segs if hw != PIECE_HW]
        for hw, blob in segs:
            if hw == PIECE_HW:
                print(f"  {what:14s} stripped piece segment @hw 0x{hw:06X} "
                      f"({len(blob):,} bytes)")
        return kept

    from rl_roms import verify as verify_rom

    # mu50: the waves (from the upper 16 MB) and the program ROM into PSRAM
    mu_w, mu_p = mu50_images(a.mu50_roms)
    place(MU50_UPPER_OFF, mu_w, 'mu50 waves (upper)', MU50_UPPER_SLOT)
    place(MU50_PROG_OFF, mu_p, 'mu50 program', 0x80000)
    mu50_imgs = [(MU50_UPPER_OFF, len(mu_w), 0), (MU50_PROG_OFF, len(mu_p), MU50_PROG_HW)]

    # mt32: the 512 KB PCM into PSRAM, the control ROM into its BRAM window
    mt32_segs = rom_only(mem_segments(read_word_mem(a.mt32_sdram), max_segs=2), 'mt32 psram')
    mt32_ctl = read_byte_mem(a.mt32_ctl)
    if len(mt32_ctl) != MT32_CTL_SLOT:
        sys.exit(f"mt32 control ROM: {len(mt32_ctl)} bytes, the MT-32 2.07's is 131072")
    mt32_imgs, mo = place_segs(MT32_DATA_OFF, DATA_SLOT - 0x10000, mt32_segs, 'mt32 psram')
    place(MT32_CTL_OFF, mt32_ctl, 'mt32 ctlrom', MT32_CTL_SLOT)
    mt32_imgs += [(MT32_CTL_OFF, len(mt32_ctl), CTL_WINDOW_HW)]

    # sc55mk2: wave ROMs + rom2 in the upper 16 MB, rom1 / rom_sm in the lower
    place(MK2_BIT_OFF, bits['sc55mk2'], 'mk2 bitstream', BIT_SLOT)
    mk2_imgs, _ = place_segs(MK2_UPPER_OFF, MK2_UPPER_SLOT, mk2_images(a.sc55mk2_roms),
                             'mk2 psram (upper)')
    mk2_rom1 = bytes(verify_rom(os.path.join(a.sc55mk2_roms, 'sc55mk2_rom1.bin')))
    mk2_romsm = bytes(verify_rom(os.path.join(a.sc55mk2_roms, 'sc55mk2_rom_sm.bin')))
    if len(mk2_rom1) != 32768 or len(mk2_romsm) != 4096:
        sys.exit(f"mk2 rom1/rom_sm: {len(mk2_rom1)}/{len(mk2_romsm)} bytes, "
                 f"expected 32768/4096")
    place(MK2_ROM1_OFF, mk2_rom1, 'mk2 rom1', MK2_ROM_SLOT)
    place(MK2_ROMSM_OFF, mk2_romsm, 'mk2 rom_sm', MK2_ROM_SLOT)
    mk2_imgs += [(MK2_ROM1_OFF, len(mk2_rom1), ROM1_WINDOW_HW),
                 (MK2_ROMSM_OFF, len(mk2_romsm), ROMSM_WINDOW_HW)]

    # cm32l: a 1 MB PCM at hw 0. The lower 512 KB must equal the stored mt32
    # PCM segment byte for byte; the record points into the mt32 slot for it
    # and the cm32l slot stores only the upper half.
    cm32l_segs = rom_only(mem_segments(read_word_mem(a.cm32l_sdram), max_segs=2), 'cm32l psram')
    cm32l_ctl = read_byte_mem(a.cm32l_ctl)
    pcm_hw, pcm_blob = cm32l_segs[0]
    if pcm_hw != 0 or len(pcm_blob) != 2 * PCM_HALF_B:
        sys.exit(f"cm32l seg0 unexpected: hw={pcm_hw:#x} len={len(pcm_blob):#x} "
                 f"(want hw 0, 1 MB permuted PCM)")
    mt32_pcm_off, mt32_pcm_len, mt32_pcm_hw = mt32_imgs[0]
    if mt32_pcm_hw != 0 or mt32_pcm_len != PCM_HALF_B:
        sys.exit("mt32 seg0 is not the 512 KB PCM segment; the shared PCM half cannot be used")
    if bytes(img[mt32_pcm_off:mt32_pcm_off + mt32_pcm_len]) != pcm_blob[:PCM_HALF_B]:
        sys.exit("cm32l PCM lower half != stored mt32 PCM segment (permutation drift?)")
    print(f"  {'cm32l pcm lo':14s} -> shared with mt32 seg0 @0x{mt32_pcm_off:06X} (byte-verified)")
    cm32l_imgs = [(mt32_pcm_off, mt32_pcm_len, 0)]
    rest = [(PCM_HALF_HW, pcm_blob[PCM_HALF_B:])] + cm32l_segs[1:]
    placed, co = place_segs(CM32L_DATA_OFF, DATA_SLOT - 0x10000, rest, 'cm32l psram')
    cm32l_imgs += placed
    cctl_off = (co + 0xFFF) & ~0xFFF
    place(cctl_off, cm32l_ctl, 'cm32l ctlrom', CM32L_DATA_OFF + DATA_SLOT - cctl_off)
    cm32l_imgs.append((cctl_off, len(cm32l_ctl), CTL_WINDOW_HW))

    # gs2k: bitstream and control tables in the lower 16 MB, samples in the
    # upper (PSRAM hw 0 in its own frame). The firmware reads ctl.bin in place
    # (FW_TABLE_HW: never pushed).
    place(GS2K_BIT_OFF, bits['gs2k'], 'gs2k bitstream', BIT_SLOT)
    samples = open(os.path.join(a.gs2k_pack, 'samples.bin'), 'rb').read()
    gctl = open(os.path.join(a.gs2k_pack, 'ctl.bin'), 'rb').read()
    if gctl[:4] != b'GS2K':
        sys.exit("ctl.bin: not a GS2K control blob")
    if len(samples) & 3:
        samples += b'\0' * (4 - (len(samples) & 3))
    place(GS2K_SAMPLES_OFF, samples, 'gs2k samples (upper)', GS2K_SAMPLES_SLOT)
    place(GS2K_CTL_OFF, gctl, 'gs2k ctl tables', GS2K_CTL_SLOT)
    gs2k_imgs = [(GS2K_SAMPLES_OFF, len(samples), 0), (GS2K_CTL_OFF, len(gctl), FW_TABLE_HW)]

    # BB_BTS / OPL3: the bb bitstream, nothing else (the BeepBlaster's
    # firmware is in it, the OPL3's instruments are in the RP2040 firmware)
    place(BB_BIT_OFF, bits['bb'], 'bb bitstream', BB_BIT_SLOT)

    if a.fb01_rom:
        place(FB01_ROM_OFF, bytes(verify_rom(a.fb01_rom)), 'fb01 rom', FB01_ROM_SLOT)
    fb01_imgs = [(FB01_ROM_OFF, FB01_ROM_SLOT, ROM1_WINDOW_HW)]

    # awe32: bitstream, sound ROM and the GS RAM samples pushed, the bank tables read in place
    place(AWE32_BIT_OFF, bits['awe32'], 'awe32 bitstream', BIT_SLOT)
    awe32_imgs = awe32_place(a, place)

    def persona(name, imgs, sel_hw, sel_val, fmt):
        if len(imgs) > 4:
            sys.exit(f"{name}: {len(imgs)} images (> 4)")
        b = name.encode()[:8].ljust(8, b'\0')
        b += struct.pack('<III', BIT_SLOTS[name], len(bits[BIT_OF[name]]), len(imgs))
        for i in range(4):
            off, ln, hw = imgs[i] if i < len(imgs) else (0, 0, 0)
            b += struct.pack('<III', off, ln, hw)
        # 0x44 sel_hw, 0x48 sel value, 0x4A telemetry fmt, 0x4B codec,
        # 0x4C uncompressed length (0 for a stored bitstream)
        b += struct.pack('<IHBB', sel_hw, sel_val, fmt, CODEC_STORED)
        b += struct.pack('<I', 0)
        assert len(b) == REC_LEN, f"manifest record is {len(b)} bytes, fw walks {REC_LEN}"
        return b

    # Record order mt32, cm32l, sc55mk1, sc55mk2, gs2k, BB_BTS, OPL3, FB01 is the
    # order the button cycles through. The firmware, the flasher and the tools look personas up
    # by name; the hash tables below follow the same order.
    man = struct.pack('<III', MAGIC, MANIFEST_VER, len(PERSONAS))
    man += persona('mt32', mt32_imgs, SEL_REG_HW, SEL_LIVE, a.mt32_fmt)
    man += persona('cm32l', cm32l_imgs, SEL_REG_HW, SEL_LIVE, a.cm32l_fmt)
    man += persona('mu50', mu50_imgs, SEL_REG_HW, SEL_LIVE, FMT_MU50)
    man += persona('sc55mk2', mk2_imgs, SEL_REG_HW, SEL_LIVE, a.sc55mk2_fmt)
    man += persona('gs2k', gs2k_imgs, SEL_HW_GS2K, 0, FMT_GS2K)
    man += persona('BB_BTS', [], SEL_REG_HW, SEL_BB_BTS, FMT_BB)
    man += persona('OPL3', [], SEL_REG_HW, SEL_OPL3, FMT_BB)
    man += persona('FB01', fb01_imgs, SEL_REG_HW, SEL_FB01, FMT_BB)
    man += persona('awe32', awe32_imgs, SEL_REG_HW, SEL_LIVE, FMT_AWE32)
    img[MANIFEST_OFF:MANIFEST_OFF+len(man)] = man

    # Expected bulk-push hashes, one per persona, in manifest order. Hashed
    # from the bytes placed in flash rather than from the source files, so a
    # bad flash write is caught as well as a bad link. The table sits in the
    # manifest sector, so one sector write updates both.
    gs2k_pushed = [im for im in gs2k_imgs if im[2] != FW_TABLE_HW]
    # FB01's entry is empty here, so all its hashes come out as "none"
    awe32_pushed = [im for im in awe32_imgs if im[2] != FW_TABLE_HW]
    all_imgs = [mt32_imgs, cm32l_imgs, mu50_imgs, mk2_imgs, gs2k_pushed, [], [], [], awe32_pushed]
    tbl = struct.pack('<II', PUSH_TBL_MAGIC, len(all_imgs))
    for imgs in all_imgs:
        tbl += struct.pack('<Q', push_hash([(hw, bytes(img[o:o+ln])) for o, ln, hw in imgs]))
    img[PUSH_TBL_OFF:PUSH_TBL_OFF+len(tbl)] = tbl
    print(f"  {'push hashes':14s} @0x{PUSH_TBL_OFF:06X}  {len(tbl):>9,} bytes "
          f"({len(all_imgs)} personas)")
    # Resident map (RLRM): u32 magic, u32 fmt 2, u32 n, u32 0, then per
    # persona in manifest order u32 base_hw, u32 extent_hw, u64 hash_cold,
    # u64 hash_warm (24 bytes).
    sel_hws = [SEL_REG_HW] * 4 + [SEL_HW_GS2K] + [SEL_REG_HW] * 4
    res_in = list(zip(PERSONAS, all_imgs, sel_hws))
    res = resident_map(res_in, img)
    rtbl = struct.pack('<IIII', RES_TBL_MAGIC, RES_TBL_FMT, len(res), 0)
    for b, e, hc, hw_ in res:
        rtbl += struct.pack('<IIQQ', b, e, hc, hw_)
    img[RES_TBL_OFF:RES_TBL_OFF + len(rtbl)] = rtbl
    write_solo(img, solo_hashes(res_in, res, img))
    write_fwtab(img, [mt32_imgs, cm32l_imgs, mu50_imgs, mk2_imgs, gs2k_imgs, [], [], [], awe32_imgs])
    print(f"  {'resident map':14s} @0x{RES_TBL_OFF:06X}  {len(rtbl):>9,} bytes: " +
          ', '.join(f"{n} @{b:#x}" for n, (b, e, _, _) in zip(PERSONAS, res)) +
          f"  (top {max(b + (e & 0x7FFFFFFF) for b, e, _, _ in res):#x} of {PSRAM_HW:#x} halfwords)")
    print(f"  {f'manifest v{MANIFEST_VER}':14s} @0x{MANIFEST_OFF:06X}  {len(man):>9,} bytes "
          f"({len(PERSONAS)} personas, bitstreams stored)")

    write_version_block(a, img)

    open(a.out, 'wb').write(img)
    print(f"wrote {a.out} ({len(img):,} bytes)")

    if a.emit_data_sector:
        write_data_sector(a.emit_data_sector, img)

    emit_uf2s(a, img)


def emit_uf2s(a, img):
    """Write the UF2 files the command line asked for, from the finished image.

    A release UF2 carries the firmware, the manifest sector (forced, so the
    version block and records land whole and a stale manifest never
    survives), the five bitstream slots and the OPL3's DMXOPL bank (forced,
    so no stale block survives either). It never carries a data slot:
    those hold Roland ROMs."""
    release_ranges = [(FW_OFF, FW_SLOT, False),
                      (MANIFEST_OFF, MANIFEST_OFF + 0x1000, True)] \
                   + [(off, off + BIT_SLOT, False) for off in
                      (CM32L_BIT_OFF, SC55MK1_BIT_OFF, MK2_BIT_OFF, GS2K_BIT_OFF, AWE32_BIT_OFF)] \
                   + [(BB_BIT_OFF, BB_BIT_OFF + BB_BIT_SLOT, False),
                      (OPL3_DMX_OFF, OPL3_DMX_OFF + OPL3_DMX_SLOT, True)]
    from rl_fwcrc import ext_info
    x = ext_info(bytes(img[FW_OFF:FW_OFF + FW_SLOT]))
    if x:                                # forced: every sector the firmware checks lands
        release_ranges.append((FW_EXT_OFF, FW_EXT_OFF + (x[1] + 0xFFF & ~0xFFF), True))
    if a.uf2_release:
        # The update artifact: the card keeps its ROM data and settings. A
        # card without ROM data boots to the red "no ROM data" state until
        # the web flasher writes the ROMs.
        write_uf2_file(a.uf2_release, release_ranges, img)
    if a.uf2_full:
        # The recovery artifact: the same payload, covering all of the lower
        # 16 MB, so every sector the release does not fill is written blank.
        # That wipes the ROM data slots, the free space and the settings
        # sector. It is built from a masked copy of the image, so everything
        # outside release_ranges is FF by construction and no ROM byte can
        # reach it.
        wipe = bytearray(b'\xFF' * LOWER_SIZE)
        for start, end, _force in release_ranges:
            wipe[start:end] = img[start:end]
        write_uf2_file(a.uf2_full, [(0, LOWER_SIZE, True)], wipe)


if __name__ == '__main__':
    main()
