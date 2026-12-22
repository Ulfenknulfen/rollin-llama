// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mu50_core.sv: the MU50 without its memories: H8/3003 (h8h_core +
// h83003_io), the board's port wiring and LCD (mu50_board), the SWP00 (swp00),
// 64 KB RAM and the on-chip 512 bytes, and the clock that joins CPU and sound.
//
// Time: the CPU counts its states (vcyc, MAME's total_cycles). The SWP00 is
// told a sample boundary has passed (tick) when the CPU's time crosses it:
// MAME's stream holds n(c) = floor(c * 1e11 / P) + 1 samples at cycle c, with
// P = 22675736961451 attoseconds per sample (attotime for 44.1 kHz), checked
// against every SWP00 write of a MAME run (ref/mu50: RL_SWPCYC). Before an
// SWP00 access the tick count is brought up to the access's cycle.
//
// Memory map (MAME ymmu50.cpp): ROM 0x000000-0x07ffff (512 KB, outside:
// rom_*), RAM 0x200000-0x20ffff, SWP00 0x400000-0x4007ff (byte registers;
// a word access is two, even byte first), on-chip RAM 0xfffd10-0xffff0f,
// registers 0xffff1c-0xffffff. Everything else reads 0xffff (unmapped).
//
// `hold` keeps the CPU from starting an access (pacing to the audio clock;
// reset with the RAM loaded through host_*).
// =============================================================================
module mu50_core #(parameter UCODE = "meg_ucode.hex") (
    input  wire        clk, rst,
    input  wire        hold,
    // ROM, 16-bit words, big-endian as the CPU sees them (byte a in [15:8])
    output reg         rom_req,
    output reg  [18:1] rom_addr,
    input  wire        rom_ack,
    input  wire [15:0] rom_data,
    // RAM from the host: written while rst is held, read at any time (battery backup)
    input  wire        host_we,
    input  wire [15:1] host_addr,
    input  wire [15:0] host_wdata,
    output reg  [15:0] host_rdata,
    // the SWP00's memories
    output wire        b_req,
    output wire [23:0] b_addr,
    input  wire        b_gnt,
    input  wire        b_valid,
    input  wire [31:0] b_word,
    output wire        m_valid,
    input  wire        m_ready,
    output wire        m_we,
    output wire [1:0]  m_buf,
    output wire [16:0] m_addr,
    output wire [31:0] m_wdata,
    input  wire        r_valid,
    output wire        r_ready,
    input  wire [31:0] r_data,
    // audio
    output wire        o_v,
    output wire signed [17:0] o_l, o_r,
    output wire [15:0] tick_cnt, meg_cnt,
    // serial receive line writes (MIDI in on SCI1) at time bnd_t, taken before the next access after it
    input  wire        bnd_v,
    input  wire [63:0] bnd_t,
    input  wire        bnd_u, bnd_s,
    output reg         bnd_take,
    output wire [1:0]  sci_tx,
    output wire [1:0]  sci_re,
    output wire        lcd_wv, lcd_rs,
    output wire [7:0]  lcd_d,
    // panel
    input  wire [7:0]  key_o0, key_o1, key_o2,
    input  wire [7:0]  disp_addr,
    output wire [7:0]  disp_data,
    output wire [6:0]  disp_shift,
    output wire        disp_on,
    output wire [4:0]  leds,
    output wire [2:0]  contrast,
    // time and checks
    output wire [63:0] vcyc,
    output wire        illegal,
    output wire        tr_v,
    output wire [23:0] tr_pc,
    output wire [63:0] tr_cyc,
    output wire [255:0] tr_regs,
    output wire        io_rd_v,
    output wire [7:0]  io_rd_addr,
    output wire [15:0] io_rd_data,
    output wire [15:0] meg_frame_clks,
    output wire [31:0] wc_hits, wc_misses
);
    // ---------------------------------------------------------------- CPU and peripherals
    wire b_req_c; wire [1:0] b_kind; wire [23:0] b_addr_c; wire [15:0] b_wdata; reg [15:0] b_rdata; reg b_ack;
    wire [7:0] irq_vec, ack_vec, ccr, syscr; wire filt_upd, irq_ack;
    h8h_core u_cpu (.clk, .rst, .b_req(b_req_c), .b_kind, .b_addr_o(b_addr_c), .b_wdata_o(b_wdata), .b_ack, .b_rdata, .vcyc,
        .irq_vector(irq_vec), .irq_ack, .irq_ack_vec(ack_vec), .filt_upd, .ccr, .syscr, .illegal, .tr_v, .tr_pc, .tr_cyc, .tr_regs);
    wire ev_due;
    reg io_req, sync_req, bnd_req; wire io_ack, io_mine, sync_ack, bnd_ack; wire [15:0] io_rdata;
    wire pw_v, pr_v; wire [3:0] pw_port, pr_port; wire [7:0] pw_data, pr_data; wire [79:0] adc_in;
    h83003_io u_io (.clk, .rst, .io_req, .io_we(b_kind[1]), .io_sz16(!b_kind[0]), .io_addr(b_addr_c[7:0]), .io_wdata(b_wdata),
        .io_ack, .io_rdata, .io_mine, .now(vcyc), .sync_req, .sync_ack, .irq_vector(irq_vec), .cpu_irq_ack(irq_ack), .cpu_irq_vec(ack_vec),
        .cpu_filt_upd(filt_upd), .cpu_ccr(ccr), .syscr, .inj_v(1'b0), .inj_vec(8'd0), .inj_set(1'b0),
        .pw_v, .pw_port, .pw_data, .pr_v, .pr_port, .pr_data, .adc_in,
        .bnd_req, .bnd_ack, .bnd_t, .bnd_rx(1'b1), .bnd_u, .bnd_s, .sci_tx, .sci_re, .ev_due);
    mu50_board u_board (.clk, .rst, .now(vcyc), .pw_v, .pw_port, .pw_data, .pr_v, .pr_port, .pr_data, .adc_in,
        .key_o0, .key_o1, .key_o2, .disp_addr, .disp_data, .disp_shift, .disp_on, .leds, .contrast, .lcd_wv, .lcd_rs, .lcd_d);

    // ---------------------------------------------------------------- sample ticks from the CPU's time
    localparam [63:0] P_AS = 64'd22675736961451, C_AS = 64'd100000000000;
    reg [63:0] t_c, t_r; reg tick, tick0;
    wire t_caught = (t_c == vcyc);
    always @(posedge clk) begin
        tick <= 1'b0;
        if (rst) begin t_c <= 64'd0; t_r <= 64'd0; tick0 <= 1'b1; end
        else if (tick0) begin tick0 <= 1'b0; tick <= 1'b1; end          // n(0) = 1
        else if (t_c != vcyc) begin
            t_c <= t_c + 64'd1;
            if (t_r + C_AS >= P_AS) begin t_r <= t_r + C_AS - P_AS; tick <= 1'b1; end
            else t_r <= t_r + C_AS;
        end
    end

    // ---------------------------------------------------------------- SWP00
    reg s_req, s_we; reg [10:0] s_addr; reg [7:0] s_wdata; wire [7:0] s_rdata; wire s_ack;
    wire [15:0] awm_cnt;
    swp00 #(.UCODE(UCODE)) u_swp (.clk, .rst, .cpu_req(s_req), .cpu_we(s_we), .cpu_addr(s_addr), .cpu_wdata(s_wdata),
        .cpu_rdata(s_rdata), .cpu_ack(s_ack), .tick, .tick_cnt, .awm_cnt, .meg_cnt, .o_v, .o_l, .o_r,
        .b_req, .b_addr, .b_gnt, .b_valid, .b_word, .m_valid, .m_ready, .m_we, .m_buf, .m_addr, .m_wdata,
        .r_valid, .r_ready, .r_data, .meg_frame_clks, .wc_hits, .wc_misses);

    // ---------------------------------------------------------------- RAMs
    reg [7:0] iram_h [0:255], iram_l [0:255];           // 0xfffd10-0xffff0f


    // ---------------------------------------------------------------- bus
    wire [23:0] a = b_addr_c;
    wire is_io   = a >= 24'hffff1c;
    wire is_iram = a >= 24'hfffd10 && a < 24'hffff10;
    wire is_rom  = a < 24'h080000;
    wire is_ram  = a >= 24'h200000 && a < 24'h210000;
    wire is_swp  = a >= 24'h400000 && a < 24'h400800;
    wire [7:0] ia = 8'((a - 24'hfffd10) >> 1);
    localparam [3:0] G_IDLE = 0, G_IO = 1, G_SYNC = 2, G_ACK = 3, G_BND = 4, G_ROM = 5, G_SWP = 6, G_SWP2 = 7, G_MEM = 8, G_BCHK = 9;
    reg [3:0] g;
    // 64 KB at 0x200000 in block RAM, high (even) and low (odd) bytes; port A follows the bus address
    wire [7:0] ram_qh, ram_ql, hq_h, hq_l;
    wire ram_wh = (g == G_MEM) && is_ram && (b_kind == 2'd2 || (b_kind == 2'd3 && !a[0]));
    wire ram_wl = (g == G_MEM) && is_ram && (b_kind == 2'd2 || (b_kind == 2'd3 &&  a[0]));
    mu50_ram_lane u_ram_h (.clk, .a_we(ram_wh), .a_addr(a[15:1]), .a_d(b_kind == 2'd2 ? b_wdata[15:8] : b_wdata[7:0]), .a_q(ram_qh),
                           .b_we(host_we && rst), .b_addr(host_addr), .b_d(host_wdata[15:8]), .b_q(hq_h));
    mu50_ram_lane u_ram_l (.clk, .a_we(ram_wl), .a_addr(a[15:1]), .a_d(b_wdata[7:0]), .a_q(ram_ql),
                           .b_we(host_we && rst), .b_addr(host_addr), .b_d(host_wdata[7:0]), .b_q(hq_l));
    always @(*) host_rdata = {hq_h, hq_l};
    reg rd_v; reg [7:0] rd_a; reg [15:0] rd_d; reg s_second;
    assign io_rd_v = rd_v; assign io_rd_addr = rd_a; assign io_rd_data = rd_d;
    always @(posedge clk) begin
        b_ack <= 1'b0; rd_v <= 1'b0; bnd_take <= 1'b0;
        if (rst) begin
            g <= G_IDLE; io_req <= 0; sync_req <= 0; bnd_req <= 0; rom_req <= 0; s_req <= 0;
        end
        else case (g)
        G_IDLE: if (b_req_c && !b_ack && !bnd_take && !hold) begin
            if (is_io) begin io_req <= 1'b1; g <= G_IO; end
            else if (is_rom) begin
                if (b_kind[1]) begin g <= G_BCHK; end            // writes to ROM go nowhere
                else begin rom_req <= 1'b1; rom_addr <= a[18:1]; g <= G_ROM; end
            end else if (is_swp) begin
                if (t_caught) begin
                    s_req <= 1'b1; s_we <= b_kind[1]; s_second <= 1'b0;
                    s_addr <= (b_kind[0] ? a[10:0] : {a[10:1], 1'b0});
                    s_wdata <= (b_kind == 2'd2) ? b_wdata[15:8] : b_wdata[7:0];
                    g <= G_SWP;
                end
            end else g <= G_MEM;
        end
        G_MEM: begin
            // RAM, on-chip RAM, unmapped: one clock
            if (is_ram) begin
                // the address has been on port A since G_IDLE: q is its word; writes go with ram_wh / ram_wl
                if (b_kind == 2'd0) b_rdata <= {ram_qh, ram_ql};
                else if (b_kind == 2'd1) b_rdata <= {2{a[0] ? ram_ql : ram_qh}};
            end else if (is_iram) begin
                case (b_kind)
                2'd0: b_rdata <= {iram_h[ia], iram_l[ia]};
                2'd1: b_rdata <= {2{a[0] ? iram_l[ia] : iram_h[ia]}};
                2'd2: begin iram_h[ia] <= b_wdata[15:8]; iram_l[ia] <= b_wdata[7:0]; end
                default: if (a[0]) iram_l[ia] <= b_wdata[7:0]; else iram_h[ia] <= b_wdata[7:0];
                endcase
            end else b_rdata <= 16'hffff;
            g <= G_BCHK;
        end
        G_ROM: if (rom_ack) begin
            rom_req <= 1'b0;
            b_rdata <= b_kind[0] ? {2{a[0] ? rom_data[7:0] : rom_data[15:8]}} : rom_data;
            g <= G_BCHK;
        end
        G_SWP: if (s_ack) begin
            s_req <= 1'b0;
            if (!b_kind[0] && !s_second) begin
                // the odd byte of a word access
                if (!b_kind[1]) b_rdata[15:8] <= s_rdata;
                s_second <= 1'b1; s_addr <= {a[10:1], 1'b1}; s_wdata <= b_wdata[7:0]; g <= G_SWP2;
            end else begin
                if (!b_kind[1]) begin if (b_kind[0]) b_rdata <= {2{s_rdata}}; else b_rdata[7:0] <= s_rdata; end
                g <= G_BCHK;
            end
        end
        G_SWP2: begin s_req <= 1'b1; g <= G_SWP; end
        G_IO: if (io_ack) begin
            io_req <= 1'b0;
            b_rdata <= io_mine ? io_rdata : 16'hffff;
            rd_v <= io_mine && !b_kind[1]; rd_a <= a[7:0]; rd_d <= io_rdata;
            g <= G_BCHK;
        end
        G_BCHK: if (bnd_v && bnd_t <= vcyc && !bnd_take) begin bnd_req <= 1'b1; g <= G_BND; end
                else if (!bnd_take && ev_due) begin sync_req <= 1'b1; g <= G_SYNC; end
                else if (!bnd_take) begin b_ack <= 1'b1; g <= G_IDLE; end   // nothing due: no sync
        G_SYNC: if (sync_ack) begin sync_req <= 1'b0; b_ack <= 1'b1; g <= G_IDLE; end
        G_ACK: g <= G_IDLE;
        G_BND: if (bnd_ack) begin bnd_req <= 1'b0; bnd_take <= 1'b1; g <= G_BCHK; end
        default: g <= G_IDLE;
        endcase
    end
endmodule
`default_nettype wire
