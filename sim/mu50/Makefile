# sim/mu50: the SWP00 reference model (MAME's swp00.cpp, standalone) and its replay
CXXFLAGS = -O2 -std=c++17
replay: replay.cpp swp00_model.cpp swp00_model.h mame_shim.h
	$(CXX) $(CXXFLAGS) -DRL_ENV_MAME -o $@ replay.cpp swp00_model.cpp
clean:
	rm -f replay

AWM_SRCS = ../../hdl/mu50/swp00_awm.sv ../../hdl/mu50/swp00_wcache.sv awm_top.sv
obj_awm/Vawm_top: $(AWM_SRCS) tb_awm.cpp swp00_model.cpp swp00_model.h mame_shim.h
	verilator --cc --exe --build -j 2 -O3 +define+RL_DPCM_EXACT +define+RL_ENV_MAME --public-flat-rw -Wno-fatal -Wno-WIDTH --top-module awm_top -Mdir obj_awm \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR) -DRL_ENV_MAME" $(AWM_SRCS) tb_awm.cpp swp00_model.cpp -o Vawm_top > build_awm.log 2>&1 || (tail -30 build_awm.log; false)
awm: obj_awm/Vawm_top

MEG_SRCS = ../../hdl/mu50/swp00_meg.sv
obj_meg/Vswp00_meg: $(MEG_SRCS) tb_meg.cpp swp00_model.cpp swp00_model.h mame_shim.h ../../hdl/mu50/meg_ucode.hex
	verilator --cc --exe --build -j 2 -O3 -Wno-fatal -Wno-WIDTH --top-module swp00_meg -Mdir obj_meg \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR) -DRL_ENV_MAME" $(MEG_SRCS) tb_meg.cpp swp00_model.cpp -o Vswp00_meg > build_meg.log 2>&1 || (tail -30 build_meg.log; false)
meg: obj_meg/Vswp00_meg

SWP_SRCS = ../../hdl/mu50/swp00_awm.sv ../../hdl/mu50/swp00_wcache.sv ../../hdl/mu50/swp00_meg.sv ../../hdl/mu50/swp00.sv
obj_swp/Vswp00: $(SWP_SRCS) tb_swp.cpp swp00_model.cpp swp00_model.h mame_shim.h ../../hdl/mu50/meg_ucode.hex
	verilator --cc --exe --build -j 2 -O3 +define+RL_DPCM_EXACT +define+RL_ENV_MAME -Wno-fatal -Wno-WIDTH --top-module swp00 -Mdir obj_swp \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR) -DRL_ENV_MAME" $(SWP_SRCS) tb_swp.cpp swp00_model.cpp -o Vswp00 > build_swp.log 2>&1 || (tail -30 build_swp.log; false)
swp: obj_swp/Vswp00

H8_SRCS = ../../hdl/mu50/h8h_core.sv
obj_h8/Vh8h_core: $(H8_SRCS) ../../hdl/mu50/h8h_core_body.svh ../../hdl/mu50/h8h_helpers.svh tb_h8.cpp
	verilator --cc --exe --build -j 2 -O2 -Wno-fatal -Wno-WIDTH --top-module h8h_core -Mdir obj_h8 -I../../hdl/mu50 \
	  -CFLAGS "-O2 -std=c++17" $(H8_SRCS) tb_h8.cpp -o Vh8h_core > build_h8.log 2>&1 || (tail -30 build_h8.log; false)
h8: obj_h8/Vh8h_core

H8IO_SRCS = ../../hdl/mu50/h8h_core.sv ../../hdl/mu50/h83003_io.sv ../../hdl/mu50/mu50_board.sv h8io_top.sv
obj_h8io/Vh8io_top: $(H8IO_SRCS) ../../hdl/mu50/h8h_core_body.svh ../../hdl/mu50/h8h_helpers.svh tb_h8io.cpp
	verilator --cc --exe --build -j 2 -O2 -Wno-fatal -Wno-WIDTH --top-module h8io_top -Mdir obj_h8io -I../../hdl/mu50 \
	  -CFLAGS "-O2 -std=c++17" $(H8IO_SRCS) tb_h8io.cpp -o Vh8io_top > build_h8io.log 2>&1 || (tail -30 build_h8io.log; false)
h8io: obj_h8io/Vh8io_top

MU50_SRCS = ../../hdl/mu50/uh8_core.sv ../../hdl/mu50/h83003_io.sv ../../hdl/mu50/mu50_board.sv ../../hdl/mu50/swp00_awm.sv \
  ../../hdl/mu50/swp00_wcache.sv ../../hdl/mu50/swp00_meg.sv ../../hdl/mu50/swp00.sv ../../hdl/mu50/mu50_ram.sv ../../hdl/mu50/mu50_core.sv
obj_mu50/Vmu50_core: $(MU50_SRCS) uh8hex ../../hdl/mu50/uh8_help.svh ../../hdl/mu50/uh8_dec.svh ../../hdl/mu50/h8h_helpers.svh ../../hdl/mu50/meg_ucode.hex tb_mu50.cpp
	verilator --cc --exe --build -j 2 -O3 +define+RL_DPCM_EXACT +define+RL_ENV_MAME -Wno-fatal -Wno-WIDTH --top-module mu50_core -Mdir obj_mu50 -I../../hdl/mu50 \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17" $(MU50_SRCS) tb_mu50.cpp -o Vmu50_core > build_mu50.log 2>&1 || (tail -30 build_mu50.log; false)
mu50: obj_mu50/Vmu50_core

CARD_SRCS = $(MU50_SRCS) ../../hdl/fb01/fb_ram_dump.sv ../../hdl/mu50/mu50_card.sv
obj_card/Vmu50_card: $(CARD_SRCS) uh8hex ../../hdl/mu50/h8h_helpers.svh ../../hdl/mu50/meg_ucode.hex tb_card.cpp
	verilator --cc --exe --build -j 2 -O3 --public-flat-rw -Wno-fatal -Wno-WIDTH -Wno-TIMESCALEMOD --top-module mu50_card -Mdir obj_card -I../../hdl/mu50 \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17" $(CARD_SRCS) tb_card.cpp -o Vmu50_card > build_card.log 2>&1 || (tail -30 build_card.log; false)
card: obj_card/Vmu50_card

# the compact core (uh8_core.sv, micro-code from mkh8u.py) in place of the generated one
UH8 = ../../hdl/mu50/uh8_core.sv
uh8hex:
	ln -sf ../../hdl/mu50/uh8_ucode.hex ../../hdl/mu50/uh8_dec1.hex ../../hdl/mu50/uh8_dec2.hex .
obj_h8iou/Vh8io_top: $(UH8) ../../hdl/mu50/h83003_io.sv ../../hdl/mu50/mu50_board.sv h8io_top.sv ../../hdl/mu50/uh8_help.svh ../../hdl/mu50/uh8_dec.svh tb_h8io.cpp uh8hex
	verilator --cc --exe --build -j 2 -O2 -Wno-fatal -Wno-WIDTH --top-module h8io_top -Mdir obj_h8iou -I../../hdl/mu50 \
	  -CFLAGS "-O2 -std=c++17" $(UH8) ../../hdl/mu50/h83003_io.sv ../../hdl/mu50/mu50_board.sv h8io_top.sv tb_h8io.cpp -o Vh8io_top > build_h8iou.log 2>&1 || (tail -30 build_h8iou.log; false)
h8iou: obj_h8iou/Vh8io_top
