// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// synth_top_mk1.sv — the Rollin' Llama SC-55 mk1 synth: h8532_core + MK1 pcm_core
// on one bus. This is the card's internal architecture: the CPU's external
// PCM window (page 0, 0xE000-0xE03F) routes to the PCM's command port with
// an ack handshake; PCM update pacing derives from the CPU's own 12-cycle
// quantum counter (mirroring MCU_StepTail's PCM_Update(cycles)); irq_line
// edge-detects into the CPU's IRQ0. MIDI bytes enter the CPU's UART port;
// raw audio frames leave the PCM's sample port. The 3 MB wave ROM is
// external behind the wv_* fetch handshake. No replay anywhere — the
// closed loop IS the synth.
//
// Update-pacing equivalence with the multi-cycle (time-mux) PCM: a tick now
// takes ~600 cycles, so the oracle's atomic step-tail catch-up is reproduced
// by STALLING the CPU at its step boundary (S_CHECK) while pcm_cycles <
// dbg_cycles or the engine is busy. Interrupts raised during catch-up are
// therefore taken at the same retire boundary as the oracle's, and every
// CPU access to the PCM window observes a fully caught-up engine (accesses
// are only accepted, and acked, when the engine is idle and caught up).

module synth_top_mk1
(
    input  logic        clk,
    input  logic        rst_n,

    // CPU boot forcing (reset vector computed by the tb from rom1)
    input  logic        force_valid,
    input  logic [15:0] force_pc,
    input  logic [7:0]  force_cp,

    // MIDI in (MCU_PostUART equivalent)
    input  logic        uart_wr,
    input  logic [7:0]  uart_wdata,

    // real-time pacing (demo): hold the CPU at its step boundary; 0 = free-run
    input  logic        pace_stall,
    // 1 = run CPU and PCM concurrently (real-silicon asynchrony; NOT oracle
    // bit-exact — IRQ boundaries drift). 0 = serial atomic catch-up (acceptance).
    input  logic        overlap,

    // CPU external memory (ROM1/ROM2/SRAM served by the tb / fabric)
    output logic        mem_req,
    output logic        mem_we,
    output logic [23:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic [7:0]  mem_rdata,
    input  logic        mem_ack,

    // external wave-ROM fetch (24-bit linear; mk1 packing keeps
    // bit 23 constant 0 — see pcm_core wave_lin)
    output logic        wv_req,
    output logic [23:0] wv_a,
    output logic [4:0]  wv_slot,
    input  logic [7:0]  wv_data,
    input  logic        wv_ack,

    // raw audio out (one pulse per completed PCM tick that emitted frames)
    output logic        samp_tick,
    output logic [1:0]  samp_n,
    output logic signed [31:0] samp_l0, samp_r0, samp_l1, samp_r1,

    // progress/debug
    output logic        pcm_busy,
    output logic [1:0]  pcm_section,
    output logic        wq_draining,
    output logic        dbg_retire,
    output logic        sci_re,       // firmware MIDI-ready (h8532_core)
    output logic [15:0] dbg_pc,
    output logic [7:0]  dbg_cp,
    output logic [63:0] dbg_cycles,
    // display writes (h8532_core disp_*), for rl_disp_stream
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    // ---- CPU ----
    logic        c_req, c_we, c_ack;
    logic [23:0] c_addr;
    logic [7:0]  c_wdata, c_rdata;
    logic        irq0_wr, irq0_st;
    logic        cpu_stall;
    logic        pcm_ack_r;

    h8532_core u_cpu (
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
        .midi_drop(),
        .irq0_wr, .irq0_st,
        .dbg_retire, .sci_re,
        .dbg_pc, .dbg_cp, .dbg_cycles,
        .disp_v, .disp_rs, .disp_data
    );

    // ---- PCM (time-mux) ----
    logic [1:0]  p_cmd;
    logic [5:0]  p_addr;
    logic [7:0]  p_wdata, p_rdata;
    logic [63:0] p_cycles;
    logic        p_irq, p_done, p_busy;

    pcm_core #(.MK1(1'b1)) u_pcm (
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

    // ---- bus split: PCM window vs external ----
    wire pcm_sel = c_req && (c_addr[19:16] == 4'h0)
                   && (c_addr[15:0] >= 16'hE000) && (c_addr[15:0] < 16'hE040);

    assign mem_req   = c_req && !pcm_sel;
    assign mem_we    = c_we  && !pcm_sel;
    assign mem_addr  = c_addr;
    assign mem_wdata = c_wdata;

    // ---- update pacing: catch up whenever the CPU's quantum is ahead ----
    // Wrap-safe 32-bit delta (LA bus_stall model). dbg_cycles[31:0] already
    // includes the same-cycle +12; do not register this compare.
    wire need_tick = ($signed(dbg_cycles[31:0] - p_cycles[31:0]) > 32'sd0);

    // the CPU holds at its step boundary while the PCM catches up or runs a
    // peek, so IRQs land at the oracle's retire boundary (see header)
    assign cpu_stall = (overlap ? 1'b0 : (need_tick || p_busy)) || pace_stall;

    // Demo-mode (overlap) PCM WRITE QUEUE: dense passages have the firmware
    // hammering voice registers; ack-withholding those writes during ticks
    // re-serializes the CPU on the PCM (profiled: the dominant dense-section
    // cost). Writes are accepted into a 16-deep FIFO immediately and applied
    // between ticks — the oracle's own ordering — so the CPU never waits.
    // Reads (rare) still require idle+caught-up+drained. Acceptance mode
    // (overlap=0) bypasses the queue entirely and stays bit-exact.
    logic [13:0] wq [0:15];
    logic [3:0]  wq_w, wq_r;
    wire wq_empty = (wq_w == wq_r);
    wire wq_full  = (wq_w + 4'd1 == wq_r);
    wire wq_push  = overlap && pcm_sel && c_we && !pcm_ack_r && !wq_full;
    wire wq_pop   = !wq_empty && !p_busy;
    assign wq_draining = !wq_empty;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin wq_w <= '0; wq_r <= '0; end
        else begin
            if (wq_push) begin wq[wq_w] <= {c_addr[5:0], c_wdata}; wq_w <= wq_w + 4'd1; end
            if (wq_pop) wq_r <= wq_r + 4'd1;
        end
    end

    // PCM access ack: overlap writes ack on queue-accept; everything else
    // (reads, and all acceptance-mode access) only when idle+caught-up+drained
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) pcm_ack_r <= 1'b0;
        else if (overlap && c_we)
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !wq_full;
        else
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !need_tick && !p_busy && wq_empty;
    end
    assign c_ack   = pcm_sel ? pcm_ack_r : mem_ack;
    assign c_rdata = pcm_sel ? p_rdata   : mem_rdata;

    // ---- PCM command mux: catch-up ticks first, then CPU access ----
    always_comb begin
        p_cmd   = 2'd0;
        p_addr  = c_addr[5:0];
        p_wdata = c_wdata;
        if (p_busy)                                p_cmd = 2'd0;
        else if (!wq_empty) begin                  // drain queued writes first
            p_cmd   = 2'd1;
            p_addr  = wq[wq_r][13:8];
            p_wdata = wq[wq_r][7:0];
        end
        else if (need_tick)                        p_cmd = 2'd3;
        else if (pcm_sel && !pcm_ack_r
                 && !(overlap && c_we))            p_cmd = c_we ? 2'd1 : 2'd2;
    end

    // sample strobe: frames are valid when the multi-cycle tick completes
    assign samp_tick = p_done && (samp_n != 2'd0);
    assign pcm_busy  = p_busy;

    // ---- irq_line -> CPU IRQ0 (edge to SetRequest pulse) ----
    logic irq_prev;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) irq_prev <= 1'b0;
        else        irq_prev <= p_irq;
    end
    assign irq0_wr = (p_irq != irq_prev);
    assign irq0_st = p_irq;

endmodule

`default_nettype wire
