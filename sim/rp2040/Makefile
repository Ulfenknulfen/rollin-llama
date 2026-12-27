# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# Firmware tests: fw/rp2040/core compiled natively, driving the Verilated
# sc55mk1 card top through the real pins (see the tb_rl_fw.sv header), plus
# host unit tests of single core modules.
#
# The sc55mk1 card tests expect the production telemetry format (0x51). A top
# built with TELEM_INSTR = 1 sends 0x53; to run against it:
#     RL_SC55MK1_FMT=0x53 make run
HDL  := ../../hdl
CARD := $(HDL)/card
FW   := ../../fw/rp2040/core

COMMON_SV := $(CARD)/rl_afifo.sv $(CARD)/rl_bulk_rx.sv $(CARD)/rl_uart.sv $(CARD)/rl_audio_stream.sv $(CARD)/rl_disp_stream.sv $(CARD)/rl_aux_mux.sv \
             $(CARD)/rl_i2s_tx.sv $(CARD)/rl_dac_gain.sv $(CARD)/rl_vol_rom.sv $(CARD)/rl_analog_stage.sv $(CARD)/rl_analog_coef.sv $(CARD)/rl_psram_ctrl.sv $(CARD)/rl_psram_bridge.sv \
             $(CARD)/rl_clkgen.sv \
             ../models/rl_sim_prims.sv ../psram/rl_sim_psram.sv ../psram/rl_sim_psram_pads.sv rl_s7_cfg_model.sv

# CPU + PCM engine RTL from the sc55-hdl submodule (override SC55_RTL=...),
# behind the in-repo rename shims. The MT-32/CM-32L personas are gated in
# sim/mt32top and sim/cm32ltop.
SC55_RTL ?= ../../ext/sc55-hdl/rtl

SC55MK1_SV := $(SC55_RTL)/h8532_cpu.sv $(HDL)/h8532/h8532_core.sv \
           $(SC55_RTL)/pcm_engine.sv $(HDL)/pcm/pcm_core.sv \
           $(HDL)/sc55/synth_top_mk1.sv \
           $(CARD)/sc55mk1_cpu_mem.sv $(CARD)/midi_replayer.sv \
           $(CARD)/audio_hash.sv $(CARD)/sc55mk1_core.sv \
           $(COMMON_SV) $(CARD)/rl_top_sc55mk1.sv tb_rl_fw.sv

C_SRCS := $(abspath hal_sim.c fw_tests.c \
          $(FW)/bulk_push.c $(FW)/midi_pump.c $(FW)/midi_merge.c $(FW)/telemetry.c $(FW)/link_rx.c $(FW)/settings.c $(FW)/volume.c $(FW)/synthdef.c \
          $(FW)/fpga_config.c $(FW)/persona.c $(FW)/flash_layout.c \
          $(FW)/persona_select.c $(FW)/display.c)

SC55MK1_DATA := rom1.hex sdram_init.mem midi_chord.mem midi_bytes.txt

.PHONY: run unit unitstatus unitpsel unitlink unitsettings unitsettingsjs unitresample unitvol unitfwcrc unitopl3 unitopl3dmx unitopl3set unitsynthdef unitdisplay unitmidistate unitmidistatemerge unitfb01bat boot midi rompush persona manifest cycle codecrefuse pushhash resident residentshared upperflash solo data clean
run: unit unitstatus unitpsel unitlink unitsettings unitresample unitvol unitfwcrc unitopl3 unitopl3dmx unitopl3set unitsynthdef unitdisplay unitmidistate unitmidistatemerge unitfb01bat boot midi rompush persona manifest cycle codecrefuse pushhash resident residentshared upperflash solo

unitvol:
	cc -Wall -o obj_unit_vol unit_vol.c $(FW)/volume.c && ./obj_unit_vol

unitlink:
	cc -Wall -o obj_unit_lr unit_link_rx.c $(FW)/link_rx.c && ./obj_unit_lr

unitsettings:
	cc -Wall -o obj_unit_set unit_settings.c $(FW)/settings.c $(FW)/link_rx.c $(FW)/volume.c && ./obj_unit_set

# The same sector images through the web flasher's decoder (docs/settings.js).
unitsettingsjs:
	cc -Wall -o obj_unit_set unit_settings.c $(FW)/settings.c $(FW)/link_rx.c $(FW)/volume.c
	rm -rf obj_settings_img && mkdir obj_settings_img && ./obj_unit_set obj_settings_img
	node settings_js_test.mjs obj_settings_img

unitresample:
	cc -O2 -Wall -o obj_unit_rs unit_resample.c $(FW)/resample.c -lm && ./obj_unit_rs

unitfwcrc:
	cc -Wall -o obj_unit_fw unit_fw_check.c $(FW)/fw_check.c -lz && ./obj_unit_fw

# The OPL3 persona's GM driver against a register file (no chip).
unitopl3:
	cc -Wall -o obj_unit_opl3 unit_opl3.c $(FW)/opl3_ctl.c -lm && ./obj_unit_opl3

# The DMXOPL driver on the flash block (build/opl3-dmxopl.bin).
unitopl3dmx:
	cc -Wall -o obj_unit_opl3dmx unit_opl3dmx.c $(FW)/opl3_dmx.c $(FW)/fw_check.c -lm -lz && ./obj_unit_opl3dmx

# The user's own sets: the web flasher's block (docs/opl3bank.js) in the driver.
unitopl3set: unitopl3dmx
	node opl3bank_js_test.mjs obj_unit_opl3set.bin && ./obj_unit_opl3dmx obj_unit_opl3set.bin "Test Set"

# The synths' user defaults: messages, resets, the card-manager commands.
unitsynthdef:
	cc -Wall -o obj_unit_sd unit_synthdef.c $(FW)/synthdef.c && ./obj_unit_sd

unitfb01bat:
	cc -Wall -fsanitize=address,undefined -o obj_unit_fbb unit_fb01bat.c $(FW)/fb01_bat.c && ./obj_unit_fbb

unitmidistate:
	cc -Wall -fsanitize=address,undefined -o obj_unit_ms unit_midistate.c $(FW)/midi_state.c && ./obj_unit_ms

# midi_state.c with the real midi_merge.c, as main.c connects them
unitmidistatemerge:
	cc -Wall -fsanitize=address,undefined -o obj_unit_msm unit_midistate_merge.c $(FW)/midi_state.c $(FW)/midi_merge.c && ./obj_unit_msm

unitdisplay:
	cc -Wall -fsanitize=address,undefined -o obj_unit_dp unit_display.c $(FW)/display.c && ./obj_unit_dp obj_unit_dp.txt && node display_js_test.mjs obj_unit_dp.txt

unitstatus:
	cc -Wall -o obj_unit_st unit_status.c $(FW)/status.c && ./obj_unit_st

unitpsel:
	cc -Wall -o obj_unit_ps unit_psel.c $(FW)/persona_select.c $(FW)/flash_layout.c $(FW)/volume.c $(FW)/synthdef.c $(FW)/display.c && ./obj_unit_ps

manifest: obj_fw/Vtb data
	./obj_fw/Vtb +test=6

cycle: obj_fw/Vtb data
	./obj_fw/Vtb +test=7

codecrefuse: obj_fw/Vtb data
	./obj_fw/Vtb +test=8
pushhash: obj_fw/Vtb data
	./obj_fw/Vtb +test=9
resident: obj_fw/Vtb data
	./obj_fw/Vtb +test=10 +wdog_s=20
residentshared: obj_fw/Vtb data
	./obj_fw/Vtb +test=11
upperflash: obj_fw/Vtb data
	./obj_fw/Vtb +test=12
solo: obj_fw/Vtb data
	./obj_fw/Vtb +test=13 +wdog_s=60

unit:
	cc -Wall -o obj_unit_mm unit_midi_merge.c $(FW)/midi_merge.c && ./obj_unit_mm

boot: obj_fw/Vtb data
	./obj_fw/Vtb +test=0
midi: obj_fw/Vtb data
	./obj_fw/Vtb +test=1
rompush: obj_fw/Vtb data
	./obj_fw/Vtb +test=2
persona: obj_fw/Vtb data
	./obj_fw/Vtb +test=4

obj_fw/Vtb: $(SC55MK1_SV) $(C_SRCS) $(FW)/rl_hal.h rl_fw_driver.svh
	verilator --binary -j 0 --timing --top-module tb_rl_fw \
	    -I$(HDL)/pcm -I. -Mdir obj_fw -Wno-fatal $(SC55MK1_SV) $(C_SRCS) \
	    -CFLAGS -DRL_SIM_TRACE -LDFLAGS "-lpthread -lz" -o Vtb

data: $(SC55MK1_DATA)
$(SC55MK1_DATA):
	ln -sf ../sc55mk1top/$@ $@

clean:
	rm -rf obj_fw obj_unit_mm obj_unit_st obj_unit_ps obj_unit_lr obj_unit_set obj_unit_rs obj_unit_vol obj_unit_fw obj_unit_opl3 obj_unit_opl3dmx obj_unit_opl3set.bin obj_unit_sd obj_settings_img $(SC55MK1_DATA)
