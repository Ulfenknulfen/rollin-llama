// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
// =============================================================================
// synth_top_jv880.sv: the Roland JV-880 synth, h8532_core_jv + the mk2 PCM
// (MK1=0) on one bus. hdl/sc55/synth_top_mk2.sv without the sub-MCU, with the
// JV-880 deltas of Nuked-SC55 (mcu_jv880):
//   - MIDI goes to the H8's own serial port (as on the mk1)
//   - the PCM window is 0xF000-0xF3FF
//   - the PCM's interrupt goes to the gate array's line 5, which raises IRQ0
//     (MCU_GA_SetGAInt(5, ...)); the encoder pulses lines 3 and 4
//   - PCM time: each frame adds (cycles * 25) / 29 of the CPU's cycles
//     (pcm.cpp: pcm.cycles += mcu_jv880 ? (cycles * 25) / 29 : cycles), so
//     the pacing compares the CPU's count with that sum, not pcm_cycles
// overlap = 0: the PCM catches up while the CPU stalls at its step boundary
// (bit-exact against Nuked); overlap = 1: real time, as synth_top_mk2.
// =============================================================================
(* keep_hierarchy = "yes" *)
module synth_top_jv880 (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        force_valid,
    input  logic [15:0] force_pc,
    input  logic [7:0]  force_cp,

    // MIDI in (MCU_PostUART)
    input  logic        uart_wr,
    input  logic [7:0]  uart_wdata,

    // the panel: [13:0] the key matrix (1 = held); enc_pulse/enc_dir one
    // detent of the data dial (MCU_EncoderTrigger(dir): line 3 + dir low,
    // then high)
    input  logic [13:0] btn,
    input  logic        enc_pulse,
    input  logic        enc_dir,

    input  logic        pace_stall,
    // real-time mode (the card's live play): the CPU runs on while the PCM
    // catches up and PCM writes queue, as synth_top_mk2's overlap; 0 is the
    // lockstep pacing the simulation compares against Nuked with
    input  logic        overlap,

    // CPU external memory (ROM1/ROM2/SRAM/NVRAM/card RAM)
    output logic        mem_req,
    output logic        mem_we,
    output logic [23:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic [7:0]  mem_rdata,
    input  logic        mem_ack,

    // wave-ROM fetch ({bank[2:0], addr[20:0]})
    output logic        wv_req,
    output logic [23:0] wv_a,
    output logic [4:0]  wv_slot,
    input  logic [7:0]  wv_data,
    input  logic        wv_ack,

    output logic        samp_tick,
    output logic [1:0]  samp_n,
    output logic signed [31:0] samp_l0, samp_r0, samp_l1, samp_r1,

    output logic        pcm_busy,
    output logic [1:0]  pcm_section,
    output logic        dbg_retire,
    output logic        sci_re,       // the firmware's serial receiver is on
    output logic [15:0] dbg_pc,
    output logic [7:0]  dbg_cp,
    output logic [63:0] dbg_cycles,
    output logic [63:0] jv_pcm_cycles,
    output logic [7:0]  midi_drop,
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    logic        c_req, c_we, c_ack;
    logic [23:0] c_addr;
    logic [7:0]  c_wdata /*verilator public_flat_rd*/;
    logic [7:0]  c_rdata;
    logic        cpu_stall;
    logic        pcm_ack_r;
    logic        ga_wr;
    logic [2:0]  ga_line;
    logic        ga_st;

    h8532_core_jv u_cpu (
        .clk, .rst_n,
        .force_valid, .force_boot(1'b1),
        .force_r0('0), .force_r1('0), .force_r2('0), .force_r3('0),
        .force_r4('0), .force_r5('0), .force_r6('0), .force_r7('0),
        .force_pc, .force_sr(16'h0700),
        .force_cp, .force_dp('0), .force_ep('0), .force_tp('0), .force_br('0),
        .force_cycles('0),
        .stall(cpu_stall),
        .mem_req(c_req), .mem_we(c_we), .mem_addr(c_addr),
        .mem_wdata(c_wdata), .mem_rdata(c_rdata), .mem_ack(c_ack),
        .uart_wr, .uart_wdata,
        .midi_drop,
        .irq0_wr(1'b0), .irq0_st(1'b0),
        .ga_wr, .ga_line, .ga_st,
        .btn,
        .dbg_retire, .sci_re,
        .dbg_pc, .dbg_cp, .dbg_cycles,
        .disp_v, .disp_rs, .disp_data
    );

    // ---- PCM (mk2 datapath) ----
    logic [1:0]  p_cmd;
    logic [5:0]  p_addr;
    logic [7:0]  p_wdata;
    logic [7:0]  p_rdata;
    logic [63:0] p_cycles;
    logic        p_irq;
    logic        p_done, p_busy;

    pcm_core #(.MK1(1'b0)) u_pcm (
        .clk, .rst_n,
        .cmd(p_cmd), .addr(p_addr), .wdata(p_wdata), .rdata(p_rdata),
        .rom_we(1'b0), .rom_sel('0), .rom_addr('0), .rom_data('0),
        .pcm_cycles(p_cycles),
        .samp_l0, .samp_r0, .samp_l1, .samp_r1, .samp_n,
        .state_hash(), .dbg_slot('0), .dbg_idx('0), .dbg_r1(), .dbg_r2(),
        .dbg_accl(), .dbg_accr(), .dbg_rc0(), .dbg_rc1(),
        .irq_line(p_irq),
        .tick_done(p_done),
        .wv_req, .wv_a, .wv_slot, .wv_data, .wv_ack,
        .cmd_busy(p_busy),
        .dbg_section(pcm_section)
    );

    // ---- the JV-880's PCM time: + (d * 25) / 29 per frame, d = the frame's
    // own count ((slots + 2) * 25, at most 34 * 25); (x * 18079) >> 19 is
    // x / 29 exactly for x < 25000 ----
    logic [63:0] jv_acc, p_prev;
    wire  [31:0] p_d   = p_cycles[31:0] - p_prev[31:0];
    wire  [31:0] p_x   = p_d * 32'd25;
    wire  [47:0] p_m   = p_x * 48'd18079;
    wire  [31:0] p_inc = {3'b000, p_m[47:19]};
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin jv_acc <= '0; p_prev <= '0; end
        else if (p_done) begin jv_acc <= jv_acc + {32'd0, p_inc}; p_prev <= p_cycles; end
    end
    // live in the cycle the frame ends, as pcm_cycles is on the mk2
    assign jv_pcm_cycles = jv_acc + (p_done ? {32'd0, p_inc} : 64'd0);

    // ---- bus split: PCM window / external ----
    wire page0   = (c_addr[19:16] == 4'h0);
    wire pcm_sel = c_req && page0
                   && (c_addr[15:0] >= 16'hF000) && (c_addr[15:0] < 16'hF400);

    assign mem_req   = c_req && !pcm_sel;
    assign mem_we    = c_we  && !pcm_sel;
    assign mem_addr  = c_addr;
    assign mem_wdata = c_wdata;

    wire need_tick = ($signed(dbg_cycles[31:0] - jv_pcm_cycles[31:0]) > 32'sd0);

    assign cpu_stall = (overlap ? 1'b0 : (need_tick || p_busy || ga_wr)) || pace_stall;

    // ---- PCM write queue (overlap mode; synth_top_mk2's) ----
    logic [13:0] wq [0:15];
    logic [3:0]  wq_w, wq_r;
    wire wq_empty = (wq_w == wq_r);
    wire wq_full  = (wq_w + 4'd1 == wq_r);
    wire wq_push  = overlap && pcm_sel && c_we && !pcm_ack_r && !wq_full;
    wire wq_pop   = !wq_empty && !p_busy;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin wq_w <= '0; wq_r <= '0; end
        else begin
            if (wq_push) begin wq[wq_w] <= {c_addr[5:0], c_wdata}; wq_w <= wq_w + 4'd1; end
            if (wq_pop) wq_r <= wq_r + 4'd1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) pcm_ack_r <= 1'b0;
        else if (overlap && c_we)
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !wq_full;
        else
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !need_tick && !p_busy && wq_empty;
    end
    assign c_ack   = pcm_sel ? pcm_ack_r : mem_ack;
    assign c_rdata = pcm_sel ? p_rdata   : mem_rdata;

    always_comb begin
        p_cmd   = 2'd0;
        p_addr  = c_addr[5:0];
        p_wdata = c_wdata;
        if (p_busy)                        p_cmd = 2'd0;
        else if (!wq_empty) begin
            p_cmd   = 2'd1;
            p_addr  = wq[wq_r][13:8];
            p_wdata = wq[wq_r][7:0];
        end
        else if (need_tick)                p_cmd = 2'd3;
        else if (pcm_sel && !pcm_ack_r
                 && !(overlap && c_we))    p_cmd = c_we ? 2'd1 : 2'd2;
    end

    assign samp_tick = p_done && (samp_n != 2'd0);
    assign pcm_busy  = p_busy;

    // ---- the gate array's lines: PCM irq on line 5 (level changes), the
    // encoder on lines 3/4 (a detent: low, then high). The encoder waits
    // until no PCM change is pending; one write per cycle. ----
    // the encoder lands at an instruction boundary: only while the CPU waits
    // for its next step anyway (no PCM catch-up in flight)
    wire cpu_stall_for_enc;
    logic irq_prev;
    logic [1:0] enc_ph;       // 0 idle, 1 low pending, 2 high pending
    logic       enc_line4;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin irq_prev <= 1'b0; enc_ph <= 2'd0; enc_line4 <= 1'b0; end
        else begin
            if (p_irq != irq_prev) irq_prev <= p_irq;
            else if (enc_ph != 2'd0 && !cpu_stall_for_enc) enc_ph <= (enc_ph == 2'd1) ? 2'd2 : 2'd0;
            if (enc_pulse && enc_ph == 2'd0) begin enc_ph <= 2'd1; enc_line4 <= enc_dir; end
        end
    end
    assign cpu_stall_for_enc = need_tick || p_busy;
    wire enc_go = (p_irq == irq_prev) && enc_ph != 2'd0 && !cpu_stall_for_enc;
    assign ga_wr   = (p_irq != irq_prev) || enc_go;
    assign ga_line = (p_irq != irq_prev) ? 3'd5 : (enc_line4 ? 3'd4 : 3'd3);
    assign ga_st   = (p_irq != irq_prev) ? p_irq : (enc_ph == 2'd2);

endmodule

`default_nettype wire
