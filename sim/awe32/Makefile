# sim/awe32: the AWE32 persona's reference render. The driver (fw/rp2040/core/awe_drv.c)
# against 86Box's EMU8000 model (src/sound/snd_emu8k.c, GPL-2.0-or-later), and
# the bank converter (tools/awe/awe_mkbank.c) on awesfx's AWElib (GPL-2.0-or-later).
# Both are fetched into ext/ (not committed):
#   make fetch     clone 86Box (sparse: src/sound, src/include) and awesfx
#   make           awehost + awe_mkbank
#   ./awe_mkbank SYNTHGM.SBK gm.aweb
#   ./awehost awe32.raw gm.aweb song.txt 60 out.s16      (python3 mid2txt.py song.mid song.txt)
#   ./awefx   the same through emu8k_fx.c, the fixed-point EMU8000 the HDL matches
#             (Cl45, GM bank: 47.8 dB SNR against 86Box; dry 59 dB)
EXT    ?= ext
CORE   := ../../fw/rp2040/core
CFLAGS := -O2 -w

all: awehost awefx awe_mkbank

fetch:
	mkdir -p $(EXT)
	test -d $(EXT)/86box || (git clone -q --depth 1 --filter=blob:none --sparse https://github.com/86Box/86Box.git $(EXT)/86box && cd $(EXT)/86box && git sparse-checkout set src/sound src/include/86box)
	test -d $(EXT)/awesfx || git clone -q --depth 1 https://github.com/tiwai/awesfx.git $(EXT)/awesfx

awehost: awehost.c dbg_voices.c $(CORE)/awe_drv.c $(CORE)/awe_drv.h $(CORE)/awe_bank.h
	mkdir -p gen/86box && cp $(EXT)/86box/src/include/86box/snd_emu8k.h gen/86box/
	$(CC) $(CFLAGS) -Istub -Igen -I$(CORE) -include stdarg.h -o $@ awehost.c dbg_voices.c $(EXT)/86box/src/sound/snd_emu8k.c $(CORE)/awe_drv.c -lm

awefx: awehost.c dbg_voices.c emu8k_fx.c emu8k_fx.h $(CORE)/awe_drv.c $(CORE)/awe_drv.h $(CORE)/awe_bank.h
	mkdir -p gen/86box && cp $(EXT)/86box/src/include/86box/snd_emu8k.h gen/86box/
	$(CC) $(CFLAGS) -DFX -Istub -Igen -I$(CORE) -I. -include stdarg.h -o $@ awehost.c dbg_voices.c $(EXT)/86box/src/sound/snd_emu8k.c emu8k_fx.c $(CORE)/awe_drv.c -lm

awe_mkbank: ../../tools/awe/awe_mkbank.c $(CORE)/awe_bank.h
	mkdir -p gen && printf '#define DEFAULT_SF_PATH "."\n#define SYSTEM_RCFILE "/dev/null"\n#define VERSION "0.5.1"\n' > gen/config.h
	$(CC) $(CFLAGS) -Dlinux -DHAVE_CONFIG_H -Igen -I$(EXT)/awesfx/include -I$(CORE) -o $@ ../../tools/awe/awe_mkbank.c $(EXT)/awesfx/awelib/*.c -lm

# HDL against the fixed-point model (Verilator 5): make tb_voice tb_fxu, then
#   obj_voice/Vtb_voice_top awe32.raw gm.aweb song.txt SECONDS   (voice sums per frame, through the wave cache; PSLAT=clocks per miss)
#   obj_fxu/Vemu8k_fxu     awe32.raw gm.aweb song.txt SECONDS   (output per frame; FXCYCLE=1 walks all presets)
HDL = ../../hdl/awe32
VL  = verilator --cc --exe --build -j 2 -O2 -Wno-fatal -Wno-WIDTH -GTDIR='"$(abspath $(HDL))/tables/"' -I$(HDL)/tables \
      -CFLAGS "-O2 -I$(abspath $(CORE)) -I$(abspath .)"
tb_voice: tb_voice_top.sv $(HDL)/emu8k_voice.sv ../../hdl/mu50/swp00_wcache.sv tb_voice.cpp emu8k_fx.c $(CORE)/awe_drv.c
	$(VL) --top-module tb_voice_top -Mdir obj_voice $^ -o Vtb_voice_top
tb_fxu: $(HDL)/emu8k_fxu.sv tb_fxu.cpp emu8k_fx.c $(CORE)/awe_drv.c
	$(VL) --top-module emu8k_fxu -Mdir obj_fxu $^ -o Vemu8k_fxu
tb_card: $(HDL)/awe32_card.sv $(HDL)/emu8k_voice.sv $(HDL)/emu8k_fxu.sv ../../hdl/mu50/swp00_wcache.sv tb_card.cpp emu8k_fx.c $(CORE)/awe_drv.c $(CORE)/awe_fxdec.c
	$(VL) --top-module awe32_card -Mdir obj_card $^ -o Vawe32_card
.PHONY: tb_voice tb_fxu tb_card

# The bank converter for Web Llamero: awe_mkbank + AWElib as wasm32-wasi
# (zig cc: pip install ziglang), embedded base64 in docs/awe_mkbank_wasm.js.
# docs/awe32pack.js runs it; its output equals the native awe_mkbank's.
awe-wasm: ../../tools/awe/awe_mkbank.c $(CORE)/awe_bank.h
	mkdir -p gen/linux && printf '#define DEFAULT_SF_PATH "."\n#define SYSTEM_RCFILE "/dev/null"\n#define VERSION "0.5.1"\n' > gen/config.h
	printf '#ifndef _LINUX_PATCHKEY_H\n#define _LINUX_PATCHKEY_H\n#define _PATCHKEY(id) ((id<<8)|0x00fd)\n#endif\n' > gen/linux/patchkey.h
	echo '/* empty: loadbank.c needs nothing from it */' > gen/linux/soundcard.h
	python3 -m ziglang cc -target wasm32-wasi -Os -w -Dlinux -DHAVE_CONFIG_H "-Dpopen(a,b)=((FILE*)0)" "-Dpclose(f)=0" \
	    -Igen -I$(EXT)/awesfx/include -I$(CORE) -o gen/awe_mkbank.wasm ../../tools/awe/awe_mkbank.c $(EXT)/awesfx/awelib/*.c
	python3 ../../tools/awe/embed_wasm.py gen/awe_mkbank.wasm ../../docs/awe_mkbank_wasm.js
.PHONY: awe-wasm

clean:
	rm -rf awehost awefx awe_mkbank gen
