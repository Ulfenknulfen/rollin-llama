// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_fb01.sv: a Yamaha FB-01 running its own firmware, for rl_top_bb.
// =============================================================================
// The machine (MAME src/mame/yamaha/fb01.cpp has the map): a Z80 at 6 MHz,
// 32 KB of program ROM at 0000, 16 KB of battery RAM at 8000 (mirrored at
// C000), and on the I/O bus
//   00/01  YM2164 (OPP) at 4 MHz        IRQ
//   10/11  uPD71051 USART, 31250 baud   TxRDY and RxRDY IRQ
//   20     the 8 panel keys             none is ever pressed (FF)
//   30/31  HD44780, 2 x 8 shown as 1 x 16
// The three interrupt requests share INT; the bus reads FF during the
// acknowledge.
//
// Every original clock is an exact fraction of the 40.96 MHz system clock:
// 6 MHz = 75/512, 4 MHz = 25/256, and the chip's 62.5 kHz frames become the
// card's 48 kHz by 96/125 (rl_fb01_src.sv), so nothing drifts against the DAC.
//
// The RAM's battery is the RP2040's flash: before the start it pushes the RAM
// back that it read out the last time (ram_we, through the second port), or
// nothing, and then the RAM is zero and the firmware sets itself up as after
// a dead battery. While it runs, the same port reads it out (dump_a / dump_q,
// fb_ram_dump.sv in the card top).
//
// The USART is modelled at its registers. A byte from the card's MIDI queue
// goes to the receiver when the last one has been read, so there is no
// overrun; bytes that come while the receiver is off are lost, as on the
// original. MIDI OUT goes nowhere: the transmitter only takes its time.
//
// The LCD's busy flag always reads 0. Its writes go out on disp_* for
// rl_disp_stream; its display RAM is kept to answer reads.
//
// ready: the firmware has switched the receiver on.
// =============================================================================
`default_nettype none

module rl_fb01 #(
    parameter FIR_MEM = "fb_fir.mem"
) (
    input  wire        clk,             // 40.96 MHz
    input  wire        rst,
    input  wire        run,
    // the program ROM, before run: 16 K halfwords, low byte first
    input  wire        rom_we,
    input  wire [13:0] rom_wa,
    input  wire [15:0] rom_wd,
    // the battery RAM, before run: 8 K halfwords, low byte first
    input  wire        ram_we,
    input  wire [12:0] ram_wa,
    input  wire [15:0] ram_wd,
    // the RAM read out while it runs: dump_q is RAM[dump_a] two cycles later
    input  wire [13:0] dump_a,
    output reg  [7:0]  dump_q,
    // MIDI in
    input  wire        midi_valid,
    input  wire [7:0]  midi_byte,
    // audio, 48 kHz
    output wire        aud_tick,
    output wire signed [15:0] aud_l, aud_r,
    // display writes
    output reg         disp_v,
    output reg         disp_rs,
    output reg  [7:0]  disp_data,
    // status
    output reg         ready,
    output reg  [31:0] frames,
    output reg  [63:0] hash,
    output reg  [15:0] midi_cnt,
    output reg  [7:0]  midi_drop
);
    // ---- clocks -------------------------------------------------------------------
    reg  [8:0] ph_cpu = '0;
    reg  [7:0] ph_opp = '0;
    reg        cen_cpu = 1'b0, cen_opp = 1'b0;
    wire [9:0] nx_cpu = {1'b0, ph_cpu} + 10'd75;
    wire [8:0] nx_opp = {1'b0, ph_opp} + 9'd25;
    // the OPP's reset needs 64 of its clocks; the Z80 starts after it
    reg  [8:0] rcnt = '0;
    wire       opp_ic_n  = rcnt >= 9'd256;
    wire       cpu_rst   = !(&rcnt);
    always_ff @(posedge clk) begin
        if (rst || !run) begin
            ph_cpu <= '0; ph_opp <= '0; cen_cpu <= 1'b0; cen_opp <= 1'b0; rcnt <= '0;
        end else begin
            {cen_cpu, ph_cpu} <= nx_cpu;
            {cen_opp, ph_opp} <= nx_opp;
            if (cen_opp && cpu_rst) rcnt <= rcnt + 9'd1;
        end
    end

    // ---- Z80 and memory --------------------------------------------------------------
    wire [15:0] a;
    wire [7:0]  cpu_do;
    reg  [7:0]  cpu_di;
    wire        mreq_n, iorq_n, rd_n, wr_n, wr;
    wire        int_n;
    fb_cpu u_cpu (
        .clk(clk), .rst(cpu_rst), .cen(cen_cpu), .int_n(int_n),
        .di(cpu_di), .a(a), .dout(cpu_do),
        .mreq_n(mreq_n), .iorq_n(iorq_n), .rd_n(rd_n), .wr_n(wr_n), .wr(wr), .fetch()
    );
    (* ram_style = "block" *) reg [15:0] rom [0:16383];
    (* ram_style = "block" *) reg [7:0]  ram [0:16383];
`ifndef SYNTHESIS
    initial for (int i = 0; i < 16384; i++) ram[i] = 8'h00;   // as block RAM comes up without an INIT
`endif
    reg [15:0] rom_q;
    reg [7:0]  ram_q;
    always_ff @(posedge clk) begin
        if (rom_we) rom[rom_wa] <= rom_wd;
        rom_q <= rom[a[14:1]];
    end
    always_ff @(posedge clk) begin
        if (wr && !mreq_n && a[15]) ram[a[13:0]] <= cpu_do;
        ram_q <= ram[a[13:0]];
    end
    // port B: a pushed halfword as two bytes, else the dump's reads
    reg  [13:0] pb_a = '0;
    reg  [7:0]  pb_d = '0, pb_hi = '0;
    reg         pb_we = 1'b0, pb_hi_pend = 1'b0;
    reg  [12:0] pb_hi_wa = '0;
    always_ff @(posedge clk) begin
        pb_we <= 1'b0;
        if (ram_we) begin
            pb_a <= {ram_wa, 1'b0}; pb_d <= ram_wd[7:0]; pb_we <= 1'b1;
            pb_hi <= ram_wd[15:8]; pb_hi_wa <= ram_wa; pb_hi_pend <= 1'b1;
        end else if (pb_hi_pend) begin
            pb_a <= {pb_hi_wa, 1'b1}; pb_d <= pb_hi; pb_we <= 1'b1; pb_hi_pend <= 1'b0;
        end else
            pb_a <= dump_a;
    end
    always_ff @(posedge clk) begin
        if (pb_we) ram[pb_a] <= pb_d;
        dump_q <= ram[pb_a];
    end

    // ---- I/O -----------------------------------------------------------------------------
    wire io_wr = wr && !iorq_n;
    wire io_rd = !iorq_n && !rd_n;
    reg  io_rd_q = 1'b0;
    always_ff @(posedge clk) io_rd_q <= io_rd;
    wire io_rd_end = io_rd_q && !io_rd;      // the T state after the one that took the byte
    reg  [7:0] rd_port = '0;
    always_ff @(posedge clk) if (io_rd) rd_port <= a[7:0];
    wire [7:0] port = a[7:0];

    wire [7:0] opp_do;
    wire       opp_irq_n;
    reg  [7:0] us_data;
    wire [7:0] us_stat;
    wire [7:0] lcd_do;
    always_comb begin
        if (!iorq_n && rd_n) cpu_di = 8'hFF;                       // interrupt acknowledge
        else if (!iorq_n)
            case (port)
                8'h01:   cpu_di = opp_do;
                8'h10:   cpu_di = us_data;
                8'h11:   cpu_di = us_stat;
                8'h30:   cpu_di = {1'b0, lcd_ac};
                8'h31:   cpu_di = lcd_do;
                default: cpu_di = 8'hFF;
            endcase
        else if (a[15]) cpu_di = ram_q;
        else            cpu_di = a[0] ? rom_q[15:8] : rom_q[7:0];
    end

    // ---- the USART ---------------------------------------------------------------------------
    // Asynchronous mode is all the firmware can use for MIDI. The mode register
    // still follows the chip, sync characters included: the usual way to reset
    // it from an unknown state writes 00 00 00 40.
    localparam [1:0] UM_MODE = 2'd0, UM_SYN = 2'd1, UM_CMD = 2'd2;
    reg  [1:0] um;
    reg  [1:0] syn_left;
    reg        tx_en, rx_en;
    reg        rx_rdy;
    reg        tx_full;                    // the holding register
    reg        tx_busy;                    // the shifter
    reg [13:0] tx_cnt;                     // 10 bits at 31250 baud = 13107 clocks
    assign us_stat = {1'b1, 4'b0000, !tx_full && !tx_busy, rx_rdy, !tx_full};   // DSR on
    assign int_n = !(!opp_irq_n || (tx_en && !tx_full) || rx_rdy);

    // the card's MIDI queue: the RP2040 sends a byte every 325 us
    reg  [7:0] mq [0:63];
    reg  [6:0] mq_w, mq_r;
    wire [6:0] mq_n = mq_w - mq_r;
    always_ff @(posedge clk) if (midi_valid && !mq_n[6]) mq[mq_w[5:0]] <= midi_byte;

    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            um <= UM_MODE; syn_left <= '0; tx_en <= 1'b0; rx_en <= 1'b0; rx_rdy <= 1'b0;
            tx_full <= 1'b0; tx_busy <= 1'b0; tx_cnt <= '0; us_data <= 8'h00;
            mq_w <= '0; mq_r <= '0; ready <= 1'b0; midi_cnt <= '0; midi_drop <= '0;
        end else begin
            // receiver
            if (midi_valid) begin
                if (!mq_n[6]) mq_w <= mq_w + 7'd1;
                else if (midi_drop != 8'hFF) midi_drop <= midi_drop + 8'd1;
            end
            if (mq_n != 7'd0 && !rx_en) mq_r <= mq_r + 7'd1;
            else if (mq_n != 7'd0 && !rx_rdy) begin
                us_data <= mq[mq_r[5:0]]; mq_r <= mq_r + 7'd1; rx_rdy <= 1'b1; midi_cnt <= midi_cnt + 16'd1;
            end
            if (io_rd_end && rd_port == 8'h10) rx_rdy <= 1'b0;
            // transmitter
            if (tx_busy) begin
                tx_cnt <= tx_cnt - 14'd1;
                if (tx_cnt == 14'd0) tx_busy <= 1'b0;
            end else if (tx_full && tx_en) begin
                tx_full <= 1'b0; tx_busy <= 1'b1; tx_cnt <= 14'd13106;
            end
            if (io_wr && port == 8'h10) tx_full <= 1'b1;
            // control
            if (io_wr && port == 8'h11) case (um)
                UM_MODE:
                    if (cpu_do[1:0] != 2'b00) um <= UM_CMD;
                    else begin um <= UM_SYN; syn_left <= cpu_do[7] ? 2'd1 : 2'd2; end
                UM_SYN: begin
                    syn_left <= syn_left - 2'd1;
                    if (syn_left == 2'd1) um <= UM_CMD;
                end
                default:
                    if (cpu_do[6]) begin
                        um <= UM_MODE; tx_en <= 1'b0; rx_en <= 1'b0; rx_rdy <= 1'b0; tx_full <= 1'b0; tx_busy <= 1'b0;
                    end else begin
                        tx_en <= cpu_do[0]; rx_en <= cpu_do[2];
                        if (cpu_do[2]) ready <= 1'b1;
                        else rx_rdy <= 1'b0;
                    end
            endcase
        end
    end

    // ---- the LCD -----------------------------------------------------------------------------
    reg  [6:0] lcd_ac;
    reg        lcd_dec, lcd_cg;
    reg  [7:0] ddram [0:127];
    initial for (int i = 0; i < 128; i++) ddram[i] = 8'h20;
    assign lcd_do = ddram[lcd_ac];
    wire lcd_wr = io_wr && port[7:1] == 7'h18;
    wire lcd_rd = io_rd_end && rd_port == 8'h31;
    always_ff @(posedge clk) if (lcd_wr && port[0] && !lcd_cg) ddram[lcd_ac] <= cpu_do;
    always_ff @(posedge clk) begin
        disp_v <= lcd_wr; disp_rs <= port[0]; disp_data <= cpu_do;
        if (cpu_rst) begin
            lcd_ac <= '0; lcd_dec <= 1'b0; lcd_cg <= 1'b0; disp_v <= 1'b0;
        end else if (lcd_wr && !port[0]) begin
            if (cpu_do[7])                 begin lcd_ac <= cpu_do[6:0]; lcd_cg <= 1'b0; end
            else if (cpu_do[6])            begin lcd_ac <= {1'b0, cpu_do[5:0]}; lcd_cg <= 1'b1; end
            else if (cpu_do[7:2] == 6'd1)  lcd_dec <= !cpu_do[1];
            else if (cpu_do[7:2] == 6'd0)  begin lcd_ac <= '0; lcd_cg <= 1'b0; if (cpu_do == 8'h01) lcd_dec <= 1'b0; end
        end else if ((lcd_wr && port[0]) || lcd_rd)
            lcd_ac <= lcd_dec ? lcd_ac - 7'd1 : lcd_ac + 7'd1;
    end

    // ---- the YM2164 --------------------------------------------------------------------------
    wire opp_cs_n = iorq_n || port[7:1] != 7'd0;
    wire opp_smp_r, opp_smp_l;
    wire signed [15:0] opp_l, opp_r;
    IKAOPM #(.FULLY_SYNCHRONOUS(1), .FAST_RESET(0), .USE_BRAM(0), .OPP(1)) u_opp (
        .i_EMUCLK(clk), .i_phiM_PCEN_n(!cen_opp), .i_IC_n(opp_ic_n), .o_phi1(),
        .i_CS_n(opp_cs_n), .i_RD_n(rd_n), .i_WR_n(wr_n), .i_A0(a[0]),
        .i_D(cpu_do), .o_D(opp_do), .o_D_OE(), .o_CT2(), .o_CT1(), .o_IRQ_n(opp_irq_n),
        .o_SH1(), .o_SH2(), .o_SO(),
        .o_EMU_R_SAMPLE(opp_smp_r), .o_EMU_L_SAMPLE(opp_smp_l),
        .o_EMU_R_EX(), .o_EMU_L_EX(), .o_EMU_R(opp_r), .o_EMU_L(opp_l)
    );
    // The chip updates its right output, half a frame later its left one: a pair
    // is taken when the left strobe ends, so both are of the same frame.
    reg smp_q = 1'b0, opp_tick = 1'b0;
    always_ff @(posedge clk) begin
        smp_q <= opp_smp_l && !cpu_rst;
        opp_tick <= smp_q && !opp_smp_l;
    end

    // ---- 62.5 -> 48 kHz ------------------------------------------------------------------------
    rl_fb01_src #(.FIR_MEM(FIR_MEM)) u_src (
        .clk(clk), .rst(cpu_rst), .in_tick(opp_tick), .in_l(opp_l), .in_r(opp_r),
        .out_tick(aud_tick), .out_l(aud_l), .out_r(aud_r)
    );
    always_ff @(posedge clk) begin
        if (cpu_rst) begin
            frames <= '0; hash <= '0;
        end else if (aud_tick) begin
            frames <= frames + 32'd1;
            hash <= {hash[62:0], hash[63]} ^ {32'd0, aud_l, aud_r};
        end
    end
    wire _unused = opp_smp_r;
endmodule

`default_nettype wire
