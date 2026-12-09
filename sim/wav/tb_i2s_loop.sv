// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_i2s_loop.sv: bit-exact I2S loopback.
//
// Known samples go through rl_i2s_tx in the card's 32 kHz configuration. The
// pin-level rl_wav_rec decodes them into i2s_loop.wav, and this tb reads the
// WAV back and compares every frame with the samples it sent. A serializer or
// decoder defect shows as a mismatch. The source runs four patterns of 16384
// frames each: a ramp, alternating full-scale extremes, a 1 kHz sine and LFSR
// noise.
//
// The recorder starts at the first frame that differs from the one before,
// so the tb finds the offset between sent and recorded frames by matching the
// first ALIGN_N recorded frames, then compares all N.
//
// Prints I2S-LOOP-PASS or I2S-LOOP-FAIL.
// =============================================================================

module tb_i2s_loop;
    localparam int N       = 64_000;          // 2 s @ 32 kHz
    localparam int REF_N   = N + 256;         // room for the alignment offset
    localparam int ALIGN_N = 64;
    localparam int MAX_OFF = 128;

    logic mclk = 0; always #20.345 mclk = ~mclk;
    logic rst = 1;

    // sample source, advanced on frame_tick (the card shell pops on it too)
    logic signed [15:0] src_l = '0, src_r = '0;
    logic [31:0] lfsr = 32'hACE1_BEEF;
    int sent = 0;

    // rl_dac_gain at unity gain hands rl_i2s_tx {s16, 16'b0}
    wire bclk, lrck, din, frame_tick;
    rl_i2s_tx u_tx (
        .mclk(mclk), .reset(rst),
        .sample_l({src_l, 16'b0}), .sample_r({src_r, 16'b0}),
        .bclk(bclk), .lrck(lrck), .din(din), .frame_tick(frame_tick)
    );

    wire rec_done;
    rl_wav_rec #(.RATE(32_000), .FRAMES(N), .ONSET(0), .ACT_N(1),
                 .FNAME("i2s_loop.wav")) u_rec (
        .bclk(bclk), .lrck(lrck), .din(din), .stop(1'b0), .done(rec_done)
    );

    // what was presented at each frame latch
    logic signed [15:0] ref_l [0:REF_N-1];
    logic signed [15:0] ref_r [0:REF_N-1];

    function automatic logic signed [15:0] nxt(input int k, input bit right);
        logic [15:0] v;
        case (k[15:14])
            2'd0: v = 16'(k * 7 + (right ? 3 : 0));            // ramp
            2'd1: v = k[0] ? 16'h7FFF : 16'h8000;              // extremes
            2'd2: v = 16'($rtoi(12000.0 * $sin(k * 0.19634954))); // 1 kHz sine
            default: v = lfsr[15:0] ^ (right ? 16'hA5A5 : 16'h0);  // noise
        endcase
        return $signed(v);
    endfunction

    always @(posedge mclk) begin
        if (!rst && frame_tick) begin
            // the value latched this tick is the current src; log it, then
            // advance for the next frame
            if (sent < REF_N) begin
                ref_l[sent] <= src_l;
                ref_r[sent] <= src_r;
            end
            sent <= sent + 1;
            lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
            src_l <= nxt(sent + 1, 0);
            src_r <= nxt(sent + 1, 1);
        end
    end

    logic signed [15:0] wav_l [0:N-1];
    logic signed [15:0] wav_r [0:N-1];

    function automatic logic [15:0] rd16(input int fd);
        int lo, hi;
        lo = $fgetc(fd); hi = $fgetc(fd);
        return {hi[7:0], lo[7:0]};
    endfunction

    function automatic bit aligned(input int o);
        for (int i = 0; i < ALIGN_N; i++)
            if (wav_l[i] !== ref_l[o + i] || wav_r[i] !== ref_r[o + i]) return 0;
        return 1;
    endfunction

    initial begin
        int fd, off, errors;
        repeat (10) @(posedge mclk);
        rst = 0;
        wait (rec_done);
        $display("I2S loop: %0d frames sent, %0d recorded", sent, N);

        fd = $fopen("i2s_loop.wav", "rb");
        if (fd == 0) begin $display("*** I2S-LOOP-FAIL: cannot open i2s_loop.wav ***"); $finish; end
        void'($fseek(fd, 44, 0));             // canonical 44-byte header
        for (int i = 0; i < N; i++) begin
            wav_l[i] = $signed(rd16(fd));
            wav_r[i] = $signed(rd16(fd));
        end
        $fclose(fd);

        off = -1;
        for (int o = 0; o <= MAX_OFF && off < 0; o++)
            if (o + N <= sent && aligned(o)) off = o;
        if (off < 0) begin
            $display("*** I2S-LOOP-FAIL: no alignment within %0d frames (first recorded %04h/%04h) ***",
                     MAX_OFF, wav_l[0], wav_r[0]);
            $finish;
        end

        errors = 0;
        for (int i = 0; i < N; i++)
            if (wav_l[i] !== ref_l[off + i] || wav_r[i] !== ref_r[off + i]) begin
                if (errors < 10)
                    $display("  frame %0d: got %04h/%04h want %04h/%04h", i,
                             wav_l[i], wav_r[i], ref_l[off + i], ref_r[off + i]);
                errors++;
            end
        if (errors == 0)
            $display("*** I2S-LOOP-PASS: %0d frames bit-exact (offset %0d) ***", N, off);
        else
            $display("*** I2S-LOOP-FAIL: %0d of %0d frames differ ***", errors, N);
        $finish;
    end

    initial begin
        #4_000_000_000;
        $display("*** I2S-LOOP-FAIL: timeout, sent=%0d rec=%0d ***", sent, u_rec.rec);
        $finish;
    end
endmodule
