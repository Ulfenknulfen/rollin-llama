// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ns/1ps
// =============================================================================
// synth_top_mk2.sv — the Rollin' Llama SC-55mk2 synth: h8532_core (MK2) +
// sm37450_core + MK1=0 pcm_core on one bus.
//
// The mk1 synth_top pattern, extended per the oracle's MCU_Step tail:
//   cycles += 12; PCM_Update(cycles); [timers in-core]; SM_Update(cycles);
// Both catch-ups run while the CPU stalls at its step boundary (S_CHECK), so
// interrupts land at the oracle's retire boundaries. Window routing:
//   0xE000-0xE3FF -> PCM cmd port (addr & 0x3f)     [wide mk2 window]
//   0xEC00-0xEFFF -> SM mailbox   (addr & 0xff)     [SysRead/SysWrite]
// Mutual exclusion is structural in acceptance mode: window ops happen
// mid-instruction (CPU unstalled), SM bursts happen only while it stalls.
// MIDI enters the SHARED uart buffer (a fifo here — mcu.uart_buffer), which
// the SM consumes with its own pacing; the H8's uart is inert on mk2. The
// SM's GA line 5 level edge-forwards into the CPU's ga injection port
// (MCU_GA_SetGAInt semantics live in the core; level-change forwarding is
// oracle-equivalent since repeated same-level calls are idempotent).
//
// overlap=1 (real-time mode) keeps the mk1 write-queue trick for the PCM and
// lets the SM run concurrently — same-edge H8-window/step collisions are
// safe (the SM core applies H8 ops before the step body), but boundaries
// drift like mk1 overlap; acceptance gates run overlap=0.
// =============================================================================

// keep_hierarchy: full-context synthesis can miscompile logic that is clean
// when synthesised standalone (on mk1 it starves a shared DSP and kills the
// reverb, with every RTL sim passing). Without this fence the card wedges a
// CPU on an unimplemented opcode within one frame. Do not remove it without
// comparing the netlist with the RTL (sim/funcsim song-mk2 and song-mk2-rtl).
(* keep_hierarchy = "yes" *)
module synth_top_mk2 (
    input  logic        clk,
    input  logic        rst_n,

    // boot-time SM program-ROM fill (from the card's 0x710000 window)
    input  logic        rom_sm_we,
    input  logic [9:0]  rom_sm_waddr,
    input  logic [31:0] rom_sm_wdata,

    input  logic        force_valid,
    input  logic [15:0] force_pc,
    input  logic [7:0]  force_cp,

    // MIDI in (MCU_PostUART equivalent -> the SM-side uart buffer)
    input  logic        uart_wr,
    input  logic [7:0]  uart_wdata,

    input  logic        pace_stall,
    input  logic        overlap,

    // CPU external memory (ROM1/ROM2/SRAM served by the tb / fabric)
    output logic        mem_req,
    output logic        mem_we,
    output logic [23:0] mem_addr,
    output logic [7:0]  mem_wdata,
    input  logic [7:0]  mem_rdata,
    input  logic        mem_ack,

    // external wave-ROM fetch (mk2 packing {bank[2:0], addr[20:0]})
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
    output logic        wq_draining,
    output logic        dbg_retire,
    output logic        u1_rxen,      // SM firmware MIDI-ready (sm37450_core)
    output logic [15:0] dbg_pc,
    output logic [7:0]  dbg_cp,
    output logic [63:0] dbg_cycles,
    // SM cycle counter, exported for the card's MIDI feed contract: a byte
    // recorded at step s becomes visible once dbg_sm_cycles >= 60*s (the
    // render posts exactly when the SM completed its catch-up to 60*s).
    output logic [63:0] dbg_sm_cycles,
    // Saturating drop count on the live ufifo (H8 uart_wr is tied off).
    output logic [7:0]  midi_drop,
    // display writes (h8532_core disp_*), for rl_disp_stream
    output logic        disp_v,
    output logic        disp_rs,
    output logic [7:0]  disp_data
);
`default_nettype none

    // ---- CPU (MK2 memory map / devices) ----
    logic        c_req, c_we, c_ack;
    logic [23:0] c_addr;
    logic [7:0]  c_wdata /*verilator public_flat_rd*/;
    logic [7:0]  c_rdata;
    logic        irq0_wr, irq0_st;
    logic        cpu_stall;
    logic        pcm_ack_r;
    logic        ga_wr;
    logic [2:0]  ga_line;
    logic        ga_st;

    h8532_core #(.MK2(1'b1)) u_cpu (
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
        .uart_wr(1'b0), .uart_wdata(8'h0),      // mk2: the H8 uart is inert
        .midi_drop(),                          // live drops are the ufifo's
        .irq0_wr, .irq0_st,
        .ga_wr, .ga_line, .ga_st,
        .dbg_retire, .sci_re(),                // mk2 MIDI-ready is SM-side
        .dbg_pc, .dbg_cp, .dbg_cycles,
        .disp_v, .disp_rs, .disp_data
    );

    // ---- PCM (time-mux, mk2 datapath) ----
    logic [1:0]  p_cmd /*verilator public_flat_rd*/;
    logic [5:0]  p_addr /*verilator public_flat_rd*/;
    logic [7:0]  p_wdata /*verilator public_flat_rd*/;
    logic [7:0]  p_rdata;
    logic [63:0] p_cycles;
    logic        p_irq /*verilator public_flat_rd*/;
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

    // ---- SM (M37450) + the shared uart buffer ----
    wire         sm_h8_ack;
    wire         sm_h8_rd /*verilator public_flat_rd*/;
    wire         sm_h8_wr /*verilator public_flat_rd*/;
    logic [7:0]  sm_h8_addr /*verilator public_flat_rd*/;
    logic [7:0]  sm_h8_rdata /*verilator public_flat_rd*/;
    logic        sm_step, sm_retire, sm_busy;
    logic        sm_uart_avail;
    logic        sm_uart_consume /*verilator public_flat_rd*/;
    logic [7:0]  sm_uart_byte /*verilator public_flat_rd*/;
    logic        ga5;
    logic [63:0] sm_cyc /*verilator public_flat_rd*/;

    assign dbg_sm_cycles = sm_cyc;

    sm37450_core u_sm (
        .clk, .rst_n,
        .rom_sm_we, .rom_sm_waddr, .rom_sm_wdata,
        .h8_req(sm_sel), .h8_we(c_we), .h8_ack(sm_h8_ack),
        .h8_addr(sm_h8_addr), .h8_wdata(c_wdata), .h8_rdata(sm_h8_rdata),
        .uart_avail(sm_uart_avail), .uart_byte(sm_uart_byte),
        .uart_consume(sm_uart_consume),
        .u1_rxen(u1_rxen),
        .ga5,
        .step(sm_step), .busy(sm_busy), .retire(sm_retire),
        // (no fault pins on the SM module: an SM contract violation surfaces
        // as acceptance divergence, not a flag)
        .dbg_pc(), .dbg_cycles(sm_cyc)
    );

    // mcu.uart_buffer: 8192-deep byte fifo, tb/card pushes, SM pops.
    // (public: the acceptance tb pokes a step's bytes in ATOMICALLY at the
    // retire boundary — the recorded contract has them all buffered before
    // the step's SM tail; the card's real 1 Mbaud feed uses the port.)
    // BRAM + prefetched HEAD register: an async-read array would be
    // ~65K FFs + ~70K LUTs of mux fabric. The head refills in 2 cycles;
    // uart_head_rdy gates sm_step so no SM uart check can ever observe a
    // stale head — pure stall time, architecturally invisible.
    (* ram_style = "block" *) logic [7:0] ufifo [0:8191] /*verilator public_flat_rw*/;
    logic [13:0] uf_w /*verilator public_flat_rw*/;
    logic [13:0] uf_r;
    logic [7:0]  uf_q;
    logic        head_v, head_fill;
    // 14-bit pointers: a 13-bit wrap with no full test looks empty and
    // overwrites the oldest unread byte. Refuse the push (do not stall
    // uart_wr) and count the drop — same as the LA mq_drop.
    wire         uf_full = (uf_w[12:0] == uf_r[12:0]) && (uf_w[13] != uf_r[13]);
    wire         uf_push = uart_wr && !uf_full;
    // BRAM ports in clk-only processes (an async-reset write port defeats
    // BRAM inference and dissolves the array into 65K flops)
    always_ff @(posedge clk) uf_q <= ufifo[uf_r[12:0]];
    always_ff @(posedge clk) if (uf_push) ufifo[uf_w[12:0]] <= uart_wdata;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            uf_w <= '0; uf_r <= '0; head_v <= 1'b0; head_fill <= 1'b0;
            midi_drop <= '0;
        end else begin
            if (uf_push) uf_w <= uf_w + 14'd1;
            if (uart_wr && uf_full && midi_drop != 8'hFF)
                midi_drop <= midi_drop + 8'd1;
            if (sm_uart_consume) begin
                uf_r <= uf_r + 14'd1;
                head_v <= 1'b0; head_fill <= 1'b0;
            end else if (!head_v && uf_w != uf_r) begin
                if (head_fill) begin head_v <= 1'b1; head_fill <= 1'b0; end
                else head_fill <= 1'b1;          // uf_q loads this cycle
            end
        end
    end
    assign sm_uart_avail = head_v;
    assign sm_uart_byte  = uf_q;
    wire uart_head_rdy = head_v || (uf_w == uf_r);

    // ---- bus split: PCM window / SM window / external ----
    wire page0   = (c_addr[19:16] == 4'h0);
    wire pcm_sel = c_req && page0
                   && (c_addr[15:0] >= 16'hE000) && (c_addr[15:0] < 16'hE400);
    wire sm_sel  = c_req && page0
                   && (c_addr[15:0] >= 16'hEC00) && (c_addr[15:0] < 16'hF000);

    assign mem_req   = c_req && !pcm_sel && !sm_sel;
    assign mem_we    = c_we  && !pcm_sel && !sm_sel;
    assign mem_addr  = c_addr;
    assign mem_wdata = c_wdata;

    // ---- pacing: PCM first, then SM (oracle tail order; both before the
    // next instruction, which is all bit-exactness requires) ----
    // Wrap-safe 32-bit deltas (LA bus_stall model). The same-cycle +12 in
    // dbg_cycles[31:0] stays in both subtracts — registering these without
    // it reopens the IRQ/GA race (one quantum late). *5 is a 32-bit
    // shift-add; (5 * x)[31:0] == 5 * x[31:0] (mod 2^32).
    wire need_tick = ($signed(dbg_cycles[31:0] - p_cycles[31:0]) > 32'sd0);
    wire [31:0] sm_tgt = (dbg_cycles[31:0] << 2) + dbg_cycles[31:0]; // *5
    wire sm_need   = ($signed(sm_tgt - sm_cyc[31:0]) > 32'sd0);

    // The ga_wr/irq0_wr terms close a one-cycle race: when the LAST SM step
    // of a boundary burst raises ga5 (or the last PCM tick flips irq_line),
    // sm_need/need_tick drop on the same edge that starts the edge-forward
    // pulse — without these terms S_CHECK releases one cycle before ipend
    // latches, and the interrupt lands one instruction late (oracle: SM/PCM
    // tails complete, THEN MCU_Interrupt_Handle sees their interrupts).
    // sm_busy covers the multi-cycle SM instruction in flight.
    assign cpu_stall = (overlap ? 1'b0 : (need_tick || p_busy || sm_need
                                          || sm_busy || ga_wr || irq0_wr))
                       || pace_stall;

    // SM instructions issue while behind, after the PCM caught up
    // (acceptance); each takes 1-8 clocks (busy). In overlap mode a pending
    // H8 window op takes priority so it lands at an instruction boundary.
    assign sm_step = sm_need && !sm_busy && uart_head_rdy
                     && !(sm_sel && !sm_h8_ack)
                     && (overlap || (!need_tick && !p_busy));

    // ---- SM mailbox access (1-cycle ack). The side-effect pulses fire ON
    // the ack cycle — the same posedge where the CPU latches c_rdata — so a
    // read returns the PRE-side-effect value (SysRead semantics: IPCE
    // return-then-zero, access-flag clears). Firing them one cycle early
    // zeroed IPCE before the CPU sampled it (cost: the whole MIDI path went
    // dead while every probe of the combinational value looked correct).
    // Ack waits for the SM to be idle: window ops are only legal at
    // an SM instruction boundary. In acceptance mode the CPU only runs while
    // the SM is caught up (idle), so the 1-cycle ack timing is unchanged;
    // in overlap mode the ack stretches until the in-flight instruction
    // retires (the CPU handshake tolerates multi-cycle acks).
    // The ack register lives INSIDE the SM module: it owns its boundary
    // rule and answers with a one-cycle h8_ack. sm_h8_rd/wr stay as derived
    // wires because the synth tbs probe them by name.
    assign sm_h8_addr = c_addr[7:0];
    assign sm_h8_wr   = sm_sel &&  c_we && sm_h8_ack;
    assign sm_h8_rd   = sm_sel && !c_we && sm_h8_ack;

    // ---- PCM write queue (overlap mode; verbatim mk1 machinery) ----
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

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) pcm_ack_r <= 1'b0;
        else if (overlap && c_we)
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !wq_full;
        else
            pcm_ack_r <= pcm_sel && !pcm_ack_r && !need_tick && !p_busy && wq_empty;
    end
    assign c_ack   = pcm_sel ? pcm_ack_r :
                     sm_sel  ? sm_h8_ack : mem_ack;
    assign c_rdata = pcm_sel ? p_rdata   :
                     sm_sel  ? sm_h8_rdata : mem_rdata;

    // ---- PCM command mux (mk1 pattern) ----
    always_comb begin
        p_cmd   = 2'd0;
        p_addr  = c_addr[5:0];
        p_wdata = c_wdata;
        if (p_busy)                                p_cmd = 2'd0;
        else if (!wq_empty) begin
            p_cmd   = 2'd1;
            p_addr  = wq[wq_r][13:8];
            p_wdata = wq[wq_r][7:0];
        end
        else if (need_tick)                        p_cmd = 2'd3;
        else if (pcm_sel && !pcm_ack_r
                 && !(overlap && c_we))            p_cmd = c_we ? 2'd1 : 2'd2;
    end

    assign samp_tick = p_done && (samp_n != 2'd0);
    assign pcm_busy  = p_busy;

    // debug: the cycle where the CPU latches a PCM read (value = p_rdata)
    wire dbg_pcm_rd_ack /*verilator public_flat_rd*/ = pcm_sel && !c_we && pcm_ack_r;
    wire [7:0] dbg_pcm_rdata /*verilator public_flat_rd*/ = p_rdata;

    // ---- PCM irq_line -> CPU IRQ0 (edge to SetRequest pulse) ----
    logic irq_prev;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) irq_prev <= 1'b0;
        else        irq_prev <= p_irq;
    end
    assign irq0_wr = (p_irq != irq_prev);
    assign irq0_st = p_irq;

    // ---- SM ga5 level -> CPU GA line 5 (edge-forwarded; see header) ----
    logic ga5_prev;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) ga5_prev <= 1'b0;
        else        ga5_prev <= ga5;
    end
    assign ga_wr   = (ga5 != ga5_prev);
    assign ga_line = 3'd5;
    assign ga_st   = ga5;

endmodule

`default_nettype wire
