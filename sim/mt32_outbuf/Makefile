# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# mt32_outbuf against a model of the LA32 chip that is sometimes late.
SRCS := ../../hdl/mt32/mt32_outbuf.sv tb_mt32_outbuf.sv

.PHONY: run clean
run: obj_dir/Vtb
	./obj_dir/Vtb

obj_dir/Vtb: $(SRCS)
	verilator --binary -j 0 --timing --top-module tb_mt32_outbuf -Wno-fatal -Mdir obj_dir $(SRCS) -o Vtb

clean:
	rm -rf obj_dir
