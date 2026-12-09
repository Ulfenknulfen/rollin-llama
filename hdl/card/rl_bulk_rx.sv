// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_bulk_rx.sv — Rollin' Llama bulk-link receiver (RP2040 -> FPGA data push).
// =============================================================================
// The RP2040
// masters a source-synchronous quad link (BL_CLK up to 40 MHz, BL_CS active
// low, BL_D[3:0] RP2040-driven) and pushes persona data into PSRAM/BRAM via
// the cores' bl_hi_* fill port. This module deserializes the link and
// drives that port as the
// bl_hi requester (handshake: hold req with addr/data stable, the core
// pulses ack for one cycle per committed halfword, advance on ack).
//
// Physical layer
//   - bl_clk is a real clock (route via BUFG; ball C1 is MRCC). Data is
//     sampled on the RISING bl_clk edge; the RP2040 PIO program must drive
//     D[3:0] (and CS) such that they are stable across that edge (drive on
//     the falling edge / opposite side-set phase).
//   - bl_cs HIGH asynchronously resets the frame SEQUENCING (SPI-slave
//     pattern): no CS edge detection, no dummy clocks needed. The clock may
//     idle between and WITHIN frames (DMA stalls are fine); state advances
//     only on rising edges while CS is low. The master stops the clock
//     BEFORE raising CS (PIO contract).
//
// Frame format (CS low .. CS high), nibbles HIGH-first per byte:
//   byte 0        CMD
//   bytes 1..3    24-bit halfword start address, MSB first (addr[23:16] first)
//   CMD 0xA5 WRITE: payload = halfwords, LOW byte first, address auto-
//                   increments per halfword; length implicit (ends at CS rise;
//                   a dangling odd byte is dropped and counted in err_cnt)
//   CMD 0x5A DONE:  exactly the 4 header bytes (address ignored). Pushes a
//                   token THROUGH the fifo, so boot_done can never overtake
//                   in-flight writes. boot_done is sticky until reset.
//   other CMDs:     frame swallowed, counted in err_cnt.
//   Master contract: never pulse CS low/high without sending a full header
//   (frame-end accounting samples per-frame flags at the CS rise).
//
// Flow control: NONE on the wire (6 pins, by design), so the SENDER paces.
// Full-rate 40 MHz delivers a halfword per
// 100 ns while the core's bl_hi->PSRAM path drains one per ~16 clk_sys
// (~390 ns at 40.96 MHz, ~325 ns at 49.152), so sustained full-rate streaming WILL overrun: the
// RP2040 must either pace halfwords to the drain rate or send chunks of
// <= FIFO depth - 8 halfwords with drain gaps. An overrun drops the halfword
// and bumps err_cnt (gray-synced to clk_sys) — telemetry, plus a data hole
// the push protocol's verify pass would catch.
//
// Reset: clk_sys reset drives the drain FSM and the fifo read side. The
// bl_clk side relies on configuration GSR init + the CS frame reset (a
// clocked reset cannot work — bl_clk has no edges at reset time). After any
// FPGA-side reset the RP2040 restarts the whole push from scratch.
// =============================================================================
`default_nettype none

module rl_bulk_rx #(
    parameter int LOG2DEPTH = 6      // afifo depth 64: absorbs chunked pushes
) (
    // ---- bulk link pins (bl_clk domain) ------------------------------------
    input  wire         bl_clk,
    input  wire         bl_cs,          // active low; high = frame reset
    input  wire [3:0]   bl_d,

    // ---- system side (clk_sys domain) --------------------------------------
    input  wire         clk,
    input  wire         rst,

    // bl_hi fill port (to the persona core)
    output reg          bl_hi_req,
    output reg  [23:0]  bl_hi_addr,
    output reg  [15:0]  bl_hi_wdata,
    input  wire         bl_hi_ack,

    output reg          boot_done,      // sticky; ordered after all writes

    // DAC volume register: a halfword write to
    // VOL_ADDR is consumed HERE — never forwarded on bl_hi_* (the mt32 tops
    // treat all of 0x7xxxxx as the ctl-ROM window and the SC-55 cores forward
    // unknown addresses to PSRAM, so the register must be stolen before
    // either sees it). Works after DONE: this receiver has no post-boot lock.
    // vol_tgl flips on every accepted write; rl_dac_gain synchronises it.
    output reg  [6:0]   vol_idx,        // reset 127 = unity
    output reg          vol_tgl,
    // PSRAM base register (design/psram-design.md, "Resident map"): a halfword
    // write to BASE_ADDR sets the 64 K-halfword (128 KB) unit the bridge adds
    // to every PSRAM address — fill AND run-time alike, so a persona's whole
    // map moves as one block and all four stay resident in the 16 MB. Same
    // stolen-register mechanism as the volume; reset 0, so a gate that never
    // writes it sees the unshifted map. Written
    // before the data that depends on it; the fifo keeps that order.
    output reg  [6:0]   ps_base,
    // Vintage output stage register (design/analog-stage.md): a halfword write
    // to AN_ADDR — bit 0 stage on, bit 1 capture tap after the stage. Same
    // stolen-register mechanism as the volume (toggle for the CDC); reset 0
    // = stage off, tap before the stage.
    output reg  [1:0]   an_mode,
    output reg          an_tgl,
    // Piece-select register: a halfword write to SEL_ADDR sets the byte the
    // Roland cores latch once after boot_done ([2:0] piece, [3] demo, [4]
    // LIVE). It is a register, not a PSRAM halfword, because a select
    // halfword at base + offset would land in another persona's resident
    // data. Same stolen-register
    // mechanism as the volume (no CDC: every reader sits in this clock);
    // reset 0x10 = LIVE, so a boot that never writes it plays live MIDI.
    output reg  [7:0]   sel,
    // Volume-knob register (MT-32 / CM-32L): a halfword write to KNOB_ADDR
    // sets the 10-bit A/D level the control CPU reads on ACH7, its front-panel
    // VOLUME pot; the ROM turns it into the master volume (0x3FF = vol:100).
    // Reset = full scale: a mid-scale knob (vol:50) puts both LA personas
    // ~6.5 dB under the SC-55s. Live: a later write is a
    // knob turn. Unused (left open) by the other tops.
    output reg  [9:0]   knob,
    output wire [7:0]   err_cnt,        // overruns + malformed frames (mod 256)
    output wire [15:0]  drop_cnt,       // fifo-overrun drops ONLY (mod 65536).
                                        // Kept apart from err_cnt, which also
                                        // counts benign malformed frames
                                        // (config-time CS glitches)
    output wire [15:0]  wr_cnt,         // halfwords accepted into the fifo (mod 64K)

    // Running hash over every ACCEPTED halfword — the link's only content
    // check. wr_cnt proves the right NUMBER of halfwords arrived; it says
    // nothing about the bytes, and this link has no CRC, no parity and no
    // readback path. A single flipped bit in 3.7 MB of wave data would play
    // one wrong sample forever with every counter reading clean.
    // Folded as audio_hash.sv does: rotl64(h,1) ^ ((addr,data) + seq). The
    // address is in the fold so a misdirected chunk cannot alias, and the
    // sequence number so omission, duplication and reordering cannot.
    output wire [63:0]  push_hash
);

    localparam [7:0] CMD_WRITE = 8'hA5, CMD_DONE = 8'h5A;
    localparam [23:0] VOL_ADDR  = 24'hFFFF00;  // outside every persona map
    localparam [23:0] BASE_ADDR = 24'hFFFF02;  // (0xFFFF01 is a plain address: sim/bulk proves the neighbour is forwarded)
    localparam [23:0] AN_ADDR   = 24'hFFFF04;  // vintage output stage mode
    localparam [23:0] SEL_ADDR  = 24'hFFFF06;  // piece select (reset LIVE)
    localparam [23:0] KNOB_ADDR = 24'hFFFF08;  // MT-32 / CM-32L volume knob (reset full scale)

    // ------------------------------------------------------------------------
    // bl_clk domain, block 1: frame SEQUENCING — the only state that needs the
    // CS async reset (alignment). Everything else re-initializes through the
    // header flow and lives in block 2, so it can be sampled at the CS rise
    // without racing this reset.
    // ------------------------------------------------------------------------
    reg        nib_phase;     // 0 = expecting high nibble, 1 = low nibble
    reg [1:0]  hdr_cnt;       // header bytes received (0..3)
    reg        in_payload;    // header complete

    always @(posedge bl_clk or posedge bl_cs) begin
        if (bl_cs) begin
            nib_phase  <= 1'b0;
            hdr_cnt    <= 2'd0;
            in_payload <= 1'b0;
        end else begin
            nib_phase <= ~nib_phase;
            if (nib_phase) begin                       // byte completes this edge
                if (!in_payload) begin
                    if (hdr_cnt == 2'd3) in_payload <= 1'b1;
                    else                 hdr_cnt    <= hdr_cnt + 2'd1;
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // bl_clk domain, block 2: byte assembly, header capture, payload packing,
    // fifo push, counters. No CS reset (see above); gated on !bl_cs so a
    // spurious edge outside a frame does nothing.
    // ------------------------------------------------------------------------
    reg [3:0]  nib_hi;
    reg [7:0]  cmd;
    reg        frame_bad;     // unknown CMD: swallow the frame (set at byte 0)
    reg [23:0] cur_addr;
    reg        hw_phase;      // payload: 0 = expecting low byte, 1 = high byte
    reg [7:0]  hw_lo;

    reg [15:0] drop_cnt_bl;   // fifo-overrun drops (16-bit so a
                              // large loss cannot alias mod 256)
    reg [15:0] wr_cnt_bl;     // accepted halfwords
    reg [63:0] hash_bl;       // running content hash (bl_clk domain)

    wire [7:0] cur_byte = {nib_hi, bl_d};

    // Fifo push is COMBINATIONAL into the afifo write port so the entry
    // commits on the completing byte's OWN bl_clk edge — the master stops the
    // clock after the last byte, so a registered push would strand the final
    // halfword of every frame. All terms are registered state or bl_d, which
    // the source-synchronous contract holds stable across the rising edge.
    // fifo entry: {is_done, addr[23:0], data[15:0]}
    wire        wfull;
    wire byte_edge = !bl_cs && nib_phase;              // this edge completes a byte
    wire pay_hw    = byte_edge && in_payload && !frame_bad
                     && (cmd == CMD_WRITE) && hw_phase;
    wire done_tok  = byte_edge && !in_payload && (hdr_cnt == 2'd3)
                     && !frame_bad && (cmd == CMD_DONE);
    // A DONE token that meets a full fifo is dropped+counted like any overrun;
    // boot_done then never rises and the RP2040 re-sends DONE (idempotent —
    // boot_done is sticky and a duplicate token is harmless).
    wire        wpush = (pay_hw || done_tok) && !wfull;
    wire [40:0] wdata = done_tok ? {1'b1, 24'd0, 16'd0}
                                 : {1'b0, cur_addr, cur_byte, hw_lo};

    always @(posedge bl_clk) begin
        if (!bl_cs) begin
            if (!nib_phase) begin
                nib_hi <= bl_d;                        // high nibble first
            end else begin                             // full byte in cur_byte
                if (!in_payload) begin
                    case (hdr_cnt)
                        2'd0: begin
                            cmd       <= cur_byte;
                            frame_bad <= (cur_byte != CMD_WRITE && cur_byte != CMD_DONE);
                        end
                        2'd1: cur_addr[23:16] <= cur_byte;
                        2'd2: cur_addr[15:8]  <= cur_byte;
                        2'd3: begin
                            cur_addr[7:0] <= cur_byte;
                            hw_phase      <= 1'b0;
                            if (!frame_bad && cmd == CMD_DONE && wfull)
                                drop_cnt_bl <= drop_cnt_bl + 16'd1;  // dropped DONE
                        end
                    endcase
                end else if (!frame_bad && cmd == CMD_WRITE) begin
                    if (!hw_phase) begin
                        hw_lo    <= cur_byte;          // low byte first
                        hw_phase <= 1'b1;
                    end else begin
                        hw_phase <= 1'b0;
                        if (!wfull) begin
                            wr_cnt_bl <= wr_cnt_bl + 16'd1;
                            hash_bl   <= {hash_bl[62:0], hash_bl[63]}
                                       ^ ({24'd0, cur_addr, cur_byte, hw_lo}
                                          + {48'd0, wr_cnt_bl});
                        end
                        else        drop_cnt_bl <= drop_cnt_bl + 16'd1;   // overrun
                        cur_addr <= cur_addr + 24'd1;
                    end
                end
                // frame_bad: swallow bytes until CS rises
            end
        end
    end

    // Frame-end accounting, in the clk_sys domain: a 2FF-synced CS rising
    // edge samples frame_bad/hw_phase. Those are bl_clk-domain registers, but
    // the master stops the link clock BEFORE raising CS (PIO contract), so by
    // the time the synced edge fires (>= 2 clk_sys later) they are quasi-
    // static and safe to sample. (Clocking on posedge bl_cs would make bl_cs a
    // clock. This form needs no clock routing, and the counter lands in
    // clk_sys.)
    // A malformed frame ended with an unknown CMD or a dangling odd byte.
    (* ASYNC_REG = "true" *) reg cs_s1, cs_s2;
    reg       cs_s3;
    reg [7:0] ferr_cnt_sys;
    // The content hash rides the SAME synced CS rising edge, for the same
    // reason: at frame end the link clock has already stopped, so hash_bl is
    // quasi-static and a flat sample is safe. A 64-bit value cannot be
    // gray-coded like the counters, so it needs a moment of guaranteed
    // stillness rather than a coding trick — and CS framing gives one after
    // every chunk. What telemetry reports is therefore the hash as of the last
    // COMPLETED frame, which is exactly the quantity worth comparing.
    reg [63:0] hash_sys;
    always @(posedge clk) begin
        if (rst) begin
            cs_s1 <= 1'b1; cs_s2 <= 1'b1; cs_s3 <= 1'b1;
            ferr_cnt_sys <= 8'd0;
            hash_sys <= 64'd0;
        end else begin
            cs_s1 <= bl_cs; cs_s2 <= cs_s1; cs_s3 <= cs_s2;
            if (cs_s2 && !cs_s3) begin
                hash_sys <= hash_bl;
                if (frame_bad || hw_phase) ferr_cnt_sys <= ferr_cnt_sys + 8'd1;
            end
        end
    end
    assign push_hash = hash_sys;

    // ------------------------------------------------------------------------
    // CDC: 41-bit {done, addr, data} entries through the async fifo;
    // counters gray-synced into clk_sys (wdog_cnt pattern), then summed.
    // ------------------------------------------------------------------------
    wire        rempty;
    wire [40:0] rdata;
    reg         rpop;

    rl_afifo #(.WIDTH(41), .LOG2DEPTH(LOG2DEPTH)) u_fifo (
        .wclk(bl_clk), .wrst(1'b0), .wpush(wpush), .wdata(wdata), .wfull(wfull),
        .rclk(clk), .rrst(rst), .rpop(rpop), .rdata(rdata), .rempty(rempty)
    );

    wire [15:0] drop_gray = drop_cnt_bl ^ (drop_cnt_bl >> 1);
    wire [15:0] wr_gray   = wr_cnt_bl   ^ (wr_cnt_bl   >> 1);
    (* ASYNC_REG = "true" *) reg [15:0] drop_g1, drop_g2;
    (* ASYNC_REG = "true" *) reg [15:0] wr_g1, wr_g2;
    always @(posedge clk) begin
        drop_g1 <= drop_gray;  drop_g2 <= drop_g1;
        wr_g1   <= wr_gray;    wr_g2   <= wr_g1;
    end
    reg [15:0] drop_bin;
    reg [15:0] wr_bin;
    integer gi;
    always @* begin
        drop_bin[15] = drop_g2[15];
        for (gi = 14; gi >= 0; gi = gi - 1) drop_bin[gi] = drop_bin[gi+1] ^ drop_g2[gi];
        wr_bin[15] = wr_g2[15];
        for (gi = 14; gi >= 0; gi = gi - 1) wr_bin[gi] = wr_bin[gi+1] ^ wr_g2[gi];
    end
    assign err_cnt  = drop_bin[7:0] + ferr_cnt_sys;  // ferr is clk_sys-native
    assign drop_cnt = drop_bin;
    assign wr_cnt  = wr_bin;

    // ------------------------------------------------------------------------
    // clk_sys domain: drain the fifo into the bl_hi handshake. One entry in
    // flight; req held while a write is loaded, released on ack.
    // ------------------------------------------------------------------------
    localparam [1:0] D_IDLE = 2'd0, D_POP = 2'd1, D_REQ = 2'd2;
    reg [1:0] d_state;

    always @(posedge clk) begin
        if (rst) begin
            d_state     <= D_IDLE;
            rpop        <= 1'b0;
            bl_hi_req   <= 1'b0;
            bl_hi_addr  <= 24'd0;
            bl_hi_wdata <= 16'd0;
            boot_done   <= 1'b0;
            vol_idx     <= 7'd127;
            vol_tgl     <= 1'b0;
            ps_base     <= 7'd0;
            an_mode     <= 2'b00;
            an_tgl      <= 1'b0;
            sel         <= 8'h10;
            knob        <= 10'h3FF;
        end else begin
            rpop <= 1'b0;
            case (d_state)
                D_IDLE: if (!rempty) begin
                    rpop    <= 1'b1;         // rdata valid now; pop advances after
                    d_state <= D_POP;
                    if (rdata[40]) begin
                        boot_done <= 1'b1;   // DONE token: ordered after all writes
                    end else if (rdata[39:16] == VOL_ADDR) begin
                        vol_idx <= rdata[6:0];     // consumed here, no bl_hi_req
                        vol_tgl <= ~vol_tgl;
                    end else if (rdata[39:16] == BASE_ADDR) begin
                        ps_base <= rdata[6:0];     // consumed here, no bl_hi_req
                    end else if (rdata[39:16] == AN_ADDR) begin
                        an_mode <= rdata[1:0];     // consumed here, no bl_hi_req
                        an_tgl  <= ~an_tgl;
                    end else if (rdata[39:16] == SEL_ADDR) begin
                        sel     <= rdata[7:0];     // consumed here, no bl_hi_req
                    end else if (rdata[39:16] == KNOB_ADDR) begin
                        knob    <= rdata[9:0];     // consumed here, no bl_hi_req
                    end else begin
                        bl_hi_addr  <= rdata[39:16];
                        bl_hi_wdata <= rdata[15:0];
                        bl_hi_req   <= 1'b1;
                    end
                end
                D_POP: d_state <= bl_hi_req ? D_REQ : D_IDLE;   // done token: no wait
                D_REQ: if (bl_hi_ack) begin
                    bl_hi_req <= 1'b0;
                    d_state   <= D_IDLE;
                end
                default: d_state <= D_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
