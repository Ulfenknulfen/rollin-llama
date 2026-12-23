// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// h83003_io.sv: the H8/3003 on-chip peripherals the MU50 program uses, as
// MAME models them (src/devices/cpu/h8, Olivier Galibert): the interrupt
// controller (h8h_intc), the five 16-bit timer channels (h8h_timer16_channel,
// 2 TGR + 2 TBR each, interrupt bases 24/28/32/36/40), SYSCR, the I/O ports
// P4-PC (h8_port; what is wired to them is the board's, `pw_*` / `pr_*`), the
// A/D converter (h8_adc_3337, vector 60) and the refresh controller's
// registers (written, never read by the MU50) and the two serial ports
// (h8_sci, asynchronous mode with the internal clock, vectors 52-55 / 56-59).
//
// A receive line changes at a time of its own (MAME: a timer that ends the
// CPU's time slice at bnd_t). The CPU stops after the first access at or past
// bnd_t; then come the events before bnd_t, the line write (do_rx_w), and the
// next slice's internal_update(bnd_t). `bnd_*` is taken that way after the
// access, before its own event sync. On the card the receive line is driven
// from inside the FPGA the same way.
//
// Time is the CPU's state count (h8h_core vcyc). MAME's rules, kept here:
//   - a register access happens at the time `now` of the bus cycle; the timer
//     handlers bring their counter up to `now` themselves (update_counter);
//   - after every bus access (`sync`), the events due up to `now` run, the
//     earliest first (internal_update(event_time)), each timer catching up to
//     its event time;
//   - a write whose recalc_event() moves the channel's event runs the due
//     events of all units at once (m_cpu->internal_update()).
// The timer arithmetic is MAME's update_counter / recalc_event line for line;
// the phase is always 0 (MAME compares the count type with the DIV_2 enum).
// =============================================================================
module h83003_io (
    input  wire        clk, rst,
    // register access (0xffff00..0xffffff), one at a time
    input  wire        io_req,
    input  wire        io_we,
    input  wire        io_sz16,
    input  wire [7:0]  io_addr,
    input  wire [15:0] io_wdata,
    output reg         io_ack,
    output reg  [15:0] io_rdata,
    output reg         io_mine,                         // the address is served here (else: not modelled)
    input  wire [63:0] now,
    // after every bus access: run the events due up to `now`
    input  wire        sync_req,
    output reg         sync_ack,
    // to / from the CPU
    output reg  [7:0]  irq_vector,
    input  wire        cpu_irq_ack,
    input  wire [7:0]  cpu_irq_vec,
    input  wire        cpu_filt_upd,
    input  wire [7:0]  cpu_ccr,
    output reg  [7:0]  syscr,
    // other units' interrupt requests
    input  wire        inj_v,
    input  wire [7:0]  inj_vec,
    input  wire        inj_set,
    // the ports' outside (MAME do_write_port on a change / do_read_port)
    output reg         pw_v,
    output reg  [3:0]  pw_port,
    output reg  [7:0]  pw_data,
    output reg         pr_v,
    output reg  [3:0]  pr_port,
    input  wire [7:0]  pr_data,
    input  wire [79:0] adc_in,                          // A/D inputs, 8 x 10 bits
    // a time-slice boundary: an rx line write (when bnd_rx) at bnd_t, then the events up to bnd_t
    input  wire        bnd_req,
    output reg         bnd_ack,
    input  wire [63:0] bnd_t,
    input  wire        bnd_rx,
    input  wire        bnd_u,
    input  wire        bnd_s,
    output reg  [1:0]  sci_tx,                          // the transmit lines
    output wire [1:0]  sci_re,                          // the receivers are on and interrupt (SCR.RE, RIE)
    output wire        ev_due                           // an event is due at `now`: the sync has work
);
    // ---------------------------------------------------------------- interrupt controller
    reg [63:0] pending;
    reg [7:0]  ier, isr, iscr, irq_input;
    reg [23:0] icr;
    reg [1:0]  icr_filter;
    function automatic integer slot_of(input integer v);
        if (v < 12) slot_of = -1;
        else if (v < 14) slot_of = v - 12;              // IRQ0, IRQ1
        else if (v < 16) slot_of = 2;
        else if (v < 20) slot_of = 3;
        else slot_of = 4 + (v - 20) / 4;
    endfunction
    // update_irq_state: the pending vector of the highest level, ties to the lower vector.
    // Levels are 0..2, so: one mask per level, the highest non-empty eligible
    // one wins, and a priority encoder picks its lowest vector (shallow logic;
    // the old loop compared integers 64 times in a row).
    reg [63:0] lv1, lv2;                                // vectors whose level is 1 / 2
    always @(*) begin : lvls
        integer v, s;
        lv1 = 64'd0; lv2 = 64'd0;
        lv2[7] = 1'b1;
        for (v = 12; v < 64; v = v + 1) begin
            s = slot_of(v);
            lv1[v] = icr[s ^ 7];
        end
    end
    function automatic [7:0] lowest(input [63:0] m);
        integer i;
        begin
            lowest = 8'd0;
            for (i = 63; i >= 0; i = i - 1) if (m[i]) lowest = i[7:0];
        end
    endfunction
    always @(*) begin : sel
        reg [63:0] p, m2, m1, m0;
        p = pending;
        p[19:12] = isr & ier;
        m2 = p & lv2;
        m1 = p & lv1 & ~lv2;
        m0 = p & ~lv1 & ~lv2;
        if (m2 != 0 && icr_filter <= 2'd2) irq_vector = lowest(m2);
        else if (m1 != 0 && icr_filter <= 2'd1) irq_vector = lowest(m1);
        else if (m0 != 0 && icr_filter == 2'd0) irq_vector = lowest(m0);
        else irq_vector = 8'd0;
    end
    // update_irq_filter (SYSCR bit 3 set: mode 1)
    function automatic [1:0] filter_of(input [7:0] ccr, input [7:0] sc);
        if (sc[3]) filter_of = ccr[7] ? 2'd2 : 2'd0;
        else filter_of = (ccr[7:6] == 2'b11) ? 2'd2 : ccr[7] ? 2'd1 : 2'd0;
    endfunction

    // ---------------------------------------------------------------- timers
    reg [7:0]  tstr;
    reg [7:0]  t_tcr [0:4], t_tier [0:4];
    reg [4:0]  t_ier [0:4], t_isr [0:4];                // IRQ_A 1, IRQ_B 2, IRQ_V 0x10
    reg [15:0] t_tcnt [0:4];
    reg [15:0] t_tgr [0:4][0:3];
    reg [1:0]  t_clr [0:4];                             // 0 none, 1 tgr A, 2 tgr B, 3 external
    reg        t_div1 [0:4];                            // clock type DIV_1 (internal clock)
    reg [1:0]  t_div [0:4];
    reg [16:0] t_cycle [0:4];
    reg [63:0] t_last [0:4], t_ev [0:4];
    reg        t_act [0:4];
    function automatic [7:0] tbase(input integer c); tbase = 8'd24 + 8'(c * 4); endfunction

    // ---------------------------------------------------------------- ports P4..PC (index 4..12)
    // h8_port: mask bits read 1 and drive nothing; port_r = mask | dr&ddr | pins&~ddr
    // (the pins only while not all bits are outputs); DDR reads 0xff
    function automatic [7:0] pmask(input [3:0] p);
        case (p) 4'd6: pmask = 8'h80; 4'd8: pmask = 8'he0; 4'd9: pmask = 8'hc0; default: pmask = 8'h00; endcase
    endfunction
    function automatic [7:0] pddr0(input [3:0] p);
        case (p) 4'd5: pddr0 = 8'h0f; 4'd6: pddr0 = 8'h80; 4'd8: pddr0 = 8'hf0; default: pddr0 = 8'h00; endcase
    endfunction
    reg [7:0]  p_dr [4:12], p_ddr [4:12];
    reg [15:0] p_last [4:12];
    reg [7:0]  pcr;
    // decode: kind 1 DDR, 2 DR, 3 port read only (P7)
    reg [3:0]  a_port; reg [1:0] a_pk;
    always @(*) begin
        a_port = 4'd0; a_pk = 2'd0;
        case (io_addr)
        8'hc5: begin a_port = 4'd4; a_pk = 2'd1; end   8'hc7: begin a_port = 4'd4;  a_pk = 2'd2; end
        8'hc8: begin a_port = 4'd5; a_pk = 2'd1; end   8'hca: begin a_port = 4'd5;  a_pk = 2'd2; end
        8'hc9: begin a_port = 4'd6; a_pk = 2'd1; end   8'hcb: begin a_port = 4'd6;  a_pk = 2'd2; end
        8'hce: begin a_port = 4'd7; a_pk = 2'd3; end
        8'hcd: begin a_port = 4'd8; a_pk = 2'd1; end   8'hcf: begin a_port = 4'd8;  a_pk = 2'd2; end
        8'hd0: begin a_port = 4'd9; a_pk = 2'd1; end   8'hd2: begin a_port = 4'd9;  a_pk = 2'd2; end
        8'hd1: begin a_port = 4'ha; a_pk = 2'd1; end   8'hd3: begin a_port = 4'ha;  a_pk = 2'd2; end
        8'hd4: begin a_port = 4'hb; a_pk = 2'd1; end   8'hd6: begin a_port = 4'hb;  a_pk = 2'd2; end
        8'hd5: begin a_port = 4'hc; a_pk = 2'd1; end   8'hd7: begin a_port = 4'hc;  a_pk = 2'd2; end
        default: ;
        endcase
    end
    always @(*) pr_port = a_port;

    // ---------------------------------------------------------------- A/D (h8_adc_3337)
    reg [7:0]  adcsr, adcr;
    reg [9:0]  adc_addr [0:3];
    reg        adc_act, adc_scan;                       // mode ACTIVE, ACTIVE|REPEAT|ROTATE
    reg [2:0]  adc_ch;
    reg [63:0] adc_ev;
    wire [2:0] adc_start = adcsr[4] ? {adcsr[2], 2'b00} : adcsr[2:0];
    wire [2:0] adc_end   = adcsr[2:0];
    function automatic [9:0] adc_val(input [79:0] in, input [2:0] c); adc_val = in[c * 10 +: 10]; endfunction
    reg        adc_from_acc;

    // ---------------------------------------------------------------- serial ports (h8_sci)
    localparam [2:0] ST_IDLE = 0, ST_START = 1, ST_BIT = 2, ST_PARITY = 3, ST_STOP = 4, ST_LAST = 5;
    reg [7:0]  s_smr [0:1], s_brr [0:1], s_scr [0:1], s_ssr [0:1], s_ssrr [0:1], s_rdr [0:1], s_tdr [0:1], s_rsr [0:1], s_tsr [0:1];
    reg [2:0]  s_txst [0:1], s_rxst [0:1];
    reg [3:0]  s_txbit [0:1], s_rxbit [0:1], s_txc [0:1], s_rxc [0:1];
    reg        s_txpar [0:1], s_rxpar [0:1], s_rxv [0:1];
    reg [1:0]  s_cs [0:1];                              // clock state: bit0 TX, bit1 RX
    reg [63:0] s_ev [0:1];
    reg [16:0] s_step [0:1];
    function automatic [16:0] sdiv(input [7:0] smr, input [7:0] brr);
        sdiv = (17'd2 << (2 * smr[1:0])) * (17'(brr) + 17'd1);
    endfunction
    function automatic [7:0] svec(input reg u, input integer k); svec = (u ? 8'd56 : 8'd52) + 8'(k); endfunction
    // clock_start from scratch: event = (t / step + 1) * step (+ step when started inside a tick), sequentially
    reg        cs_u, cs_add; reg [63:0] cs_t, cs_x, cs_r; reg [6:0] cs_i; reg [4:0] cs_ret;
    reg [63:0] e_lim; reg e_now; reg [2:0] em_i;
    reg [31:0] r_delay;                                 // recalc_event: the delay found in S_R
    reg        su;
    assign sci_re = {s_scr[1][4] & s_scr[1][6], s_scr[0][4] & s_scr[0][6]};
    assign ev_due = (adc_ev != 64'd0 && adc_ev <= now) || (s_ev[0] != 64'd0 && s_ev[0] <= now) || (s_ev[1] != 64'd0 && s_ev[1] <= now) ||
                    (t_ev[0] != 64'd0 && t_ev[0] <= now) || (t_ev[1] != 64'd0 && t_ev[1] <= now) || (t_ev[2] != 64'd0 && t_ev[2] <= now) ||
                    (t_ev[3] != 64'd0 && t_ev[3] <= now) || (t_ev[4] != 64'd0 && t_ev[4] <= now);

    // ---------------------------------------------------------------- sequencer
    // operations: U = update_counter(ch, time), R = recalc_event(ch, time),
    // E = run the events up to `now`
    localparam [4:0] S_IDLE = 0, S_ACC = 1, S_U0 = 2, S_U1 = 3, S_UMOD = 4, S_U2 = 5, S_R = 6, S_E0 = 7, S_E1 = 8,
                     S_DONE = 9, S_TSTR = 10, S_T1 = 11, S_POST = 12, S_T2 = 13, S_EA = 14,
                     S_ES = 15, S_CS = 16, S_CSD = 17, S_B0 = 18, S_B1 = 19, S_B2 = 20, S_EM = 21, S_R2 = 22;
    reg [4:0]  st, ret_u, ret_r, ret_e;
    reg [2:0]  ch, ev_dev;
    reg [63:0] u_time, r_time;
    reg        r_update_cpu, r_changed;
    reg [63:0] u_tt, u_delta;
    reg [15:0] u_prev;
    reg [63:0] m_x; reg [16:0] m_y; reg [6:0] m_i; reg [63:0] m_r;   // sequential modulo
    reg [2:0]  tstr_i; reg [7:0] tstr_new;
    reg        acc_is_io_done, e_from_acc;
    reg [63:0] e_min;
    reg        pend_ack_io, pend_ack_sync;
    // decoded access
    reg [2:0]  a_ch; reg [3:0] a_reg; reg a_tmr;

    // timer register decode: channel base offsets 0x64 0x6e 0x78 0x82 0x92
    always @(*) begin
        a_tmr = 1'b1; a_ch = 3'd0; a_reg = 4'd0;
        if (io_addr >= 8'h64 && io_addr <= 8'h6d) begin a_ch = 3'd0; a_reg = 4'(io_addr - 8'h64); end
        else if (io_addr >= 8'h6e && io_addr <= 8'h77) begin a_ch = 3'd1; a_reg = 4'(io_addr - 8'h6e); end
        else if (io_addr >= 8'h78 && io_addr <= 8'h81) begin a_ch = 3'd2; a_reg = 4'(io_addr - 8'h78); end
        else if (io_addr >= 8'h82 && io_addr <= 8'h8f) begin a_ch = 3'd3; a_reg = 4'(io_addr - 8'h82); end
        else if (io_addr >= 8'h92 && io_addr <= 8'h9f) begin a_ch = 3'd4; a_reg = 4'(io_addr - 8'h92); end
        else a_tmr = 1'b0;
    end
    wire served = a_tmr || (io_addr >= 8'h60 && io_addr <= 8'h63) || io_addr == 8'h90 || io_addr == 8'h91 ||
                  a_pk != 2'd0 || io_addr == 8'hda || (io_addr >= 8'hb0 && io_addr <= 8'hb5) || (io_addr >= 8'hb8 && io_addr <= 8'hbd) || (io_addr >= 8'had && io_addr <= 8'haf) || (io_addr >= 8'he0 && io_addr <= 8'he9) ||
                  io_addr == 8'hf2 || io_addr == 8'hf4 || io_addr == 8'hf5 || io_addr == 8'hf6 || io_addr == 8'hf8 || io_addr == 8'hf9;

    // a 16-bit register of the timers read as a byte or a word (big-endian bus)
    function automatic [15:0] rd16(input [15:0] v); rd16 = v; endfunction

    integer i;
    always @(posedge clk) begin
        io_ack <= 1'b0; sync_ack <= 1'b0; pw_v <= 1'b0; pr_v <= 1'b0; bnd_ack <= 1'b0;
        if (rst) begin
            st <= S_IDLE; pending <= 64'd0; ier <= 8'd0; isr <= 8'h01; iscr <= 8'd0; irq_input <= 8'h01; icr <= 24'd0;
            icr_filter <= 2'd2; syscr <= 8'h09; tstr <= 8'he0;
            for (i = 4; i <= 12; i = i + 1) begin
                p_dr[i] <= 8'h00; p_ddr[i] <= pddr0(4'(i));
                // the reset write (m_last_output starts at -1) has been made: the board starts from it
                p_last[i] <= {pddr0(4'(i)) & ~pmask(4'(i)), ~pddr0(4'(i)) & ~pmask(4'(i))};
            end
            pcr <= 8'h00;
            adcsr <= 8'h00; adcr <= 8'h00; adc_act <= 1'b0; adc_scan <= 1'b0; adc_ch <= 3'd0; adc_ev <= 64'd0;
            for (i = 0; i < 4; i = i + 1) adc_addr[i] <= 10'd0;
            for (i = 0; i < 2; i = i + 1) begin
                s_smr[i] <= 8'h00; s_brr[i] <= 8'hff; s_scr[i] <= 8'h00; s_ssr[i] <= 8'h84; s_ssrr[i] <= 8'h00; s_rdr[i] <= 8'h00;
                s_tdr[i] <= 8'hff; s_rsr[i] <= 8'h00; s_tsr[i] <= 8'hff; s_txst[i] <= ST_IDLE; s_rxst[i] <= ST_IDLE;
                s_txbit[i] <= 0; s_rxbit[i] <= 0; s_txc[i] <= 0; s_rxc[i] <= 0; s_txpar[i] <= 0; s_rxpar[i] <= 0; s_rxv[i] <= 1'b1;
                s_cs[i] <= 2'd0; s_ev[i] <= 64'd0; s_step[i] <= 17'd0;
            end
            sci_tx <= 2'b11; e_now <= 1'b0; e_lim <= 64'd0;
            for (i = 0; i < 5; i = i + 1) begin
                t_tcr[i] <= 0; t_tier[i] <= 8'h00; t_ier[i] <= 0; t_isr[i] <= 0; t_tcnt[i] <= 0;
                t_tgr[i][0] <= 16'hffff; t_tgr[i][1] <= 16'hffff; t_tgr[i][2] <= 16'hffff; t_tgr[i][3] <= 16'hffff;
                t_clr[i] <= 0; t_div1[i] <= 1'b1; t_div[i] <= 0; t_cycle[i] <= 17'h10000; t_last[i] <= 0; t_ev[i] <= 0;
                t_act[i] <= 1'b0;                       // tstr default 0xe0: channels 0-4 off
            end
        end else begin
            // the CPU's interrupt acknowledge and filter updates, and other units' requests
            if (cpu_irq_ack) begin
                pending[cpu_irq_vec] <= 1'b0;
                if (cpu_irq_vec >= 8'd12 && cpu_irq_vec < 8'd20) begin
                    // level-low with the line asserted keeps its ISR bit
                    if (iscr[cpu_irq_vec - 8'd12] || !irq_input[cpu_irq_vec - 8'd12]) isr[cpu_irq_vec - 8'd12] <= 1'b0;
                end
            end
            if (cpu_filt_upd) icr_filter <= filter_of(cpu_ccr, syscr);
            if (inj_v) pending[inj_vec] <= inj_set;

            case (st)
            S_IDLE: begin
                if (io_req && !io_ack) begin io_mine <= served; st <= S_ACC; end
                else if (sync_req && !sync_ack) begin e_from_acc <= 1'b0; e_lim <= now; e_now <= 1'b0; st <= S_E0; end
                else if (bnd_req && !bnd_ack) st <= S_B0;
            end
            // ---------------------------------------------------- register access
            S_ACC: begin
                io_rdata <= 16'h0000;
                if (!served) begin io_ack <= 1'b1; st <= S_IDLE; end
                else if (a_tmr) begin
                    ch <= a_ch;
                    // reads that bring the counter up to date first: TSR (3), TCNT (4,5);
                    // writes: all but TIOR (1) and TBR
                    if ((!io_we && (a_reg == 4'd3 || a_reg == 4'd4 || a_reg == 4'd5)) ||
                        (io_we && a_reg != 4'd1 && a_reg < 4'd10)) begin
                        u_time <= now; ret_u <= S_POST; st <= S_U0;
                    end else st <= S_POST;
                end else if (a_pk != 2'd0) begin : port
                    reg [7:0] dr, ddr, m, r; reg [15:0] o;
                    st <= S_DONE;
`ifndef SYNTHESIS
                    if (io_sz16) $display("h83003_io: word access to port register %02x (not modelled)", io_addr);
`endif
                    dr = p_dr[a_port]; ddr = p_ddr[a_port]; m = pmask(a_port);
                    if (io_we) begin
                        if (a_pk == 2'd1) ddr = io_wdata[7:0]; else if (a_pk == 2'd2) dr = io_wdata[7:0];
                        p_dr[a_port] <= dr; p_ddr[a_port] <= ddr;
                        o = {ddr & ~m, (dr | ~ddr) & ~m};
                        if (a_pk != 2'd3 && o != p_last[a_port]) begin
                            p_last[a_port] <= o; pw_v <= 1'b1; pw_port <= a_port; pw_data <= o[7:0];
                        end
                    end else if (a_pk == 2'd1) io_rdata <= 16'hffff;
                    else begin
                        r = m | (dr & ddr);
                        if ((ddr & ~m) != ~m) begin r = r | (pr_data & ~ddr); pr_v <= 1'b1; end
                        io_rdata <= {r, r};
                    end
                end else if ((io_addr >= 8'hb0 && io_addr <= 8'hb5) || (io_addr >= 8'hb8 && io_addr <= 8'hbd)) begin : sci
                    reg u; reg [7:0] d, scr, ssr, delta; reg upd, start;
                    u = io_addr[3]; d = io_wdata[7:0]; scr = s_scr[u]; ssr = s_ssr[u]; upd = 1'b0; start = 1'b0;
                    st <= S_DONE;
                    if (!io_we) case (io_addr[2:0])
                        3'd0: io_rdata <= {2{s_smr[u]}};
                        3'd1: io_rdata <= {2{s_brr[u]}};
                        3'd2: io_rdata <= {2{s_scr[u]}};
                        3'd3: io_rdata <= {2{s_tdr[u]}};
                        3'd4: begin io_rdata <= {2{ssr}}; s_ssrr[u] <= ssr; end
                        default: io_rdata <= {2{s_rdr[u]}};
                    endcase else case (io_addr[2:0])
                        3'd0: begin s_smr[u] <= d;
`ifndef SYNTHESIS
                            if (d[7]) $display("h83003_io: SCI%0d synchronous mode (not modelled)", u);
`endif
                        end
                        3'd1: s_brr[u] <= d;
                        3'd2: begin
                            delta = scr ^ d; s_scr[u] <= d;
`ifndef SYNTHESIS
                            if (d[1:0] != 2'd0) $display("h83003_io: SCI%0d clock CKE=%0d (not modelled)", u, d[1:0]);
`endif
                            if (delta[4] && !d[4]) begin
                                s_rxst[u] <= ST_IDLE;
                                s_cs[u][1] <= 1'b0; if (s_cs[u] == 2'b10 || s_cs[u] == 2'b00) begin s_ev[u] <= 64'd0; s_step[u] <= 17'd0; end
                                upd = 1'b1;
                            end
                            if (delta[7] && d[7] && ssr[7]) pending[svec(u, 2)] <= 1'b1;
                            if (delta[2] && d[2] && ssr[2]) pending[svec(u, 3)] <= 1'b1;
                            if (delta[6] && d[6] && ssr[6]) pending[svec(u, 1)] <= 1'b1;
                            if (delta[6] && d[6] && (ssr[5] | ssr[4] | ssr[3])) pending[svec(u, 0)] <= 1'b1;
                            if (delta[7] && !d[7]) pending[svec(u, 2)] <= 1'b0;
                            if (delta[2] && !d[2]) pending[svec(u, 3)] <= 1'b0;
                            if (delta[6] && !d[6]) begin pending[svec(u, 1)] <= 1'b0; pending[svec(u, 0)] <= 1'b0; end
                        end
                        3'd3: s_tdr[u] <= d;
                        3'd4: begin : ssrw
                            reg [7:0] rd; rd = s_ssrr[u];
                            if (scr[5] && (ssr & rd & 8'h80) != 8'd0 && !d[7]) ssr = ssr & ~8'h84;
                            ssr = (ssr & (~rd | d | 8'h86) & ~8'h01) | (d & 8'h01);
                            s_ssrr[u] <= rd & ssr;
                            if (s_txst[u] == ST_IDLE && !ssr[7]) begin
                                // tx_start, clock_start(TX) at total_cycles = now
                                ssr[7] = 1'b1; s_tsr[u] <= s_tdr[u]; s_txpar[u] <= !s_smr[u][4];
                                if (scr[7]) pending[svec(u, 2)] <= 1'b1;
                                s_txst[u] <= ST_START; s_txbit[u] <= 4'd1;
                                if (!s_cs[u][0]) begin
                                    s_txc[u] <= 4'd15; s_cs[u] <= s_cs[u] | 2'b01;
                                    if (s_cs[u] == 2'b00) begin s_step[u] <= sdiv(s_smr[u], s_brr[u]); start = 1'b1; end
                                end
                            end
                            s_ssr[u] <= ssr;
                        end
                        default: ;
                    endcase
                    if (start) begin cs_u <= u; cs_t <= now; cs_add <= 1'b0; cs_ret <= S_E0; st <= S_CS;
                        e_from_acc <= 1'b1; e_lim <= now; e_now <= 1'b1; ret_e <= S_DONE; end
                    else if (upd) begin e_from_acc <= 1'b1; e_lim <= now; e_now <= 1'b1; ret_e <= S_DONE; st <= S_E0; end
                end else if (io_addr >= 8'he0 && io_addr <= 8'he9) begin
                    st <= S_DONE;
                    if (io_addr < 8'he8) begin : adr
                        reg [9:0] v; reg [7:0] b; v = adc_addr[io_addr[2:1]];
                        b = io_addr[0] ? {v[1:0], 6'd0} : v[9:2];
                        if (!io_we) io_rdata <= {b, b};
                    end else if (io_addr == 8'he9) begin
                        if (io_we) adcr <= io_wdata[7:0]; else io_rdata <= {adcr, adcr};
                    end else if (!io_we) io_rdata <= {adcsr, adcsr};
                    else begin : adcsrw
                        reg [7:0] n, d;
                        d = io_wdata[7:0];
                        n = (d & 8'h7f) | (adcsr & d & 8'h80);
                        adcsr <= n;
                        if (!adcsr[5] && n[5]) begin
                            // start_conversion: sample (constant inputs), the first conversion time, internal_update()
                            adc_act <= 1'b1; adc_scan <= n[4];
                            adc_ch <= n[4] ? {n[2], 2'b00} : n[2:0];
                            adc_ev <= now + (n[3] ? 64'd134 : 64'd266);
                            e_from_acc <= 1'b1; e_lim <= now; e_now <= 1'b1; ret_e <= S_DONE; st <= S_E0;
                        end
                    end
                end else begin
                    st <= S_DONE;
                    case (io_addr)
                    8'hda: if (io_we) pcr <= io_wdata[7:0]; else io_rdata <= {pcr, pcr};
                    8'h60: if (io_we) begin tstr_new <= io_sz16 ? io_wdata[15:8] : io_wdata[7:0]; tstr_i <= 3'd0; st <= S_TSTR; end
                           else io_rdata <= {tstr, tstr};
                    8'hf2: if (io_we) begin syscr <= io_wdata[7:0]; icr_filter <= filter_of(cpu_ccr, io_wdata[7:0]); end
                           else io_rdata <= {syscr, syscr};
                    8'hf4: if (io_we) begin iscr <= io_wdata[7:0];
                               // update_irq_types + check_level_irqs: level-low lines asserted set their ISR bit
                               for (i = 0; i < 8; i = i + 1) if (!io_wdata[i] && irq_input[i]) isr[i] <= 1'b1;
                           end else io_rdata <= {iscr, iscr};
                    8'hf5: if (io_we) ier <= io_wdata[7:0]; else io_rdata <= {ier, ier};
                    8'hf6: if (io_we) begin : isrw
                               reg [7:0] n; n = isr & io_wdata[7:0];
                               for (i = 0; i < 8; i = i + 1) if (!iscr[i] && irq_input[i]) n[i] = 1'b1;
                               isr <= n;
                           end else io_rdata <= {isr, isr};
                    8'hf8, 8'hf9: begin : icrx
                               integer o; o = (io_addr == 8'hf8) ? 0 : 1;
                               if (io_we) icr <= (icr & (24'hff << (8 * o))) | (24'(io_wdata[7:0]) << (8 * o));
                               else io_rdata <= {2{8'(icr >> (8 * o))}};
                           end
                    default: ;                          // tsyr, tmdr, tfcr, toer, tocr: written, read 0
                    endcase
                end
            end
            S_POST: begin
                // the register itself, then recalc_event where MAME calls it
                st <= S_DONE;
                case (a_reg)
                4'd0: if (io_we) begin : tcrw
                          reg [7:0] d; d = io_wdata[7:0];
                          t_tcr[ch] <= d;
                          case (d[6:5]) 2'd0: t_clr[ch] <= 2'd0; 2'd1: t_clr[ch] <= 2'd1; 2'd2: t_clr[ch] <= 2'd2; default: t_clr[ch] <= 2'd3; endcase
                          if (d[2:0] < 3'd4) begin t_div1[ch] <= 1'b1; t_div[ch] <= d[1:0]; end else begin t_div1[ch] <= 1'b0; t_div[ch] <= 2'd0; end
                          r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_DONE; st <= S_R;
                      end else io_rdata <= {t_tcr[ch], t_tcr[ch]};
                4'd1: ;                                 // TIOR
                4'd2: if (io_we) begin
                          t_tier[ch] <= io_wdata[7:0] | 8'hf8;
                          t_ier[ch] <= {io_wdata[2], 2'b00, io_wdata[1], io_wdata[0]};
                          r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_DONE; st <= S_R;
                      end else io_rdata <= {t_tier[ch], t_tier[ch]};
                4'd3: if (io_we) begin : tsrw
                          reg [4:0] n; n = t_isr[ch];
                          if (!io_wdata[0]) n[0] = 1'b0; if (!io_wdata[1]) n[1] = 1'b0; if (!io_wdata[2]) n[4] = 1'b0;
                          t_isr[ch] <= n;
                          r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_DONE; st <= S_R;
                      end else begin : tsrr
                          reg [7:0] v; v = 8'hf8 | {5'd0, t_isr[ch][4], t_isr[ch][1], t_isr[ch][0]};
                          io_rdata <= {v, v};
                      end
                4'd4, 4'd5: if (io_we) begin
                          if (io_sz16) t_tcnt[ch] <= io_wdata;
                          else if (a_reg == 4'd4) t_tcnt[ch][15:8] <= io_wdata[7:0]; else t_tcnt[ch][7:0] <= io_wdata[7:0];
                          r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_DONE; st <= S_R;
                      end else io_rdata <= t_tcnt[ch];
                default: begin : tgrx                    // 6..9 TGR A/B, 10..13 TBR A/B (tgr[2], tgr[3])
                          integer k; k = (a_reg - 4'd6) >> 1;
                          if (io_we) begin
                              if (io_sz16) t_tgr[ch][k] <= io_wdata;
                              else if (!a_reg[0]) t_tgr[ch][k][15:8] <= io_wdata[7:0]; else t_tgr[ch][k][7:0] <= io_wdata[7:0];
                              if (a_reg < 4'd10) begin r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_DONE; st <= S_R; end
                          end else io_rdata <= t_tgr[ch][k];
                      end
                endcase
            end
            S_TSTR: begin
                // set_enable on each channel: update_counter, active, recalc_event (with internal_update)
                if (tstr_i == 3'd5) begin tstr <= tstr_new; st <= S_DONE; end
                else begin ch <= tstr_i; u_time <= now; ret_u <= S_T1; st <= S_U0; end
            end
            S_T1: begin
                t_act[ch] <= tstr_new[ch];
                r_time <= now; r_update_cpu <= 1'b1; ret_r <= S_T2; st <= S_R;
            end
            S_T2: begin tstr_i <= tstr_i + 3'd1; st <= S_TSTR; end
            S_DONE: begin
                io_ack <= 1'b1; st <= S_IDLE;
            end
            // ---------------------------------------------------- update_counter(ch, u_time)
            S_U0: begin
                if (!t_div1[ch]) st <= ret_u;
                else if (!t_act[ch]) begin t_last[ch] <= u_time; st <= ret_u; end
                else begin : u0
                    reg [63:0] b, n;
                    b = t_last[ch] >> t_div[ch]; n = u_time >> t_div[ch];
                    t_last[ch] <= u_time;
                    if (n == b) st <= ret_u;
                    else begin
                        u_prev <= t_tcnt[ch]; u_delta <= n - b; u_tt <= 64'(t_tcnt[ch]) + (n - b);
                        st <= S_U1;
                    end
                end
            end
            S_U1: begin
                // the new count: modulo the counter cycle
                if (u_prev >= t_cycle[ch]) begin
                    if (u_tt >= 64'h10000) begin m_x <= u_tt - 64'h10000; m_y <= t_cycle[ch]; m_i <= 7'd64; m_r <= 0; st <= S_UMOD; end
                    else begin t_tcnt[ch] <= u_tt[15:0]; st <= S_U2; end
                end else begin m_x <= u_tt; m_y <= t_cycle[ch]; m_i <= 7'd64; m_r <= 0; st <= S_UMOD; end
            end
            S_UMOD: begin : umod
                reg [64:0] r;
                r = {m_r, m_x[63]};
                if (r >= {48'd0, m_y}) r = r - {48'd0, m_y};
                m_r <= r[63:0]; m_x <= m_x << 1; m_i <= m_i - 7'd1;
                if (m_i == 7'd1) begin t_tcnt[ch] <= r[15:0]; st <= S_U2; end
            end
            S_U2: begin : u2
                reg [15:0] tcnt, cmp; reg match; integer k; reg [4:0] n; reg [63:0] tt, delta; reg [16:0] cyc; reg [15:0] prev;
                tcnt = t_tcnt[ch]; tt = u_tt; delta = u_delta; cyc = t_cycle[ch]; prev = u_prev; n = t_isr[ch];
                for (k = 0; k < 2; k = k + 1) begin
                    cmp = t_tgr[ch][k] + 16'd1;
                    match = (tcnt == cmp) || (tt == 64'(cmp) && tt == 64'(cyc));
                    if (!match) begin
                        if ({1'b0, prev} >= cyc)
                            match = (cmp > prev && tt >= 64'(cmp)) || ({1'b0, cmp} <= cyc && {1'b0, tcnt} < cyc && (delta - (64'h10000 - 64'(prev))) >= 64'(cmp));
                        else if ({1'b0, cmp} <= cyc)
                            match = delta >= 64'(cyc) || (prev < cmp && tt >= 64'(cmp)) || (tcnt <= prev && tcnt >= cmp);
                    end
                    if (match) begin
                        n[k] = 1'b1;
                        if (t_ier[ch][k]) pending[tbase(ch) + k] <= 1'b1;
                    end
                end
                if (tt >= 64'h10000 && (cyc == 17'h10000 || {1'b0, prev} >= cyc)) begin
                    n[4] = 1'b1;
                    if (t_ier[ch][4]) pending[tbase(ch) + 2] <= 1'b1;
                end
                t_isr[ch] <= n;
                st <= ret_u;
            end
            // ---------------------------------------------------- recalc_event(ch, r_time)
            // (two clocks: the delay, then the event time and its compare)
            S_R: begin : rc
                reg [16:0] cyc; reg [31:0] delay, nd; reg [15:0] tcnt, cmp; integer k;
                st <= S_R2;
                if (!t_act[ch] || !t_div1[ch]) begin
                    r_delay <= 32'hffffffff;
                end else begin
                    cyc = (t_clr[ch] == 2'd1) ? 17'(t_tgr[ch][0]) + 17'd1 : (t_clr[ch] == 2'd2) ? 17'(t_tgr[ch][1]) + 17'd1 : 17'h10000;
                    t_cycle[ch] <= cyc;
                    tcnt = t_tcnt[ch]; delay = 32'hffffffff;
                    if (t_ier[ch][4] && (cyc == 17'h10000 || {1'b0, tcnt} >= cyc)) delay = 32'h10000 - 32'(tcnt);
                    for (k = 0; k < 2; k = k + 1) if (t_ier[ch][k]) begin
                        nd = 32'hffffffff;
                        cmp = t_tgr[ch][k] + 16'd1;
                        if (cmp > tcnt) begin
                            if ({1'b0, tcnt} >= cyc || {1'b0, cmp} <= cyc) nd = 32'(cmp) - 32'(tcnt);
                        end else if ({1'b0, cmp} <= cyc) begin
                            if ({1'b0, tcnt} < cyc) nd = (32'(cyc) - 32'(tcnt)) + 32'(cmp);
                            else nd = (32'h10000 - 32'(tcnt)) + 32'(cmp);
                        end
                        if (delay > nd) delay = nd;
                    end
                    r_delay <= delay;
                end
            end
            S_R2: begin : rc2
                reg [63:0] ev;
                if (r_delay != 32'hffffffff)
                    ev = ((((r_time + (64'd1 << t_div[ch])) >> t_div[ch]) + 64'(r_delay) - 64'd1) << t_div[ch]);
                else ev = 64'd0;
                r_changed <= (ev != t_ev[ch]);
                t_ev[ch] <= ev;
                if (r_update_cpu && ev != t_ev[ch]) begin e_from_acc <= 1'b1; e_lim <= now; e_now <= 1'b1; ret_e <= ret_r; st <= S_E0; end
                else st <= ret_r;
            end
            // ---------------------------------------------------- internal_update: events <= now
            S_E0: begin : e0
                // anything due up to e_lim? (eight compares side by side; the earliest is looked for only then)
                reg due; integer d;
                due = (adc_ev != 64'd0 && adc_ev <= e_lim);
                for (d = 0; d < 2; d = d + 1) if (s_ev[d] != 64'd0 && s_ev[d] <= e_lim) due = 1'b1;
                for (d = 0; d < 5; d = d + 1) if (t_ev[d] != 64'd0 && t_ev[d] <= e_lim) due = 1'b1;
                if (!due) begin
                    if (e_from_acc) begin e_from_acc <= 1'b0; st <= ret_e; end
                    else begin sync_ack <= 1'b1; st <= S_IDLE; end
                end else begin e_min <= 64'hffffffffffffffff; em_i <= 3'd0; st <= S_EM; end
            end
            S_EM: begin : em
                // the earliest event, one unit a clock: adc, sci0, sci1, timer0..4
                reg [63:0] v;
                case (em_i)
                3'd0: v = adc_ev; 3'd1: v = s_ev[0]; 3'd2: v = s_ev[1];
                default: v = t_ev[em_i - 3'd3];
                endcase
                if (v != 64'd0 && v < e_min) e_min <= v;
                if (em_i == 3'd7) begin ev_dev <= 3'd0; st <= S_EA; end
                em_i <= em_i + 3'd1;
            end
            S_EA: begin
                // the A/D first (device order): timeout() at the event time, or at `now` when a register write
                // ran internal_update() (MAME passes total_cycles() then)
                st <= S_ES; su <= 1'b0;
                if (adc_ev != 64'd0 && adc_ev <= e_min) begin : adt
                    reg [63:0] t, ct; t = e_now ? e_lim : e_min;
                    ct = adcsr[3] ? 64'd128 : 64'd256;
                    adc_addr[adc_ch[1:0]] <= adc_val(adc_in, adc_ch);
                    if (adc_scan && adc_ch != adc_end) begin adc_ch <= adc_ch + 3'd1; adc_ev <= t + ct; end
                    else begin
                        adcsr[7] <= 1'b1;
                        if (adcsr[6]) pending[60] <= 1'b1;
                        if (adc_scan) begin adc_ch <= adc_start; adc_ev <= t + ct; end
                        else begin adc_act <= 1'b0; adcsr[5] <= 1'b0; adc_ev <= 64'd0; end
                    end
                end
            end
            S_ES: begin
                // serial port su: internal_update at its clock event (tx tick, rx tick, next event)
                if (s_ev[su] != 64'd0 && s_ev[su] <= e_min) begin : sct
                    reg [7:0] smr, scr, ssr, rsr, tsr, rdr; reg [2:0] txst, rxst; reg [3:0] txbit, rxbit, txc, rxc;
                    reg txpar, rxpar, rxv, tx; reg [1:0] cs; reg [63:0] ev; reg [16:0] stp; reg restart; reg [7:0] tdr;
                    smr = s_smr[su]; scr = s_scr[su]; ssr = s_ssr[su]; rsr = s_rsr[su]; tsr = s_tsr[su]; rdr = s_rdr[su]; tdr = s_tdr[su];
                    txst = s_txst[su]; rxst = s_rxst[su]; txbit = s_txbit[su]; rxbit = s_rxbit[su]; txc = s_txc[su]; rxc = s_rxc[su];
                    txpar = s_txpar[su]; rxpar = s_rxpar[su]; rxv = s_rxv[su]; tx = sci_tx[su]; cs = s_cs[su]; ev = s_ev[su]; stp = s_step[su];
                    restart = 1'b0;
                    if (cs[0]) begin                                    // tx_async_tick
                        txc = txc + 4'd1;
                        if (txc == 4'd0) case (txst)
                        ST_START: begin tx = 1'b0; txst = ST_BIT; txbit = smr[6] ? 4'd7 : 4'd8; end
                        ST_BIT: begin
                            txpar = txpar ^ tsr[0]; tx = tsr[0]; tsr = tsr >> 1; txbit = txbit - 4'd1;
                            if (txbit == 4'd0) begin
                                if (smr[5]) begin txst = ST_PARITY; txbit = 4'd1; end
                                else begin txst = ST_STOP; txbit = smr[3] ? 4'd2 : 4'd1; end
                            end
                        end
                        ST_PARITY: begin tx = txpar; txst = ST_STOP; txbit = smr[3] ? 4'd2 : 4'd1; end
                        ST_STOP: begin
                            tx = 1'b1; txbit = txbit - 4'd1;
                            if (txbit == 4'd0) begin
                                if (!ssr[7]) begin              // tx_start, the clock runs on
                                    ssr[7] = 1'b1; tsr = tdr; txpar = !smr[4];
                                    if (scr[7]) pending[svec(su, 2)] <= 1'b1;
                                    txst = ST_START; txbit = 4'd1;
                                end else begin txst = ST_LAST; txbit = 4'd0; end
                            end
                        end
                        ST_LAST: begin
                            txst = ST_IDLE; txbit = 4'd0;
                            cs[0] = 1'b0; if (cs == 2'd0) begin ev = 64'd0; stp = 17'd0; end
                            tx = 1'b1;
                            if (scr[2]) pending[svec(su, 3)] <= 1'b1;
                            if (scr[5] && !ssr[7]) begin        // tx_start: clock_start(TX)
                                ssr[7] = 1'b1; tsr = tdr; txpar = !smr[4];
                                if (scr[7]) pending[svec(su, 2)] <= 1'b1;
                                txst = ST_START; txbit = 4'd1;
                                txc = 4'd15; cs[0] = 1'b1;
                                if (cs == 2'b01) begin stp = sdiv(smr, s_brr[su]); restart = 1'b1; end
                            end else ssr[2] = 1'b1;
                        end
                        default: ;
                        endcase
                    end
                    if (cs[1]) begin                                    // rx_async_tick
                        rxc = rxc + 4'd1;
                        if (rxc == 4'd8) case (rxst)
                        ST_START: if (rxv) begin
                                rxst = ST_IDLE; cs[1] = 1'b0; if (cs == 2'd0) begin ev = 64'd0; stp = 17'd0; end
                            end else begin rxst = ST_BIT; rxbit = smr[6] ? 4'd7 : 4'd8; end
                        ST_BIT: begin
                            rsr = rsr >> 1;
                            if (rxv) begin rxpar = !rxpar; rsr = rsr | (smr[7:6] == 2'b01 ? 8'h40 : 8'h80); end
                            rxbit = rxbit - 4'd1;
                            if (rxbit == 4'd0) begin rxst = smr[5] ? ST_PARITY : ST_STOP; rxbit = 4'd1; end
                        end
                        ST_PARITY: begin rxpar = rxpar ^ rxv; rxst = ST_STOP; rxbit = 4'd1; end
                        ST_STOP: begin
                            if (!rxv) ssr[4] = 1'b1; else if (smr[5] && rxpar) ssr[3] = 1'b1;
                            // rx_done
                            if (!ssr[4]) begin
                                if (smr[5] && rxpar) ssr[3] = 1'b1;
                                else if (ssr[6]) ssr[5] = 1'b1;
                                else begin ssr[6] = 1'b1; rdr = rsr; end
                            end
                            if (scr[6]) begin
                                if (ssr[5] | ssr[4] | ssr[3]) pending[svec(su, 0)] <= 1'b1; else pending[svec(su, 1)] <= 1'b1;
                            end
                            rxst = ST_IDLE; cs[1] = 1'b0; if (cs == 2'd0) begin ev = 64'd0; stp = 17'd0; end
                        end
                        default: ;
                        endcase
                    end
                    if (cs != 2'd0) begin if (stp != 17'd0) ev = ev + 64'(stp); else ev = 64'd0; end
                    else ev = 64'd0;
                    s_ssr[su] <= ssr; s_rsr[su] <= rsr; s_tsr[su] <= tsr; s_rdr[su] <= rdr;
                    s_txst[su] <= txst; s_rxst[su] <= rxst; s_txbit[su] <= txbit; s_rxbit[su] <= rxbit; s_txc[su] <= txc; s_rxc[su] <= rxc;
                    s_txpar[su] <= txpar; s_rxpar[su] <= rxpar; sci_tx[su] <= tx; s_cs[su] <= cs; s_ev[su] <= ev; s_step[su] <= stp;
                    // m_cpu->internal_update() ran inside: the rest happens at the current time
                    e_now <= 1'b1;
                    if (restart) begin cs_u <= su; cs_t <= e_lim; cs_add <= 1'b1; cs_ret <= su ? S_E1 : S_ES; st <= S_CS; su <= 1'b1; end
                    else if (su) st <= S_E1; else su <= 1'b1;
                end else begin
                    if (su) st <= S_E1; else su <= 1'b1;
                end
            end
            // clock_start's first event: (cs_t / step + 1) * step, plus step inside a tick (MAME adds it after the ticks)
            S_CS: begin cs_x <= cs_t; cs_r <= 64'd0; cs_i <= 7'd64; st <= S_CSD; end
            S_CSD: begin : csd
                reg [64:0] r;
                r = {cs_r, cs_x[63]};
                if (r >= {48'd0, s_step[cs_u]}) r = r - {48'd0, s_step[cs_u]};
                cs_r <= r[63:0]; cs_x <= cs_x << 1; cs_i <= cs_i - 7'd1;
                if (cs_i == 7'd1) begin
                    s_ev[cs_u] <= cs_t - r[63:0] + 64'(s_step[cs_u]) + (cs_add ? 64'(s_step[cs_u]) : 64'd0);
                    st <= cs_ret;
                end
            end
            // ---------------------------------------------------- time-slice boundary
            S_B0: begin
                // the events before the boundary (MAME's time slice ends at bnd_t; an event at bnd_t itself waits
                // for the next slice), then the line write
                e_lim <= bnd_t - 64'd1; e_now <= 1'b0; e_from_acc <= 1'b1; ret_e <= S_B2; st <= S_E0;
            end
            S_B2: begin
                // the line write at bnd_t; after it the next slice starts with internal_update(bnd_t)
                e_lim <= bnd_t; e_now <= 1'b1; e_from_acc <= 1'b1; ret_e <= S_B1;
                if (bnd_rx) begin : rxw
                    reg u; reg go; u = bnd_u; go = 1'b0;
                    if (bnd_s != s_rxv[u] && s_cs[u][1] && (s_rxc[u] == 4'd1 || s_rxc[u] == 4'd15)) s_rxc[u] <= 4'd0;
                    if (s_rxst[u] == ST_IDLE && !s_smr[u][7] && s_scr[u][4] && s_rxv[u] && !bnd_s) begin
                        // rx_start: clock_start(RX) at now_as_cycles = bnd_t
                        s_rxpar[u] <= !s_smr[u][4]; s_rsr[u] <= 8'h00; s_rxst[u] <= ST_START; s_rxbit[u] <= 4'd1;
                        if (!s_cs[u][1]) begin
                            s_rxc[u] <= 4'd15; s_cs[u] <= s_cs[u] | 2'b10;
                            if (s_cs[u] == 2'b00) begin
                                s_step[u] <= sdiv(s_smr[u], s_brr[u]);
                                cs_u <= u; cs_t <= bnd_t; cs_add <= 1'b0; cs_ret <= S_E0; go = 1'b1;
                            end
                        end
                    end
                    s_rxv[u] <= bnd_s;
                    st <= go ? S_CS : S_E0;
                end else st <= S_E0;
            end
            S_B1: begin bnd_ack <= 1'b1; st <= S_IDLE; end
            S_E1: begin
                // device ev_dev: its events up to e_min (update_counter, recalc_event at the event time)
                if (ev_dev == 3'd5) st <= S_E0;
                else if (t_ev[ev_dev] != 64'd0 && e_min >= t_ev[ev_dev]) begin
                    ch <= ev_dev; u_time <= t_ev[ev_dev]; r_time <= t_ev[ev_dev]; r_update_cpu <= 1'b0;
                    ret_u <= S_R; ret_r <= S_E1; st <= S_U0;
                end else ev_dev <= ev_dev + 3'd1;
            end
            default: st <= S_IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
