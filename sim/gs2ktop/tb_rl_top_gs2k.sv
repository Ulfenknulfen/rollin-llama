// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_top_gs2k.sv: card-top acceptance gate, gs2k persona.
//
// rl_top_gs2k at the pins. The two PSRAM models hold the GS2K sample pack
// (pack.mem, from samples.bin), as after the firmware's boot push. The bulk
// BFM pushes a few pack halfwords through the PSRAM write path and sends
// DONE. After boot_done it replays regs.txt, the register writes the
// firmware's synth control (fw/rp2040/core/synth_ctl.c, run on the host by
// sim/rp2040/host_synth_ctl.c) makes for song.sched, at their times: one
// millisecond is 48 frames. Consecutive addresses due together go in one
// link frame, as bulk_write sends them.
//
// Checks: a 64-bit FNV-1a hash of the first NFR frames the core puts out
// after boot_done equals +expect=<hex> (absent = only print it); the output is not
// silent; the shell's FIFO pops the frames in the order the core wrote them;
// the I2S pins carry the DAC words; one telemetry frame (fmt 0x60,
// boot_done and ready set, no bulk errors) arrives through the real UART.
//
// +raw=<file> writes the hashed frames as raw s16le stereo at 48 kHz.
// +regs=<file> replays <file> instead of regs.txt; +nfr=<n> hashes n frames
// instead of NFR.
//
// +retrig=<slot> adds the retrigger check (make retrigger): the schedule keys
// one note twice, the second time after the first voice has retired, so both
// voices play on <slot>. The second voice's first RT_N outputs must match the
// first voice's within RT_TOL. A voice that starts from state the slot's
// previous voice left behind fails it.
// =============================================================================
module tb_rl_top_gs2k #(
    // the persona's PSRAM base register value (64 K-halfword units): 0 = the
    // plain gate; 62 (0x3E) = gs2k's base in the v8 five-persona resident map
    // (make run-base). The pack is preloaded base up; the core must find it
    // there through rl_psram_bridge's base adder.
    parameter int PS_BASE = 0,
    parameter int NFR = 4800
);
    localparam int PAYB = 40;
    logic clk24m = 0; always #20.345 clk24m = ~clk24m;
    logic bl_clk = 0, bl_cs = 1; logic [3:0] bl_d = 0;
    logic uart_rx_i = 1; wire uart_tx_o;
    wire [1:0] ps_clk, ps_ce_n; wire [3:0] ps0_sio, ps1_sio; wire i2s_bck, i2s_lrck, i2s_din;
    rl_top_gs2k #(.TELEM_PERIOD_CLKS(73_728), .PS_INIT_WAIT(200)) dut (
        .clk24m(clk24m), .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("pack.mem"), .INIT_WORDS(2097152), .INIT_OFFSET(PS_BASE * 32'h8000)) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("pack.mem"), .INIT_WORDS(2097152), .INIT_OFFSET(PS_BASE * 32'h8000)) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    int errors = 0;

    // ---- bulk-link master BFM (sim/bulk) -----------------------------------------
    task automatic clock_nibble(input [3:0] n); bl_d = n; #25.0; bl_clk = 1; #25.0; bl_clk = 0; endtask
    task automatic send_byte(input [7:0] b); clock_nibble(b[7:4]); clock_nibble(b[3:0]); endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0; send_byte(cmd); send_byte(addr[23:16]); send_byte(addr[15:8]); send_byte(addr[7:0]);
    endtask
    task automatic frame_end(); #50.0; bl_cs = 1; #100.0; endtask
    task automatic push_hw(input [23:0] addr, input [15:0] d);   // one halfword in its own frame
        frame_start(8'hA5, addr); send_byte(d[7:0]); send_byte(d[15:8]); frame_end();
    endtask

    // ---- UART telemetry receiver (as the other card-top gates) ----------------------
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    logic [7:0] urx_q [$];
    initial begin : urx_proc
        logic [7:0] b; int i;
        forever begin
            @(negedge uart_tx_o); #(UBIT_NS / 2.0);
            if (uart_tx_o !== 1'b0) continue;
            for (i = 0; i < 8; i++) begin #(UBIT_NS); b[i] = uart_tx_o; end
            #(UBIT_NS); if (uart_tx_o === 1'b1) urx_q.push_back(b);
        end
    end
    task automatic recv_byte(output [7:0] b); while (urx_q.size() == 0) #(UBIT_NS); b = urx_q.pop_front(); endtask
    function automatic logic [15:0] ucrc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        ucrc16 = x;
    endfunction
    task automatic uart_align();
        logic [7:0] b, pk [0:136], tmp [$]; int n, k; logic [15:0] c;
        forever begin
            recv_byte(b);
            if (b != 8'hA6 && b != 8'hA7) continue;
            n = (b == 8'hA6) ? 137 : 31; pk[0] = b; c = ucrc16(16'hFFFF, b);
            for (k = 1; k < n; k++) begin recv_byte(pk[k]); if (k < n - 2) c = ucrc16(c, pk[k]); end
            if ({pk[n-1], pk[n-2]} == c) return;
            tmp.delete(); for (k = 1; k < n; k++) tmp.push_back(pk[k]); urx_q = {tmp, urx_q};
        end
    endtask
    task automatic recv_frame(output [7:0] fr [$], output bit ok);
        int k; logic [7:0] b, sum;
        fr.delete(); sum = 0; ok = 1; urx_q.delete(); uart_align(); recv_byte(b);
        while (b == 8'hA6 || b == 8'hA7) begin repeat ((b == 8'hA6) ? 136 : 30) recv_byte(b); recv_byte(b); end
        fr.push_back(b); sum += b;
        for (k = 1; k < PAYB + 3; k++) begin recv_byte(b); fr.push_back(b); sum += b; end
        if (fr[0] !== 8'hA5 || sum !== 8'd0) ok = 0;
    endtask

    // ---- the core's output: hash of the first nfr frames after boot_done ----------
    wire clk_sys = dut.clk_sys;
    int nfr = NFR;                                          // +nfr=<n>
    int cur_fr = -1, nout = 0, nz = 0, peak = 0, raw_fd = 0;
    longint unsigned h = 64'hcbf29ce484222325;
    function automatic longint unsigned fnv_byte(input longint unsigned x, input logic [7:0] b);
        fnv_byte = (x ^ {56'd0, b}) * 64'h00000100000001b3;
    endfunction
    always @(posedge clk_sys) begin
        if (dut.boot_done && dut.u_core.frame) cur_fr = cur_fr + 1;
        if (dut.boot_done && dut.u_core.aud_tick && nout < nfr) begin
            h = fnv_byte(h, dut.u_core.aud_l[7:0]); h = fnv_byte(h, dut.u_core.aud_l[15:8]);
            h = fnv_byte(h, dut.u_core.aud_r[7:0]); h = fnv_byte(h, dut.u_core.aud_r[15:8]);
            if (dut.u_core.aud_l != 0 || dut.u_core.aud_r != 0) nz++;
            if ($signed(dut.u_core.aud_l) > peak) peak = $signed(dut.u_core.aud_l);
            if (-$signed(dut.u_core.aud_l) > peak) peak = -$signed(dut.u_core.aud_l);
            if ($signed(dut.u_core.aud_r) > peak) peak = $signed(dut.u_core.aud_r);
            if (-$signed(dut.u_core.aud_r) > peak) peak = -$signed(dut.u_core.aud_r);
            if (raw_fd != 0) $fwrite(raw_fd, "%c%c%c%c", dut.u_core.aud_l[7:0], dut.u_core.aud_l[15:8], dut.u_core.aud_r[7:0], dut.u_core.aud_r[15:8]);
            nout++;
        end
    end

    // ---- the frames written to the FIFO must come out of the FIFO in order, and the I2S
    // pins must carry the DAC words: two queues, compared at the end (alignment by the
    // first non-zero frame, because the elastic FIFO's lead makes the offset arbitrary) ---
    logic [31:0] fifo_seq [$], dac_q [$], dec_q [$]; int pop_errs = 0, i2s_checked = 0, i2s_errs = 0;
    always @(posedge clk_sys) if (dut.aud_tick && !dut.fifo_full) fifo_seq.push_back({dut.aud_l, dut.aud_r});
    always @(posedge dut.clk_mclk) begin
        if (dut.frame_tick && !dut.fifo_empty) begin
            if (fifo_seq.size() == 0 || dut.fifo_q !== fifo_seq[0]) begin pop_errs++; if (pop_errs <= 4) $display("  FIFO pop %08x != written %08x", dut.fifo_q, fifo_seq.size() ? fifo_seq[0] : 32'hxxxxxxxx); end
            else void'(fifo_seq.pop_front());
        end
        if (dut.frame_tick) dac_q.push_back({dut.dac_l[31:16], dut.dac_r[31:16]});
    end
    logic [31:0] wl, wr; int bit_n = 0; logic lr_q = 0;
    always @(posedge i2s_bck) begin
        if (i2s_lrck != lr_q) begin
            lr_q = i2s_lrck; bit_n = 0;
            if (i2s_lrck == 1'b0) dec_q.push_back({wl[30:15], wr[30:15]});   // right word complete (31 slot bits: word[31:1] on slot bits 1..31)
        end else bit_n++;
        if (bit_n >= 1 && bit_n <= 32) begin
            if (i2s_lrck) wr = {wr[30:0], i2s_din}; else wl = {wl[30:0], i2s_din};
        end
    end
    task automatic check_i2s();
        int a = -1, b = -1, k;
        for (k = 0; k < dac_q.size(); k++) if (dac_q[k] != 32'd0) begin a = k; break; end
        for (k = 0; k < dec_q.size(); k++) if (dec_q[k] != 32'd0) begin b = k; break; end
        if (a < 0 || b < 0) begin $display("FAIL: no non-zero frame on the DAC/I2S side (dac %0d dec %0d)", dac_q.size(), dec_q.size()); errors++; return; end
        for (k = 0; a + k < dac_q.size() && b + k < dec_q.size(); k++) begin
            i2s_checked++;
            if (dac_q[a + k] !== dec_q[b + k]) begin i2s_errs++; if (i2s_errs <= 4) $display("  I2S frame %0d: pins %08x != dac word %08x", k, dec_q[b + k], dac_q[a + k]); end
        end
    endtask

    // ---- the register writes: "W <ms> <address> <value>" (host_synth_ctl's trace) ------
    int nw = 0, wf [$]; logic [23:0] wa [$]; logic [15:0] wv [$];
    task automatic load_regs();
        int fd, c, f0; real ms; logic [23:0] a; logic [15:0] v; string tag, fn;
        if (!$value$plusargs("regs=%s", fn)) fn = "regs.txt";
        fd = $fopen(fn, "r");
        if (fd == 0) begin $display("FATAL: %s missing (make data)", fn); $finish; end
        while (!$feof(fd)) begin
            c = $fscanf(fd, "%s %f %h %h\n", tag, ms, a, v);
            if (c != 4) break;
            wf.push_back($rtoi(ms * 48.0)); wa.push_back(a); wv.push_back(v); nw++;
        end
        $fclose(fd);
    endtask
    // every write due at frame `fr`, in order, consecutive addresses in one link frame
    int wi = 0;
    task automatic send_due(input int fr);
        logic [23:0] next;
        while (wi < nw && wf[wi] <= fr) begin
            frame_start(8'hA5, wa[wi]);
            send_byte(wv[wi][7:0]); send_byte(wv[wi][15:8]);
            next = wa[wi] + 24'd1; wi++;
            while (wi < nw && wf[wi] <= fr && wa[wi] == next) begin
                send_byte(wv[wi][7:0]); send_byte(wv[wi][15:8]);
                next = wa[wi] + 24'd1; wi++;
            end
            frame_end();
        end
    endtask

    // byte `hi` of pack halfword `a` as the PSRAM models hold it: halfword 2w on chip 0, 2w+1 on
    // chip 1, each at bytes 2w (high) and 2w+1 (low) of its chip (rl_sim_psram's preload)
    function automatic logic [7:0] pack_byte(input logic [23:0] a, input bit hi);
        int w; w = a >> 1;
        if (a[0]) pack_byte = hi ? u_ps1.chip.mem[2*w] : u_ps1.chip.mem[2*w + 1];
        else      pack_byte = hi ? u_ps0.chip.mem[2*w] : u_ps0.chip.mem[2*w + 1];
    endfunction

    // ---- +retrig=<slot>: the first RT_N outputs of the first two voices on the slot -------
    // A voice's first output comes from the pass that starts it (start1 at c1, the
    // output at c13 of the same pass), so the start is counted before its sample.
    localparam int RT_N = 240, RT_TOL = 2;                  // 5 ms; a few LSB of slack
    int rt_slot = -1, rt_starts = 0, rt_n [2] = '{0, 0};
    logic signed [15:0] rt_out [2][RT_N];
    always @(posedge clk_sys) if (rt_slot >= 0) begin
        if (dut.u_core.u_engine.v1 && dut.u_core.u_engine.start1 && dut.u_core.u_engine.s1 == rt_slot[6:0]) rt_starts++;
        if (rt_starts >= 1 && rt_starts <= 2 && dut.u_core.u_engine.slot_v && dut.u_core.u_engine.slot_id == rt_slot[6:0] && rt_n[rt_starts - 1] < RT_N) begin
            rt_out[rt_starts - 1][rt_n[rt_starts - 1]] = dut.u_core.u_engine.slot_out;
            rt_n[rt_starts - 1]++;
        end
    end
    task automatic check_retrig();
        int k, d, bad = 0, worst = 0, pk = 0;
        if (rt_starts < 2 || rt_n[1] < RT_N) begin
            $display("FAIL: retrigger: slot %0d started %0d voice(s), %0d samples of the second", rt_slot, rt_starts, rt_n[1]); errors++; return;
        end
        for (k = 0; k < RT_N; k++) begin
            d = rt_out[0][k]; if (d < 0) d = -d; if (d > pk) pk = d;
            d = rt_out[1][k] - rt_out[0][k]; if (d < 0) d = -d; if (d > worst) worst = d;
            if (d > RT_TOL) begin bad++; if (bad <= 4) $display("  retrigger sample %0d: first voice %0d, second voice %0d", k, rt_out[0][k], rt_out[1][k]); end
        end
        $display("retrigger: slot %0d, %0d samples, peak %0d, %0d differ by more than %0d LSB, worst %0d", rt_slot, RT_N, pk, bad, RT_TOL, worst);
        if (pk < 64) begin $display("FAIL: retrigger: the first voice is silent"); errors++; end
        if (bad != 0) begin $display("FAIL: retrigger: the second voice on slot %0d starts differently from the first", rt_slot); errors++; end
    endtask

    // ---- stimulus --------------------------------------------------------------------
    int i, tries; logic [7:0] fr [$]; bit fok; string raw_name; longint unsigned expect_h = 0; bit have_expect;
    initial begin
        void'($value$plusargs("nfr=%d", nfr));
        void'($value$plusargs("retrig=%d", rt_slot));
        load_regs();
        have_expect = $value$plusargs("expect=%h", expect_h);
        if ($value$plusargs("raw=%s", raw_name)) raw_fd = $fopen(raw_name, "wb");
        #12_000_000;                                        // MMCM lock + reset stretch
        $display("[%0t] pushing 16 pack halfwords and DONE; %0d register writes to replay", $time, nw);
        if (PS_BASE != 0) begin
            push_hw(24'hFFFF02, PS_BASE[15:0]);             // rl_bulk_rx's PSRAM base register
            $display("[%0t] PSRAM base register = 0x%02x (pack preloaded base up)", $time, PS_BASE);
        end else begin
            // a few pack halfwords through the PSRAM write path (values = what is there already, so the image is unchanged)
            frame_start(8'hA5, 24'h000100);
            for (i = 0; i < 16; i++) begin send_byte(pack_byte(24'h000100 + i, 0)); send_byte(pack_byte(24'h000100 + i, 1)); #600.0; end
            frame_end();
        end
        frame_start(8'h5A, 24'h0); frame_end();
        wait (dut.boot_done);
        $display("[%0t] boot_done: the engine runs", $time);
        // the firmware starts the synth control at boot_done: its time 0 is frame 0
        while (nout < nfr) begin
            send_due(cur_fr < 0 ? 0 : cur_fr);
            @(posedge clk_sys);
        end
        if (raw_fd != 0) $fclose(raw_fd);
        $display("[%0t] %0d frames out, %0d of %0d register writes sent", $time, nout, wi, nw);
        // ---- telemetry: one good frame, fmt 0x60 ----
        for (tries = 0; tries < 8; tries++) begin
            recv_frame(fr, fok);
            if (fok) break;
        end
        if (!fok) begin $display("FAIL: no telemetry frame"); errors++; end
        else begin
            $display("telemetry: fmt=%02x active=%0d fxmode=%0d pass/4=%0d starve=%0d frames=%0d hash=%02x%02x%02x%02x%02x%02x%02x%02x bulk_err=%0d done=%0d",
                     fr[2], fr[3], fr[4], fr[5], fr[6], {fr[10], fr[9], fr[8], fr[7]}, fr[18], fr[17], fr[16], fr[15], fr[14], fr[13], fr[12], fr[11], fr[2+33], fr[2+37]);
            if (fr[2] !== 8'h60) begin $display("FAIL: fmt %02x", fr[2]); errors++; end
            if (fr[2+33] !== 8'd0) begin $display("FAIL: bulk err_cnt %0d", fr[2+33]); errors++; end
            if (fr[2+37] !== 8'h03) begin $display("FAIL: [37] %02x", fr[2+37]); errors++; end
        end
        #2_000_000;                                            // let the I2S side drain a little more
        check_i2s();
        if (rt_slot >= 0) check_retrig();
        $display("frames %0d: %0d non-zero, peak %0d; FIFO pop errors %0d (backlog %0d); I2S frames checked %0d, errors %0d; bulk err %0d drops %0d; fetch starve %0d engine starve %0d",
                 nout, nz, peak, pop_errs, fifo_seq.size(), i2s_checked, i2s_errs, dut.u_bulk.err_cnt, dut.u_bulk.drop_cnt, dut.u_core.fetch_starve_cnt, dut.u_core.starve_cnt);
        $display("GS2K_HASH %016x over %0d frames", h, nout);
        if (nz < nfr / 2) begin $display("FAIL: the output is mostly silent"); errors++; end
        if (pop_errs != 0) begin $display("FAIL: FIFO pops differ from the written frames"); errors++; end
        if (i2s_errs != 0) begin $display("FAIL: I2S pins differ from the DAC words"); errors++; end
        if (i2s_checked < nfr / 2) begin $display("FAIL: too few I2S frames checked"); errors++; end
        if (!have_expect) $display("no +expect hash given: not checked");
        else if (h != expect_h) begin $display("FAIL: hash %016x, recorded %016x", h, expect_h); errors++; end
        if (errors == 0) $display("*** GS2K-CARDTOP-PASS ***");
        else $display("*** GS2K-CARDTOP-FAIL: %0d error(s) ***", errors);
        $finish;
    end
    initial begin #400_000_000; $display("*** GS2K-CARDTOP-TIMEOUT *** cur_fr=%0d nout=%0d boot_done=%0d", cur_fr, nout, dut.boot_done); $finish; end
endmodule
