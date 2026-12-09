// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_aux_mux.sv — two packet sources onto rl_uart's one auxiliary port.
// =============================================================================
// rl_uart drains ONE aux byte stream (valid/ready, plus a "no packet in
// flight" boundary it needs before starting a telemetry frame). The card now
// has two packetisers — rl_audio_stream (0xA6/0xA7) and rl_disp_stream
// (0xA9) — so this merges them at PACKET granularity: the selected source
// keeps the port until its packet is complete, then the other source gets
// it if it has anything to say. Alternation is fairness enough: display
// packets are small (72 B) and rare (a few per 100 ms) next to the audio
// stream's 137 B every millisecond.
//
// The switch happens only while the selected source is between packets AND
// presents no byte: a presented byte may be sampled by rl_uart on any cycle,
// and its ready pulse (the cycle after) must reach the source that owns it.
// A source that is deselected while holding a byte simply waits.
// =============================================================================
`default_nettype none

module rl_aux_mux (
    input  wire       clk,
    input  wire       rst,

    // source A (audio capture)
    input  wire [7:0] a_byte,
    input  wire       a_valid,
    input  wire       a_boundary,
    output wire       a_ready,

    // source B (display)
    input  wire [7:0] b_byte,
    input  wire       b_valid,
    input  wire       b_boundary,
    output wire       b_ready,

    // merged (to rl_uart aux_*)
    output wire [7:0] m_byte,
    output wire       m_valid,
    output wire       m_boundary,
    input  wire       m_ready
);

    reg sel;    // 0 = A, 1 = B

    wire sel_valid    = sel ? b_valid    : a_valid;
    wire sel_boundary = sel ? b_boundary : a_boundary;
    wire oth_valid    = sel ? a_valid    : b_valid;

    always_ff @(posedge clk) begin
        if (rst) sel <= 1'b0;
        else if (sel_boundary && !sel_valid && !m_ready && oth_valid) sel <= ~sel;
    end

    assign m_byte     = sel ? b_byte : a_byte;
    assign m_valid    = sel_valid;
    assign m_boundary = sel_boundary;
    assign a_ready    = m_ready && !sel;
    assign b_ready    = m_ready &&  sel;

endmodule

`default_nettype wire
