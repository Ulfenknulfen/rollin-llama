// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// swp00_meg.sv: the effects half of the SWP00 (reverb, chorus, variation),
// executing the microcode mkmeg.py assembles from MAME's effects code. The
// semantics of every op are sim/mu50/meg_interp.h's; tb_meg.cpp checks this
// module against it (and the interpreter is checked against the model).
//
// One frame per `go`: the seven AWM2 buses go into r1..r7, the program runs
// from word 0 to END, out_l/out_r are r8/r9 >> 6 clamped to 18 bits.
//
// Pipeline: the microcode word is read from block RAM a clock ahead (F); the
// issue stage (I) reads its operands from the register file (LUTRAM,
// asynchronous), checks the scoreboard and
//   - ALU ops: computes and writes back in the same clock;
//   - multiplies (MUL, MULV, MULU, MAC, MACZ): a 3-stage pipe that writes back
//     (or accumulates) three clocks later; ACCSH waits for the pipe to drain;
//   - memory ops (MRD, MWR): into the in-order request queue; read data comes
//     back in order and is written to its destination register.
// One register-file write port: the memory return has priority, then the
// multiplier; an ALU op is held while either writes. Every value has its own
// register (SSA), so a busy bit per register is the whole hazard check.
//
// Memory port: m_valid/m_ready request (m_we, m_buf 0 rev / 1 cho / 2 var,
// m_addr word index within the buffer, m_wdata); reads answer in order with
// r_valid/r_data (r_ready back-pressure).
// =============================================================================
module swp00_meg #(parameter UCODE = "meg_ucode.hex", parameter integer NWORDS = 1024) (
    input  wire        clk, rst,
    // register port (0x004, 0x180..0x37f), idle only
    input  wire        wr_v,
    input  wire [10:0] wr_addr,
    input  wire [7:0]  wr_data,
    // frame
    input  wire        go,
    input  wire signed [31:0] i_dry_l, i_dry_r, i_rev, i_cho_l, i_cho_r, i_var_l, i_var_r,
    output wire        busy,
    output reg         done,
    output reg  signed [17:0] out_l, out_r,
    // delay memory
    output wire        m_valid,
    input  wire        m_ready,
    output wire        m_we,
    output wire [1:0]  m_buf,
    output wire [16:0] m_addr,
    output wire [31:0] m_wdata,
    input  wire        r_valid,
    output wire        r_ready,
    input  wire [31:0] r_data,
    // diagnostics: clocks of the last frame, stall counts
    output reg  [15:0] frame_clks
);
    localparam [5:0] O_NOP = 0, O_MUL = 1, O_MULV = 2, O_ADD = 3, O_SUB = 4, O_LDC = 5, O_LDI = 6, O_ANDM = 7,
                     O_SHL = 8, O_ASR = 9, O_LSR = 10, O_LSAT = 11, O_SAT18 = 12, O_GSTEP = 13, O_LWRAP = 14,
                     O_LWRAPK = 15, O_ALFOB = 16, O_MULU = 17, O_MACZ = 18, O_MAC = 19, O_ACCSH = 20, O_MRD = 21,
                     O_MWR = 22, O_JEQ = 23, O_JMP = 24, O_END = 25, O_LDR = 26, O_ADDI = 27, O_MOV = 28;

    // ---------------------------------------------------------------- state
    reg [15:0] cst [0:191];
    reg [15:0] offs [0:63];
    reg [7:0]  control;
    reg [16:0] bufoff;
    (* ram_style = "distributed" *) reg [31:0] R [0:511];
    reg [511:0] pend;                                   // busy bit per register

    // microcode
    (* rom_style = "block" *) reg [56:0] ucode [0:NWORDS-1];
    initial $readmemh(UCODE, ucode);
    reg [9:0]  pc;                                      // address of the word being fetched
    reg [56:0] iw;                                      // word at the issue stage
    reg        iw_v;

    // ---------------------------------------------------------------- frame control
    localparam [2:0] S_IDLE = 0, S_LOAD = 1, S_RUN = 2, S_END = 3, S_OUT = 4;
    reg [2:0]  st;
    reg [2:0]  ld_i;
    assign busy = (st != S_IDLE);

    // ---------------------------------------------------------------- helpers
    function automatic signed [31:0] rext(input [15:0] c);
        reg [9:0] v;
        begin v = c[9:0]; rext = (v > 10'h200) ? {{22{1'b1}}, v} : {22'd0, v}; end
    endfunction
    function automatic [31:0] lwrap(input [31:0] ph, input [31:0] d);
        reg [31:0] p;
        begin p = (ph - (d << 13)) & 32'h7fffff; if (p[22]) p = p ^ 32'h7fffff; lwrap = p; end
    endfunction

    // ---------------------------------------------------------------- decode at issue
    wire [5:0]  op = iw[5:0];
    wire [8:0]  fd = iw[14:6], fa = iw[23:15], fb = iw[32:24];
    wire [7:0]  fk = iw[40:33];
    wire [15:0] fx = iw[56:41];
    wire signed [31:0] A = R[fa], B = R[fb];
    wire [15:0] ck = cst[fk];
    wire signed [31:0] rk = rext(ck);

    wire is_mul  = (op == O_MUL) || (op == O_MULV) || (op == O_MULU) || (op == O_MAC) || (op == O_MACZ);
    wire is_mem  = (op == O_MRD) || (op == O_MWR);
    wire uses_a  = !(op == O_NOP || op == O_LDC || op == O_LDI || op == O_GSTEP || op == O_LDR || op == O_MACZ ||
                     op == O_ACCSH || op == O_JEQ || op == O_JMP || op == O_END);
    wire uses_b  = (op == O_MULV) || (op == O_ADD) || (op == O_SUB) || (op == O_LWRAP) || (op == O_MULU) || (op == O_MAC);
    wire writes  = !(op == O_NOP || op == O_MACZ || op == O_MAC || op == O_MWR || op == O_JEQ || op == O_JMP || op == O_END) && fd != 9'd0;

    // the multiply pipe
    reg        p1_v, p2_v, p3_v;
    reg [1:0]  p1_kind, p2_kind, p3_kind;               // 0 write d, 1 mac, 2 macz
    reg [8:0]  p1_d, p2_d, p3_d;
    reg [4:0]  p1_sh, p2_sh, p3_sh;
    reg        p1_lo, p2_lo, p3_lo;                     // MULU: low 32 bits
    reg signed [32:0] p1_a, p1_b;
    reg signed [65:0] p2_p, p3_p;
    reg signed [63:0] acc;
    wire mul_pipe_mac = (p1_v && p1_kind != 2'd0) || (p2_v && p2_kind != 2'd0) || (p3_v && p3_kind != 2'd0);
    wire mul_wb = p3_v && p3_kind == 2'd0 && p3_d != 9'd0;
    reg  [31:0] mul_res;
    always @(*) mul_res = p3_lo ? p3_p[31:0] : 32'(p3_p >>> p3_sh);

    // memory: the in-order request queue from the issue stage, a unit that
    // serves it through a write-through cache (direct mapped, filled by writes
    // and by read misses: the reverb's 16 K words, chorus and variation 1 K
    // each; the reverb's taps reach furthest back, at 1 K it missed ~17 times a
    // sample, at 16 K ~7.5), and the PSRAM queue
    localparam integer QD = 16;
    reg [51:0] mq [0:QD-1];                             // {we, buf, addr, data (write) / dest (read)}
    reg [4:0]  mq_w, mq_r;
    wire [4:0] mq_n = mq_w - mq_r;
    wire       mq_full = (mq_n >= 5'(QD - 2));
    wire [51:0] mq_h = mq[mq_r[3:0]];
    wire        h_we = mq_h[51];
    wire [1:0]  h_buf = mq_h[50:49];
    wire [16:0] h_addr = mq_h[48:32] & ((h_buf == 2'd1) ? 17'h7fff : 17'h1ffff);
    wire [31:0] h_data = mq_h[31:0];
    // caches: the reverb's {valid, tag[2:0], data[31:0]} at addr[13:0]; chorus
    // and variation {valid, tag[6:0], data[31:0]} at {buf[1], addr[9:0]}
    (* ram_style = "block" *) reg [35:0] crev [0:16383];
    (* ram_style = "block" *) reg [39:0] coth [0:2047];
    initial begin for (int n = 0; n < 16384; n++) crev[n] = 36'd0; for (int n = 0; n < 2048; n++) coth[n] = 40'd0; end
    reg  [35:0] c_r; reg [39:0] c_o;
    wire        c_hit  = (h_buf == 2'd0) ? (c_r[35] && c_r[34:32] == h_addr[16:14]) : (c_o[39] && c_o[38:32] == h_addr[16:10]);
    wire [31:0] c_data = (h_buf == 2'd0) ? c_r[31:0] : c_o[31:0];
    // PSRAM queue
    reg [51:0] pq [0:7];
    reg [3:0]  pq_w, pq_r;
    wire       pq_full = (4'(pq_w - pq_r) >= 4'd7);
    // a read miss goes ahead of the queued writes unless one of them is to its
    // address (the writes keep their order among themselves)
    reg        rq_v; reg [51:0] rq;
    reg        rd_conf;
    always @(*) begin
        rd_conf = 1'b0;
        for (int n = 0; n < 8; n++)
            if (3'(n - pq_r[2:0]) < 3'(pq_w - pq_r) && pq[n][50:32] == rq[50:32]) rd_conf = 1'b1;
    end
    wire       sel_rd = rq_v && !rd_conf;
    assign m_valid = sel_rd || (pq_w != pq_r);
    assign {m_we, m_buf, m_addr, m_wdata} = sel_rd ? rq : pq[pq_r[2:0]];
    assign r_ready = 1'b1;
    // the unit
    localparam [1:0] U_IDLE = 0, U_LOOK = 1, U_WAIT = 2, U_RET = 3;
    reg [1:0]  u_st;
    reg [31:0] u_data;                                  // value to return
    reg        ret_v;                                   // u_data waits for the register port
    wire       mem_wb = ret_v && !mul_wb;
    wire       mem_idle = (mq_n == 0) && (u_st == U_IDLE) && !ret_v;
    // ---------------------------------------------------------------- hazards
    wire a_busy = uses_a && pend[fa];
    wire b_busy = uses_b && pend[fb];
    wire acc_busy = (op == O_ACCSH) && mul_pipe_mac;
    wire port_busy = writes && !is_mul && !is_mem && (mem_wb || mul_wb);
    wire q_busy = is_mem && mq_full;
    // the multiply pipe's write-back clock must be free of a returning read
    // (the read wins); a multiply that would collide waits a clock
    wire mul_slot_busy = 1'b0;
    wire stall = a_busy || b_busy || acc_busy || port_busy || q_busy || (op == O_END && (p1_v || p2_v || p3_v || !mem_idle || pend[8] || pend[9]));
    wire issue = (st == S_RUN) && iw_v && !stall;
    wire taken = issue && ((op == O_JMP) || (op == O_JEQ && control[7:6] == fk[1:0]));
    // the microcode ROM: one registered read with an enable (a block RAM)
    wire       u_ld = (st == S_LOAD && ld_i == 3'd6) || (issue && op != O_END);
    wire [9:0] u_a  = (st == S_LOAD) ? 10'd0 : taken ? fx[9:0] : pc;
    always @(posedge clk) if (u_ld) iw <= ucode[u_a];

    // ALU result
    reg [31:0] alu;
    always @(*) begin
        alu = 32'd0;
        case (op)
        O_ADD:   alu = A + B;
        O_SUB:   alu = A - B;
        O_LDC:   alu = {16'd0, ck};
        O_LDI:   alu = {{16{fx[15]}}, fx} << fk[4:0];
        O_ANDM:  alu = A & ((32'd1 << fk[4:0]) - 32'd1);
        O_SHL:   alu = A << fk[4:0];
        O_ASR:   alu = A >>> fk[4:0];
        O_LSR:   alu = $unsigned(A) >> fk[4:0];
        O_LSAT:  alu = (A < -32'sh400000) ? -32'sh400000 : (A >= 32'sh400000) ? 32'sh3fffff : A;
        O_SAT18: alu = (A <= -32'sh20000) ? -32'sh20000 : (A > 32'sh1ffff) ? 32'sh1ffff : A;
        O_GSTEP: alu = {25'd0, ck[6:0]} << ((ck[9:7] == 3'd7) ? 5'd15 : {2'd0, ck[9:7]});
        O_LWRAP: alu = lwrap(A, B);
        O_LWRAPK: alu = lwrap(A, {{16{fx[15]}}, fx});
        O_ALFOB: begin : alfob
            reg signed [31:0] bamp;
            bamp = ({22'd0, A[8:0]} | 32'h200) << A[12:9];
            bamp = bamp >>> 8;
            if (bamp <= -32'sh200) bamp = -32'sh1ff; else if (bamp >= 32'sh200) bamp = 32'sh200;
            alu = bamp;
        end
        O_ACCSH: alu = 32'(acc >>> fk[5:0]);
        O_LDR:   alu = rext(ck);
        O_ADDI:  alu = A + {{16{fx[15]}}, fx};
        O_MOV:   alu = A;
        default: alu = 32'd0;
        endcase
    end

    // ---------------------------------------------------------------- register file: one write port
    reg        rf_we; reg [8:0] rf_wa; reg [31:0] rf_wd;
    always @(*) begin
        rf_we = 1'b0; rf_wa = 9'd0; rf_wd = 32'd0;
        if (st == S_LOAD) begin
            rf_we = 1'b1; rf_wa = 9'(ld_i) + 9'd1;
            case (ld_i) 3'd0: rf_wd = i_dry_l; 3'd1: rf_wd = i_dry_r; 3'd2: rf_wd = i_rev; 3'd3: rf_wd = i_cho_l;
                        3'd4: rf_wd = i_cho_r; 3'd5: rf_wd = i_var_l; default: rf_wd = i_var_r; endcase
        end else if (mul_wb) begin rf_we = 1'b1; rf_wa = p3_d; rf_wd = mul_res; end
        else if (mem_wb) begin rf_we = 1'b1; rf_wa = h_data[8:0]; rf_wd = u_data; end
        else if (issue && writes && !is_mul && !is_mem && op != O_END) begin rf_we = 1'b1; rf_wa = fd; rf_wd = alu; end
    end
    always @(posedge clk) if (rf_we) R[rf_wa] <= rf_wd;
    reg signed [31:0] r8, r9;                           // copies of the two outputs
    always @(posedge clk) if (rf_we) begin if (rf_wa == 9'd8) r8 <= rf_wd; if (rf_wa == 9'd9) r9 <= rf_wd; end
    initial for (int n = 0; n < 512; n++) R[n] = 32'd0;
    initial begin for (int n = 0; n < 192; n++) cst[n] = 16'd0; for (int n = 0; n < 64; n++) offs[n] = 16'd0; end

    // ---------------------------------------------------------------- the machine
    reg [15:0] fclk;
    integer i;
    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            st <= S_IDLE; iw_v <= 1'b0; pend <= '0; control <= 8'd0; bufoff <= 17'd0;
            p1_v <= 1'b0; p2_v <= 1'b0; p3_v <= 1'b0; acc <= 0;
            mq_w <= 0; mq_r <= 0; pq_w <= 0; pq_r <= 0; u_st <= U_IDLE; ret_v <= 1'b0; rq_v <= 1'b0;
        end else begin
            // memory side: hand a request over, take back a read
            if (m_valid && m_ready) begin if (sel_rd) rq_v <= 1'b0; else pq_r <= pq_r + 4'd1; end
            // memory unit
            case (u_st)
            U_IDLE: if (mq_n != 0 && !ret_v) begin c_r <= crev[h_addr[13:0]]; c_o <= coth[{h_buf[1], h_addr[9:0]}]; u_st <= U_LOOK; end
            U_LOOK: begin
                if (h_we) begin
                    if (!pq_full) begin
                        if (h_buf == 2'd0) crev[h_addr[13:0]] <= {1'b1, h_addr[16:14], h_data};
                        else coth[{h_buf[1], h_addr[9:0]}] <= {1'b1, h_addr[16:10], h_data};
                        pq[pq_w[2:0]] <= {mq_h[51], h_buf, h_addr, mq_h[31:0]}; pq_w <= pq_w + 4'd1;
                        mq_r <= mq_r + 5'd1; u_st <= U_IDLE;
                    end
                end else if (c_hit) begin
                    u_data <= c_data; ret_v <= 1'b1; u_st <= U_RET;
                end else begin
                    rq <= {mq_h[51], h_buf, h_addr, mq_h[31:0]}; rq_v <= 1'b1; u_st <= U_WAIT;
                end
            end
            U_WAIT: if (r_valid) begin
                if (h_buf == 2'd0) crev[h_addr[13:0]] <= {1'b1, h_addr[16:14], r_data};
                else coth[{h_buf[1], h_addr[9:0]}] <= {1'b1, h_addr[16:10], r_data};
                u_data <= r_data; ret_v <= 1'b1; u_st <= U_RET;
            end
            U_RET: if (mem_wb) begin
                pend[h_data[8:0]] <= 1'b0; ret_v <= 1'b0; mq_r <= mq_r + 5'd1; u_st <= U_IDLE;
            end
            default: u_st <= U_IDLE;
            endcase

            // multiply pipe
            p2_v <= p1_v; p2_kind <= p1_kind; p2_d <= p1_d; p2_sh <= p1_sh; p2_lo <= p1_lo;
            p2_p <= p1_a * p1_b;
            p3_v <= p2_v; p3_kind <= p2_kind; p3_d <= p2_d; p3_sh <= p2_sh; p3_lo <= p2_lo; p3_p <= p2_p;
            if (p3_v) begin
                if (p3_kind == 2'd2) acc <= 0;
                else if (p3_kind == 2'd1) acc <= acc + 64'(p3_p);
                else if (p3_d != 9'd0) pend[p3_d] <= 1'b0;
            end
            p1_v <= 1'b0;

            case (st)
            S_IDLE: begin
                if (wr_v) begin
                    if (wr_addr == 11'h004) control <= wr_data;
                    else if (wr_addr >= 11'h180 && wr_addr <= 11'h1ff) begin
                        if (wr_addr[0]) offs[6'((wr_addr - 11'h180) >> 1)][7:0] <= wr_data;
                        else offs[6'((wr_addr - 11'h180) >> 1)][15:8] <= wr_data;
                    end else if (wr_addr >= 11'h200 && wr_addr <= 11'h37f) begin
                        if (wr_addr[0]) cst[8'((wr_addr - 11'h200) >> 1)][7:0] <= wr_data;
                        else cst[8'((wr_addr - 11'h200) >> 1)][15:8] <= wr_data;
                    end
                end
                if (go) begin st <= S_LOAD; ld_i <= 3'd0; fclk <= 16'd0; end
            end
            S_LOAD: begin
                // the buses into r1..r7 (memory returns and products never
                // target them), then the first word
                ld_i <= ld_i + 3'd1;
                if (ld_i == 3'd6) begin iw_v <= 1'b1; pc <= 10'd1; st <= S_RUN; end
            end
            S_RUN: begin
                if (issue) begin
                    if (op == O_END) begin
                        iw_v <= 1'b0; st <= S_OUT;
                    end else begin
                        // next word (or the jump target)
                        if (taken) pc <= fx[9:0] + 10'd1;
                        else pc <= pc + 10'd1;
                        if (is_mul) begin
                            p1_v <= 1'b1; p1_d <= fd; p1_sh <= fx[4:0]; p1_lo <= (op == O_MULU);
                            p1_kind <= (op == O_MAC) ? 2'd1 : (op == O_MACZ) ? 2'd2 : 2'd0;
                            p1_a <= (op == O_MULU) ? {1'b0, A} : {A[31], A};
                            p1_b <= (op == O_MUL) ? {rk[31], rk} : (op == O_MULU) ? {1'b0, B} : {B[31], B};
                            if (op != O_MAC && op != O_MACZ && fd != 9'd0) pend[fd] <= 1'b1;
                        end else if (op == O_MRD) begin
                            mq[mq_w[3:0]] <= {1'b0, fx[1:0], 17'(bufoff + offs[fk[5:0]] + A + {8'd0, fb}), 23'd0, fd};
                            mq_w <= mq_w + 5'd1;
                            pend[fd] <= 1'b1;
                        end else if (op == O_MWR) begin
                            mq[mq_w[3:0]] <= {1'b1, fx[1:0], 17'(bufoff + offs[fk[5:0]]), A};
                            mq_w <= mq_w + 5'd1;
                        end
                    end
                end
            end
            S_OUT: begin : outs
                reg signed [31:0] l, r;
                l = r8 >>> 6; r = r9 >>> 6;
                out_l <= (l < -32'sh20000) ? -18'sh20000 : (l > 32'sh1ffff) ? 18'sh1ffff : l[17:0];
                out_r <= (r < -32'sh20000) ? -18'sh20000 : (r > 32'sh1ffff) ? 18'sh1ffff : r[17:0];
                bufoff <= bufoff - 17'd1;
                frame_clks <= fclk;
                done <= 1'b1; st <= S_IDLE;
            end
            default: st <= S_IDLE;
            endcase
            if (st != S_IDLE) fclk <= fclk + 16'd1;
        end
    end
endmodule
`default_nettype wire
