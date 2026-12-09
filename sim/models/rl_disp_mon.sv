// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_disp_mon.sv — sim-only observer of a persona's front-panel display
// writes (the HD44780-style register writes the SC-55 cores ack-and-drop,
// the gate-array LCD FIFO writes of the MT-32 board). Nothing in the DUT
// depends on it; the testbenches instantiate it against hierarchical refs
// and it does nothing unless +displog=<file> is given.
//
// Per write it logs "<time_ns> <frames> <rs> <byte_hex>" and at the end
// prints a summary for sizing the FPGA->RP2040 display stream: total
// writes, writes per simulated second, the densest 1 ms / 10 ms windows,
// and the longest burst (writes less than 50 us apart).
// =============================================================================
`timescale 1ns/1ps
module rl_disp_mon #(
    parameter string NAME = "disp"
) (
    input wire        clk,
    input wire        v,          // level or strobe: a write is its rising edge
    input wire        rs,         // register select (1 = data)
    input wire [7:0]  data,
    input wire [31:0] frames      // the persona's DAC frame counter
);
    string  fname;
    int     fd = 0;
    logic   v_q = 1'b0;
    longint n = 0, n_data = 0;
    real    t_first = -1, t_last = -1, t_prev = -1;
    // 1 ms and 10 ms sliding windows over the last 4096 write times
    real    ts[4096];
    int     head = 0;
    int     max1ms = 0, max10ms = 0;
    int     burst = 0, max_burst = 0;
    // per-second counts (first 64 s)
    int     per_sec[64];

    initial begin
        if ($value$plusargs("displog=%s", fname)) begin
            fd = $fopen(fname, "w");
            if (fd == 0) $display("rl_disp_mon(%s): cannot open %s", NAME, fname);
        end
        for (int i = 0; i < 64; i++) per_sec[i] = 0;
    end

    // NB: block-local variables are static in SV and an initializer runs once
    // at time 0 (first cut logged t = 0 for every write); assign explicitly.
    real t;
    int  sec, k, c1, c10;
    always @(posedge clk) begin
        v_q <= v;
        if (fd != 0 && v && !v_q) begin
            t   = $realtime;         // ns
            sec = int'(t / 1.0e9);
            $fdisplay(fd, "%0.0f %0d %0d %02x", t, frames, rs, data);
            $fflush(fd);             // keep the log readable while the sim runs
            n++;
            if (rs) n_data++;
            if (t_first < 0) t_first = t;
            t_last = t;
            if (sec >= 0 && sec < 64) per_sec[sec]++;
            if (t_prev >= 0 && t - t_prev < 50_000.0) burst++; else burst = 1;
            if (burst > max_burst) max_burst = burst;
            t_prev = t;
            ts[head] = t; head = (head + 1) % 4096;
            c1 = 0; c10 = 0;
            for (k = 0; k < 4096; k++) begin
                if (ts[k] > 0 && t - ts[k] <= 1_000_000.0) c1++;
                if (ts[k] > 0 && t - ts[k] <= 10_000_000.0) c10++;
            end
            if (c1 > max1ms) max1ms = c1;
            if (c10 > max10ms) max10ms = c10;
        end
    end

    final begin
        if (fd != 0) begin
            $display("DISPMON %s: %0d writes (%0d data, %0d cmd) over %0.3f s active (first %0.3f s, last %0.3f s)",
                     NAME, n, n_data, n - n_data,
                     (t_last - t_first) / 1.0e9, t_first / 1.0e9, t_last / 1.0e9);
            $display("DISPMON %s: max %0d writes in any 1 ms, %0d in any 10 ms; longest burst (<50 us gaps) %0d",
                     NAME, max1ms, max10ms, max_burst);
            $write("DISPMON %s: per second:", NAME);
            for (int i = 0; i < 64; i++) if (per_sec[i] != 0 || i < int'($realtime / 1.0e9) + 1)
                $write(" %0d:%0d", i, per_sec[i]);
            $write("\n");
            $fclose(fd);
        end
    end
endmodule
