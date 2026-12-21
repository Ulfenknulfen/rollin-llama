# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
#
# Repo-root targets. The sims have their own Makefiles (sim/*), the
# bitstreams their Vivado TCLs (build/*) and the firmware its CMake tree
# (fw/rp2040/tierb). This file turns their outputs into flash artifacts.
# BUILDING.md walks through the whole sequence.
#
#   make uf2      build the two public UF2s WITHOUT ROMs: the firmware, the
#                 six bitstreams in BITS and the committed data records
#                 (build/v8-data-sector.hex). Writes
#                 build/card/rollin-llama-<version>.uf2 (update: keeps ROMs
#                 and settings) and -full.uf2 (recovery: wipes the lower
#                 16 MB). <version> is `git describe`. Also writes
#                 rollin-llama-<version>-nodata.img, the 32 MB image the UF2s
#                 come from, with no ROM data in it.
#   make release  the same two UF2s plus the full 32 MB .img, built WITH the
#                 ROMs. Refuses to run unless HEAD is exactly a clean tag,
#                 checks with rl_bits_check that every bitstream's .src
#                 stamp names HEAD and a clean tree, verifies the image with
#                 rl_manifest_check, and fails if the data records no longer
#                 match build/v8-data-sector.hex.
#                 FULL_ONLY=1 builds the -full file alone, for a release that
#                 changes the flash map or the manifest layout.
#   make gs2k-pack
#                 build the GS2K pack (samples.bin + ctl.bin) from your
#                 MU2000 ROMs in roms/mu2000, into GS2K_PACK.
#   make venv     create .venv with the Python packages in requirements.txt.
#                 tools/test.sh uses it when it exists.
#   make test     run the tests with tools/test.sh. TESTS names the tiers
#                 or tests (default: quick), JOBS how many run at a time.
#                 CONTRIBUTING.md says which tests a change needs.
#   make dos      assemble dos/ROLLIN.COM from dos/rollin.asm (nasm).
#   make clean    wipe every build artifact: all sim objects and staged
#                 data, the ROM-derived build/data tree, bitstreams and
#                 images in build/card, the test runs in build/test,
#                 the firmware CMake tree, logs and __pycache__.
#
# clean does not touch the inputs you supply: roms/, .venv,
# sim/synth/ref_data/, the staged unisim cells in sim/funcsim, or the
# submodules in ext/.

CLEAN_DIRS := sim/analog_stage sim/audio_stream sim/bulk sim/cm32ltop \
              sim/dac_gain sim/disp_stream sim/funcsim sim/gs2ktop sim/live \
              sim/mcs96/pacer sim/mcs96/sfr sim/midi_ovf sim/mt32_outbuf sim/mt32top \
              sim/psram sim/rp2040 sim/sc55mk1 sim/sc55mk1top sim/sc55mk2 \
              sim/sm_romfill sim/uart sim/wav sim/wcache

PERSONAS    := mt32 cm32l sc55mk1 sc55mk2 gs2k BB_BTS OPL3 FB01
# one bitstream per name; BB_BTS, OPL3 and FB01 share bb_card.bit
BITSTREAMS  := mt32 cm32l sc55mk1 sc55mk2 gs2k bb
FW_BIN      := fw/rp2040/tierb/build/rl_tierb.bin
DATA_SECTOR := build/v8-data-sector.hex
# Bitstreams: <name>_card.bit from the build/<name> TCLs, -2 speed
# grade (rev 1.1 boards), all built from the same commit as the firmware.
BITS        ?= build/card/release-bits
# The GS2K pack is ROM-derived: staged locally like roms/, never committed.
# Only the release .img carries it. A UF2 cannot reach the upper 16 MB where
# the samples live.
GS2K_PACK   ?= build/data/gs2k
FULL_ONLY   ?=
TESTS       ?= quick
JOBS        ?=

BIT_ARGS := --mt32-bit $(BITS)/mt32_card.bit --cm32l-bit $(BITS)/cm32l_card.bit \
            --sc55mk1-bit $(BITS)/sc55mk1_card.bit --sc55mk2-bit $(BITS)/sc55mk2_card.bit \
            --gs2k-bit $(BITS)/gs2k_card.bit --bb-bit $(BITS)/bb_card.bit

.PHONY: help uf2 release gs2k-pack venv test dos clean

help:
	@grep '^#   make' Makefile | cut -c2-

check-inputs:
	@test -f $(FW_BIN) || { echo "missing $(FW_BIN): build the firmware first (BUILDING.md)"; exit 1; }
	@for f in $(BITSTREAMS); do \
	  test -f $(BITS)/$${f}_card.bit || { echo "missing $(BITS)/$${f}_card.bit"; exit 1; }; \
	done
.PHONY: check-inputs

uf2: check-inputs
	@mkdir -p build/card
	@ver=$$(git describe --tags --always --dirty); \
	python3 tools/rl_mkflash.py --version $$ver --fw $(FW_BIN) $(BIT_ARGS) \
	  --data-sector $(DATA_SECTOR) \
	  -o build/card/rollin-llama-$$ver-nodata.img \
	  --uf2-release build/card/rollin-llama-$$ver.uf2 \
	  --uf2-full build/card/rollin-llama-$$ver-full.uf2

release: check-inputs
	@ver=$$(git describe --tags --always --dirty); \
	case "$$ver" in \
	  *-dirty) echo "refusing: working tree is dirty ($$ver)"; exit 1;; \
	  v[0-9]*-g*|v[0-9]*-*-g*) echo "refusing: HEAD is past the tag ($$ver)"; exit 1;; \
	  v[0-9]*) ;; \
	  *) echo "refusing: no release tag at HEAD ($$ver)"; exit 1;; \
	esac; \
	python3 tools/rl_bits_check.py $(BITS) $(BITSTREAMS) || exit 1; \
	test -f $(GS2K_PACK)/samples.bin -a -f $(GS2K_PACK)/ctl.bin || \
	  { echo "refusing: no GS2K pack in $(GS2K_PACK) (make gs2k-pack, or GS2K_PACK=<dir>)"; exit 1; }; \
	echo "building release $$ver"; \
	mkdir -p build/card; \
	python3 tools/rl_mkflash.py --fw $(FW_BIN) $(BIT_ARGS) \
	  --sc55mk1-sdram sim/sc55mk1top/sdram_init_pack.mem \
	  --sc55mk1-rom1 roms/sc55-mk1/sc55mk1_rom1.bin \
	  --mt32-sdram sim/mt32top/sdram_init.mem --mt32-ctl sim/mt32top/ctl.mem \
	  --cm32l-sdram sim/cm32ltop/sdram_init.mem --cm32l-ctl sim/cm32ltop/ctl.mem \
	  --sc55mk2-roms roms/sc55-mk2 --gs2k-pack $(GS2K_PACK) \
	  -o build/card/rollin-llama-$$ver.img \
	  --emit-data-sector build/card/v8-data-sector.hex \
	  --uf2-full build/card/rollin-llama-$$ver-full.uf2 \
	  $(if $(FULL_ONLY),,--uf2-release build/card/rollin-llama-$$ver.uf2) && \
	python3 tools/rl_manifest_check.py build/card/rollin-llama-$$ver.img \
	  $(foreach p,$(BITSTREAMS),--bit $(p)=$(BITS)/$(p)_card.bit) && \
	{ diff -q build/card/v8-data-sector.hex $(DATA_SECTOR) || \
	  { echo "the data records changed: copy build/card/v8-data-sector.hex to $(DATA_SECTOR) and commit it"; exit 1; }; } && \
	echo "release $$ver: $(if $(FULL_ONLY),,build/card/rollin-llama-$$ver.uf2 (public update) + )build/card/rollin-llama-$$ver-full.uf2 (public recovery) + .img (32 MB with ROMs, do not publish)"

gs2k-pack:
	node tools/gs2k_pack.mjs roms/mu2000 $(GS2K_PACK)

dos:
	cd dos && nasm -f bin rollin.asm -o ROLLIN.COM

venv:
	python3 -m venv .venv
	.venv/bin/python3 -m pip install -r requirements.txt

test:
	tools/test.sh $(if $(JOBS),-j $(JOBS)) $(TESTS)

clean:
	for d in $(CLEAN_DIRS); do $(MAKE) -C $$d clean || exit 1; done
	rm -rf build/data build/card build/test fw/rp2040/tierb/build
	find sim -name '*.log' -delete
	find . -path ./ext -prune -o -name __pycache__ -type d -prune -exec rm -rf {} +
