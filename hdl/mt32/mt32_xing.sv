// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// mt32_xing.sv — ctrl <-> engine (MCLK) domain crossing
// =============================================================================
// The control side runs faster than the engine clock so the firmware's
// ramp-IRQ service stays well inside an engine tick. This module is the
// complete bridge:
//   - parameter writes: 25-bit async FIFO (order-preserving; the SoC stalls
//     the store on full via soc_pw_full — it can't outrun the engine anyway)
//   - W1C clears: accumulated masks serialized into the FIFO's free cycles
//     as engine reg B/C writes (the former tb-glue, productionized)
//   - IRQ/ACTIVE vectors: per-bit 2FF sync (sticky bits, latency-tolerant)
//   - tick: engine sample-COMPLETE strobe (out_valid) -> toggle -> 2FF ->
//     edge. The firmware's within-tick ordering (service ramp IRQs, then
//     the 4 kHz pitch pass) requires post-engine state at the tick boundary.
//   - fetch-service fw client: 4-phase toggle handshake (single outstanding
//     transaction by construction — FETCH_DATA stalls the CPU)
// Both clocks come from the same MMCM (integer-related, phase-locked), but
// everything here is built async-safe, so the relationship is not load-bearing.
// =============================================================================

`default_nettype none

module mt32_xing #(
    // Parameter-write FIFO depth, log2.  A producer that stalls its store
    // on soc_pw_full only buys burst tolerance from depth.  The card tops
    // raise it — the
    // producer is the window-side job sequencer, which can emit a write every
    // clk_ctrl cycle while the engine drains one per clk_root cycle (half the
    // rate), so a multi-step job burst needs somewhere to sit.
    parameter int PW_LOG2DEPTH = 4
) (
    // ---- SoC domain ----------------------------------------------------------
    input  wire         clk_soc,
    input  wire         rst_soc,

    input  wire         soc_pw_valid,
    input  wire  [4:0]  soc_pw_slot,
    input  wire  [3:0]  soc_pw_reg,
    input  wire  [15:0] soc_pw_data,
    output wire         soc_pw_full,

    input  wire  [31:0] soc_clr_amp,        // 1-cycle W1C masks from the SoC
    input  wire  [31:0] soc_clr_cut,

    output logic [31:0] soc_amp_irq,        // 2FF-synced engine vectors
    output logic [31:0] soc_cut_irq,
    output logic [31:0] soc_active,
    output logic        soc_tick,           // 1-cycle strobe per engine sample

    input  wire         soc_fw_req_valid,   // SoC's fetch client (soc domain)
    output logic        soc_fw_req_ready,
    input  wire         soc_fw_we,
    input  wire  [23:0] soc_fw_addr,
    input  wire  [15:0] soc_fw_wdata,
    output logic        soc_fw_resp_valid,
    output logic [15:0] soc_fw_resp_data,
    input  wire         soc_fw_resp_pop,

    // ---- engine domain (MCLK) --------------------------------------------------
    input  wire         clk_mclk,
    input  wire         rst_mclk,

    output logic        eng_pw_valid,
    output logic [4:0]  eng_pw_slot,
    output logic [3:0]  eng_pw_reg,
    output logic [15:0] eng_pw_data,
    input  wire         eng_pw_hold,        // another master owns the engine
                                            // port this cycle (debug pokes)

    input  wire  [31:0] eng_amp_irq,
    input  wire  [31:0] eng_cut_irq,
    input  wire  [31:0] eng_active,
    input  wire         eng_tick,           // engine out_valid (sample done)

    output logic        mclk_fw_req_valid,  // to mt32_fetch (mclk side)
    input  wire         mclk_fw_req_ready,
    output logic        mclk_fw_we,
    output logic [23:0] mclk_fw_addr,
    output logic [15:0] mclk_fw_wdata,
    input  wire         mclk_fw_resp_valid,
    input  wire  [15:0] mclk_fw_resp_data,
    output logic        mclk_fw_resp_pop
);

    // ---- parameter-write FIFO + W1C serializer (soc -> mclk) -------------------
    function automatic [4:0] f_first(input [31:0] v);
        f_first = 5'd0;
        for (int i = 31; i >= 0; i--) if (v[i]) f_first = 5'(i);
    endfunction

    logic [31:0] pend_amp, pend_cut;
    wire  [4:0]  amp_slot = f_first(pend_amp);
    wire  [4:0]  cut_slot = f_first(pend_cut);

    wire        pw_wfull;
    wire        can_clr  = !soc_pw_valid && !pw_wfull;
    wire        push_amp = can_clr && (pend_amp != 0);
    wire        push_cut = can_clr && (pend_amp == 0) && (pend_cut != 0);

    always_ff @(posedge clk_soc) begin
        if (rst_soc) begin
            pend_amp <= '0;
            pend_cut <= '0;
        end else begin
            pend_amp <= (pend_amp | soc_clr_amp) & ~(push_amp ? (32'd1 << amp_slot) : 32'd0);
            pend_cut <= (pend_cut | soc_clr_cut) & ~(push_cut ? (32'd1 << cut_slot) : 32'd0);
        end
    end

    wire        pw_push  = (soc_pw_valid && !pw_wfull) || push_amp || push_cut;
    wire [24:0] pw_wdata = soc_pw_valid ? {soc_pw_slot, soc_pw_reg, soc_pw_data}
                         : push_amp     ? {amp_slot, 4'hB, 16'h0001}
                                        : {cut_slot, 4'hC, 16'h0001};
    assign soc_pw_full = pw_wfull;

    wire        pw_rempty;
    wire [24:0] pw_rdata;

    rl_afifo #(.WIDTH(25), .LOG2DEPTH(PW_LOG2DEPTH)) u_pwfifo (
        .wclk(clk_soc),  .wrst(rst_soc),
        .wpush(pw_push), .wdata(pw_wdata), .wfull(pw_wfull),
        .rclk(clk_mclk), .rrst(rst_mclk),
        .rpop(!pw_rempty && !eng_pw_hold), .rdata(pw_rdata), .rempty(pw_rempty)
    );

    always_ff @(posedge clk_mclk) begin
        if (rst_mclk) begin
            eng_pw_valid <= 1'b0;
        end else begin
            eng_pw_valid <= !pw_rempty && !eng_pw_hold;
            {eng_pw_slot, eng_pw_reg, eng_pw_data} <= pw_rdata;
        end
    end

    // ---- status vectors (mclk -> soc, per-bit 2FF; bits are sticky) ------------
    logic [31:0] amp_m1, cut_m1, act_m1;
    always_ff @(posedge clk_soc) begin
        {soc_amp_irq, amp_m1} <= {amp_m1, eng_amp_irq};
        {soc_cut_irq, cut_m1} <= {cut_m1, eng_cut_irq};
        {soc_active,  act_m1} <= {act_m1, eng_active};
    end

    // ---- tick (sample-complete strobe, mclk -> soc) -----------------------------
    logic tick_tgl_m;
    always_ff @(posedge clk_mclk)
        if (rst_mclk) tick_tgl_m <= 1'b0;
        else if (eng_tick) tick_tgl_m <= ~tick_tgl_m;

    logic tick_s1, tick_s2, tick_s3;
    always_ff @(posedge clk_soc) begin
        {tick_s2, tick_s1} <= {tick_s1, tick_tgl_m};
        tick_s3  <= tick_s2;
        soc_tick <= tick_s2 ^ tick_s3;
    end

    // ---- fetch client (4-phase toggle handshake, single outstanding) -----------
    logic        req_tgl_s, rsp_seen_s;
    logic [40:0] req_pl;                       // {we, addr[23:0], wdata[15:0]}
    logic        req_is_write;                 // current outstanding request is a write
    logic        rsp_s1, rsp_s2, rsp_s3;
    logic        rsp_tgl_m;
    logic [15:0] rsp_data_m;

    always_ff @(posedge clk_soc) begin
        soc_fw_req_ready <= 1'b0;
        {rsp_s2, rsp_s1} <= {rsp_s1, rsp_tgl_m};
        rsp_s3 <= rsp_s2;
        if (rst_soc) begin
            req_tgl_s <= 1'b0;
            rsp_seen_s <= 1'b0;
            soc_fw_resp_valid <= 1'b0;
            req_is_write <= 1'b0;
        end else begin
            if (soc_fw_req_valid && !soc_fw_req_ready && (req_tgl_s == rsp_s2)
                && !soc_fw_resp_valid) begin
                // idle (toggles equal, no response pending): accept
                req_pl    <= {soc_fw_we, soc_fw_addr, soc_fw_wdata};
                req_is_write <= soc_fw_we;
                req_tgl_s <= ~req_tgl_s;
                soc_fw_req_ready <= 1'b1;
            end
            if ((rsp_s2 ^ rsp_s3) && (rsp_s2 == req_tgl_s)) begin
                // toggle caught up: reads latch a response; writes complete
                // silently (no soc_fw_resp_valid, so the next request can go).
                if (!req_is_write) begin
                    soc_fw_resp_valid <= 1'b1;
                    soc_fw_resp_data  <= rsp_data_m;   // quasi-static since toggle
                end
            end
            if (soc_fw_resp_valid && soc_fw_resp_pop)
                soc_fw_resp_valid <= 1'b0;
        end
    end

    logic req_m1, req_m2, req_m3;
    typedef enum logic [1:0] { FX_IDLE, FX_REQ, FX_RESP } fx_e;
    fx_e fx;

    always_ff @(posedge clk_mclk) begin
        {req_m2, req_m1} <= {req_m1, req_tgl_s};
        req_m3 <= req_m2;
        mclk_fw_resp_pop <= 1'b0;
        if (rst_mclk) begin
            fx <= FX_IDLE;
            mclk_fw_req_valid <= 1'b0;
            rsp_tgl_m <= 1'b0;
        end else begin
            case (fx)
                FX_IDLE: if (req_m2 ^ req_m3) begin   // new request toggle
                    {mclk_fw_we, mclk_fw_addr, mclk_fw_wdata} <= req_pl;
                    mclk_fw_req_valid <= 1'b1;
                    fx <= FX_REQ;
                end
                FX_REQ: if (mclk_fw_req_ready) begin
                    mclk_fw_req_valid <= 1'b0;
                    if (req_pl[40]) begin            // WRITE: no response — complete now
                        rsp_tgl_m <= ~rsp_tgl_m;
                        fx <= FX_IDLE;
                    end else fx <= FX_RESP;
                end
                FX_RESP: if (mclk_fw_resp_valid) begin
                    rsp_data_m <= mclk_fw_resp_data;
                    mclk_fw_resp_pop <= 1'b1;
                    rsp_tgl_m <= ~rsp_tgl_m;
                    fx <= FX_IDLE;
                end
                default: fx <= FX_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
