// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// midi_replayer_smc.sv — mk2 variant of midi_replayer: injection is keyed on
// the SM CYCLE COUNTER, not the H8 retire count. The proven mk2 feed contract
// contract: the render posts a byte recorded at step s exactly
// when the SM has completed its catch-up to sm-cycle 60*s, so the byte is due
// once sm_cycles >= 60*step. Retire-keyed pushes are off-by-one in BOTH
// directions (early: a check-slot landing exactly ON 60*s consumes a slot
// early; late: the push loses the race against the boundary burst's first
// check). After the crossing, the next SM burst cannot start before the next
// CPU retire (>=7 fabric clocks away), so the 2-cycle injection latency is
// race-free; same-step multi-byte runs drain one byte per 2 cycles, well
// inside the SM's 12000-smcyc consume pacing.
//
// The prefetch and PSRAM read logic is a copy of midi_replayer's, which
// sc55mk1 uses unchanged.

module midi_replayer_smc (
    input  logic        clk,
    input  logic        rst_n,

    input  logic [23:0] base_addr,       // PSRAM word address of midi.bin
    input  logic [31:0] ev_count,        // number of events

    // SM progress (synth_top_mk2 dbg_sm_cycles)
    input  logic [63:0] sm_cycles,

    // UART injection into synth_top_mk2 (the SM-side fifo)
    output logic        uart_wr,
    output logic [7:0]  uart_wdata,

    // PSRAM read client (16-bit words)
    output logic        rd_req,
    output logic [23:0] rd_addr,         // word address
    input  logic [15:0] rd_data,
    input  logic        rd_ack,

    output logic [31:0] dbg_injected
);

    // ---- event FIFO: 16 x {step[31:0], byte[7:0]} ----
    logic [39:0] fifo [0:15];
    logic [3:0]  wptr, rptr;
    logic [4:0]  level;
    wire         fifo_full  = (level == 5'd16);
    wire         fifo_empty = (level == 5'd0);
    wire [39:0]  head = fifo[rptr];

    // ---- prefetch FSM: 4 sequential 16-bit word reads per event ----
    // LE layout in 16-bit words: w0=step[15:0], w1=step[31:16], w2[7:0]=b, w3=pad
    logic [31:0] fetched;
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

    // ---- injection: head is due once the SM has caught up to 60*step ----
    wire [31:0] head_step = head[39:8];
    wire [7:0]  head_byte = head[7:0];
    // 60*step = 32s + 16s + 8s + 4s; steps < 2^32 keep this in 38 bits
    wire [37:0] due60 = {1'b0, head_step, 5'b0} + {2'b0, head_step, 4'b0}
                      + {3'b0, head_step, 3'b0} + {4'b0, head_step, 2'b0};
    wire        inject = !fifo_empty && (sm_cycles >= {26'd0, due60}) && !uart_wr;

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
