// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// tb_rl_analog_stage.sv — vintage output stage gate (design/analog-stage.md).
// =============================================================================
// rl_analog_stage + rl_analog_coef driven with the tops' pop convention
// (sample registers update one clock after frame_tick, one frame every
// FRAME_CLKS clocks) through the 4096-frame stimulus of
// tools/rl_mkanalog.py --golden (impulse, full-scale steps, chirp, noise,
// rails; the right channel is the negated stimulus) and checked, frame by
// frame, against the generator's integer model of the arithmetic — an
// independent implementation, so a mismatch is a bug in one of them.
//
// Checks:
//   1. mode off (reset default): out == in, bit-exact, every frame;
//   2. mode on from frame SWITCH_AT: out == golden (the filter ran warm
//      through the off phase, as on the card);
//   3. out_valid exactly once per frame, within MAX_LAT clocks of frame_tick,
//      and post_tgl flips with it; the latency is the same in both modes;
//   4. CDC: a write from the clk_sys side lands within 8 frames... (it lands
//      within a few clocks; checked at the frame boundary);
//   5. tap_post follows bit 1 and does not disturb the audio path.
// =============================================================================
`default_nettype none

module tb_rl_analog_stage;
    parameter         PERSONA    = "mt32";
    parameter integer FRAME_CLKS = 768;        // 24.576 MHz / 32 kHz (mk2: 256)
    parameter integer SYS_HZ     = 40_960_000;
    parameter         GOLD_DIR   = "golden";
    localparam integer N = 4096, SWITCH_AT = 1000, MAX_LAT = 64;   // bypass checked < SWITCH_AT-2, golden >= SWITCH_AT+2
    localparam real CLK_HALF = 1.0e9 / (2.0 * 24_576_000);
    localparam real SYS_HALF = 1.0e9 / (2.0 * SYS_HZ);

    logic clk = 0;  always #(CLK_HALF) clk = ~clk;
    logic sclk = 0; always #(SYS_HALF) sclk = ~sclk;
    logic reset = 1;

    // ---- register side (clk_sys), as rl_bulk_rx drives it ------------------
    logic [1:0] mode_sys = 2'b00;
    logic       mode_tgl = 1'b0;
    task automatic write_mode(input [1:0] m);
        @(posedge sclk); mode_sys = m; mode_tgl = ~mode_tgl;
    endtask

    // ---- frame tick + pop convention -----------------------------------------
    integer fcnt = 0;
    logic frame_tick = 0;
    always @(posedge clk) begin
        frame_tick <= (fcnt == FRAME_CLKS - 1);
        fcnt <= (fcnt == FRAME_CLKS - 1) ? 0 : fcnt + 1;
    end

    logic [15:0] in_l_mem [0:N-1], in_r_mem [0:N-1], gl_mem [0:N-1], gr_mem [0:N-1];
    logic signed [15:0] y_l = '0, y_r = '0;
    integer frame = -1;                       // index of the sample in y_l/y_r
    always @(posedge clk) if (!reset && frame_tick) begin
        if (frame + 1 < N) begin
            frame <= frame + 1;
            y_l <= in_l_mem[frame + 1]; y_r <= in_r_mem[frame + 1];
        end
    end

    // ---- DUT ----------------------------------------------------------------
    wire signed [15:0] out_l, out_r;
    wire out_valid, post_tgl, enabled, tap_post;
    rl_analog_stage #(.PERSONA(PERSONA)) dut (
        .clk(clk), .reset(reset), .frame_tick(frame_tick),
        .in_l(y_l), .in_r(y_r),
        .mode_sys(mode_sys), .mode_tgl_sys(mode_tgl),
        .out_l(out_l), .out_r(out_r), .out_valid(out_valid), .post_tgl(post_tgl),
        .enabled(enabled), .tap_post(tap_post)
    );

    // ---- checker --------------------------------------------------------------
    integer errors = 0, valids_this_frame = 0, lat = 0, lat_off = -1, lat_on = -1, nchecked = 0;
    logic post_tgl_d = 0;
    always @(posedge clk) if (!reset) begin
        if (frame_tick) begin
            if (frame >= 0 && valids_this_frame != 1) begin
                $display("FAIL: frame %0d had %0d out_valid pulses", frame, valids_this_frame); errors++;
            end
            valids_this_frame <= 0; lat <= 0;
        end else lat <= lat + 1;
        post_tgl_d <= post_tgl;
        if (out_valid) begin
            valids_this_frame <= valids_this_frame + 1;
            if (lat > MAX_LAT) begin $display("FAIL: out_valid %0d clocks after frame_tick (frame %0d)", lat, frame); errors++; end
            if (post_tgl == post_tgl_d) begin $display("FAIL: post_tgl did not flip (frame %0d)", frame); errors++; end
            if (frame >= 0) begin
                if (frame < SWITCH_AT - 2) begin             // the mode write lands during frame SWITCH_AT-2
                    if (lat_off < 0) lat_off = lat;
                    if (out_l !== y_l || out_r !== y_r) begin
                        $display("FAIL: bypass frame %0d: out %0d/%0d in %0d/%0d", frame, out_l, out_r, y_l, y_r); errors++;
                    end
                end else if (frame >= SWITCH_AT + 2) begin
                    if (lat_on < 0) lat_on = lat;
                    if (out_l !== $signed(gl_mem[frame]) || out_r !== $signed(gr_mem[frame])) begin
                        if (errors < 20)
                            $display("FAIL: frame %0d: out %0d/%0d golden %0d/%0d", frame, out_l, out_r,
                                     $signed(gl_mem[frame]), $signed(gr_mem[frame]));
                        errors++;
                    end
                    nchecked++;
                end
            end
        end else if (post_tgl != post_tgl_d) begin
            $display("FAIL: post_tgl flipped without out_valid (frame %0d)", frame); errors++;
        end
    end

    initial begin
        $readmemh({GOLD_DIR, "/in_l.hex"}, in_l_mem);
        $readmemh({GOLD_DIR, "/in_r.hex"}, in_r_mem);
        $readmemh({GOLD_DIR, "/out_", PERSONA, "_l.hex"}, gl_mem);
        $readmemh({GOLD_DIR, "/out_", PERSONA, "_r.hex"}, gr_mem);
        repeat (20) @(posedge clk);
        reset = 0;
        // off phase: wait for frame SWITCH_AT - 2, then write mode 1 (lands
        // within a few clocks; the frame after next is checked against golden)
        wait (frame == SWITCH_AT - 2);
        write_mode(2'b01);
        wait (frame == SWITCH_AT + 1);
        if (!enabled) begin $display("FAIL: enabled not set after the write"); errors++; end
        if (tap_post) begin $display("FAIL: tap_post set by mode 1"); errors++; end
        // tap bit on/off mid-stream: audio path unaffected (golden still holds)
        wait (frame == 2000);
        write_mode(2'b11);
        wait (frame == 2010);
        if (!tap_post || !enabled) begin $display("FAIL: mode 3 not reflected"); errors++; end
        wait (frame == 3000);
        write_mode(2'b01);
        wait (frame == 3010);
        if (tap_post) begin $display("FAIL: tap_post not cleared"); errors++; end
        wait (frame == N - 1);
        repeat (FRAME_CLKS) @(posedge clk);
        if (lat_off != lat_on) begin $display("FAIL: latency differs by mode: off %0d on %0d", lat_off, lat_on); errors++; end
        if (nchecked < N - SWITCH_AT - 3) begin $display("FAIL: only %0d frames checked", nchecked); errors++; end
        if (errors == 0)
            $display("PASS tb_rl_analog_stage %s FRAME_CLKS=%0d: %0d frames bypass, %0d frames golden, latency %0d clocks",
                     PERSONA, FRAME_CLKS, SWITCH_AT, nchecked, lat_on);
        else
            $display("FAIL tb_rl_analog_stage %s: %0d errors", PERSONA, errors);
        $finish;
    end
endmodule

`default_nettype wire
