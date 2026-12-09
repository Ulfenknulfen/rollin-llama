// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// rl_wav_rec.sv — SIM-ONLY WAV recorder on the card's I2S pins.
//
// Decodes the PCM5102A-facing Philips I2S stream exactly as the DAC would:
// DIN sampled on the BCLK RISING edge, channel MSB one BCLK after the LRCK
// edge, 16 bits MSB-first in each 32-BCLK slot, LRCK low = left. Triggers on
// MUSIC ONSET — ACT_N frames of sustained frame-to-frame activity (|delta| >
// ONSET on either channel). One-off DC steps (silence -> the SC-55's ~512
// idle bias when the FIFO primes) contribute a single count and never
// trigger; music varies continuously and trips it within milliseconds.
// (Two failed simpler schemes are on record: first-nonzero triggered on the
// DC bias itself; a fixed DC-reference triggered on the priming step.
// The test packs also carry a deliberate ~10-15 s GS-reset settle gap
// before the song — real lead-in, not a hang.) Then records exactly
// FRAMES stereo frames into a complete, correctly-sized 16-bit PCM
// WAV file (sample rate = RATE — must match the DUT's LRCK; the card runs
// 32 kHz native). Progress line once per recorded second. Every frame is
// flushed, so the file can be played while the simulation is still running
// (the header claims FRAMES until the recorder finishes or is stopped).
// =============================================================================

module rl_wav_rec #(
    parameter int    RATE   = 32_000,       // WAV header sample rate (match the DUT)
    parameter int    FRAMES = 320_000,      // 10 s @ 32 kHz
    parameter int    ONSET  = 64,           // per-frame activity threshold
    parameter int    ACT_N  = 100,          // active frames required to trigger
    parameter string FNAME  = "out.wav"
) (
    input  wire bclk,
    input  wire lrck,
    input  wire din,
    input  wire stop,       // finalize early: patch RIFF sizes to the actual
                            // frame count and close (for open-ended songs)
    output reg  done
);
    int fd;
    int unsigned dsize;
    bit finalized = 0;

    task automatic wr16(input [15:0] v);
        $fwrite(fd, "%c%c", v[7:0], v[15:8]);
    endtask
    task automatic wr32(input [31:0] v);
        $fwrite(fd, "%c%c%c%c", v[7:0], v[15:8], v[23:16], v[31:24]);
    endtask

    initial begin
        done  = 0;
        dsize = FRAMES * 4;
        fd = $fopen(FNAME, "wb");
        if (fd == 0) begin $display("rl_wav_rec: cannot open %s", FNAME); $finish; end
        $fwrite(fd, "RIFF"); wr32(36 + dsize); $fwrite(fd, "WAVE");
        $fwrite(fd, "fmt "); wr32(16); wr16(1); wr16(2);
        wr32(RATE); wr32(RATE * 4); wr16(4); wr16(16);
        $fwrite(fd, "data"); wr32(dsize);
        $fflush(fd);
    end

    // ---- I2S pin decode ----------------------------------------------------
    reg        lrck_d = 0;
    int        bit_in_slot = -1;            // BCLK rising edges since LRCK edge
    reg [15:0] sh;
    reg [15:0] cur_l, cur_r;
    reg        have_l = 0;
    bit        rolling = 0;                 // music onset seen
    reg signed [15:0] prev_l, prev_r;
    bit        have_prev = 0;
    int        act_cnt = 0;
    int        rec = 0;

    function automatic int absd(input signed [15:0] a, input signed [15:0] b);
        absd = (a > b) ? (a - b) : (b - a);
    endfunction

    always @(posedge bclk) begin
        if (lrck != lrck_d) begin
            // slot boundary: the finished slot's 16 bits are in sh
            if (bit_in_slot >= 16) begin
                if (lrck) begin             // rising edge: LEFT slot ended
                    cur_l <= sh; have_l <= 1;
                end else if (have_l) begin  // falling edge: RIGHT ended = frame
                    cur_r = sh;
                    if (!rolling && have_prev &&
                        (absd($signed(cur_l), prev_l) > ONSET ||
                         absd($signed(cur_r), prev_r) > ONSET)) begin
                        act_cnt++;
                        if (act_cnt >= ACT_N) begin
                            rolling = 1;
                            $display("[%0t] rl_wav_rec: music onset — recording starts", $time);
                        end
                    end
                    prev_l = $signed(cur_l); prev_r = $signed(cur_r);
                    have_prev = 1;
                    if (rolling && !finalized && rec < FRAMES) begin
                        wr16(cur_l); wr16(cur_r);
                        $fflush(fd);            // unbuffered: the file grows as the sim runs
                        rec++;
                        if (rec % RATE == 0)
                            $display("[%0t] rl_wav_rec: %0d s recorded", $time, rec / RATE);
                        if (rec == FRAMES) begin
                            $fclose(fd); finalized = 1;
                            $display("[%0t] rl_wav_rec: DONE — %0d frames -> %s", $time, rec, FNAME);
                            done <= 1;
                        end
                    end
                end
            end
            lrck_d      <= lrck;
            bit_in_slot <= 0;               // this edge's cycle = delay bit 0
            sh          <= 16'd0;
        end else begin
            bit_in_slot <= bit_in_slot + 1;
            if (bit_in_slot >= 0 && bit_in_slot < 16)
                sh <= {sh[14:0], din};      // MSB first, bits at positions 1..16
        end
    end

    // early finalize: rewrite the RIFF/data sizes for the ACTUAL frame count
    always @(posedge stop) if (!finalized && fd != 0) begin
        finalized = 1;
        dsize = rec * 4;
        void'($fseek(fd, 4, 0));  wr32(36 + dsize);
        void'($fseek(fd, 40, 0)); wr32(dsize);
        $fclose(fd);
        $display("[%0t] rl_wav_rec: STOPPED — %0d frames (%0d.%0d s) -> %s",
                 $time, rec, rec / RATE, (rec % RATE) / (RATE / 10), FNAME);
        done <= 1;
    end

endmodule

