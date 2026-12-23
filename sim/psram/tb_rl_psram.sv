// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_psram.sv — rl_psram_bridge + rl_psram_ctrl against two rl_sim_psram
// models, driven the way the cores drive the memory port.
// =============================================================================
// Configs (Makefile): clk_ps = 3 x 40.96 MHz and 2 x 49.152 MHz, plus a
// WARM variant where both chips start in QPI mode holding data (a persona
// switch: the FPGA was reconfigured, the PSRAM kept running).
//
// Checks:
//   1. start-up reaches ready, leaves both chips in QPI, and issues NO reset
//      (WARM: the pre-existing contents are still readable afterwards)
//   2. CPU-port halfword writes then reads, random addresses across both
//      chips, including the last/first halfword around 1 KB page boundaries
//   3. wave-port reads return the right halfword AND the right 32-bit word
//   4. both ports hammered concurrently: every read still matches a shadow
//      memory, flags/gnt/rvalid keep their protocol shape
//   5. the models' protocol/timing checkers stay silent (tCLK, tCSP, tCHD,
//      tCPH, tCEM, setup, page wrap, unknown commands)
//   6. the base register (resident map): both ports land base x 64 K halfwords
//      up, carry dropped; a base change between raw-sequential writes closes
//      the burst frame (the second stream lands at ITS base, not after the
//      first); the same raw address under two bases is two halfwords
// Reports the measured wave-read latency in clk_sys cycles.
// =============================================================================
module tb_rl_psram;
    parameter int  R          = 3;        // clk_ps = R x clk_sys
    parameter int  PS_HALF_PS = 4069;     // clk_ps half period, ps (4069 -> 122.88 MHz)
    parameter real CAP_DLY_NS = 4.069;    // capture-clock phase, as a delay
    parameter int  RD_LAT     = 2;
    parameter bit  WARM       = 1'b0;

    // Run-time timing knobs (plusargs), so one build sweeps corners and phases:
    //   +cap=<ns>   capture-clock phase as a delay (default CAP_DLY_NS)
    //   +dout=<ns>  FPGA clock -> chip pin     +din=<ns>  chip pin -> capture FF
    //   +taclk=<ns> +tkoh=<ns>  the chip's output window (datasheet 2..5.5 / 1.5)
    //   +quick      short run for sweeps
    real cap_dly = CAP_DLY_NS, a_dout = 0.0, a_din = 0.0, a_taclk = 3.0, a_tkoh = 1.5;
    bit  quick = 0;
    initial begin
        void'($value$plusargs("cap=%f", cap_dly));
        void'($value$plusargs("dout=%f", a_dout));
        void'($value$plusargs("din=%f", a_din));
        void'($value$plusargs("taclk=%f", a_taclk));
        void'($value$plusargs("tkoh=%f", a_tkoh));
        quick = $test$plusargs("quick");
        chip0.d_out = a_dout; chip1.d_out = a_dout; chip0.d_in = a_din; chip1.d_in = a_din;
        chip0.chip.t_aclk = a_taclk; chip1.chip.t_aclk = a_taclk;
        chip0.chip.t_koh  = a_tkoh;  chip1.chip.t_koh  = a_tkoh;
    end

    logic clk_ps = 0, clk_sys = 0, clk_cap = 0;
    always #(PS_HALF_PS / 1000.0)     clk_ps  = ~clk_ps;
    always #(R * PS_HALF_PS / 1000.0) clk_sys = ~clk_sys;
    // clk_cap = clk_ps delayed by cap_dly, as its own generator: a delayed
    // nonblocking copy (`clk_cap <= #d clk_ps`) silently aliases to d mod T/2
    // under Verilator once d reaches half a period.
    initial begin
        void'($value$plusargs("cap=%f", cap_dly));
        #(cap_dly);
        forever #(PS_HALF_PS / 1000.0) clk_cap = ~clk_cap;
    end

    logic reset = 1;
    logic [24:0] address = 0;
    logic [6:0]  base = 0;                // PSRAM base register (rl_bulk_rx ps_base)
    logic [15:0] data_in = 0;
    wire  [15:0] data_out;
    logic write_request = 0, read_request = 0;
    wire  write_flag, read_flag, idle, mem_ready;
    logic wvb_req = 0;
    logic gsb_req = 0; logic [22:0] gsb_addr = 0; logic [3:0] gsb_blen = 0; wire gsb_gnt, gsb_rvalid; wire [31:0] gsb_word;
    logic [23:0] wvb_addr = 0;
    wire  wvb_gnt, wvb_rvalid;
    wire  [15:0] wvb_rdata;
    wire  [31:0] wvb_rword;
    wire  [1:0] ps_clk, ps_ce_n;
    wire  [3:0] ps0_sio, ps1_sio;

    rl_psram_bridge #(.INIT_WAIT_CLKS(200), .RD_LAT(RD_LAT)) dut (
        .clock(clk_sys), .reset(reset), .address(address), .base(base), .data_in(data_in),
        .data_out(data_out), .write_request(write_request), .read_request(read_request),
        .enable_refresh(1'b0), .write_flag(write_flag), .read_flag(read_flag),
        .refresh_mode(), .idle(idle),
        .wvb_rd_req(wvb_req), .wvb_rd_addr(wvb_addr), .wvb_rd_gnt(wvb_gnt),
        .wvb_rd_rvalid(wvb_rvalid), .wvb_rd_rdata(wvb_rdata), .wvb_rd_word(wvb_rword),
        .wvb_wdog_cnt(), .gsb_rd_req(gsb_req), .gsb_rd_addr(gsb_addr), .gsb_rd_blen(gsb_blen), .gsb_rd_gnt(gsb_gnt), .gsb_rd_rvalid(gsb_rvalid), .gsb_rd_word(gsb_word), .mem_ready(mem_ready),
        .clk_ps(clk_ps), .clk_ps_cap(clk_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );
    rl_sim_psram_pads #(.HALF(0), .START_QPI(WARM)) chip0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.HALF(1), .START_QPI(WARM)) chip1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));

    // ---- shadow memory (halfwords), sparse, keyed by PHYSICAL address ----------------
    logic [15:0] shadow [int];
    function automatic int phys(input int a);            // what the bridge does with `base`
        return (((a >> 16) + base) & 32'h7F) << 16 | (a & 32'hFFFF);
    endfunction
    function automatic [15:0] sh_get(input int a);
        return shadow.exists(phys(a)) ? shadow[phys(a)] : 16'h0000;
    endfunction

    int errors = 0;
    task automatic fail(input string s);
        errors++; if (errors <= 12) $display("FAIL @%0t: %s", $realtime, s);
    endtask

    // ---- CPU-port BFM (the cores' request/flag protocol) -----------------------------
    // Driven and sampled on the FALLING edge: a BFM that drives on the DUT's own
    // sampling edge races it under Verilator (the DUT saw requests a cycle early).
    task automatic cpu_write(input int a, input [15:0] d);
        @(negedge clk_sys); address <= a[24:0]; write_request <= 1'b1;
        @(negedge clk_sys); data_in <= d;                // registered write data: one clock late
        while (!write_flag) @(negedge clk_sys);
        write_request <= 1'b0;
        shadow[phys(a)] = d;
        @(negedge clk_sys);
    endtask
    task automatic cpu_read(input int a, output [15:0] d);
        @(negedge clk_sys); address <= a[24:0]; read_request <= 1'b1;
        while (!read_flag) @(negedge clk_sys);
        d = data_out; read_request <= 1'b0;
        // Port rule of rl_psram_bridge: after a read the request must
        // stay low >= 3 clocks — the port re-arms only when it sees the request low AND
        // the completion unwound in the same cycle. The cores' memory FSMs do this.
        repeat (3) @(negedge clk_sys);
    endtask

    // ---- wave-port BFM -------------------------------------------------------------------
    int wv_lat_sum = 0, wv_lat_n = 0, wv_lat_max = 0;
    task automatic wave_read(input int a);
        int t0; logic [31:0] expw; logic [15:0] exph;
        @(negedge clk_sys); wvb_addr <= a[23:0]; wvb_req <= 1'b1; t0 = 0;
        while (!wvb_gnt) begin @(negedge clk_sys); t0++; end
        wvb_req <= 1'b0;
        while (!wvb_rvalid) begin @(negedge clk_sys); t0++; end
        expw = {sh_get(a | 1), sh_get(a & ~1)};
        exph = sh_get(a);
        if (wvb_rword !== expw) fail($sformatf("wave word @%06x: got %08x want %08x", a, wvb_rword, expw));
        if (wvb_rdata !== exph) fail($sformatf("wave half @%06x: got %04x want %04x", a, wvb_rdata, exph));
        wv_lat_sum += t0; wv_lat_n++; if (t0 > wv_lat_max) wv_lat_max = t0;
    endtask


    // ---- burst-port BFM: 1 + blen words from a 64-byte-aligned halfword address --------
    int gsb_words = 0, gsb_bursts = 0;
    task automatic burst_read(input int a, input int blen);
        int k, got; logic [31:0] expw;
        @(negedge clk_sys); gsb_addr <= a[22:0]; gsb_blen <= blen[3:0]; gsb_req <= 1'b1;
        while (!gsb_gnt) @(negedge clk_sys);
        gsb_req <= 1'b0; got = 0;
        while (got <= blen) begin
            @(negedge clk_sys);
            if (gsb_rvalid) begin
                expw = {sh_get(a + 2*got + 1), sh_get(a + 2*got)};
                if (gsb_word !== expw) fail($sformatf("burst @%06x blen %0d word %0d: got %08x want %08x", a, blen, got, gsb_word, expw));
                got++; gsb_words++;
            end
        end
        gsb_bursts++;
        repeat (2) @(negedge clk_sys);
        if (gsb_rvalid) fail($sformatf("burst @%06x blen %0d: extra word", a, blen));
    endtask

    // ---- a wave read and a 4-word burst asked for in the same clock --------------------
    task automatic wave_and_burst(input int wa, input int ba);
        int got, n; logic wdone, gg; logic [31:0] expw;
        @(negedge clk_sys); wvb_addr <= wa[23:0]; wvb_req <= 1'b1; gsb_addr <= ba[22:0]; gsb_blen <= 4'd3; gsb_req <= 1'b1;
        got = 0; wdone = 0; gg = 0; n = 0;
        while ((!wdone || got < 4) && n < 2000) begin
            @(negedge clk_sys); n++;
            if (wvb_gnt) wvb_req <= 1'b0;
            if (gsb_gnt) begin gsb_req <= 1'b0; gg = 1; end
            if (wvb_rvalid) begin
                wdone = 1;
                if (wvb_rword !== {sh_get(wa | 1), sh_get(wa & ~1)}) fail($sformatf("wave+burst: wave word @%06x got %08x", wa, wvb_rword));
            end
            if (gsb_rvalid) begin
                expw = {sh_get(ba + 2*got + 1), sh_get(ba + 2*got)};
                if (!gg) fail($sformatf("wave+burst: a burst word before the burst's grant (%08x)", gsb_word));
                else if (gsb_word !== expw) fail($sformatf("wave+burst @%06x word %0d: got %08x want %08x", ba, got, gsb_word, expw));
                got++;
            end
        end
        if (n >= 2000) fail("wave+burst: timeout");
        repeat (40) begin @(negedge clk_sys); if (gsb_rvalid) fail($sformatf("wave+burst @%06x: extra word %08x", ba, gsb_word)); end
    endtask

    // ---- sequential halfword stream (the ROM push), with an optional gap ------------
    // Verifies the write-combining / burst-write path end to end: data lands in
    // the right chip at the right address, frames stay inside the 1 KB page and
    // the CE#-low budget (the model checks tCEM), and a read straight after the
    // stream sees every halfword (ordering: held halves and open frames flush
    // before a read is dispatched).
    int seq_frames0;
    task automatic seq_stream(input int start, input int n, input int gap, input string tag);
        realtime t0; int k;
        logic [15:0] rd2;
        seq_frames0 = chip0.chip.writes + chip1.chip.writes;
        t0 = $realtime;
        for (k = 0; k < n; k++) begin
            cpu_write(start + k, 16'($urandom));
            repeat (gap) @(negedge clk_sys);
        end
        // the model counts one write frame per chip: a burst frame is 2 of them
        $display("[%0t] %s: %0d halfwords from %06x, gap %0d: %0.1f clk_sys/halfword, %0d chip write frames (~%0.1f halfwords per burst)",
                 $realtime, tag, n, start, gap,
                 ($realtime - t0) / (2.0 * R * PS_HALF_PS / 1000.0) / n,
                 chip0.chip.writes + chip1.chip.writes - seq_frames0,
                 2.0 * n / (chip0.chip.writes + chip1.chip.writes - seq_frames0));
        // read back at once (the last writes may still be held / in an open frame)
        for (k = n - 1; k >= 0; k -= (n > 64 ? 7 : 1)) begin
            cpu_read(start + k, rd2);
            if (rd2 !== sh_get(start + k)) fail($sformatf("%s: read @%06x got %04x want %04x", tag, start + k, rd2, sh_get(start + k)));
        end
        wave_read(start); wave_read(start + n - 1);
    endtask

    function automatic int rnd_addr(input int seed_i);
        // spread over both chips and the whole 16 MB; every 4th lands on a 1 KB
        // page edge (chip byte address ...3FE / ...400)
        int a;
        a = $urandom_range(0, (1 << 23) - 1);
        if (seed_i % 4 == 0) a = (a & ~32'h7FF) | (seed_i % 8 == 0 ? 32'h7FE : 32'h7FF);
        if (seed_i % 4 == 1) a = (a & ~32'h7FF);
        return a;
    endfunction

    logic [15:0] rd;
    realtime t_wr0;
    int a, i, n_cpu_bg;
    logic bg_run = 0;
    initial begin
        if (WARM) begin                       // data a previous persona left behind
            chip0.chip.mem[2*'h1234]   = 8'hCA; chip0.chip.mem[2*'h1234+1] = 8'hFE;
            chip1.chip.mem[2*'h1234]   = 8'hBE; chip1.chip.mem[2*'h1234+1] = 8'hEF;
            shadow['h2468] = 16'hCAFE; shadow['h2469] = 16'hBEEF;
        end
        repeat (6) @(posedge clk_sys); reset <= 0;
        while (!mem_ready) @(posedge clk_sys);
        $display("[%0t] ready", $realtime);
        if (!chip0.chip.qpi || !chip1.chip.qpi) fail("chips not in QPI mode after start-up");
        if (chip0.chip.reset_count != 0 || chip1.chip.reset_count != 0) fail("start-up issued a reset");
        if (WARM) wave_read('h2468);          // survived the start-up sequence?

        // 2. CPU writes then reads
        t_wr0 = $realtime;
        for (i = 0; i < (quick ? 60 : 400); i++) begin a = rnd_addr(i); cpu_write(a, 16'($urandom)); end
        $display("[%0t] writes done: %0.1f clk_sys per back-to-back CPU write", $realtime,
                 ($realtime - t_wr0) / (2.0 * R * PS_HALF_PS / 1000.0) / 400.0);
        foreach (shadow[k]) begin
            cpu_read(k, rd);
            if (rd !== shadow[k]) fail($sformatf("cpu read @%06x: got %04x want %04x", k, rd, shadow[k]));   // base is 0 here: phys == raw
        end
        $display("[%0t] cpu reads done", $realtime);
        // 2b. sequential streams: back-to-back, link-paced (~350 ns), across a page
        //     boundary (chip byte 0x3FE/0x400 = halfword 0x3FE.. per chip pair), odd start,
        //     and a stream that ends on a held even half (idle flush)
        seq_stream(32'h1003F0, quick ? 64 : 1100, 0, "seq back-to-back, page crossing");
        seq_stream(32'h200100, quick ? 48 : 300, 12, "seq link-paced");
        seq_stream(32'h300201, quick ? 33 : 201, 0, "seq odd start, odd length");
        seq_stream(32'h400000, 2, 0, "seq two halfwords");
        begin : held_flush                      // one even halfword, then silence: must flush by itself
            logic [15:0] rd3;
            cpu_write(32'h500000, 16'hA5C3);
            repeat (80) @(negedge clk_sys);
            if (dut.pend_any || dut.burst_open) fail("held halfword not flushed by the idle timeout");
            cpu_read(32'h500000, rd3);
            if (rd3 !== 16'hA5C3) fail($sformatf("held halfword lost: %04x", rd3));
        end
        begin : mid_stream_read                 // a read of a just-written address inside a stream
            int k; logic [15:0] rd4;
            for (k = 0; k < 40; k++) begin
                cpu_write(32'h600000 + k, 16'(k * 257));
                if (k % 9 == 8) begin
                    cpu_read(32'h600000 + k - 1, rd4);
                    if (rd4 !== 16'((k - 1) * 257)) fail($sformatf("mid-stream read @%06x got %04x", 32'h600000 + k - 1, rd4));
                end
            end
            wave_read(32'h600000 + 7); wave_read(32'h600000 + 38);
        end
        begin : base_register               // 6. the resident map's base offset
            logic [15:0] rd5; int k, w0;
            // two streams at the SAME raw address under two bases: two blocks
            base = 7'd0;    seq_stream(32'h120000, quick ? 40 : 300, 0, "base 0x00, raw 0x120000");
            base = 7'h2A;   seq_stream(32'h120000, quick ? 40 : 300, 0, "base 0x2A, raw 0x120000 (phys 0x3C0000)");
            for (k = 0; k < 10; k++) begin
                cpu_read(32'h120000 + k, rd5);
                if (rd5 !== shadow[32'h3C0000 + k]) fail($sformatf("base 0x2A read @%06x got %04x want %04x", 32'h120000 + k, rd5, shadow[32'h3C0000 + k]));
            end
            base = 7'd0;
            for (k = 0; k < 10; k++) begin                       // the base-0 block is untouched...
                cpu_read(32'h120000 + k, rd5);
                if (rd5 !== shadow[32'h120000 + k]) fail($sformatf("base 0 read @%06x got %04x want %04x", 32'h120000 + k, rd5, shadow[32'h120000 + k]));
                cpu_read(32'h3C0000 + k, rd5);                   // ...and the other block is where phys says
                if (rd5 !== shadow[32'h3C0000 + k]) fail($sformatf("phys read @%06x got %04x want %04x", 32'h3C0000 + k, rd5, shadow[32'h3C0000 + k]));
            end
            if (chip0.chip.mem[2 * 32'h1E0000] !== shadow[32'h3C0000][15:8]) fail("base 0x2A block not in chip 0 at the physical byte address");
            // wrap: base 0x7F + raw 0x010000 = phys 0x000000 (carry dropped)
            base = 7'h7F;   cpu_write(32'h010010, 16'h5A17);
            base = 7'd0;    cpu_read(32'h000010, rd5);
            if (rd5 !== 16'h5A17) fail($sformatf("base wrap: phys 0x000010 got %04x", rd5));
            // a base change between RAW-sequential writes: the burst frame must not
            // continue — the second write lands at its own base
            base = 7'd0;
            w0 = chip0.chip.writes + chip1.chip.writes;
            for (k = 0; k < 8; k++) cpu_write(32'h140000 + k, 16'(k + 16'h1100));
            base = 7'h10;
            for (k = 8; k < 16; k++) cpu_write(32'h140000 + k, 16'(k + 16'h2200));   // raw-sequential, phys +0x100000
            repeat (80) @(negedge clk_sys);
            if (chip0.chip.writes + chip1.chip.writes - w0 < 4) fail("base change did not close the burst frame");
            base = 7'd0;
            for (k = 0; k < 8; k++) begin
                cpu_read(32'h140000 + k, rd5);
                if (rd5 !== 16'(k + 16'h1100)) fail($sformatf("pre-change word %0d got %04x", k, rd5));
                cpu_read(32'h140008 + k, rd5);
                if (rd5 !== 16'h0000 && rd5 === 16'(k + 8 + 16'h2200)) fail($sformatf("post-change word %0d continued the old frame", k));
                cpu_read(32'h240008 + k, rd5);
                if (rd5 !== 16'(k + 8 + 16'h2200)) fail($sformatf("post-change word %0d not at its base: got %04x", k, rd5));
            end
            // wave port under a base
            base = 7'h2A;   wave_read(32'h120004); wave_read(32'h120005);
            base = 7'd0;
        end
        $display("[%0t] sequential streams done, write frames so far: chip0 %0d chip1 %0d", $realtime, chip0.chip.writes, chip1.chip.writes);
        // 3. wave reads of everything written (both halves of each word)
        foreach (shadow[k]) begin wave_read(k); wave_read(k ^ 1); end
        $display("wave read latency, idle CPU port: avg %0.2f max %0d clk_sys (%0d reads)",
                 real'(wv_lat_sum) / wv_lat_n, wv_lat_max, wv_lat_n);

        $display("[%0t] wave reads done", $realtime);
        // 3b. burst reads over everything written, 64-byte aligned windows, all lengths
        begin
            int kk, bl; int seen[int];
            foreach (shadow[k]) begin
                kk = k & ~32'h1F;
                if (!seen.exists(kk)) begin seen[kk] = 1; bl = $urandom % 16; burst_read(kk, bl); end
            end
            // under a base, and back to back
            base = 7'h2A; burst_read(32'h120000, 15); burst_read(32'h120020, 3); base = 7'd0;
            $display("[%0t] burst reads done: %0d bursts, %0d words", $realtime, gsb_bursts, gsb_words);
            // a wave read and a burst asked for at once (the MU50: effects memory on
            // the wave port, ROM and sample lines on the burst port): the wave
            // read's word must not end up in the burst
            begin
                int wa, ba, nb;
                nb = 0;
                foreach (shadow[k]) if ((k & 32'h1F) == 0 && nb < 40) begin
                    ba = k; wa = (k ^ 32'h40) | 32'h3; nb++;
                    if (!shadow.exists(wa)) wa = k | 32'h1;
                    wave_and_burst(wa, ba);
                end
            end
            $display("[%0t] wave + burst at once done", $realtime);
            // the MU50's effects memory, one sample's worth as its MEG asks: 13
            // 32-bit writes (two halfwords each on the CPU port) and 22 reads on
            // the wave port, random addresses, one after the other
            begin
                realtime t0, t1; int a2, wa; int wl[$]; real tw = 0, tr = 0;
                t0 = $realtime;
                for (int smp = 0; smp < 50; smp++) begin
                    t1 = $realtime;
                    for (int w = 0; w < 13; w++) begin
                        a2 = 32'h300000 | (($urandom % 32'h40000) & ~32'h1);
                        cpu_write(a2, 16'($urandom)); cpu_write(a2 | 1, 16'($urandom)); wl.push_back(a2);
                    end
                    tw += $realtime - t1; t1 = $realtime;
                    for (int r = 0; r < 22; r++) wave_read(wl[$urandom % wl.size()]);
                    tr += $realtime - t1;
                end
                $display("MEG pattern, a sample: 13 writes %0.1f clk_sys, 22 reads %0.1f clk_sys",
                         tw / (2.0 * R * PS_HALF_PS / 1000.0) / 50, tr / (2.0 * R * PS_HALF_PS / 1000.0) / 50);
            end
        end
        // 4. both ports at once
        bg_run = 1;
        fork
            begin : bg_cpu
                while (bg_run) begin
                    a = rnd_addr(n_cpu_bg + 3) & 32'h3FFFFF; n_cpu_bg++;   // lower half: the wave side reads the upper
                    if (n_cpu_bg % 3 == 0) cpu_write(a, 16'($urandom));
                    else begin
                        cpu_read(a, rd);
                        if (rd !== sh_get(a)) fail($sformatf("bg cpu read @%06x: got %04x want %04x", a, rd, sh_get(a)));
                    end
                end
            end
            begin : fg_wave
                int k2;
                for (k2 = 0; k2 < (quick ? 80 : 600); k2++) begin
                    int wa; wa = $urandom_range(0, (1 << 23) - 1);
                    // never race a background write to the same word: reads of words the
                    // CPU side never touches are always stable
                    wave_read(wa | 32'h400000);
                end
                bg_run = 0;
            end
        join
        repeat (40) @(posedge clk_sys);

        if (chip0.chip.errors + chip1.chip.errors != 0)
            fail($sformatf("model protocol/timing errors: chip0 %0d chip1 %0d", chip0.chip.errors, chip1.chip.errors));
        if (chip0.chip.reset_count != 0 || chip1.chip.reset_count != 0) fail("a reset reached the chips");
        $display("chip0 reads %0d writes %0d, chip1 reads %0d writes %0d, bg cpu ops %0d",
                 chip0.chip.reads, chip0.chip.writes, chip1.chip.reads, chip1.chip.writes, n_cpu_bg);
        $display("timing: RD_LAT=%0d cap=%0.3f dout=%0.2f din=%0.2f taclk=%0.1f tkoh=%0.1f", RD_LAT, cap_dly, a_dout, a_din, a_taclk, a_tkoh);
        if (errors == 0) $display("tb_rl_psram (R=%0d WARM=%0d): ALL PASS", R, WARM);
        else             $display("tb_rl_psram (R=%0d WARM=%0d): %0d FAIL(S)", R, WARM, errors);
        $finish;
    end

    initial begin #120_000_000;
        $display("tb_rl_psram: TIMEOUT  b_state=%0d k_state=%0d req=%b done=%b rdreq=%b wrreq=%b ctrl.st=%0d tgl=%b/%b/%b",
                 dut.b_state, dut.k_state, dut.req, dut.done, read_request, write_request, dut.u_ctrl.st,
                 dut.op_tgl, dut.done_tgl, dut.done_seen);
        $finish; end
`ifdef PSDBG   // pad-level trace of the first read bursts (debugging the capture timing)
    int dn = 0;
    always @(negedge ps_clk[0]) if (!ps_ce_n[0] && chip0.chip.cmd == 8'hEB && chip0.chip.nclk >= 14 && dn < 12) begin
        dn++; $display("%0t padfall(nclk=%0d) at the FPGA pin", $realtime, chip0.chip.nclk); end
    always @(ps0_sio) if (dn > 0 && dn < 12) $display("%0t   sio@fpga=%h", $realtime, ps0_sio);
    always @(posedge clk_cap) if (dn > 0 && dn < 12 && !ps_ce_n[0]) $display("%0t   clk_cap rise samples %h", $realtime, ps0_sio);
    always @(posedge clk_ps) if (dn > 0 && dn < 12 && !ps_ce_n[0]) $display("%0t clk_ps rise cyc=%0d in0=%h acc0=%h", $realtime, dut.u_ctrl.cyc, dut.u_ctrl.in0, dut.u_ctrl.acc0);
`endif
endmodule
