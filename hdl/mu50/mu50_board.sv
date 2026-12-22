// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// mu50_board.sv: what the MU50 wires to the H8/3003's ports, as MAME's
// ymmu50.cpp (Olivier Galibert) does it, with the HD44780 of the LCD module
// (hd44780.cpp, mulcd: 270 kHz) inside:
//   P6  bit0 LCD E (inverted as written), bit1 R/W, bit2 RS; read back as written
//   PA  LCD data; read: the LCD's status / data while E and R/W are set
//   PB  LEDs (bits 2-6, low active), contrast bit 1; read back as written
//   P9  contrast bits; reads 0, P7 reads 0
//   PC  key rows (bits 0, 1, 7 select O0, O1, O2), keys read low active
//   A/D ch0, ch2 mic levels 0x3ff (silence), ch4 MIDI switch 0, ch6 battery 0x200
// The LCD's busy flag is counted in CPU states: a command busy for n LCD clocks
// is busy for ceil(n * 10 MHz / 270 kHz) states (ref/mu50: RL_LCDDET, MAME
// patched the same way, so the status reads match MAME cycle for cycle).
// The display contents (DDRAM, CGRAM, shift, on/off, LEDs) leave through the
// `disp_*` read port for the host (RP2040 → Web Llamero).
// =============================================================================
module mu50_board (
    input  wire        clk, rst,
    input  wire [63:0] now,
    // port write (MAME do_write_port: the port's output changed)
    input  wire        pw_v,
    input  wire [3:0]  pw_port,
    input  wire [7:0]  pw_data,
    // port read (MAME do_read_port), combinational; pr_v marks the real read (side effects)
    input  wire        pr_v,
    input  wire [3:0]  pr_port,
    output reg  [7:0]  pr_data,
    output wire [79:0] adc_in,                          // 8 x 10 bits, channel 0 in [9:0]
    // keys, low active: O0, O1, O2 rows (MAME's input ports)
    input  wire [7:0]  key_o0, key_o1, key_o2,
    // display state for the host
    input  wire [7:0]  disp_addr,                       // 0x00-0x7f DDRAM, 0x80-0xbf CGRAM
    output wire [7:0]  disp_data,
    output wire [6:0]  disp_shift,
    output wire        disp_on,
    output wire [4:0]  leds,
    output wire [2:0]  contrast,
    // every LCD write (register select, data) for the host's display stream
    output reg         lcd_wv,
    output reg         lcd_rs,
    output reg  [7:0]  lcd_d
);
    assign adc_in = {10'd0, 10'h200, 10'd0, 10'd0, 10'd0, 10'h3ff, 10'd0, 10'h3ff};

    reg [7:0] cur_p6, cur_p9, cur_pa, cur_pb, cur_pc;

    // ---------------------------------------------------------------- HD44780
    reg [7:0]  ddram [0:127];                           // distributed RAM: one write port, a clear runs 128 clocks
    reg [7:0]  cgram [0:63];
    reg        clr_act; reg [6:0] clr_i;
    reg        m_we, m_cg; reg [6:0] m_a; reg [7:0] m_d;
    integer    ac;                                      // MAME's int m_ac
    reg        cg;                                      // active RAM: CGRAM
    reg        on, cur_on, blink_on, shift_on, first_cmd;
    integer    dir, disp_sh;
    reg        two_line, len8;
    reg [3:0]  char_size;
    reg [63:0] busy_until;
    localparam [63:0] BUSY10 = 64'd371, BUSY410 = 64'd15186;   // ceil(n * 1e7 / 270000)

    assign disp_data = disp_addr[7] ? cgram[disp_addr[5:0]] : ddram[disp_addr[6:0]];
    assign disp_shift = 7'(disp_sh);
    assign disp_on = on;
    assign leds = ~cur_pb[6:2];
    assign contrast = {(~cur_p9 >> 3) & 3'h6} | {2'b0, ~cur_pb[1]};

    function automatic integer correct(input integer a, input reg c, input reg two);
        integer mx;
        if (c) correct = a & 8'h3f;
        else begin
            mx = two ? 8'h67 : 8'h4f;
            if (a > mx) correct = a - (mx + 1);
            else if (a < 0) correct = mx;
            else if (two && a > 8'h27 && a < 8'h40) correct = 8'h40 + (a - 8'h28);
            else correct = a;
        end
    endfunction
    function automatic integer step(input integer a, input integer d, input reg c, input reg two);
        if (!c && two && d == -1 && a == 8'h40) step = correct(8'h27, c, two);
        else step = correct(a + d, c, two);
    endfunction
    function automatic integer shifted(input integer s, input integer d);
        shifted = s + d;
        if (shifted == 8'h50) shifted = 0; else if (shifted == -1) shifted = 8'h4f;
    endfunction

    // the PA read
    wire [7:0] lcd_status = {now < busy_until, 7'(ac)};
    wire [7:0] lcd_data = cg ? cgram[ac[5:0]] : ddram[ac[6:0]];
    always @(*) begin
        case (pr_port)
        4'd6:  pr_data = cur_p6;
        4'd7, 4'd9: pr_data = 8'h00;
        4'ha:  pr_data = !cur_p6[0] ? cur_pa : !cur_p6[1] ? 8'h00 : cur_p6[2] ? lcd_data : lcd_status;
        4'hb:  pr_data = cur_pb;
        4'hc:  begin
                   pr_data = cur_pc | 8'h7c;
                   if (!cur_pc[0]) pr_data = pr_data & key_o0;
                   if (!cur_pc[1]) pr_data = pr_data & key_o1;
                   if (!cur_pc[7]) pr_data = pr_data & key_o2;
               end
        default: pr_data = 8'hff;                       // not connected
        endcase
    end

    integer i;
    always @(posedge clk) begin
        lcd_wv <= 1'b0; m_we <= 1'b0;
        if (clr_act) begin clr_i <= clr_i + 7'd1; if (clr_i == 7'd127) clr_act <= 1'b0; end
        if (rst) begin
            // after machine_start (all 0xff) and the ports' reset writes
            cur_p6 <= 8'h7e; cur_p9 <= 8'h3f; cur_pa <= 8'hff; cur_pb <= 8'hff; cur_pc <= 8'hff;
            clr_act <= 1'b1; clr_i <= 7'd0; m_we <= 1'b0;
            ac <= 0; cg <= 1'b0; on <= 1'b0; cur_on <= 1'b0; blink_on <= 1'b0; shift_on <= 1'b0; dir <= 1;
            len8 <= 1'b1; two_line <= 1'b0; char_size <= 4'd8; disp_sh <= 0; first_cmd <= 1'b1;
            busy_until <= BUSY410;                      // device_reset at time 0
        end else begin
            if (pr_v && pr_port == 4'ha && cur_p6[0] && cur_p6[1] && cur_p6[2]) begin
                // data_read: busy, address counter moves
                busy_until <= now + BUSY10;
                ac <= step(ac, dir, cg, two_line);
            end
            if (pw_v) case (pw_port)
            4'd6: begin : p6w
                reg [7:0] d; reg [7:0] ir;
                d = pw_data ^ 8'h01;
                if (cur_p6[0] && !d[0] && !cur_p6[1]) begin
                    lcd_wv <= 1'b1; lcd_rs <= cur_p6[2]; lcd_d <= cur_pa;
                    if (cur_p6[2]) begin
                        // data_write
                        m_we <= 1'b1; m_cg <= cg; m_a <= ac[6:0]; m_d <= cur_pa;
                        busy_until <= now + BUSY10;
                        ac <= step(ac, dir, cg, two_line);
                        if (shift_on) disp_sh <= shifted(disp_sh, dir);
                    end else begin
                        // control_write
                        ir = cur_pa;
                        if (ir[7]) begin
                            cg <= 1'b0; ac <= correct(ir[6:0], 1'b0, two_line); busy_until <= now + BUSY10;
                        end else if (ir[6]) begin
                            cg <= 1'b1; ac <= ir[5:0]; busy_until <= now + BUSY10;
                        end else if (ir[5]) begin
                            if (!(!first_cmd && len8 == ir[4] && (char_size != (ir[2] ? 4'd10 : 4'd8) || two_line != ir[3]))) begin
                                first_cmd <= 1'b1;
                                char_size <= ir[3] ? 4'd8 : ir[2] ? 4'd10 : 4'd8;
                                len8 <= ir[4]; two_line <= ir[3];
                                ac <= correct(ac, cg, ir[3]);
                                busy_until <= now + BUSY10;
`ifndef SYNTHESIS
                                if (!ir[4]) $display("mu50_board: LCD set to 4-bit mode (not modelled)");
`endif
                            end
                        end else begin
                            if (ir[4]) begin
                                if (ir[3]) disp_sh <= shifted(disp_sh, ir[2] ? 1 : -1);
                                else ac <= step(ac, ir[2] ? 1 : -1, cg, two_line);
                                busy_until <= now + BUSY10;
                            end else if (ir[3]) begin
                                on <= ir[2]; cur_on <= ir[1]; blink_on <= ir[0]; busy_until <= now + BUSY10;
                            end else if (ir[2]) begin
                                dir <= ir[1] ? 1 : -1; shift_on <= ir[0]; busy_until <= now + BUSY10;
                            end else if (ir[1]) begin
                                ac <= 0; cg <= 1'b0; dir <= 1; disp_sh <= 0; busy_until <= now + BUSY410;
                            end else if (ir[0]) begin
                                ac <= 0; cg <= 1'b0; dir <= 1; disp_sh <= 0; busy_until <= now + BUSY410;
                                clr_act <= 1'b1; clr_i <= 7'd0;
                            end
                            if (!(ir[1:0] == 2'b01 && ir[7:2] == 6'd0)) first_cmd <= 1'b0;
                        end
                    end
                end
                cur_p6 <= d;
            end
            4'd9: cur_p9 <= pw_data;
            4'ha: cur_pa <= pw_data;
            4'hb: cur_pb <= pw_data;
            4'hc: cur_pc <= pw_data;
            default: ;
            endcase
        end
    end
    // the display memories: data writes, the clear, and CGRAM zeroed at reset (with the DDRAM clear)
    always @(posedge clk) begin
        if (m_we) begin if (m_cg) cgram[m_a[5:0]] <= m_d; else ddram[m_a] <= m_d; end
        else if (clr_act) begin ddram[clr_i] <= 8'h20; if (rst_clr) cgram[clr_i[5:0]] <= 8'h00; end
    end
    reg rst_clr;
    always @(posedge clk) if (rst) rst_clr <= 1'b1; else if (clr_act && clr_i == 7'd127) rst_clr <= 1'b0;
endmodule
`default_nettype wire
