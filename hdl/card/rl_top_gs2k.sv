// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_top_gs2k.sv — Rollin' Llama card top, gs2k persona (the own-design GS
// synth on the MU2000 wave set: 128 slots, 48 kHz, gs2k_core).
// =============================================================================
// The production shell around gs2k_core: rl_clkgen (40.96 system / 24.576
// audio, single-XO), rl_bulk_rx (the sample pack push into PSRAM and the
// engine/effects register writes, on the SAME bl_hi_* port), the
// rl_psram_bridge (the pack in the two quad-SPI PSRAMs; the engine's sample
// cache on the burst port), the elastic-FIFO audio path at 48 kHz NATIVE
// (BCLK = MCLK/8 = 3.072 MHz, LRCK = MCLK/512), rl_uart telemetry. Ports/pins
// = board/rl_sc55_common.xdc. No vintage output stage and no front-panel
// stream.
//
// Memory map (bulk-link halfword addresses): gs2k_core.sv.
//
// Telemetry payload (40 bytes, low byte first on the wire; fmt 0x60):
//   [0] 0x60   [1] active slots (last pass)   [2] fx mode   [3] pass clocks / 4
//   [4] engine starvations (sat 255)   [5:8] frames LE32   [9:16] hash LE64
//   (push hash before DONE, the running audio hash after)
//   [17:18] fetch starvations LE16   [19:20] bursts LE16   [21:24] hash frames LE32
//   [25:26] engine starvations LE16 (unsaturated)   [27] peak active slots since reset   [28:29] spare
//   [30:32] dac pops LE24   [33] bulk err_cnt   [34:35] bulk wr_cnt LE16
//   [36] uart ferr   [37] bit0 boot_done, bit1 ready (= boot_done: no firmware to wait for)
//   [38:39] bulk drops LE16
// =============================================================================
`default_nettype none

module rl_top_gs2k #(
    parameter integer TELEM_PERIOD_CLKS = 4_096_000,  // 100 ms @ 40.96 (VCO/18)
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency in clk_ps cycles: 3 on the card (STA: the
                                                      // pad round trip lands the nibble 1.5 cycles after its launch edge;
                                                      // pairs with the XDC multicycle), 2 in zero-delay sims
    parameter integer PS_INIT_WAIT = 20000            // PSRAM tPU in clk_ps cycles (>= 150 us); sims shorten it
) (
    input  wire        clk24m,

    // bulk link (RP2040-mastered)
    input  wire        bl_clk,
    input  wire        bl_cs,
    input  wire [3:0]  bl_d,

    // service UART (RP2040 UART1; net names are RP2040-centric)
    input  wire        uart_rx_i,       // RP2040 TX -> our RX
    output wire        uart_tx_o,       // our TX -> RP2040 RX

    // PSRAM pair (2 x APS6404L-SQN, quad-SPI, own pins per chip; LVCMOS18 bank)
    output wire [1:0]  ps_clk,
    output wire [1:0]  ps_ce_n,
    inout  wire [3:0]  ps0_sio,
    inout  wire [3:0]  ps1_sio,

    // I2S (PCM5102A, SCK grounded — no MCLK pin)
    output wire        i2s_bck,
    output wire        i2s_lrck,
    output wire        i2s_din
);

    // =========================================================================
    // Clocks + reset (rl_clkgen: XO -> 40.96 sys, 122.88 PSRAM + capture copy, 24.576 mclk)
    // =========================================================================
    wire clk_sys, clk_ps, clk_ps_cap, clk_mclk;
    wire pll_locked, sys_rst, mclk_rst;

    // SYS_DIV 18: clk_sys 40.96 MHz; PS_DIV 6: clk_ps 122.88 MHz = 3 x clk_sys
    // from the same VCO (the bridge's clk_sys <-> clk_ps crossings are
    // synchronous). The core's pacer ratio is tuned to 40.96 (sc55mk1_core.sv).
    rl_clkgen #(.SYS_DIV(18), .PS_DIV(6), .PS_CAP_PHASE_DEG(75.0)) u_clkgen (
        .clk_24576_pin(clk24m),
        .clk_sys(clk_sys), .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .clk_mclk(clk_mclk),
        .pll_locked(pll_locked), .rst_sys(sys_rst), .rst_mclk(mclk_rst)
    );

    // =========================================================================
    // Push-boot: bulk link -> bl_hi_* (the same port as the sc55 tops)
    // =========================================================================
    wire        bl_hi_req;
    wire [23:0] bl_hi_addr;
    wire [15:0] bl_hi_wdata;
    wire        bl_hi_ack;
    wire        boot_done;

    // no persona firmware here: 'ready' (telemetry [37] bit 1) = boot_done
    wire [7:0]  blk_err_cnt;
    wire [15:0] blk_wr_cnt;
    // Bulk-push content hash. The link has no CRC and no readback, so wr_cnt
    // proving the right COUNT of halfwords arrived says nothing about the
    // bytes. Reported in the hash field while boot_done is low — the firmware
    // reads it after the last image push and BEFORE it sends DONE, so the core
    // has not started and the audio hash is still zero. After DONE the field
    // reverts to its normal meaning.
    wire [63:0] blk_push_hash;
    wire [15:0] blk_drop_cnt;      // honest 16-bit count; the production
                                   // payload carries it at [39:38]

    wire [6:0]  vol_idx_sys;       // DAC volume register (rl_bulk_rx)
    wire        vol_tgl_sys;
    wire [6:0]  ps_base_sys;       // PSRAM base register (resident map): rl_bulk_rx -> bridge
    wire [1:0]  an_mode_sys;       // vintage output stage register (design/analog-stage.md)
    wire        an_tgl_sys;
    rl_bulk_rx u_bulk (
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .clk(clk_sys), .rst(sys_rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done), .err_cnt(blk_err_cnt), .drop_cnt(blk_drop_cnt),
        .vol_idx(vol_idx_sys), .vol_tgl(vol_tgl_sys), .ps_base(ps_base_sys),
        .an_mode(an_mode_sys), .an_tgl(an_tgl_sys),
        .wr_cnt(blk_wr_cnt), .push_hash(blk_push_hash),
        .sel(),                     // piece select: gs2k has no test pieces
        .knob()                     // the MT-32 / CM-32L volume knob: not here
    );

    // =========================================================================
    // PSRAM bridge (clk_sys clients; the quad-SPI engine runs on clk_ps = 3 x clk_sys)
    // =========================================================================
    wire [24:0] br_addr;
    wire [15:0] br_wdata, br_rdata;
    wire        br_wreq;
    wire        br_wflag, br_rflag;

    wire        gsb_req, gsb_gnt, gsb_rvalid;
    wire [22:0] gsb_addr;
    wire [3:0]  gsb_blen;
    wire [31:0] gsb_word;
    wire        br_refresh_mode;
    wire [7:0]  wvb_wdog_cnt;

    rl_psram_bridge #(.RD_LAT(PS_RD_LAT), .INIT_WAIT_CLKS(PS_INIT_WAIT)) u_bridge (
        .clock(clk_sys), .reset(sys_rst),
        .address(br_addr), .base(ps_base_sys),
        .data_in(br_wdata), .data_out(br_rdata),
        .write_request(br_wreq), .read_request(1'b0),
        .enable_refresh(1'b0),
        .write_flag(br_wflag), .read_flag(br_rflag),
        .refresh_mode(br_refresh_mode), .idle(),
        .wvb_rd_req(1'b0), .wvb_rd_addr(24'd0),
        .wvb_rd_gnt(), .wvb_rd_rvalid(), .wvb_rd_rdata(),
        .wvb_rd_word(),
        .wvb_wdog_cnt(wvb_wdog_cnt),
        .gsb_rd_req(gsb_req), .gsb_rd_addr(gsb_addr), .gsb_rd_blen(gsb_blen), .gsb_rd_gnt(gsb_gnt), .gsb_rd_rvalid(gsb_rvalid), .gsb_rd_word(gsb_word),
        .mem_ready(),
        .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );


    // =========================================================================
    // The gs2k core: engine + effects + bulk dispatch (clk_sys)
    // =========================================================================
    wire [7:0]  rx_byte;
    wire        rx_valid;                  // service-UART RX: unused here (the RP2040 does MIDI)
    wire        aud_tick;
    wire signed [15:0] aud_l, aud_r;
    wire [7:0]  c_active;
    wire [15:0] c_starve, c_fstarve, c_bursts, c_pass;
    wire [31:0] c_frames, c_hframes;
    wire [63:0] c_hash;
    wire [1:0]  c_fxmode;
    wire        fifo_room, fifo_low;
    gs2k_core u_core (
        .clk(clk_sys), .rst(sys_rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr), .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done),
        .br_addr(br_addr), .br_wdata(br_wdata), .br_wreq(br_wreq), .br_wflag(br_wflag),
        .gsb_rd_req(gsb_req), .gsb_rd_addr(gsb_addr), .gsb_rd_blen(gsb_blen), .gsb_rd_gnt(gsb_gnt), .gsb_rd_rvalid(gsb_rvalid), .gsb_rd_word(gsb_word),
        .fifo_room(fifo_room), .fifo_low(fifo_low),
        .aud_tick(aud_tick), .aud_l(aud_l), .aud_r(aud_r),
        .active_cnt(c_active), .starve_cnt(c_starve), .fetch_starve_cnt(c_fstarve), .burst_cnt(c_bursts), .pass_clks(c_pass),
        .frame_cnt(c_frames), .hash(c_hash), .hash_frames(c_hframes), .fx_mode(c_fxmode)
    );

    // =========================================================================
    // Audio out, 48 kHz NATIVE: s16 frames from the effects unit -> 2048-deep
    // elastic FIFO (async) -> ONE pop per I2S frame (LRCK 48 kHz = MCLK/512,
    // crystal-locked) -> rl_dac_gain -> rl_i2s_tx (BCLK 3.072 MHz = 64 fs).
    // The core paces itself on fifo_room/fifo_low (gs2k_core).
    // =========================================================================

    (* ram_style = "block" *) reg [31:0] fifo_mem [0:2047];
    reg  [11:0] wptr = '0, rptr_sys = '0;
    wire [11:0] wptr_next = wptr + 12'd1;
    wire        fifo_full = (wptr_next[10:0] == rptr_sys[10:0]) && (wptr_next[11] != rptr_sys[11]);
    wire [11:0] in_flight = wptr - rptr_sys;
    // Always-on audio capture stream: exactly the frames written to the DAC
    // FIFO (post-sat16, pedestal removed), packetised for rl_uart. Pure
    // observer; its running hash therefore describes the DAC-facing frames,
    // not the core's authentic-frame acceptance hash.
    wire [7:0] cap_byte;
    wire       cap_valid, cap_boundary, cap_ready;
    rl_audio_stream u_cap (
        .aclk(clk_sys), .arst(sys_rst),
        .atick(aud_tick && !fifo_full),
        .al(aud_l), .ar(aud_r),
        .sclk(clk_sys), .srst(sys_rst),
        .s_byte(cap_byte), .s_valid(cap_valid), .s_ready(cap_ready),
        .s_boundary(cap_boundary), .overrun_cnt()
    );

    // gs2k has no front-panel stream: the capture packets go straight to rl_uart's aux port
    reg fifo_room_r = 1'b0, fifo_low_r = 1'b1;
    always @(posedge clk_sys) begin
        fifo_room_r <= (in_flight < 12'd1536);   // high-water = 32 ms lead target at 48 kHz
        fifo_low_r  <= (in_flight < 12'd1024);   // below this the core fills faster than real time
        if (aud_tick && !fifo_full) begin
            fifo_mem[wptr[10:0]] <= {aud_l, aud_r};
            wptr <= wptr_next;
        end
    end
    assign fifo_room = fifo_room_r; assign fifo_low = fifo_low_r;
    // gray-code pointer crossing; gray value REGISTERED in its source domain
    // before crossing (a combinational gray decode glitches at the crossing).
    reg  [11:0] wptr_gray_r = '0;
    always @(posedge clk_sys) wptr_gray_r <= wptr ^ {1'b0, wptr[11:1]};
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] wg_m1, wg_m2;                 // into mclk domain
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg  [11:0] rg_s1, rg_s2;                 // into clk_sys domain
    reg  [11:0] rptr_aud = '0;
    reg  [11:0] rptr_gray_r = '0;
    always @(posedge clk_mclk) rptr_gray_r <= rptr_aud ^ {1'b0, rptr_aud[11:1]};
    always @(posedge clk_mclk) begin wg_m1 <= wptr_gray_r; wg_m2 <= wg_m1; end
    always @(posedge clk_sys)  begin rg_s1 <= rptr_gray_r; rg_s2 <= rg_s1; end
    function automatic [11:0] g2b(input [11:0] g);
        integer i;
        begin
            g2b[11] = g[11];
            for (i = 10; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ g[i];
        end
    endfunction
    always @(posedge clk_sys) rptr_sys <= g2b(rg_s2);

    // mclk side: one pop per I2S frame (32 kHz native). On underrun y holds —
    // a bounded failure mode, not the steady state (aud_hold pacing binds).
    wire [11:0] wptr_aud = g2b(wg_m2);
    wire        fifo_empty = (wptr_aud == rptr_aud);
    reg  [31:0] fifo_q;
    always @(posedge clk_mclk) fifo_q <= fifo_mem[rptr_aud[10:0]];

    wire        frame_tick;
    reg  [15:0] y_l = '0, y_r = '0;
    reg  [23:0] pop_ctr = '0;                 // 24-bit: 16 bits can alias
    reg  [23:0] pop_gray_r = '0;
    always @(posedge clk_mclk) begin
        if (frame_tick && !fifo_empty) begin
            y_l <= fifo_q[31:16]; y_r <= fifo_q[15:0];
            rptr_aud <= rptr_aud + 12'd1;
            pop_ctr <= pop_ctr + 24'd1;
        end
        pop_gray_r <= pop_ctr ^ {1'b0, pop_ctr[23:1]};
    end
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *)
    reg [23:0] pg_s1, pg_s2;
    always @(posedge clk_sys) begin pg_s1 <= pop_gray_r; pg_s2 <= pg_s1; end
    function automatic [23:0] g2b24(input [23:0] g);
        integer i;
        begin
            g2b24[23] = g[23];
            for (i = 22; i >= 0; i = i - 1) g2b24[i] = g2b24[i+1] ^ g[i];
        end
    endfunction
    wire [23:0] pops_sys = g2b24(pg_s2);

    // DAC volume stage: s16 x Q1.15 -> full-slot 32-bit words (unity = the
    // pre-volume {s16, 16'b0} pattern, bit-exact). Volume from the bulk-link
    // register, ramped per frame. The capture stream / hashes tap upstream.
    wire signed [31:0] dac_l, dac_r;
    rl_dac_gain u_gain (
        .clk(clk_mclk), .reset(mclk_rst), .frame_tick(frame_tick),
        .sample_l(y_l), .sample_r(y_r),
        .vol_sys(vol_idx_sys), .vol_tgl_sys(vol_tgl_sys),
        .word_l(dac_l), .word_r(dac_r),
        .coef_applied(), .vol_applied()
    );

    rl_i2s_tx #(.BCLK_DIV(8), .FRAME_BCLKS(64)) u_i2s (   // 48 kHz: BCLK 3.072 MHz, LRCK = MCLK/512
        .mclk(clk_mclk), .reset(mclk_rst),
        .sample_l(dac_l), .sample_r(dac_r),
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din),
        .frame_tick(frame_tick)
    );

    // =========================================================================
    // Telemetry (rl_uart TX; layout in the header), fmt 0x60
    // =========================================================================
    wire        tx_busy;
    wire [7:0]  rx_ferr_cnt;
    // muxed AFTER its inputs are declared (a forward-referenced 64-bit wire
    // would infer a 1-bit implicit net and silently truncate the hash)
    wire [63:0] rep_hash = boot_done ? c_hash : blk_push_hash;
    reg  [7:0]  act_peak;                                // the most slots any pass has run since reset (polyphony evidence)
    always_ff @(posedge clk_sys) if (sys_rst) act_peak <= 8'd0; else if (c_active > act_peak) act_peak <= c_active;
    wire [8*40-1:0] telem_payload = {
        blk_drop_cnt[15:8], blk_drop_cnt[7:0], // [39:38] drops LE16
        {6'b0, boot_done, boot_done},          // [37] bit1 = ready (= boot_done here)
        rx_ferr_cnt,                           // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],     // [35:34] LE16
        blk_err_cnt,                           // [33]
        pops_sys[23:16], pops_sys[15:8], pops_sys[7:0],   // [32:30] LE24
        16'd0,                                 // [29:28] spare
        act_peak,                              // [27] peak active slots
        c_starve[15:8], c_starve[7:0],         // [26:25] LE16 engine starvations (unsaturated)
        c_hframes[31:24], c_hframes[23:16], c_hframes[15:8], c_hframes[7:0],   // [24:21] LE32 hash frames
        c_bursts[15:8], c_bursts[7:0],         // [20:19] LE16 bursts
        c_fstarve[15:8], c_fstarve[7:0],       // [18:17] LE16 fetch starvations
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],  // [16:9] LE64
        c_frames[31:24], c_frames[23:16], c_frames[15:8], c_frames[7:0], // [8:5] LE32 frames
        (c_starve[15:8] != 8'h00) ? 8'hFF : c_starve[7:0],              // [4] engine starvations (sat)
        c_pass[9:2],                           // [3] pass clocks / 4
        {6'b0, c_fxmode},                      // [2] fx mode
        c_active,                              // [1] active slots
        8'h60                                  // [0] fmt id
    };

    // Fast telemetry during boot: an extra
    // frame every 10 ms from reset until 1 s after DONE,
    // so the RP2040's boot waits (push hash, boot_done, ready) end within
    // 10 ms of the event instead of up to one TELEM_PERIOD; the periodic
    // frame continues underneath and is all that remains afterwards. 4 KB/s
    // on the 4.096 M link while fast.
    localparam integer TELEM_FAST_CLKS = 40960000 / 100;
    localparam integer TELEM_TAIL_CLKS = 40960000;
    reg [$clog2(TELEM_FAST_CLKS)-1:0]   telem_fast_cnt = '0;
    reg [$clog2(TELEM_TAIL_CLKS+1)-1:0] telem_tail_cnt = '0;
    reg                                 telem_fast_tick = 1'b0;
    wire telem_fast = !(boot_done && telem_tail_cnt == TELEM_TAIL_CLKS);
    always @(posedge clk_sys) begin
        telem_fast_tick <= 1'b0;
        if (sys_rst) begin
            telem_fast_cnt <= '0; telem_tail_cnt <= '0;
        end else begin
            if (boot_done && telem_tail_cnt != TELEM_TAIL_CLKS) telem_tail_cnt <= telem_tail_cnt + 1'b1;
            if (telem_fast) begin
                if (telem_fast_cnt == TELEM_FAST_CLKS - 1) begin
                    telem_fast_cnt <= '0; telem_fast_tick <= 1'b1;
                end else
                    telem_fast_cnt <= telem_fast_cnt + 1'b1;
            end else
                telem_fast_cnt <= '0;
        end
    end

    rl_uart #(
        .CLK_HZ(40_960_000), .BAUD(4_096_000),
        .TX_PAYLOAD_BYTES(40), .TX_PERIOD_CLKS(TELEM_PERIOD_CLKS)
    ) u_uart (
        .clk(clk_sys), .rst(sys_rst),
        .uart_rx(uart_rx_i), .uart_tx(uart_tx_o),
        .rx_byte(rx_byte), .rx_valid(rx_valid), .rx_ferr_cnt(rx_ferr_cnt),
        .tx_payload(telem_payload), .tx_trig(telem_fast_tick), .tx_busy(tx_busy),
        .aux_byte(cap_byte), .aux_valid(cap_valid), .aux_boundary(cap_boundary),
        .aux_ready(cap_ready)
    );

    wire _unused = pll_locked & br_refresh_mode & (|wvb_wdog_cnt) & (|br_rdata) & br_rflag & (|rx_byte) & rx_valid & (|an_mode_sys) & an_tgl_sys;

endmodule

`default_nettype wire
