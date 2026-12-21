// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_fb01_src.sv: 62.5 kHz -> 48 kHz, ratio 96/125 exactly.
//
// A 96-phase FIR with 40 taps a phase (tools/fb01_mkfir.py): flat to 19 kHz,
// 90 dB down from 28 kHz on, where aliases would land below 20 kHz.
// Coefficients are signed 18 bits, 2^17 = 1, addressed {tap, phase} as
// tap * 96 + phase. One multiplier: a frame takes about 90 clocks of 853.
//
// The first LEAD frames after reset are silence, sent four times as fast: the
// card's audio FIFO then holds that many and the uneven spacing of the real
// ones (one per 1 or 2 input frames) never empties it.
// =============================================================================
`default_nettype none

module rl_fb01_src #(
    parameter     FIR_MEM = "fb_fir.mem",
    parameter int LEAD = 32
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        in_tick,
    input  wire signed [15:0] in_l, in_r,
    output reg         out_tick,
    output reg  signed [15:0] out_l, out_r
);
    localparam int PHASES = 96, STEP = 125, TAPS = 40;
    (* rom_style = "block" *) reg signed [17:0] coef [0:PHASES*TAPS-1];
    initial $readmemh(FIR_MEM, coef);

    reg [31:0] buff [0:63];
    initial for (int i = 0; i < 64; i++) buff[i] = 32'd0;
    reg [5:0]  wp = '0;
    always_ff @(posedge clk) if (in_tick) buff[wp + 6'd1] <= {in_l, in_r};

    // the lead
    reg [5:0] lead_n = '0;
    reg [7:0] lead_c = '0;
    wire      leading = lead_n != 6'(LEAD);

    // 96 n - 125 m: an output frame lies in this input interval when it is >= 0
    reg signed [8:0] acc;
    wire signed [8:0] acc_n = acc + 9'sd96;

    reg         busy, right;
    reg  [5:0]  tap;                       // 0 .. TAPS-1
    reg  [11:0] ca;
    reg  [5:0]  ra, newest;
    reg  [2:0]  v, last;                   // pipeline: address, data, product
    reg signed [17:0] c_q;
    reg signed [15:0] s_q;
    reg signed [33:0] p_q;
    reg signed [39:0] sum;
    wire [31:0] rd = buff[ra];
    function automatic signed [15:0] rnd(input signed [39:0] x);
        logic signed [39:0] y;
        y = (x + 40'sd65536) >>> 17;
        rnd = y > 40'sd32767 ? 16'sh7FFF : y < -40'sd32768 ? 16'sh8000 : y[15:0];
    endfunction

    always_ff @(posedge clk) begin
        out_tick <= 1'b0;
        c_q <= coef[ca];
        s_q <= right ? rd[15:0] : rd[31:16];
        p_q <= c_q * s_q;
        v <= {v[1:0], busy}; last <= {last[1:0], busy && tap == 6'(TAPS - 1)};
        if (rst) begin
            wp <= '0; acc <= -9'sd96; busy <= 1'b0; right <= 1'b0; tap <= '0; ca <= '0; ra <= '0; newest <= '0;
            v <= '0; last <= '0; sum <= '0; out_l <= '0; out_r <= '0; lead_n <= '0; lead_c <= '0;
        end else begin
            if (leading) begin
                lead_c <= lead_c + 8'd1;
                if (&lead_c) begin lead_n <= lead_n + 6'd1; out_tick <= 1'b1; end
            end
            if (in_tick) begin
                wp <= wp + 6'd1;
                if (acc_n >= 0) begin
                    acc <= acc_n - 9'(STEP);
                    if (!leading) begin
                        busy <= 1'b1; right <= 1'b0; tap <= '0; ca <= {3'd0, acc_n}; ra <= wp + 6'd1; newest <= wp + 6'd1;
                    end
                end else acc <= acc_n;
            end
            if (busy) begin
                tap <= tap + 6'd1; ca <= ca + 12'(PHASES); ra <= ra - 6'd1;
                if (tap == 6'(TAPS - 1)) busy <= 1'b0;
            end
            if (v[1]) sum <= sum + 40'(p_q);
            if (last[2]) begin
                sum <= '0;
                if (!right) begin
                    out_l <= rnd(sum);
                    right <= 1'b1; busy <= 1'b1; tap <= '0; ca <= ca - 12'(PHASES * TAPS); ra <= newest;
                end else begin
                    out_r <= rnd(sum); out_tick <= 1'b1;
                end
            end
        end
    end
endmodule

`default_nettype wire
