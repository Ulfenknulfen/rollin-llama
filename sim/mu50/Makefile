# sim/mu50: the SWP00 reference model (MAME's swp00.cpp, standalone) and its replay
CXXFLAGS = -O2 -std=c++17
replay: replay.cpp swp00_model.cpp swp00_model.h mame_shim.h
	$(CXX) $(CXXFLAGS) -o $@ replay.cpp swp00_model.cpp
clean:
	rm -f replay

AWM_SRCS = ../../hdl/mu50/swp00_awm.sv ../../hdl/mu50/swp00_wcache.sv awm_top.sv
obj_awm/Vawm_top: $(AWM_SRCS) tb_awm.cpp swp00_model.cpp swp00_model.h mame_shim.h
	verilator --cc --exe --build -j 2 -O3 --public-flat-rw -Wno-fatal -Wno-WIDTH --top-module awm_top -Mdir obj_awm \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)" $(AWM_SRCS) tb_awm.cpp swp00_model.cpp -o Vawm_top > build_awm.log 2>&1 || (tail -30 build_awm.log; false)
awm: obj_awm/Vawm_top

MEG_SRCS = ../../hdl/mu50/swp00_meg.sv
obj_meg/Vswp00_meg: $(MEG_SRCS) tb_meg.cpp swp00_model.cpp swp00_model.h mame_shim.h ../../hdl/mu50/meg_ucode.hex
	verilator --cc --exe --build -j 2 -O3 -Wno-fatal -Wno-WIDTH --top-module swp00_meg -Mdir obj_meg \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)" $(MEG_SRCS) tb_meg.cpp swp00_model.cpp -o Vswp00_meg > build_meg.log 2>&1 || (tail -30 build_meg.log; false)
meg: obj_meg/Vswp00_meg

SWP_SRCS = ../../hdl/mu50/swp00_awm.sv ../../hdl/mu50/swp00_wcache.sv ../../hdl/mu50/swp00_meg.sv ../../hdl/mu50/swp00.sv
obj_swp/Vswp00: $(SWP_SRCS) tb_swp.cpp swp00_model.cpp swp00_model.h mame_shim.h ../../hdl/mu50/meg_ucode.hex
	verilator --cc --exe --build -j 2 -O3 -Wno-fatal -Wno-WIDTH --top-module swp00 -Mdir obj_swp \
	  -GUCODE='"$(CURDIR)/../../hdl/mu50/meg_ucode.hex"' \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)" $(SWP_SRCS) tb_swp.cpp swp00_model.cpp -o Vswp00 > build_swp.log 2>&1 || (tail -30 build_swp.log; false)
swp: obj_swp/Vswp00
