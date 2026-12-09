// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_fs_cm32l.sv — GATE-LEVEL golden acceptance, REAL-ROM CM-32L persona.
//
// dut = the post-implementation funcsim netlist of hdl/card/rl_top_cm32l.sv
// (build/cm32l/build_cm32l.tcl, the same run that emits cm32l_card.bit).
// PIN-ONLY: nothing reaches into the netlist, which has no hierarchy left to
// reach into anyway. Boot data goes in the way the card gate sends it —
// control ROM to the 0x700000 fill window, piece-select halfword, DONE — and
// the verdict comes back out of the real UART telemetry frame (fmt 0x34).
//
// CONFIG NOTE. Like build_mt32.tcl, build_cm32l.tcl passes no generics, so
// this netlist is the shipping configuration: PS_RD_LAT=3 and 100 ms
// telemetry. The PSRAM pair sits behind pad delays (rl_sim_psram_pads), the
// same as in the RTL tb, and the telemetry frames arrive 100 ms apart.
//
// WHICH CONTROL ROM: v1.02, staged from ../cm32ltop by the Makefile. The sha1
// is compiled in (-GCTL_ID) and the tb re-hashes the bytes it actually pushes,
// so a wrong-ROM run cannot look like a clean run — see
// sim/cm32ltop/tb_rl_top_cm32l.sv for the full note.
//
// PASS = hash_valid telemetry carrying the card-world golden for piece 4.
// =============================================================================

module tb_fs_cm32l;
    parameter int unsigned CTL_BYTES = 0;      // set by the Makefile (-G)
    parameter [63:0]       CTL_ID    = 64'h0;  // sha1[0:15] of the staged ROM

    localparam [63:0] ID_V102  = 64'ha439fbb390da38ca;
    localparam [63:0] FNV_V102 = 64'hec9ed2fd75af99e4;

    // -------------------------------------------------------------------------
    // THE cm32l GATE-LEVEL GOLDEN, piece 4 (piano_chord), 19,200 frames.
    //
    // EXP_HASH is the RTL golden, GOLD_V102 in sim/cm32ltop/tb_rl_top_cm32l.sv,
    // at the full-scale volume knob, where the sticky duty reads FFH. The
    // netlist of build/cm32l/build_cm32l.tcl matches both. A run takes about
    // 2,700 s wall for 2 s of sim time.
    //
    // Two-domain personas are not guaranteed to match their RTL sim here.
    // clk_ctrl is phase-locked to clk_root, so in zero-delay simulation every
    // crossing FF sees coincident edges and whether it captures old or new
    // data falls out of module structure. RTL hierarchy and netlist
    // hierarchy can land in different delta-order classes (a 1 ps sim-only
    // clock skew on unchanged RTL moves the hash). With the tick-aligned
    // release, mt32 and cm32l netlists have matched their RTL, and that is
    // the expectation here too. A different but stable value is a platform
    // epsilon, to be recorded as its own golden, not a netlist defect.
    //
    // ONE EXTRA CROSSING ON THIS PERSONA, and it is the one to look at first
    // if the hash does move: the VCA duty handoff (vca_tog / vca_hold ->
    // vca_gain). It is a toggle handshake whose data is stable for a whole PWM
    // period, so it should be immune — and the duty in telemetry byte [32]
    // says so directly. A netlist that reports the RTL's duty and still differs is a
    // delta-order epsilon; a netlist that reports a DIFFERENT duty has a real
    // problem in that handshake. (The gain law itself is combinational off
    // that duty — one 9x9 multiply — so it cannot introduce a timing
    // difference of its own, only a wrong number.)
    //
    // Structure is the part that must always hold: 19,200 frames, 31 bytes
    // injected, sticky sign-on, the RTL's VCA duty, zero dropped MIDI, clean
    // link.
    // -------------------------------------------------------------------------
    localparam [63:0] EXP_HASH     = 64'h62d8ac007a8562a3;
    localparam [31:0] EXP_FRAMES   = 32'd19200;
    localparam [31:0] EXP_INJECTED = 32'd31;
    localparam [7:0]  EXP_VCA_DUTY = 8'hFF;    // the full-scale knob, as in the RTL tb
    localparam [7:0]  SEL_PIECE    = 8'h04;
    localparam int    PAYB = 40;

    logic clk24m = 0; always #20.345 clk24m = ~clk24m;

    logic bl_clk = 0, bl_cs = 1;
    logic [3:0] bl_d = 0;
    logic uart_rx_i = 1;
    wire  uart_tx_o;
    wire [1:0]  ps_clk, ps_ce_n;
    wire [3:0]  ps0_sio, ps1_sio;
    wire i2s_bck, i2s_lrck, i2s_din;

    rl_top_cm32l dut (
        .clk24m(clk24m),
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .uart_rx_i(uart_rx_i), .uart_tx_o(uart_tx_o),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio),
        .i2s_bck(i2s_bck), .i2s_lrck(i2s_lrck), .i2s_din(i2s_din)
    );

    // PSRAM pair behind typical FPGA pad delays (the shipping capture phase and
    // PS_RD_LAT are tuned for a real round trip, not zero-delay pads), preloaded
    // from a 32-bit word image: chip 0 holds the even halfword of every word,
    // chip 1 the odd one
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(0), .INIT_FILE("sdram_cm32l_init.mem")) u_ps0 (.clk(ps_clk[0]), .ce_n(ps_ce_n[0]), .sio(ps0_sio));
    rl_sim_psram_pads #(.D_OUT(1.9), .D_IN(0.65), .HALF(1), .INIT_FILE("sdram_cm32l_init.mem")) u_ps1 (.clk(ps_clk[1]), .ce_n(ps_ce_n[1]), .sio(ps1_sio));
    function automatic [31:0] ps_word(input int w);   // backdoor: 32-bit word w of the preloaded image
        ps_word = {u_ps1.chip.mem[2*w], u_ps1.chip.mem[2*w+1], u_ps0.chip.mem[2*w], u_ps0.chip.mem[2*w+1]};
    endfunction

    int errors = 0;

    // ---- bulk-link master BFM ----------------------------------------------
    task automatic clock_nibble(input [3:0] n);
        bl_d = n;  #25.0;
        bl_clk = 1; #25.0;
        bl_clk = 0;
    endtask
    task automatic send_byte(input [7:0] b);
        clock_nibble(b[7:4]);
        clock_nibble(b[3:0]);
    endtask
    task automatic frame_start(input [7:0] cmd, input [23:0] addr);
        bl_cs = 0; #50.0;
        send_byte(cmd);
        send_byte(addr[23:16]); send_byte(addr[15:8]); send_byte(addr[7:0]);
    endtask
    task automatic frame_end();
        #50.0; bl_cs = 1; #100.0;
    endtask

    // ---- telemetry receiver -------------------------------------------------
    // service UART bit time: 4.096 Mbaud (rl_uart BAUD in every top)
    localparam real UBIT_NS = 1.0e9 / 4_096_000.0;
    // Free-running receiver: a real UART never stops listening, so it keeps
    // byte alignment on a busy line (audio packets stream continuously).
    // recv_byte pops its queue; hunting for a start edge on demand would land
    // mid-byte and never realign.
    logic [7:0] urx_q [$];
    initial begin : urx_proc
        logic [7:0] b; int i;
        forever begin
            @(negedge uart_tx_o);
            #(UBIT_NS / 2.0);
            if (uart_tx_o !== 1'b0) continue;
            for (i = 0; i < 8; i++) begin #(UBIT_NS); b[i] = uart_tx_o; end
            #(UBIT_NS);
            if (uart_tx_o === 1'b1) urx_q.push_back(b);   // framing error: drop
        end
    end
    task automatic recv_byte(output [7:0] b, output bit ok);
        while (urx_q.size() == 0) #(UBIT_NS);
        b = urx_q.pop_front(); ok = 1;
    endtask
    function automatic logic [15:0] ucrc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        ucrc16 = x;
    endfunction
    // Re-align the byte stream on a CRC-good audio packet: a unit that fails
    // its CRC is rescanned from its second byte, so a false sync inside
    // packet data cannot skip a real boundary.
    task automatic uart_align();
        logic [7:0] b, pk [0:136], tmp [$]; bit bok; int n, k; logic [15:0] c;
        forever begin
            recv_byte(b, bok);
            if (b != 8'hA6 && b != 8'hA7) continue;
            n = (b == 8'hA6) ? 137 : 31;
            pk[0] = b; c = ucrc16(16'hFFFF, b);
            for (k = 1; k < n; k++) begin
                recv_byte(pk[k], bok);
                if (k < n - 2) c = ucrc16(c, pk[k]);
            end
            if ({pk[n-1], pk[n-2]} == c) return;
            tmp.delete();
            for (k = 1; k < n; k++) tmp.push_back(pk[k]);
            urx_q = {tmp, urx_q};
        end
    endtask
    task automatic recv_frame(output [7:0] fr [$], output bit ok);
        int k; logic [7:0] b; bit bok; logic [7:0] sum;
        fr.delete(); sum = 0; ok = 1;
        // LIVE state wanted: drop the receiver's backlog, then re-align on a
        // CRC-good audio packet (the cut may land mid-unit), then hunt for
        // the next telemetry frame, skipping the audio-capture packets
        // (0xA6 = 137 B, 0xA7 = 31 B) rl_uart interleaves with it.
        urx_q.delete();
        uart_align();
        recv_byte(b, bok);
        while (b == 8'hA6 || b == 8'hA7) begin
            repeat ((b == 8'hA6) ? 136 : 30) recv_byte(b, bok);
            recv_byte(b, bok);
        end
        if (!bok) ok = 0;
        fr.push_back(b); sum += b;
        for (k = 1; k < PAYB + 3; k++) begin
            recv_byte(b, bok);
            if (!bok) ok = 0;
            fr.push_back(b); sum += b;
        end
        if (fr[0] !== 8'hA5) ok = 0;
        if (sum !== 8'd0)    ok = 0;
    endtask

    logic [7:0] ctl [0:65535];
    initial $readmemh("ctl_cm32l.mem", ctl);

    // FNV-1a-64 over the bytes that actually go out on the link pins: an
    // independent statement about ctl_cm32l.mem, to be checked against the
    // sha1 the staging tool stamped.
    function automatic logic [63:0] ctl_fnv64(input int n);
        logic [63:0] h;
        int i;
        h = 64'hcbf29ce484222325;
        for (i = 0; i < n; i++) begin
            h = h ^ {56'd0, ctl[i]};
            h = h * 64'h00000100000001b3;
        end
        return h;
    endfunction
    logic [63:0] ctl_hash;

    logic [7:0] fr [$];
    bit fok;
    int k, tries;
    logic [63:0] rhash;
    logic [31:0] rframes, rinj, inj_cur, inj_max;
    bit got_res;

    initial begin
        if (CTL_BYTES == 0) begin
            $display("FATAL: CTL_BYTES not set"); $finish;
        end

        ctl_hash = ctl_fnv64(CTL_BYTES);
        $display("CTLROM sha1=%016x fnv=%016x %0d bytes",
                 CTL_ID, ctl_hash, CTL_BYTES);
        if (CTL_ID !== ID_V102 || ctl_hash !== FNV_V102) begin
            $display("*** CM32L-FUNCSIM-FAIL: staged ROM is not v1.02 ***");
            $display("  want sha1 %016x fnv %016x", ID_V102, FNV_V102);
            $display("  fix: (cd ../cm32ltop && make restage) && make clean-cm32l cm32l");
            $finish;
        end

        // 12 ms, the calibrated netlist-tb push time. Do not "tidy" this:
        // tb-side async events landing exactly on a clock edge produce
        // phantom bulk errors no hardware would see (known sim artifact).
        #12_000_000;

        $display("[%0t] pushing %0d ctlrom bytes (netlist dut)", $time, CTL_BYTES);
        frame_start(8'hA5, 24'h700000);
        for (k = 0; k < CTL_BYTES; k += 2) begin
            send_byte(ctl[k]);
            send_byte(ctl[k+1]);
            #600.0;
        end
        frame_end();
        frame_start(8'hA5, 24'hFFFF06);   // piece-select register (rl_bulk_rx)
        send_byte(SEL_PIECE); send_byte(8'h00);
        frame_end();
        frame_start(8'h5A, 24'h0);              // DONE
        frame_end();
        $display("[%0t] boot data in; the CM-32L boots for ~1405 ms of its own time before the first event retires",
                 $time);

        got_res = 0;
        inj_max = 0;
        // boot telemetry runs fast, so the result frame is past frame 200
        for (tries = 0; tries < 300 && !got_res; tries++) begin
            recv_frame(fr, fok);
            if (!fok) continue;
            if (fr[2] !== 8'h34) begin
                $display("FAIL: telemetry fmt byte %02x != 34", fr[2]);
                errors++; break;
            end
            // injected, payload [17:20], is the live replayer counter. It
            // clears when the board drops back into reset after the piece,
            // before the hash_valid frame, so check the peak over all frames.
            for (k = 0; k < 4; k++) inj_cur[8*k +: 8] = fr[2+17+k];
            if (inj_cur > inj_max) inj_max = inj_cur;
            if (tries % 4 == 0)
                $display("[%0t] telemetry frame %0d: signon=%02x injected=%0d duty=%0d",
                         $time, tries, fr[2+4], inj_cur, fr[2+32]);
            if (fr[2+3][0]) begin               // hash_valid (sticky)
                got_res = 1;
                for (k = 0; k < 8; k++) rhash[8*k +: 8]   = fr[2+9+k];
                for (k = 0; k < 4; k++) rframes[8*k +: 8] = fr[2+5+k];
                rinj = inj_max;
                $display("CM32L_FS_RESULT ctlrom=v1.02(%016x) duty=%0d hash=%016x frames=%0d injected=%0d",
                         CTL_ID, fr[2+32], rhash, rframes, rinj);
                if (rhash !== EXP_HASH) begin
                    $display("FAIL: hash %016x != %016x", rhash, EXP_HASH);
                    errors++;
                end
                if (rframes !== EXP_FRAMES) begin
                    $display("FAIL: frames %0d != %0d", rframes, EXP_FRAMES);
                    errors++;
                end
                if (rinj !== EXP_INJECTED) begin
                    $display("FAIL: injected %0d != %0d", rinj, EXP_INJECTED);
                    errors++;
                end
                if (fr[2+1] !== {5'b0, SEL_PIECE[2:0]}) begin
                    $display("FAIL: piece %0d != %0d", fr[2+1], SEL_PIECE[2:0]);
                    errors++;
                end
                $display("telemetry: piece%0d signon=%02x stuck_ep=%0d wedge_probe=%0d midi_drop=%0d job_ovf=%0d health=%02x duty=%0d keyons=%0d",
                         fr[2+1], fr[2+4], fr[2+21],
                         fr[2+27], fr[2+28], {fr[2+30], fr[2+29]}, fr[2+31],
                         fr[2+32], {fr[2+39], fr[2+38]});
                // Structure. These hold whatever delta-order class the netlist
                // lands in; a failure here is a real defect, not an epsilon.
                if (fr[2+28] !== 8'd0) begin
                    $display("FAIL: %0d MIDI bytes dropped", fr[2+28]); errors++;
                end
                if ({fr[2+30], fr[2+29]} !== 16'd0) begin
                    $display("FAIL: front-end job FIFO overflowed %0d times",
                             {fr[2+30], fr[2+29]}); errors++;
                end
                if (fr[2+31] !== 8'd0) begin
                    $display("FAIL: machine health byte %02x (wdt/unimpl/halt)",
                             fr[2+31]); errors++;
                end
                if (fr[2+4][1] !== 1'b1) begin
                    $display("FAIL: telemetry says the machine never signed on");
                    errors++;
                end
                // The VCA, in the frame: the netlist's own statement about the
                // duty handshake across the clock domains. See the header.
                if (fr[2+32] !== EXP_VCA_DUTY) begin
                    $display("FAIL: VCA duty %0d != %0d — the duty handoff did not survive implementation",
                             fr[2+32], EXP_VCA_DUTY);
                    errors++;
                end
            end
        end
        if (!got_res) begin
            $display("FAIL: no hash_valid frame in %0d frames", tries);
            errors++;
        end
        if (fr.size() >= PAYB + 3 && fr[2+33] !== 8'd0) begin
            $display("FAIL: bulk err_cnt %0d after clean push", fr[2+33]);
            errors++;
        end

        if (errors == 0)
            $display("*** CM32L-FUNCSIM-PASS: netlist is golden through the pins ***");
        else
            $display("*** CM32L-FUNCSIM-FAIL: %0d error(s) ***", errors);
        $finish;
    end

    // The render alone is ~2.03 s of sim time (1405 ms boot + 600 ms of
    // audio), and the 100 ms telemetry period means the result frame can trail
    // it by that much again.  mt32's 4 s cap would be tight here.
    initial begin
        #5_000_000_000;
        $display("*** CM32L-FUNCSIM WATCHDOG TIMEOUT ***");
        $finish;
    end
endmodule
