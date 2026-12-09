// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// midi_replayer.sv — deterministic MIDI injection for the acceptance tops.
// midi.bin (recmode MidiEv records: {step:u32 LE, b:u8, pad[3]} = 8 bytes) is
// bulk-loaded into PSRAM; this module prefetches events through a small FIFO
// and pulses uart_wr once the CPU's retire count reaches each event's step —
// the same pacing the reference renders used. Exact-cycle alignment is not
// required (the core's UART presents bytes on its own pacing; the reference
// renders injected with 1-cycle gaps and still matched bit for bit).
// The compare is `head_step <= retires` (not ==): the CPU keeps retiring
// while a same-step burst drains at one byte per two cycles, so equality
// would deadlock on the tail of a burst.
//
// PSRAM client: 16-bit reads, low priority (the arbiter favors wave fetches).
// One event = 4 word reads (the 4th is pad, discarded). FIFO holds 16 events.

module midi_replayer (
    input  logic        clk,
    input  logic        rst_n,

    // config (host-set via ctrl regs, stable before start)
    input  logic [23:0] base_addr,       // PSRAM word address of midi.bin
    input  logic [31:0] ev_count,        // number of events

    // CPU progress
    input  logic        retire,          // dbg_retire pulse

    // UART injection into synth_top
    output logic        uart_wr,
    output logic [7:0]  uart_wdata,

    // PSRAM read client (16-bit words)
    output logic        rd_req,
    output logic [23:0] rd_addr,         // word address
    input  logic [15:0] rd_data,
    input  logic        rd_ack,

    output logic [31:0] dbg_injected
);

    // retire counter: the step unit of the pack records
    logic [31:0] retires;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) retires <= 32'd0;
        else if (retire) retires <= retires + 32'd1;
    end

    // ---- event FIFO: 16 x {step[31:0], byte[7:0]} ----
    logic [39:0] fifo [0:15];
    logic [3:0]  wptr, rptr;
    logic [4:0]  level;
    wire         fifo_full  = (level == 5'd16);
    wire         fifo_empty = (level == 5'd0);
    wire [39:0]  head = fifo[rptr];

    // ---- prefetch FSM: 4 sequential 16-bit word reads per event ----
    // LE layout in 16-bit words: w0=step[15:0], w1=step[31:16], w2[7:0]=b, w3=pad
    logic [31:0] fetched;                // events fetched from PSRAM
    logic [1:0]  beat;
    logic [15:0] step_lo, step_hi;
    logic [7:0]  ev_b;
    logic        req_r;
    logic        push;

    wire more_events = (fetched < ev_count);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fetched <= 32'd0; beat <= 2'd0; req_r <= 1'b0;
            wptr <= 4'd0; push <= 1'b0;
        end else begin
            push <= 1'b0;
            if (!req_r && more_events && !fifo_full && !push) begin
                req_r <= 1'b1;
            end else if (req_r && rd_ack) begin
                req_r <= 1'b0;
                beat  <= beat + 2'd1;
                unique case (beat)
                    2'd0: step_lo <= rd_data;
                    2'd1: step_hi <= rd_data;
                    2'd2: ev_b    <= rd_data[7:0];
                    2'd3: begin
                        fifo[wptr] <= {step_hi, step_lo, ev_b};
                        wptr <= wptr + 4'd1;
                        fetched <= fetched + 32'd1;
                        push <= 1'b1;
                    end
                endcase
            end
        end
    end

    assign rd_req  = req_r;
    assign rd_addr = base_addr + {fetched[21:0], 2'b00} + {22'd0, beat};

    // ---- injection: head is due once its step has been reached ----
    wire [31:0] head_step = head[39:8];
    wire [7:0]  head_byte = head[7:0];
    wire        inject = !fifo_empty && (head_step <= retires) && !uart_wr;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uart_wr <= 1'b0; uart_wdata <= 8'h0;
            rptr <= 4'd0; dbg_injected <= 32'd0;
        end else begin
            uart_wr <= 1'b0;
            if (inject) begin
                uart_wr <= 1'b1;
                uart_wdata <= head_byte;
                rptr <= rptr + 4'd1;
                dbg_injected <= dbg_injected + 32'd1;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) level <= 5'd0;
        else begin
            unique case ({push, inject})
                2'b10: level <= level + 5'd1;
                2'b01: level <= level - 5'd1;
                default: ;
            endcase
        end
    end

endmodule
