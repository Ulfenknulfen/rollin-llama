// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// h83003_io.sv: the H8/3003 on-chip peripherals the MU50 program uses, as
// MAME models them (src/devices/cpu/h8, Olivier Galibert): the interrupt
// controller (h8h_intc), the five 16-bit timer channels (h8h_timer16_channel,
// 2 TGR + 2 TBR each, interrupt bases 24/28/32/36/40) and SYSCR. The other
// units come in through `inj_*` (internal_interrupt / clear_interrupt from
// outside) for now.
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
    input  wire        inj_set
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
    // update_irq_state: the pending vector of the highest level, ties to the lower vector
    always @(*) begin : sel
        integer v, lvl, best, pri, s;
        reg [63:0] p;
        p = pending;
        p[19:12] = isr & ier;
        best = -1; irq_vector = 8'd0;
        for (v = 0; v < 64; v = v + 1) if (p[v]) begin
            if (v == 7) pri = 2;
            else begin s = slot_of(v); pri = (s < 0) ? 0 : ((icr >> (s ^ 7)) & 1); end
            if (pri >= icr_filter && pri > best) begin best = pri; irq_vector = v[7:0]; end
        end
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

    // ---------------------------------------------------------------- sequencer
    // operations: U = update_counter(ch, time), R = recalc_event(ch, time),
    // E = run the events up to `now`
    localparam [4:0] S_IDLE = 0, S_ACC = 1, S_U0 = 2, S_U1 = 3, S_UMOD = 4, S_U2 = 5, S_R = 6, S_E0 = 7, S_E1 = 8,
                     S_DONE = 9, S_TSTR = 10, S_T1 = 11, S_POST = 12, S_T2 = 13;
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
                  io_addr == 8'hf2 || io_addr == 8'hf4 || io_addr == 8'hf5 || io_addr == 8'hf6 || io_addr == 8'hf8 || io_addr == 8'hf9;

    // a 16-bit register of the timers read as a byte or a word (big-endian bus)
    function automatic [15:0] rd16(input [15:0] v); rd16 = v; endfunction

    integer i;
    always @(posedge clk) begin
        io_ack <= 1'b0; sync_ack <= 1'b0;
        if (rst) begin
            st <= S_IDLE; pending <= 64'd0; ier <= 8'd0; isr <= 8'h01; iscr <= 8'd0; irq_input <= 8'h01; icr <= 24'd0;
            icr_filter <= 2'd2; syscr <= 8'h09; tstr <= 8'he0;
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
                else if (sync_req && !sync_ack) begin e_from_acc <= 1'b0; st <= S_E0; end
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
                end else begin
                    st <= S_DONE;
                    case (io_addr)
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
            S_R: begin : rc
                reg [16:0] cyc; reg [31:0] delay, nd; reg [15:0] tcnt, cmp; integer k; reg [63:0] ev;
                if (!t_act[ch] || !t_div1[ch]) begin
                    ev = 64'd0;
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
                    if (delay != 32'hffffffff)
                        ev = ((((r_time + (64'd1 << t_div[ch])) >> t_div[ch]) + 64'(delay) - 64'd1) << t_div[ch]);
                    else ev = 64'd0;
                end
                r_changed <= (ev != t_ev[ch]);
                t_ev[ch] <= ev;
                if (r_update_cpu && ev != t_ev[ch]) begin e_from_acc <= 1'b1; ret_e <= ret_r; st <= S_E0; end
                else st <= ret_r;
            end
            // ---------------------------------------------------- internal_update: events <= now
            S_E0: begin : e0
                reg [63:0] m; integer d;
                m = 64'd0;
                for (d = 0; d < 5; d = d + 1) if (t_ev[d] != 64'd0 && (m == 64'd0 || t_ev[d] < m)) m = t_ev[d];
                if (m == 64'd0 || m > now) begin
                    if (e_from_acc) begin e_from_acc <= 1'b0; st <= ret_e; end
                    else begin sync_ack <= 1'b1; st <= S_IDLE; end
                end else begin e_min <= m; ev_dev <= 3'd0; st <= S_E1; end
            end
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
