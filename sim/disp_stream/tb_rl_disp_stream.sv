// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_disp_stream.sv — directed gate for the front-panel display stream.
//
// rl_disp_stream + rl_audio_stream -> rl_aux_mux -> rl_uart, decoded at the
// pin. The display tap replays the three write cadences the personas
// produce: an MT-32 style burst (48 writes 7 us apart),
// an SC-55 style redraw (48 writes 320 us apart) and lone writes seconds
// apart; a 32 kHz LFSR audio stream runs underneath the whole time.
// Checks:
//   - every unit at the pin validates: telemetry byte-sum, packet CRC-16
//   - 0xA9: seq continuity, count 1..32, unused slots zero, writes (rs,
//     data) == generated, in order; reconstructed ticks (ts + deltas)
//     within one 125 us tick of the generation time
//   - packets close on 32 writes or 2 ms idle (burst -> 32 + 16; lone
//     writes -> one packet each)
//   - audio packets keep flowing: seq continuity, frames == generated
//   - telemetry frames keep arriving
//   - EXPECT_OVERRUN: a 100-write burst into the 64-deep FIFO drops writes;
//     flag + counter set, everything above holds for the writes that got
//     through (an ordered subsequence of the generated ones)
// Params: CLK_HZ (shared clock), BAUD, EXPECT_OVERRUN.
// =============================================================================

module tb_rl_disp_stream;
    parameter int unsigned CLK_HZ = 40_960_000;
    parameter int unsigned BAUD   = 4_096_000;
    parameter bit          EXPECT_OVERRUN = 0;

    localparam real CLK_HALF = 1.0e9 / (2.0 * CLK_HZ);
    localparam real BIT_NS   = 1.0e9 / real'(BAUD);
    localparam real TICK_NS  = 125_000.0;
    localparam int unsigned PAYB = 16;
    localparam int unsigned PERIOD_CLKS = CLK_HZ / 100;      // 10 ms telemetry
    localparam int unsigned FRAME_CLKS  = CLK_HZ / 32000;
    localparam int unsigned AU_LEN = 137, CK_LEN = 31, DP_LEN = 72, TLEN = PAYB + 3;

    logic clk = 0; always #(CLK_HALF) clk = ~clk;
    logic rst = 1;

    // ---- DUT ---------------------------------------------------------------
    logic        dv = 0, drs = 0;
    logic [7:0]  ddata = 0;
    logic        atick = 0;
    logic [15:0] al = 0, ar = 0;
    wire  [7:0]  a_byte, b_byte, m_byte;
    wire         a_valid, a_bnd, a_rdy, b_valid, b_bnd, b_rdy, m_valid, m_bnd, m_rdy;
    wire  [15:0] d_ovr;
    wire         uart_tx;
    logic [8*PAYB-1:0] tx_payload = 128'h0f0e0d0c0b0a09080706050403020100;

    rl_audio_stream #(.LOG2DEPTH(9)) u_as (
        .aclk(clk), .arst(rst), .atick(atick), .al(al), .ar(ar),
        .sclk(clk), .srst(rst),
        .s_byte(a_byte), .s_valid(a_valid), .s_ready(a_rdy), .s_boundary(a_bnd), .overrun_cnt()
    );
    rl_disp_stream #(.CLK_HZ(CLK_HZ)) u_ds (
        .clk(clk), .rst(rst), .dv(dv), .drs(drs), .ddata(ddata),
        .s_byte(b_byte), .s_valid(b_valid), .s_ready(b_rdy), .s_boundary(b_bnd), .overrun_cnt(d_ovr)
    );
    rl_aux_mux u_mux (
        .clk(clk), .rst(rst),
        .a_byte(a_byte), .a_valid(a_valid), .a_boundary(a_bnd), .a_ready(a_rdy),
        .b_byte(b_byte), .b_valid(b_valid), .b_boundary(b_bnd), .b_ready(b_rdy),
        .m_byte(m_byte), .m_valid(m_valid), .m_boundary(m_bnd), .m_ready(m_rdy)
    );
    rl_uart #(.CLK_HZ(CLK_HZ), .BAUD(BAUD), .TX_PAYLOAD_BYTES(PAYB), .TX_PERIOD_CLKS(PERIOD_CLKS)) u_uart (
        .clk(clk), .rst(rst), .uart_rx(1'b1), .uart_tx(uart_tx),
        .rx_byte(), .rx_valid(), .rx_ferr_cnt(),
        .tx_payload(tx_payload), .tx_trig(1'b0), .tx_busy(),
        .aux_byte(m_byte), .aux_valid(m_valid), .aux_boundary(m_bnd), .aux_ready(m_rdy)
    );

    int errors = 0;

    // ---- audio generator: 32 kHz LFSR frames on clk ---------------------------
    logic [31:0] lfsr = 32'hACE1_2357;
    function automatic logic [31:0] lfsr_next(input logic [31:0] x);
        lfsr_next = {x[30:0], x[31] ^ x[21] ^ x[1] ^ x[0]};
    endfunction
    logic [15:0] gen_al [$], gen_ar [$];
    int gen_frames = 0;
    bit gen_done = 0;
    initial begin
        @(negedge rst);
        while (!gen_done) begin
            repeat (FRAME_CLKS - 1) @(posedge clk);
            @(posedge clk); #1;
            lfsr = lfsr_next(lfsr); al = lfsr[15:0];
            lfsr = lfsr_next(lfsr); ar = lfsr[15:0];
            gen_al.push_back(al); gen_ar.push_back(ar);
            atick = 1; gen_frames++;
            @(posedge clk); #1; atick = 0;
        end
    end

    // ---- display generator -------------------------------------------------
    real  t_rst;
    real  gen_t  [$];
    bit   gen_rs [$];
    logic [7:0] gen_d [$];
    task automatic write(input bit rs, input logic [7:0] d);
        @(posedge clk); #1;
        drs = rs; ddata = d; dv = 1;
        gen_t.push_back($realtime); gen_rs.push_back(rs); gen_d.push_back(d);
        @(posedge clk); #1; dv = 0;
    endtask

    initial begin
        repeat (20) @(posedge clk); #1;
        rst = 0; t_rst = $realtime;
        #1_000_000;
        // A: MT-32 style burst — 8 commands then 40 data bytes, 7 us apart
        for (int i = 0; i < 48; i++) begin write(i >= 8, 8'h20 + 8'(i)); #7_000; end
        #19_000_000;
        // B: SC-55 style redraw — 48 writes 320 us apart, a command every 24
        for (int i = 0; i < 48; i++) begin write((i % 24) != 0, 8'h40 + 8'(i)); #320_000; end
        // C: lone writes, 5 ms apart (each must flush on idle)
        repeat (3) begin #5_000_000; write(0, 8'h0C); end
        if (EXPECT_OVERRUN) begin
            #5_000_000;
            for (int i = 0; i < 100; i++) begin write(1, 8'(i)); #7_000; end
        end
        #6_000_000;                                  // idle flush + drain
        gen_done = 1;
    end

    // ---- UART receiver -------------------------------------------------------
    task automatic recv_byte(output logic [7:0] b, output bit ok);
        @(negedge uart_tx);
        #(BIT_NS / 2.0);
        ok = (uart_tx == 1'b0);
        for (int i = 0; i < 8; i++) begin #(BIT_NS); b[i] = uart_tx; end
        #(BIT_NS);
        if (uart_tx !== 1'b1) ok = 0;
    endtask
    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        crc16 = x;
    endfunction

    // ---- demux + checks ------------------------------------------------------
    int telem_frames = 0, au_pkts = 0, ck_pkts = 0, dp_pkts = 0, rx_frames = 0;
    bit have_aseq = 0, have_dseq = 0; logic [7:0] last_aseq, last_dseq;
    bit overrun_seen = 0;
    bit   rx_rs [$]; logic [7:0] rx_d [$]; int rx_tick [$]; int pk_counts [$];

    initial begin
        logic [7:0] b, pk [0:AU_LEN-1]; bit ok; int n; logic [15:0] c; logic [7:0] sum;
        logic [15:0] l, r;              // no initialisers: block-local inits are static
        @(negedge rst);
        forever begin
            recv_byte(b, ok);
            if (!ok) begin $display("FAIL: framing at %0t", $time); errors++; continue; end
            case (b)
                8'hA5: begin
                    sum = b;
                    for (int k = 1; k < TLEN; k++) begin recv_byte(b, ok); sum += b; end
                    if (sum !== 8'd0) begin $display("FAIL: telemetry checksum"); errors++; end
                    telem_frames++;
                end
                8'hA6, 8'hA7, 8'hA9: begin
                    n = (b == 8'hA6) ? AU_LEN : (b == 8'hA7) ? CK_LEN : DP_LEN;
                    pk[0] = b; c = crc16(16'hFFFF, b);
                    for (int k = 1; k < n; k++) begin
                        recv_byte(pk[k], ok);
                        if (k < n - 2) c = crc16(c, pk[k]);
                    end
                    if ({pk[n-1], pk[n-2]} !== c) begin
                        $display("FAIL: CRC on %02x packet at %0t", pk[0], $time); errors++;
                    end else if (pk[0] == 8'hA9) begin
                        int cnt, t;
                        dp_pkts++;
                        if (have_dseq && pk[1] !== 8'(last_dseq + 8'd1)) begin
                            $display("FAIL: display seq %02x after %02x", pk[1], last_dseq); errors++;
                        end
                        last_dseq = pk[1]; have_dseq = 1;
                        if (pk[2][0]) overrun_seen = 1;
                        cnt = pk[3];
                        if (cnt < 1 || cnt > 32) begin $display("FAIL: display count %0d", cnt); errors++; cnt = 0; end
                        pk_counts.push_back(cnt);
                        t = {pk[5], pk[4]};
                        for (int k = 0; k < 32; k++) begin
                            if (k < cnt) begin
                                t += pk[6 + 2*k][7:1];
                                rx_rs.push_back(pk[6 + 2*k][0]); rx_d.push_back(pk[7 + 2*k]);
                                rx_tick.push_back(t & 16'hFFFF);
                                if (k == 0 && pk[6][7:1] != 0) begin $display("FAIL: first delta %0d", pk[6][7:1]); errors++; end
                            end else if (pk[6 + 2*k] != 0 || pk[7 + 2*k] != 0) begin
                                $display("FAIL: unused slot %0d not zero", k); errors++;
                            end
                        end
                    end else begin
                        if (have_aseq && pk[1] !== 8'(last_aseq + 8'd1)) begin
                            $display("FAIL: audio seq %02x after %02x", pk[1], last_aseq); errors++;
                        end
                        last_aseq = pk[1]; have_aseq = 1;
                        if (pk[0] == 8'hA6) begin
                            au_pkts++;
                            for (int k = 0; k < 32; k++) begin
                                l = {pk[8 + 4*k], pk[7 + 4*k]}; r = {pk[10 + 4*k], pk[9 + 4*k]};
                                if (rx_frames < gen_al.size() &&
                                    (l !== gen_al[rx_frames] || r !== gen_ar[rx_frames])) begin
                                    if (errors < 10) $display("FAIL: audio frame %0d mismatch", rx_frames);
                                    errors++;
                                end
                                rx_frames++;
                            end
                        end else ck_pkts++;
                    end
                end
                default: begin $display("FAIL: bad sync byte %02x at %0t", b, $time); errors++; end
            endcase
        end
    end

    // ---- verdict ---------------------------------------------------------------
    initial begin
        int exp_tick, g, got, k, lone;
        @(posedge gen_done);
        #3_000_000;
        got = rx_d.size();
        if (!EXPECT_OVERRUN) begin
            if (d_ovr != 0 || overrun_seen) begin $display("FAIL: unexpected overrun (cnt %0d)", d_ovr); errors++; end
            if (got != gen_d.size()) begin $display("FAIL: %0d of %0d writes received", got, gen_d.size()); errors++; end
            for (k = 0; k < got && k < gen_d.size(); k++) begin
                if (rx_rs[k] != gen_rs[k] || rx_d[k] !== gen_d[k]) begin
                    if (errors < 10) $display("FAIL: write %0d: rs %0d data %02x != rs %0d data %02x",
                                              k, rx_rs[k], rx_d[k], gen_rs[k], gen_d[k]);
                    errors++;
                end
                exp_tick = int'($floor((gen_t[k] - t_rst) / TICK_NS)) & 16'hFFFF;
                if (((rx_tick[k] - exp_tick) & 16'hFFFF) > 1 && ((exp_tick - rx_tick[k]) & 16'hFFFF) > 1) begin
                    if (errors < 10) $display("FAIL: write %0d tick %0d != %0d", k, rx_tick[k], exp_tick);
                    errors++;
                end
            end
            // packetisation: burst 48 -> 32 + 16, redraw 48 -> 32 + 16, three lone writes
            if (pk_counts.size() != 7 || pk_counts[0] != 32 || pk_counts[1] != 16 ||
                pk_counts[2] != 32 || pk_counts[3] != 16) begin
                $display("FAIL: packet counts %p", pk_counts); errors++;
            end
            lone = 0; for (k = 4; k < pk_counts.size(); k++) if (pk_counts[k] == 1) lone++;
            if (lone != 3) begin $display("FAIL: %0d lone-write packets", lone); errors++; end
        end else begin
            if (!overrun_seen || d_ovr == 0) begin $display("FAIL: expected overrun (flag %0d cnt %0d)", overrun_seen, d_ovr); errors++; end
            if (got != gen_d.size() - d_ovr) begin
                $display("FAIL: %0d writes received, %0d generated, %0d dropped", got, gen_d.size(), d_ovr); errors++;
            end
            g = 0;
            for (k = 0; k < got; k++) begin
                while (g < gen_d.size() && (gen_rs[g] != rx_rs[k] || gen_d[g] !== rx_d[k])) g++;
                if (g == gen_d.size()) begin $display("FAIL: write %0d not an ordered subsequence", k); errors++; break; end
                g++;
            end
        end
        if (telem_frames < 5) begin $display("FAIL: only %0d telemetry frames", telem_frames); errors++; end
        if (rx_frames < gen_frames - 64 || rx_frames > gen_frames) begin
            $display("FAIL: audio frames rx %0d gen %0d", rx_frames, gen_frames); errors++;
        end
        if (au_pkts < 40) begin $display("FAIL: only %0d audio packets", au_pkts); errors++; end
        $display("disp_stream: %0d writes in %0d packets, %0d audio pkts, %0d ckpts, %0d telemetry frames, overrun %0d",
                 got, dp_pkts, au_pkts, ck_pkts, telem_frames, d_ovr);
        if (errors == 0) $display("tb_rl_disp_stream (CLK_HZ=%0d BAUD=%0d ovr=%0d): ALL PASS", CLK_HZ, BAUD, EXPECT_OVERRUN);
        else $display("tb_rl_disp_stream (CLK_HZ=%0d BAUD=%0d ovr=%0d): %0d FAIL(S)", CLK_HZ, BAUD, EXPECT_OVERRUN, errors);
        $finish;
    end

    initial begin
        #200_000_000;
        $display("FAIL: timeout"); $finish;
    end
endmodule
