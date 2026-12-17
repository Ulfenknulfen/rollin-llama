# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# REAL-ROM MT-32 card-top acceptance gate ("mt32"): Roland's control ROM, our
# MCS-96, our board model, our LA32 engine, inside the production card shell,
# verified at the pins.
#
#   make data     build the PSRAM image + ctl.mem from roms/mt32 (gitignored)
#   make restage  re-stage ctl.mem from $(CTLROM_NAME) -- use on a ROM SWAP
#   make check-rom  assert ctl.mem really came from $(CTLROM_NAME)
#   make build    verilate the card top + tb
#   make record   gate (b) with the golden check OFF -- prints MT32_RESULT
#   make gate     gates (a)+(b): boot to sign-on, render piece 4, check golden
#   make sweep    gate (c): 5-point +bootphase sweep, all hashes must agree
#   make twice    gate (d): two runs from clean, same hash
#   make live     gate (e): live-mode smoke, a note through the card MIDI path
#   make all      data + build + gate + sweep + twice + live
#
# WHICH CONTROL ROM.  The card ships MT-32 **v1.07**
# (roms/mt32/MT32_CONTROL.ROM, the reference dump in tools/rl_roms.py), so
# that is the default here and the golden the tb checks.
#
# Switching ROMs is a `$(MAKE) restage`, never an edit-in-place: ctl.mem is
# gitignored and older-than-nothing, so a plain `make` after a swap would
# happily keep the previous ROM's bytes.  tools/mt32_mkmem.py stamps
# ctl_src.txt beside ctl.mem, `check-rom` (a prerequisite of every gate)
# compares it against $(CTLROM), and the sha1 is compiled into the tb so the
# RESULT line names the ROM that produced it.
#
# Everything ROM-derived here (ctl.mem, sdram_init.mem) is GENERATED and
# gitignored.  Nothing Roland wrote is committed, and nothing Roland wrote
# reaches the bitstream either -- see build/mt32/build_mt32.tcl.
ROMS  := ../../roms/mt32
CTLROM_NAME ?= MT32_CONTROL.ROM
CTLROM      := $(ROMS)/$(CTLROM_NAME)

HDL   := ../../hdl
CARD  := $(HDL)/card
MT32  := $(HDL)/mt32
MCS96 := $(HDL)/mcs96
# The LA32/BReverb chip RTL comes from the mt32-hdl submodule (override MT32_RTL=...).
MT32_RTL ?= ../../ext/mt32-hdl/rtl

SRCS := $(MCS96)/mcs96_decode_pkg.sv $(MCS96)/mcs96_core.sv \
        $(MCS96)/mcs96_sfr.sv $(MCS96)/mcs96_top.sv \
        $(MCS96)/mcs96_pacer.sv $(MCS96)/mt32_board.sv \
        $(MT32)/mt32_xing.sv $(MT32)/mt32_fetch.sv \
        $(MT32_RTL)/breverb_chip.sv \
        $(CARD)/midi_replayer.sv $(CARD)/audio_hash.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_mt32.sv \
        $(MT32_RTL)/la32_chip.sv $(MT32)/mt32_outbuf.sv $(MT32)/mt32_la32.sv \
        ../models/rl_sim_prims.sv ../models/rl_disp_mon.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_mt32.sv

CTL_BYTES = $(shell cat ctl_bytes.txt 2>/dev/null || echo 0)
# First 16 hex digits of the staged image's sha1, straight out of the stamp
# tools/mt32_mkmem.py wrote next to ctl.mem.  Compiled in, printed back out.
CTL_ID    = $(shell cut -c1-16 ctl_src.txt 2>/dev/null || echo 0)

# The five sweep points model the card's boot-to-boot variation: 0 is the
# alignment the golden was recorded at, the rest are arbitrary sub-tick
# offsets of the boot push.
PHASES := 0 37 100 300 767

.PHONY: displog all data restage check-rom build record gate sweep twice live mqburst clean

# Two passes on purpose: CTL_BYTES and CTL_ID are $(shell) reads of files
# `data` creates, and make expands those once, at parse time. A single-pass
# `all` on a clean tree stages the data and then verilates with CTL_BYTES=0.
all:
	$(MAKE) data
	$(MAKE) build check-rom gate sweep twice live
	@echo
	@echo "=== mt32 CARD-TOP GATE: GREEN ($(CTLROM_NAME)) ==="

# ------------------------------------------------------------------- data
data: sdram_init.mem ctl.mem

# The PSRAM image is PCM ROM + scenes; it does not depend on the control ROM,
# so it is built once and left alone across ROM swaps.
sdram_init.mem: ../../tools/mt32_mkmem.py $(ROMS)/MT32_PCM.ROM
	python3 ../../tools/mt32_mkmem.py --roms $(ROMS) \
	    --ctl-rom $(CTLROM_NAME) --out . > ctl_bytes.txt

ctl.mem ctl_src.txt: ../../tools/mt32_mkmem.py $(CTLROM)
	python3 ../../tools/mt32_mkmem.py --roms $(ROMS) \
	    --ctl-rom $(CTLROM_NAME) --ctl-only --out . > ctl_bytes.txt

# Force a re-stage.  Needed on a ROM SWAP, where the file-date rules above see
# a ctl.mem newer than a years-old .ROM and correctly do nothing -- correct,
# and exactly wrong for what we mean.
restage:
	@rm -f ctl.mem ctl_src.txt
	@$(MAKE) --no-print-directory ctl.mem

# Loud failure instead of a silent wrong-firmware render.
check-rom: ctl_src.txt
	@want=`shasum -a 1 $(CTLROM) | cut -d' ' -f1`; \
	 have=`cut -d' ' -f1 ctl_src.txt`; \
	 test "$$want" = "$$have" || { \
	   echo "ctl.mem was staged from a DIFFERENT control ROM:"; \
	   echo "  staged : $$have"; \
	   echo "  wanted : $$want  ($(CTLROM))"; \
	   echo "  fix    : make CTLROM_NAME=$(CTLROM_NAME) restage build"; \
	   exit 1; }
	@echo "[check-rom] ctl.mem is $(CTLROM_NAME)  (sha1 $(CTL_ID)...)"

# ------------------------------------------------------------------ build
build: obj_top/Vtb

# ctl_src.txt is a real prerequisite: CTL_ID is baked in at verilate time, so
# a re-staged ROM must force a rebuild or the binary would report the ROM it
# was built with rather than the one it is about to push.
obj_top/Vtb: $(SRCS) sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_mt32 \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -Mdir obj_top -Wno-fatal $(SRCS) -o Vtb

# Display-write census (rl_disp_mon, +displog): own object dir.
obj_disp/Vtb: $(SRCS) sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_mt32 \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -Mdir obj_disp -Wno-fatal $(SRCS) -o Vtb
displog: obj_disp/Vtb check-rom
	./obj_disp/Vtb +displog=disp_mt32.log 2>&1 | tee displog_run.log | grep -E "DISPMON|PASS|FAIL|TIMEOUT|MT32_RESULT"

# --------------------------------------------------------------- gate (b)
# Recording run: no golden comparison, just print MT32_RESULT.  Use this to
# produce a replacement value for EXP_HASH after an intentional HDL change --
# and record the provenance in the tb header when you do.
record: obj_top/Vtb check-rom
	./obj_top/Vtb +nogolden 2>&1 | tee record.log
	@grep MT32_RESULT record.log

# ------------------------------------------------------------ gates (a)(b)
gate: obj_top/Vtb check-rom
	./obj_top/Vtb 2>&1 | tee gate.log
	@grep -q "MT32-CARDTOP-PASS" gate.log \
	  && echo "[gate a+b] GREEN" || { echo "[gate a+b] FAIL"; exit 1; }

# --------------------------------------------------------------- gate (c)
# The release-gate proof.  Shifting the boot push against the free-running
# tick divider is the exact silicon boot-to-boot variable; if the five hashes
# do not collapse to one, the CPU is being released at an arbitrary tick phase
# and the acceptance number is luck.
sweep: obj_top/Vtb check-rom
	@rm -f sweep.txt
	@for p in $(PHASES); do \
	  echo "--- bootphase $$p ---"; \
	  ./obj_top/Vtb +bootphase=$$p +nogolden 2>&1 | tee sweep_$$p.log | \
	    grep MT32_RESULT | tee -a sweep.txt || exit 1; \
	done
	@n=$$(grep -o 'hash=[0-9a-f]*' sweep.txt | sort -u | wc -l | tr -d ' '); \
	 c=$$(wc -l < sweep.txt | tr -d ' '); \
	 echo "[gate c] $$c runs, $$n distinct hash(es)"; \
	 cat sweep.txt; \
	 test "$$n" = "1" -a "$$c" = "5" \
	   && echo "[gate c] GREEN -- release is tick-aligned" \
	   || { echo "[gate c] FAIL -- bootphase reaches the render"; exit 1; }

# --------------------------------------------------------------- gate (d)
twice: obj_top/Vtb check-rom
	./obj_top/Vtb +nogolden 2>&1 | grep MT32_RESULT > twice_a.txt
	./obj_top/Vtb +nogolden 2>&1 | grep MT32_RESULT > twice_b.txt
	@diff twice_a.txt twice_b.txt \
	  && echo "[gate d] GREEN -- two clean runs agree" \
	  || { echo "[gate d] FAIL -- run-to-run nondeterminism"; exit 1; }

# --------------------------------------------------------------- gate (e)
live: obj_top/Vtb check-rom
	./obj_top/Vtb +live 2>&1 | tee live.log
	@grep -q "MT32-LIVE-PASS" live.log \
	  && echo "[gate e] GREEN -- audio flows on the live MIDI path" \
	  || { echo "[gate e] FAIL"; exit 1; }

# 65-beat rx_valid burst; mq_drop must rise. No piece, no ROM push.
mqburst: obj_top/Vtb
	./obj_top/Vtb +mqburst 2>&1 | tee mqburst.log
	@grep -q "MT32-MQBURST-PASS" mqburst.log \
	  && echo "[mqburst] GREEN -- mq_drop rose" \
	  || { echo "[mqburst] FAIL"; exit 1; }

clean:
	rm -rf obj_top obj_disp sdram_init.mem ctl.mem ctl_src.txt ctl_bytes.txt \
	       *.log sweep.txt twice_*.txt
