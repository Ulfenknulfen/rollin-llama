# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# REAL-ROM CM-32L card-top acceptance gate ("cm32l"): Roland's v1.02 control
# ROM, our MCS-96 in its P8098 8-bit-bus configuration, our model of Roland's
# SECOND-GENERATION board, our LA32 engine with the CM-32L reverb tables and
# the gen-2 DAC transform, inside the production card shell, verified at the
# pins.  The sibling of sim/mt32top, and deliberately the same gate set.
#
#   make data     build the PSRAM image + ctl.mem from roms/cm32l (gitignored)
#   make restage  re-stage ctl.mem from $(CTLROM_NAME) -- use on a ROM SWAP
#   make check-rom  assert ctl.mem really came from $(CTLROM_NAME)
#   make build    verilate the card top + tb
#   make record   gate (b) with the golden check OFF -- prints CM32L_RESULT
#   make gate     gates (a)+(b): boot to sign-on, render piece 4, check golden
#   make sweep    gate (c): 5-point +bootphase sweep, all hashes must agree
#   make twice    gate (d): two runs from clean, same hash
#   make live     gate (e): live-mode smoke, a note through the card MIDI path
#   make all      data + build + gate + sweep + twice + live
#
#   make vcactl   the VCA POSITIVE CONTROL: the same render with VCA_MODE = 0
#                 (unity gain), in its own object dir.  Its hash must differ
#                 from the gate's.  Not part of `all`: it is a second full
#                 verilate.
#
# WHICH CONTROL ROM.  There is one: roms/cm32l/CM32L_CONTROL.ROM, the v1.02
# CM-32L / LAPC-I image, sha1 a439fbb3...  Everything here is written
# against it.  The staging tool stamps ctl_src.txt beside ctl.mem, `check-rom`
# (a prerequisite of every gate) compares it against $(CTLROM), and the sha1 is
# compiled into the tb so the RESULT line names the ROM that produced it.
#
# Switching ROMs is a `$(MAKE) restage`, never an edit-in-place: ctl.mem is
# gitignored and older-than-nothing, so a plain `make` after a swap would
# happily keep the previous ROM's bytes.
#
# BOTH PCM BANKS.  The CM-32L's 1 MiB wave ROM is the machine (the MT-32 has
# 512 KiB).  tools/mt32_mkmem.py stages the whole image contiguously at
# halfword 0 under the same bit permutation the card bootloader uses, and the
# engine's 19-bit ER_PCM_BASE/HI pair reaches sample 522,240, so both banks are
# addressable with no map change.  The firmware actually uses the second
# one (rhythm partials at pages C8/F0 = samples 409,600 and 491,520).
#
# Everything ROM-derived here (ctl.mem, sdram_init.mem) is GENERATED and
# gitignored.  Nothing Roland wrote is committed, and nothing Roland wrote
# reaches the bitstream either -- see build/cm32l/build_cm32l.tcl.
ROMS  := ../../roms/cm32l
CTLROM_NAME ?= CM32L_CONTROL.ROM
PCMROM_NAME ?= CM32L_PCM.ROM
CTLROM      := $(ROMS)/$(CTLROM_NAME)

HDL   := ../../hdl
CARD  := $(HDL)/card
MT32  := $(HDL)/mt32
MCS96 := $(HDL)/mcs96
WAVD  := ../wav
# The LA32/BReverb chip RTL comes from the mt32-hdl submodule (override MT32_RTL=...).
MT32_RTL ?= ../../ext/mt32-hdl/rtl

SRCS := $(MCS96)/mcs96_decode_pkg.sv $(MCS96)/mcs96_core.sv \
        $(MCS96)/mcs96_sfr.sv $(MCS96)/mcs96_top.sv \
        $(MCS96)/mcs96_pacer.sv $(MCS96)/cm32l_board.sv \
        $(MT32)/mt32_xing.sv $(MT32)/mt32_fetch.sv \
        $(MT32_RTL)/breverb_chip.sv \
        $(CARD)/midi_replayer.sv $(CARD)/audio_hash.sv \
        $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
        $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
        $(CARD)/rl_clkgen.sv $(CARD)/rl_top_cm32l.sv \
        $(MT32_RTL)/la32_chip.sv $(MT32)/mt32_outbuf.sv $(MT32)/mt32_la32.sv \
        ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv \
        tb_rl_top_cm32l.sv

CTL_BYTES = $(shell cat ctl_bytes.txt 2>/dev/null || echo 0)
# First 16 hex digits of the staged image's sha1, straight out of the stamp
# tools/mt32_mkmem.py wrote next to ctl.mem.  Compiled in, printed back out.
CTL_ID    = $(shell cut -c1-16 ctl_src.txt 2>/dev/null || echo 0)

# The five sweep points are sim/mt32top's. They model the card's boot-to-boot
# variation: 0 is the alignment the golden was recorded at, the rest are
# arbitrary sub-tick offsets of the boot push.
PHASES := 0 37 100 300 767

.PHONY: all data restage check-rom build record gate sweep twice live mqburst vcactl \
        render-build sched-build render-nonperturb clean

# Two passes on purpose: CTL_BYTES and CTL_ID are $(shell) reads of files
# `data` creates, and make expands those once, at parse time. A single-pass
# `all` on a clean tree stages the data and then verilates with CTL_BYTES=0.
all:
	$(MAKE) data
	$(MAKE) build check-rom gate sweep twice live
	@echo
	@echo "=== cm32l CARD-TOP GATE: GREEN ($(CTLROM_NAME)) ==="

# ------------------------------------------------------------------- data
data: sdram_init.mem ctl.mem

# The PSRAM image is PCM ROM + scenes; it does not depend on the control ROM,
# so it is built once and left alone across ROM swaps.  NAME THE CM-32L ROMS
# EXPLICITLY: mt32_mkmem.py's defaults are the MT-32's (roms/mt32 +
# MT32_{PCM,CONTROL}.ROM), same layout and same file names, different machine,
# and the only symptom of getting it wrong would be a wrong golden.
sdram_init.mem: ../../tools/mt32_mkmem.py $(ROMS)/$(PCMROM_NAME)
	python3 ../../tools/mt32_mkmem.py --roms $(ROMS) \
	    --pcm-rom $(PCMROM_NAME) --ctl-rom $(CTLROM_NAME) --out . > ctl_bytes.txt

ctl.mem ctl_src.txt: ../../tools/mt32_mkmem.py $(CTLROM)
	python3 ../../tools/mt32_mkmem.py --roms $(ROMS) \
	    --pcm-rom $(PCMROM_NAME) --ctl-rom $(CTLROM_NAME) \
	    --ctl-only --out . > ctl_bytes.txt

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
	verilator --binary -j 0 --timing --top-module tb_rl_top_cm32l \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -Mdir obj_top -Wno-fatal $(SRCS) -o Vtb

# ------------------------------------------------------------ the render rig
# The full-stack render rig: a song through the REAL stack (PSRAM under
# scanout/CPU contention, live crossing-FIFO back-pressure, the pacing FIFO
# and the VCA), with a WAV recorder on the card's own I2S pins, i.e. what the
# DAC sees.  +piece=N and +frames=N pick
# the slot; see tb_rl_top_cm32l.sv.
#
# The render binary is a SEPARATE build so the gate binary is untouched, and
# `make render-nonperturb` is the proof that the instruments do not move the
# acceptance number: same binary, no plusargs, piece 4, golden must reproduce.
WAV_FRAMES    ?= 5700000

obj_render/Vtb: $(SRCS) $(WAVD)/rl_wav_rec.sv sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_cm32l \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -GWAV_FRAMES=$(WAV_FRAMES) -GWAV_FILE='"cm32l_render.wav"' \
	    -Mdir obj_render -Wno-fatal $(SRCS) $(WAVD)/rl_wav_rec.sv -o Vtb

render-build: obj_render/Vtb

# diagnostic: render with the fetch cache bypassed (every read demand)
obj_render_nc/Vtb: $(SRCS) $(WAVD)/rl_wav_rec.sv sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_cm32l \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -GWAV_FRAMES=$(WAV_FRAMES) -GWAV_FILE='"cm32l_render_nc.wav"' \
	    -DCR_NO_FCACHE \
	    -Mdir obj_render_nc -Wno-fatal $(SRCS) $(WAVD)/rl_wav_rec.sv -o Vtb

# ------------------------------------------ deterministic MIDI-log replay
# +sched=<file> injects a logged play's MIDI at its own host send times over
# the service UART.  Separate object dir so a long piece render can run
# while this builds.
SCHED_WAV_FRAMES ?= 6000000
obj_sched/Vtb: $(SRCS) $(WAVD)/rl_wav_rec.sv sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_cm32l \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" \
	    -GWAV_FRAMES=$(SCHED_WAV_FRAMES) -GWAV_FILE='"cm32l_sched.wav"' \
	    -Mdir obj_sched -Wno-fatal $(SRCS) $(WAVD)/rl_wav_rec.sv -o Vtb

sched-build: obj_sched/Vtb

# The non-perturbation proof: the RENDER binary (recorder and stress counters
# compiled in), no plusargs, piece 4, golden comparison ON.
render-nonperturb: obj_render/Vtb
	./obj_render/Vtb 2>&1 | tee render_nonperturb.log
	@grep -q "CM32L-CARDTOP-PASS" render_nonperturb.log \
	  && echo "[nonperturb] GREEN -- instruments compiled in, golden unchanged" \
	  || { echo "[nonperturb] FAIL"; exit 1; }

# --------------------------------------------------------------- gate (b)
# Recording run: no golden comparison, just print CM32L_RESULT.  Use this to
# produce a replacement value for EXP_HASH after an intentional HDL change --
# and record the provenance in the tb header when you do.
record: obj_top/Vtb check-rom
	./obj_top/Vtb +nogolden 2>&1 | tee record.log
	@grep CM32L_RESULT record.log

# ------------------------------------------------------------ gates (a)(b)
gate: obj_top/Vtb check-rom
	./obj_top/Vtb 2>&1 | tee gate.log
	@grep -q "CM32L-CARDTOP-PASS" gate.log \
	  && echo "[gate a+b] GREEN" || { echo "[gate a+b] FAIL"; exit 1; }

# --------------------------------------------------------------- gate (c)
# The release-gate proof.  Shifting the boot push against the free-running
# tick divider is the exact silicon boot-to-boot variable; if the five hashes
# do not collapse to one, the CPU is being released at an arbitrary tick phase
# and the acceptance number is luck.  On this persona it
# proves one thing more than it does on mt32: the VCA gain is measured on the
# state-time grid, so a bootphase-dependent gain would show up here too.
sweep: obj_top/Vtb check-rom
	@rm -f sweep.txt
	@for p in $(PHASES); do \
	  echo "--- bootphase $$p ---"; \
	  ./obj_top/Vtb +bootphase=$$p +nogolden 2>&1 | tee sweep_$$p.log | \
	    grep CM32L_RESULT | tee -a sweep.txt || exit 1; \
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
	./obj_top/Vtb +nogolden 2>&1 | grep CM32L_RESULT > twice_a.txt
	./obj_top/Vtb +nogolden 2>&1 | grep CM32L_RESULT > twice_b.txt
	@diff twice_a.txt twice_b.txt \
	  && echo "[gate d] GREEN -- two clean runs agree" \
	  || { echo "[gate d] FAIL -- run-to-run nondeterminism"; exit 1; }

# --------------------------------------------------------------- gate (e)
live: obj_top/Vtb check-rom
	./obj_top/Vtb +live 2>&1 | tee live.log
	@grep -q "CM32L-LIVE-PASS" live.log \
	  && echo "[gate e] GREEN -- audio flows on the live MIDI path" \
	  || { echo "[gate e] FAIL"; exit 1; }

# 65-beat rx_valid burst; mq_drop must rise. No piece, no ROM push.
mqburst: obj_top/Vtb
	./obj_top/Vtb +mqburst 2>&1 | tee mqburst.log
	@grep -q "CM32L-MQBURST-PASS" mqburst.log \
	  && echo "[mqburst] GREEN -- mq_drop rose" \
	  || { echo "[mqburst] FAIL"; exit 1; }

# ------------------------------------------------- the VCA positive control
# A gain stage that is silently bypassed looks exactly like a gain stage that
# works, in every number the acceptance gate prints.  So build the SAME design
# with VCA_MODE = 0 and check that the hash differs from GOLD_V102.  The tb
# prints CM32L_VCA with the pre- and post-VCA peak and RMS; bypassed,
# post/pre = 1.0000.  The shipping law is gain = (250 - duty)/250.  At the
# mid-scale knob (+knob=200) v1.02 parks the duty at 45H = 69, gain 0.7236:
# pre peak 2800 rms 387.2, post peak 2026 rms 280.2.  At the default
# full-scale knob the duty is 0 and the gain is 65500/65536, so compare at
# +knob=200 (./obj_vcactl/Vtb +nogolden +knob=200) to see the level move.
# The vcactl hash is a control, not a second golden.
vcactl: obj_vcactl/Vtb check-rom
	./obj_vcactl/Vtb +nogolden 2>&1 | tee vcactl.log
	@grep -E "CM32L_RESULT|CM32L_VCA" vcactl.log
	@echo "compare with the VCA_MODE=1 numbers in record.log / gate.log"

obj_vcactl/Vtb: $(SRCS) sdram_init.mem ctl_src.txt
	verilator --binary -j 0 --timing --top-module tb_rl_top_cm32l \
	    -GCTL_BYTES=$(CTL_BYTES) -GCTL_ID="64'h$(CTL_ID)" -GVCA_MODE=0 \
	    -Mdir obj_vcactl -Wno-fatal $(SRCS) -o Vtb

clean:
	rm -rf obj_top obj_vcactl obj_render obj_render_nc obj_sched \
	       sdram_init.mem ctl.mem ctl_src.txt ctl_bytes.txt *.log *.wav \
	       sweep.txt twice_*.txt
