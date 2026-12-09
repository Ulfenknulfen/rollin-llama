// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_audio_stream.sv — directed gate for the audio capture stream.
//
// rl_audio_stream + rl_uart at the pin: a 32 kHz frame generator (silence
// first, then an LFSR) feeds the tap; a UART receiver at BAUD decodes the
// byte stream and demuxes telemetry frames / audio packets / checkpoints.
// Checks:
//   - every packet: sync, CRC-16, seq continuity across both packet types,
//     stream index bookkeeping
//   - audio payload == generated frames (no-overrun configs)
//   - checkpoints: exactly one right after each 1024-frame window; window
//     hash, running hash (first-non-zero convention) and hash frame count
//     equal the receiver's own folds over the frames it received
//   - telemetry frames keep arriving with valid checksums (interleave)
//   - overrun config (BAUD < audio rate): flag + counter set, everything
//     above still holds for the frames that did get through
// Params: CLK_HZ (UART/stream clock), BAUD, EXPECT_OVERRUN.
// =============================================================================

module tb_rl_audio_stream;
    parameter int unsigned CLK_HZ  = 49_152_000;
    parameter int unsigned BAUD    = 4_096_000;
    parameter bit          EXPECT_OVERRUN = 0;
    parameter int unsigned NFRAMES = 3328;          // > 3 windows; a multiple of
                                                    // FPP so the tail packet flushes

    localparam int unsigned ACLK_HZ  = 24_576_000;
    localparam real SCLK_HALF = 1.0e9 / (2.0 * CLK_HZ);
    localparam real ACLK_HALF = 1.0e9 / (2.0 * ACLK_HZ);
    localparam real BIT_NS    = 1.0e9 / real'(BAUD);
    localparam int unsigned PAYB = 16;
    localparam int unsigned PERIOD_CLKS = CLK_HZ / 100;   // 10 ms
    localparam int unsigned FPP = 32, WIN = 1024;
    localparam int unsigned AU_LEN = 7 + 4*FPP + 2, CK_LEN = 7 + 22 + 2;
    localparam int unsigned SILENT = 64;            // leading zero frames

    logic sclk = 0; always #(SCLK_HALF) sclk = ~sclk;
    logic aclk = 0; always #(ACLK_HALF) aclk = ~aclk;
    logic rst = 1;

    // ---- DUT ---------------------------------------------------------------
    logic        atick = 0;
    logic [15:0] al = 0, ar = 0;
    wire  [7:0]  s_byte;
    wire         s_valid, s_boundary, s_ready;
    wire  [15:0] overrun_cnt;
    wire         uart_tx;
    logic [8*PAYB-1:0] tx_payload = 128'h0f0e0d0c0b0a09080706050403020100;

    rl_audio_stream #(.LOG2DEPTH(9), .FRAMES_PER_PKT(FPP), .WINDOW_FRAMES(WIN)) u_as (
        .aclk(aclk), .arst(rst), .atick(atick), .al(al), .ar(ar),
        .sclk(sclk), .srst(rst),
        .s_byte(s_byte), .s_valid(s_valid), .s_ready(s_ready),
        .s_boundary(s_boundary), .overrun_cnt(overrun_cnt)
    );
    rl_uart #(.CLK_HZ(CLK_HZ), .BAUD(BAUD),
              .TX_PAYLOAD_BYTES(PAYB), .TX_PERIOD_CLKS(PERIOD_CLKS)) u_uart (
        .clk(sclk), .rst(rst),
        .uart_rx(1'b1), .uart_tx(uart_tx),
        .rx_byte(), .rx_valid(), .rx_ferr_cnt(),
        .tx_payload(tx_payload), .tx_trig(1'b0), .tx_busy(),
        .aux_byte(s_byte), .aux_valid(s_valid), .aux_boundary(s_boundary),
        .aux_ready(s_ready)
    );

    int errors = 0;

    // ---- frame generator: 32 kHz on aclk ---------------------------------
    logic [15:0] gen_l [0:NFRAMES-1], gen_r [0:NFRAMES-1];
    int gen_n = 0;
    bit gen_done = 0;
    logic [31:0] lfsr = 32'hACE1_2357;
    function automatic logic [31:0] lfsr_next(input logic [31:0] x);
        lfsr_next = {x[30:0], x[31] ^ x[21] ^ x[1] ^ x[0]};
    endfunction

    initial begin
        int i;
        for (i = 0; i < NFRAMES; i++) begin
            if (i < SILENT) begin gen_l[i] = 16'd0; gen_r[i] = 16'd0; end
            else begin
                lfsr = lfsr_next(lfsr); gen_l[i] = lfsr[15:0];
                lfsr = lfsr_next(lfsr); gen_r[i] = lfsr[15:0];
            end
        end
        @(negedge rst);
        repeat (100) @(posedge aclk);
        for (i = 0; i < NFRAMES; i++) begin
            repeat (767) @(posedge aclk);
            @(posedge aclk); #1;
            al = gen_l[i]; ar = gen_r[i]; atick = 1;
            @(posedge aclk); #1;
            atick = 0;
            gen_n = i + 1;
        end
        gen_done = 1;
    end

    // ---- hashes (audio_hash convention) -----------------------------------
    function automatic logic [63:0] fold(input logic [63:0] h, input logic [15:0] l,
                                         input logic [15:0] r, input logic [31:0] n);
        fold = {h[62:0], h[63]} ^ ({{16{l[15]}}, l, {16{r[15]}}, r} + {32'd0, n});
    endfunction
    function automatic logic [15:0] crc16(input logic [15:0] c, input logic [7:0] d);
        logic [15:0] x; x = c ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) x = x[15] ? ((x << 1) ^ 16'h1021) : (x << 1);
        crc16 = x;
    endfunction

    // ---- UART receiver -----------------------------------------------------
    task automatic recv_byte(output logic [7:0] b, output bit ok);
        @(negedge uart_tx);
        #(BIT_NS / 2.0);
        ok = (uart_tx == 1'b0);
        for (int i = 0; i < 8; i++) begin #(BIT_NS); b[i] = uart_tx; end
        #(BIT_NS);
        if (uart_tx !== 1'b1) ok = 0;
    endtask

    // ---- demux + checks ----------------------------------------------------
    int   rx_frames = 0;            // frames received (== stream index)
    int   telem_frames = 0, au_pkts = 0, ck_pkts = 0;
    bit   have_seq = 0; logic [7:0] last_seq;
    bit   overrun_seen = 0;
    int   ck_overrun_max = 0;
    logic [15:0] rx_l [$], rx_r [$];
    // receiver-side folds
    logic [63:0] r_win = 0, r_run = 0;
    int r_win_n = 0, r_hf = 0; bit r_heard = 0;
    // expected checkpoint (one pending at most)
    bit   ck_pending = 0;
    logic [63:0] exp_win, exp_run; int exp_hf;

    task automatic note_seq(input logic [7:0] s, input string what);
        if (have_seq && s !== 8'(last_seq + 8'd1)) begin
            $display("FAIL %s: seq %02x after %02x", what, s, last_seq); errors++;
        end
        last_seq = s; have_seq = 1;
    endtask

    logic [7:0] pk [0:AU_LEN-1];
    initial begin
        logic [7:0] b; bit ok; logic [15:0] c; logic [7:0] sum; int n, k;
        @(negedge rst);
        forever begin
            recv_byte(b, ok);
            if (!ok) begin $display("FAIL: framing at %0t", $time); errors++; continue; end
            case (b)
                8'hA5: begin                          // telemetry frame
                    sum = b;
                    for (k = 0; k < PAYB + 2; k++) begin
                        recv_byte(b, ok); if (!ok) errors++; sum += b;
                        if (k >= 1 && k < PAYB + 1 && b !== tx_payload[8*(k-1) +: 8]) begin
                            $display("FAIL: telemetry payload[%0d] %02x", k-1, b); errors++;
                        end
                    end
                    if (sum !== 8'd0) begin $display("FAIL: telemetry checksum"); errors++; end
                    telem_frames++;
                end
                8'hA6, 8'hA7: begin
                    n = (b == 8'hA6) ? AU_LEN : CK_LEN;
                    pk[0] = b; c = crc16(16'hFFFF, b);
                    for (k = 1; k < n; k++) begin
                        recv_byte(pk[k], ok); if (!ok) errors++;
                        if (k < n - 2) c = crc16(c, pk[k]);
                    end
                    if ({pk[n-1], pk[n-2]} !== c) begin
                        $display("FAIL: CRC on %02x packet at %0t", pk[0], $time); errors++;
                    end
                    note_seq(pk[1], (pk[0] == 8'hA6) ? "audio" : "ckpt");
                    if (pk[2][0]) overrun_seen = 1;
                    if ({pk[6], pk[5], pk[4], pk[3]} !== 32'(rx_frames)) begin
                        $display("FAIL: sidx %0d != %0d on %02x", {pk[6],pk[5],pk[4],pk[3]},
                                 rx_frames, pk[0]); errors++;
                    end
                    if (pk[0] == 8'hA6) begin
                        if (ck_pending) begin
                            $display("FAIL: audio packet arrived while a checkpoint was due"); errors++;
                            ck_pending = 0;
                        end
                        for (k = 0; k < FPP; k++) begin
                            logic [15:0] l, r;
                            l = {pk[7+4*k+1], pk[7+4*k]};
                            r = {pk[7+4*k+3], pk[7+4*k+2]};
                            rx_l.push_back(l); rx_r.push_back(r);
                            if (!EXPECT_OVERRUN && (l !== gen_l[rx_frames] || r !== gen_r[rx_frames])) begin
                                if (errors < 20)
                                    $display("FAIL: frame %0d %04x/%04x != %04x/%04x", rx_frames,
                                             l, r, gen_l[rx_frames], gen_r[rx_frames]);
                                errors++;
                            end
                            r_win = fold(r_win, l, r, r_win_n); r_win_n++;
                            if (r_heard || {l, r} != 32'd0) begin
                                r_run = fold(r_run, l, r, r_hf); r_hf++; r_heard = 1;
                            end
                            rx_frames++;
                            if (r_win_n == WIN) begin
                                exp_win = r_win; exp_run = r_run; exp_hf = r_hf;
                                r_win = 0; r_win_n = 0; ck_pending = 1;
                            end
                        end
                        au_pkts++;
                    end else begin
                        logic [63:0] w, rr; logic [31:0] hf; logic [15:0] ov;
                        for (k = 0; k < 8; k++) begin w[8*k +: 8] = pk[7+k]; rr[8*k +: 8] = pk[15+k]; end
                        hf = {pk[26], pk[25], pk[24], pk[23]};
                        ov = {pk[28], pk[27]};
                        if (!ck_pending) begin
                            $display("FAIL: unexpected checkpoint at frame %0d", rx_frames); errors++;
                        end else begin
                            if (w !== exp_win) begin $display("FAIL: window hash %h != %h", w, exp_win); errors++; end
                            if (rr !== exp_run) begin $display("FAIL: running hash %h != %h", rr, exp_run); errors++; end
                            if (hf !== 32'(exp_hf)) begin $display("FAIL: hash frames %0d != %0d", hf, exp_hf); errors++; end
                        end
                        if (int'(ov) > ck_overrun_max) ck_overrun_max = int'(ov);
                        ck_pending = 0;
                        ck_pkts++;
                    end
                end
                default: begin
                    $display("FAIL: bad sync byte %02x at %0t", b, $time); errors++;
                end
            endcase
        end
    end

    // ---- main --------------------------------------------------------------
    initial begin
        repeat (20) @(posedge sclk);
        rst = 0;
        wait (gen_done);
        // drain: everything queued must reach the pin
        fork
            begin
                while (rx_frames != u_as.sidx) #10000;
                #200000;
            end
            begin #60_000_000; $display("FAIL: drain timeout (rx %0d, sidx %0d)", rx_frames, u_as.sidx); errors++; end
        join_any
        disable fork;

        $display("frames: gen %0d, emitted %0d, received %0d; pkts audio %0d ckpt %0d telem %0d; overrun_cnt %0d",
                 gen_n, u_as.sidx, rx_frames, au_pkts, ck_pkts, telem_frames, overrun_cnt);

        if (ck_pkts != (rx_frames / WIN)) begin
            $display("FAIL: %0d checkpoints for %0d frames", ck_pkts, rx_frames); errors++;
        end
        if (telem_frames < 8) begin
            $display("FAIL: only %0d telemetry frames interleaved", telem_frames); errors++;
        end
        if (EXPECT_OVERRUN) begin
            if (!overrun_seen || overrun_cnt == 0 || ck_overrun_max == 0) begin
                $display("FAIL: expected overruns (flag %0d cnt %0d ck %0d)", overrun_seen,
                         overrun_cnt, ck_overrun_max); errors++;
            end
            if (rx_frames >= gen_n) begin $display("FAIL: no frames dropped?"); errors++; end
        end else begin
            if (overrun_seen || overrun_cnt != 0) begin
                $display("FAIL: unexpected overrun (cnt %0d)", overrun_cnt); errors++;
            end
            if (rx_frames != gen_n) begin
                $display("FAIL: received %0d of %0d frames", rx_frames, gen_n); errors++;
            end
        end

        if (errors == 0) $display("tb_rl_audio_stream (CLK_HZ=%0d BAUD=%0d ovr=%0d): ALL PASS",
                                  CLK_HZ, BAUD, EXPECT_OVERRUN);
        else $display("tb_rl_audio_stream (CLK_HZ=%0d BAUD=%0d ovr=%0d): %0d FAIL(S)",
                      CLK_HZ, BAUD, EXPECT_OVERRUN, errors);
        $finish;
    end

    initial begin
        #400_000_000;
        $display("tb_rl_audio_stream: GLOBAL TIMEOUT"); errors++; $finish;
    end
endmodule
