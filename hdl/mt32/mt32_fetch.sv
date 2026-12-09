// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// mt32_fetch.sv: MT-32 PSRAM fetch service (MCLK clients ↔ sys port)
// =============================================================================
// Carries event-rate control-ROM reads
// for the firmware AND the engine's PCM prefetch traffic from the MCLK
// domain to the ram_mt32_port word port in the sys domain. Two clients,
// fixed priority pcm > fw (PCM is the only near-real-time consumer).
//
// Client protocol (MCLK, per client): assert req_valid with we/addr/wdata;
// transfer when req_ready. Reads return in order on resp_valid/resp_data
// (pop with resp_pop). One op in flight at the sys side; cmd FIFOs (depth 4)
// pipeline the CDC latency away. Throughput ≈ sys_clk / ~11 ≈ 2.6 M ops/s —
// The engine sizes the PCM worst case against this and, if needed, upgrades the
// PCM path to access_num burst reads (same client API).
//
// Integration note: instantiated at TOP level (it needs both clocks) and
// muxed onto the chipset's mt port after boot_done — that wiring lands with
// the engine; the transport is verified standalone (tb_mt32_fetch).
// =============================================================================

`default_nettype none

module mt32_fetch (
    // ---- sys domain: ram_mt32_port master ----
    input  wire         clk_sys,
    input  wire         rst_sys,
    output logic        mt_req,
    output logic        mt_we,
    output logic [23:0] mt_addr,
    output logic [15:0] mt_wdata,
    input  wire  [15:0] mt_rdata,
    input  wire         mt_ack,

    // ---- MCLK domain: client 0 = PCM prefetch (priority) ----
    input  wire         clk_mclk,
    input  wire         rst_mclk,
    input  wire         pcm_req_valid,
    output wire         pcm_req_ready,
    input  wire  [23:0] pcm_addr,
    output wire         pcm_resp_valid,
    output wire  [15:0] pcm_resp_data,
    input  wire         pcm_resp_pop,

    // ---- MCLK domain: client 1 = firmware fetch (reads + writes) ----
    input  wire         fw_req_valid,
    output wire         fw_req_ready,
    input  wire         fw_we,
    input  wire  [23:0] fw_addr,
    input  wire  [15:0] fw_wdata,
    output wire         fw_resp_valid,
    output wire  [15:0] fw_resp_data,
    input  wire         fw_resp_pop
);

    // ---- command FIFOs: {we, addr[23:0], wdata[15:0]} = 41 bits ----
    wire        pcm_cmd_full, pcm_cmd_empty, fw_cmd_full, fw_cmd_empty;
    wire [40:0] pcm_cmd, fw_cmd;
    logic       pcm_cmd_pop, fw_cmd_pop;

    assign pcm_req_ready = ~pcm_cmd_full;
    assign fw_req_ready  = ~fw_cmd_full;

    rl_afifo #(.WIDTH(41), .LOG2DEPTH(2)) u_pcm_cmd (
        .wclk(clk_mclk), .wrst(rst_mclk),
        .wpush(pcm_req_valid && ~pcm_cmd_full),
        .wdata({1'b0, pcm_addr, 16'h0}),
        .wfull(pcm_cmd_full),
        .rclk(clk_sys), .rrst(rst_sys),
        .rpop(pcm_cmd_pop), .rdata(pcm_cmd), .rempty(pcm_cmd_empty)
    );

    rl_afifo #(.WIDTH(41), .LOG2DEPTH(2)) u_fw_cmd (
        .wclk(clk_mclk), .wrst(rst_mclk),
        .wpush(fw_req_valid && ~fw_cmd_full),
        .wdata({fw_we, fw_addr, fw_wdata}),
        .wfull(fw_cmd_full),
        .rclk(clk_sys), .rrst(rst_sys),
        .rpop(fw_cmd_pop), .rdata(fw_cmd), .rempty(fw_cmd_empty)
    );

    // ---- response FIFOs (sys -> MCLK), reads only ----
    logic        pcm_rsp_push, fw_rsp_push;
    wire         pcm_rsp_full, fw_rsp_full, pcm_rsp_empty, fw_rsp_empty;

    rl_afifo #(.WIDTH(16), .LOG2DEPTH(2)) u_pcm_rsp (
        .wclk(clk_sys), .wrst(rst_sys),
        .wpush(pcm_rsp_push), .wdata(mt_rdata), .wfull(pcm_rsp_full),
        .rclk(clk_mclk), .rrst(rst_mclk),
        .rpop(pcm_resp_pop), .rdata(pcm_resp_data), .rempty(pcm_rsp_empty)
    );
    rl_afifo #(.WIDTH(16), .LOG2DEPTH(2)) u_fw_rsp (
        .wclk(clk_sys), .wrst(rst_sys),
        .wpush(fw_rsp_push), .wdata(mt_rdata), .wfull(fw_rsp_full),
        .rclk(clk_mclk), .rrst(rst_mclk),
        .rpop(fw_resp_pop), .rdata(fw_resp_data), .rempty(fw_rsp_empty)
    );

    assign pcm_resp_valid = ~pcm_rsp_empty;
    assign fw_resp_valid  = ~fw_rsp_empty;

    // ---- sys-side arbiter: one op in flight, pcm > fw -----------------------
    // Resp FIFOs can't overflow: depth 4 ≥ the single in-flight op per client
    // plus client-side draining; we still guard with the full flags.
    typedef enum logic [1:0] { A_IDLE, A_ISSUE, A_WAIT } astate_t;
    astate_t astate;
    logic    cur_is_pcm;
    logic    cur_is_read;

    always_ff @(posedge clk_sys) begin
        pcm_cmd_pop  <= 1'b0;
        fw_cmd_pop   <= 1'b0;
        pcm_rsp_push <= 1'b0;
        fw_rsp_push  <= 1'b0;
        if (rst_sys) begin
            astate  <= A_IDLE;
            mt_req  <= 1'b0;
            mt_we   <= 1'b0;
            mt_addr <= '0;
            mt_wdata<= '0;
            cur_is_pcm  <= 1'b0;
            cur_is_read <= 1'b0;
        end else begin
            case (astate)
                A_IDLE: begin
                    if (!pcm_cmd_empty && !pcm_rsp_full) begin
                        mt_we       <= 1'b0;            // PCM client only reads
                        mt_addr     <= pcm_cmd[39:16];
                        mt_wdata    <= '0;
                        cur_is_pcm  <= 1'b1;
                        cur_is_read <= 1'b1;
                        pcm_cmd_pop <= 1'b1;
                        astate      <= A_ISSUE;
                    end else if (!fw_cmd_empty && !fw_rsp_full) begin
                        mt_we       <= fw_cmd[40];
                        mt_addr     <= fw_cmd[39:16];
                        mt_wdata    <= fw_cmd[15:0];
                        cur_is_pcm  <= 1'b0;
                        cur_is_read <= ~fw_cmd[40];
                        fw_cmd_pop  <= 1'b1;
                        astate      <= A_ISSUE;
                    end
                end
                A_ISSUE: begin                          // pop settles, then req
                    mt_req <= 1'b1;
                    astate <= A_WAIT;
                end
                A_WAIT: begin
                    if (mt_ack) begin
                        mt_req <= 1'b0;
                        if (cur_is_read) begin
                            if (cur_is_pcm) pcm_rsp_push <= 1'b1;
                            else            fw_rsp_push  <= 1'b1;
                        end
                        astate <= A_IDLE;
                    end
                end
                default: astate <= A_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
