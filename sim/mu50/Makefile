# sim/mu50: the SWP00 reference model (MAME's swp00.cpp, standalone) and its replay
CXXFLAGS = -O2 -std=c++17
replay: replay.cpp swp00_model.cpp swp00_model.h mame_shim.h
	$(CXX) $(CXXFLAGS) -o $@ replay.cpp swp00_model.cpp
clean:
	rm -f replay
