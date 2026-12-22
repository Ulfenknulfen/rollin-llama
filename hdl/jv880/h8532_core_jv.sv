// SPDX-License-Identifier: GPL-2.0-or-later
// h8532_core_jv.sv: hdl/h8532/h8532_core.sv for the JV-880 (h8532_cpu_jv,
// mk2 + jv straps): the gate array's lines pass to the CPU, the display
// registers are 0xF404/0xF405, and the panel matrix comes in on btn.
// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// h8532_core.sv — H8/532 main CPU behind the h8532_core interface.
//
// Wraps h8532_cpu.sv from the sc55-hdl submodule (ext/sc55-hdl,
// github.com/eivindbohler/sc55-hdl, rtl/h8532_cpu.sv), read in place at
// build time. The submodule commit pins the version. Fixes to the CPU go to
// sc55-hdl, never here.
//
// The settled port-mapping record:
//   2.1 MK2 parameter -> mk2 strap: a constant tie.
//   2.2 stall -> step/busy/retire one-shot; dbg_cycles reconstructed +12 per
//       retire (+12 per retire is the architectural rate); dbg_retire = retire.
//   2.3 force_* ignored: the module's own reset-vector fetch from 00:0000
//       produces exactly what the tops forced (both program stores begin
//       00 00 01 6C); pre_* is verification-only and compiles out.
//   2.4 uart_wr push-FIFO -> rx_valid/rx_data/rx_take paced presenting.
//   2.5 btn = 0: the contract's scan starts from 0xFF and clears bits for
//       held keys, so zero means no keys held.
//   2.6 dbg_pc/dbg_cp reassembled from the byte read-back port on a
//       three-phase round robin (image offsets 0x8490/0x8491/0x8494).
// Display data-register writes (mk1 0xF104/F105, mk2 0xE404/E405) now LEAVE
// the module as the chip really behaves; the card has no display fitted, so
// the wrapper acks and drops them here without forwarding to mem_* — the
// note's §3 "dead display panel" integration, keeping both tops untouched.
// =============================================================================
module h8532_core_jv (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        force_valid,
    input  logic        force_boot,
    input  logic [15:0] force_r0, force_r1, force_r2, force_r3,
    input  logic [15:0] force_r4, force_r5, force_r6, force_r7,
    input  logic [15:0] force_pc,
    input  logic [15:0] force_sr,
    input  logic [7:0]  force_cp, force_dp, force_ep, force_tp, force_br,
    input  logic [63:0] force_cycles,

    output logic        mem_req,
    output logic        mem_we,
    output logic [23:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic [7:0]  mem_rdata,
    input  logic        mem_ack,

    input  logic        stall,
    input  logic        uart_wr,
    input  logic [7:0]  uart_wdata,

    input  logic        irq0_wr,
    input  logic        irq0_st,

    input  logic        ga_wr,
    input  logic [2:0]  ga_line,
    input  logic        ga_st,
    // the JV-880 panel matrix: [4:0] latch FB, [9:5] F7, [13:10] EF (1 = held)
    input  logic [13:0] btn,

    output logic        dbg_retire,
    output logic        sci_re,
    output logic [15:0] dbg_pc,
    output logic [7:0]  dbg_cp,
    output logic [63:0] dbg_cycles,
    // Saturating drop count: uart_wr while the 8K FIFO is full is refused
    // (never stalls the pin — nothing on the other side waits).
    output logic [7:0]  midi_drop,
    // Display register writes, for the card's front-panel stream
    // (rl_disp_stream): one-cycle pulse, RS = address bit 0 (1 = data),
    // byte = the HD44780 command/data the firmware wrote. The card has no
    // panel; the RP2040 replays this traffic on its own.
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    // ---- imported CPU ------------------------------------------------------
    logic        xb_req, xb_we, xb_ack;
    logic [23:0] xb_addr;
    logic [7:0]  xb_wdata, xb_rdata;
    logic        step, busy, retire, did_exec;
    logic        rx_valid, rx_take;
    logic [7:0]  rx_data;
    logic [15:0] dbg_idx;
    logic [7:0]  dbg_rdata;

    h8532_cpu_jv u_cpu (
        .clk        (clk),
        .rst_n      (rst_n),
        .mk2        (1'b1),
        .jv         (1'b1),
        .xb_req     (xb_req),
        .xb_we      (xb_we),
        .xb_addr    (xb_addr),
        .xb_wdata   (xb_wdata),
        .xb_rdata   (xb_rdata),
        .xb_ack     (xb_ack),
        .step       (step),
        .busy       (busy),
        .retire     (retire),
        .did_exec   (did_exec),
        .rx_valid   (rx_valid),
        .rx_data    (rx_data),
        .rx_take    (rx_take),
        .rx_enabled (sci_re),
        .irq0_wr    (irq0_wr),
        .irq0_st    (irq0_st),
        .ga_wr      (ga_wr),
        .ga_line    (ga_line),
        .ga_st      (ga_st),
        .btn        ({18'h0, btn}),
        .pre_we     (1'b0),
        .pre_idx    (16'h0),
        .pre_data   (8'h0),
        .dbg_idx    (dbg_idx),
        .dbg_rdata  (dbg_rdata)
    );

    // ---- pacing: start a quantum whenever the card is not holding us and
    //      none is in flight (port-rename-notes §2.2 one-shot) --------------
    logic step_d;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) step_d <= 1'b0;
        else        step_d <= step;
    end
    assign step       = !stall && !busy && !step_d;
    assign dbg_retire = retire;

    // The quantum counter must be visible to the card's pacing terms IN the
    // retire cycle, not one cycle later: the pacing contract charges at
    // the quantum tail, so need_tick/sm_need were already high at the
    // boundary and no step could slip in before the PCM/SM caught up. A
    // registered-only bump leaves a one-cycle hole in which the next quantum
    // starts ahead of the catch-up burst, and every tail-sourced interrupt
    // lands one quantum late (found on the mk2 card-top gate).
    //
    // Stall compares use only the low 32 bits (wrap-safe signed delta in
    // the synth tops, same model as the LA bus_stall). The +12 is a 32-bit
    // add so that path is not a 64-bit carry chain; the high half takes
    // the wrap carry so the 64-bit export (card pacer / telem) stays exact.
    logic [63:0] cycles_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)      cycles_q <= '0;
        else if (retire) cycles_q <= cycles_q + 64'd12;
    end
    wire [32:0] cycles_sum = {1'b0, cycles_q[31:0]} + (retire ? 33'd12 : 33'd0);
    assign dbg_cycles = {cycles_q[63:32] + {31'b0, cycles_sum[32]},
                         cycles_sum[31:0]};

    // ---- serial: the injection FIFO, moved out of the core by one level ---
    // 8192 deep: the card's fw feeds
    // MIDI at up to 1 Mbaud in bursts while the part drains one byte per
    // ~250 quanta, and a shallow FIFO (16 deep, say) silently drops
    // note-offs mid-song. BRAM + prefetched head, the synth_top_mk2 ufifo
    // pattern: clk-only array ports (an async-reset write port defeats BRAM
    // inference), head refills in 2 cycles, invisible at the drain pace.
    // 14-bit pointers so full is distinguishable from empty; a 13-bit wrap
    // with no full test looks empty and overwrites the oldest unread byte.
    // Refuse the push (do not stall uart_wr) and count the drop.
    (* ram_style = "block" *) logic [7:0] fq [0:8191];
    logic [13:0] f_wp, f_rp;
    logic [7:0]  f_q;
    logic        head_v, head_fill;
    wire         fifo_full = (f_wp[12:0] == f_rp[12:0]) && (f_wp[13] != f_rp[13]);
    wire         fifo_push = uart_wr && !fifo_full;
    always_ff @(posedge clk) f_q <= fq[f_rp[12:0]];
    always_ff @(posedge clk) if (fifo_push) fq[f_wp[12:0]] <= uart_wdata;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f_wp <= '0; f_rp <= '0; head_v <= 1'b0; head_fill <= 1'b0;
            midi_drop <= '0;
        end else begin
            if (fifo_push) f_wp <= f_wp + 14'd1;
            if (uart_wr && fifo_full && midi_drop != 8'hFF)
                midi_drop <= midi_drop + 8'd1;
            if (rx_take && head_v) begin
                f_rp    <= f_rp + 14'd1;
                head_v  <= 1'b0;
                head_fill <= 1'b0;
            end else if (!head_v && f_wp != f_rp) begin
                if (head_fill) begin head_v <= 1'b1; head_fill <= 1'b0; end
                else head_fill <= 1'b1;          // f_q loads this cycle
            end
        end
    end
    assign rx_valid = head_v;
    assign rx_data  = f_q;

    // ---- display data registers: ack-and-drop (no display fitted) --------
    wire disp_sel = xb_req && xb_we && (xb_addr[23:16] == 8'h00) &&
                    (xb_addr[15:1] == 15'h7A02);           // 0xF404/0xF405
    assign mem_req   = xb_req && !disp_sel;
    assign mem_we    = xb_we && !disp_sel;
    assign mem_addr  = xb_addr;
    assign mem_wdata = xb_wdata;
    assign xb_rdata  = mem_rdata;
    assign xb_ack    = disp_sel ? 1'b1 : mem_ack;

    // the write is acked the cycle it appears, so one request = one pulse
    logic disp_sel_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            disp_sel_q <= 1'b0; disp_v <= 1'b0; disp_rs <= 1'b0; disp_data <= 8'h00;
        end else begin
            disp_sel_q <= disp_sel;
            disp_v     <= disp_sel && !disp_sel_q;
            disp_rs    <= xb_addr[0];
            disp_data  <= xb_wdata;
        end
    end

    // ---- telemetry pc/cp: three-phase round robin over the read-back port
    // (image offsets 0x8490 PC-high, 0x8491 PC-low, 0x8494 CP)
    logic [1:0] ph;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ph     <= 2'd0;
            dbg_pc <= 16'h0000;
            dbg_cp <= 8'h00;
        end else begin
            ph <= (ph == 2'd2) ? 2'd0 : ph + 2'd1;
            unique case (ph)
                2'd0: dbg_pc[15:8] <= dbg_rdata;
                2'd1: dbg_pc[7:0]  <= dbg_rdata;
                default: dbg_cp    <= dbg_rdata;
            endcase
        end
    end
    assign dbg_idx = (ph == 2'd0) ? 16'h8490 :
                     (ph == 2'd1) ? 16'h8491 : 16'h8494;

endmodule

`default_nettype wire
