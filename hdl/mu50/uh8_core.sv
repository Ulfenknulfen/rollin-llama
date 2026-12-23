// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// uh8_core.sv: a compact H8/300H for the MU50, micro-coded from MAME's h8.lst
// by mkh8u.py (uh8_ucode.hex, uh8_dec1/2.hex, uh8_help.svh, uh8_dec.svh).
// Same module name and ports as the generated h8h_core.sv (which is exact but
// too big for the FPGA): one is swapped for the other.
//
// One micro-op a clock out of a 4 K x 64 ROM; fields:
//   [63:58] op  [57:53] dst  [52:48] a  [47:43] b  [31:0] imm
// Operands: T0-T7, PC, NPC, TMP1, TMP2, PIR, IR0-IR4, CCR, the taken vector,
// q, r, the bus data (16 / 8 bits), the divider's quotient and remainder,
// imm, SYSCR, 0. The ER file is R[0..15] (16-bit halves, as h8.cpp keeps it),
// indexed by (operand >> imm) & 15. Virtual time moves only where MAME's does:
// a memory access +2 states when it goes out, internal(n) +n+1 (VCY).
// Instruction boundary (FIN): a pending interrupt (irq_vector) when the
// handler allows it, else the prefetched word; then two table look-ups
// (inst_state -> micro-op address) and the handler runs.
// =============================================================================
module h8h_core (
    input  wire        clk, rst,
    output reg         b_req,
    output reg  [1:0]  b_kind,
    output reg  [23:0] b_addr_o,
    output reg  [15:0] b_wdata_o,
    input  wire        b_ack,
    input  wire [15:0] b_rdata,
    output reg  [63:0] vcyc,
    input  wire [7:0]  irq_vector,
    output reg         irq_ack,
    output reg  [7:0]  irq_ack_vec,
    output reg         filt_upd,
    output wire [7:0]  ccr,
    input  wire [7:0]  syscr,
    output reg         illegal,
    output reg         tr_v,
    output reg  [23:0] tr_pc,
    output reg  [63:0] tr_cyc,
    output wire [255:0] tr_regs
);
    // ---------------------------------------------------------------- state
    reg [31:0] T [0:7];
    reg [31:0] PC, NPC, TMP1, TMP2, Q, Rr, DQ, DR, ST;
    reg [15:0] PIR, IR0, IR1, IR2, IR3, IR4, BUSD;
    reg [7:0]  CCR, TVEC;
    reg [15:0] R [0:15];
    reg        done_state;
    assign ccr = CCR;
    genvar gi;
    generate for (gi = 0; gi < 8; gi = gi + 1) begin : g_tr
        assign tr_regs[gi * 32 +: 32] = {R[gi + 8], R[gi]};
    end endgenerate
    reg [31:0] inst_state;

    // ---------------------------------------------------------------- micro-code and decode tables
    (* rom_style = "block" *) reg [63:0] ucode [0:4095];
    (* rom_style = "block" *) reg [15:0] dec1 [0:8191];
    (* rom_style = "block" *) reg [11:0] dec2 [0:255];
    initial begin
        $readmemh("uh8_ucode.hex", ucode);
        $readmemh("uh8_dec1.hex", dec1);
        $readmemh("uh8_dec2.hex", dec2);
    end
`include "uh8_dec.svh"
    reg [11:0] rom_a; reg [63:0] u;                     // u: the micro-op at upc (rom_a last clock)
    always @(posedge clk) u <= ucode[rom_a];
    reg [12:0] d1_a; reg [15:0] d1_q; reg [7:0] d2_a; reg [11:0] d2_q;
    always @(posedge clk) begin d1_q <= dec1[d1_a]; d2_q <= dec2[d2_a]; end

    wire [5:0]  u_op  = u[63:58];
    wire [4:0]  u_dst = u[57:53], u_a = u[52:48], u_b = u[47:43];
    wire [31:0] u_imm = u[31:0];
    localparam [5:0] NOP = 0, MOV = 1, ADD = 2, SUB = 3, AND_ = 4, OR_ = 5, XOR_ = 6, SHL = 7, SHR = 8, MUL = 9,
                     NOT_ = 10, LNOT = 11, NEG = 12, EQ = 13, NE = 14, LTU = 15, GTU = 16, LEU = 17, GEU = 18,
                     LAND = 19, LOR = 20, S8 = 21, S16 = 22, U8 = 23, U16 = 24, SLT = 25,
                     RD8 = 26, RD16 = 27, RD32 = 28, WR8 = 29, WR16 = 30, WR32 = 31, HELP = 32, NZV = 33,
                     BZ = 34, J = 35, BUS = 36, VCY = 37, DIVU = 38, DIVS = 39, FIN = 40, STATE = 41,
                     IRQACK = 42, FILT = 43, IRQSETUP = 44, ILL = 45, DONE = 46;

    // ---------------------------------------------------------------- operands
    function automatic [31:0] src(input [4:0] s);
        case (s)
        5'd0, 5'd1, 5'd2, 5'd3, 5'd4, 5'd5, 5'd6, 5'd7: src = T[s[2:0]];
        5'd8:  src = PC;   5'd9:  src = NPC;  5'd10: src = TMP1; 5'd11: src = TMP2;
        5'd12: src = {16'd0, PIR}; 5'd13: src = {16'd0, IR0}; 5'd14: src = {16'd0, IR1};
        5'd15: src = {16'd0, IR2}; 5'd16: src = {16'd0, IR3}; 5'd17: src = {16'd0, IR4};
        5'd18: src = {24'd0, CCR}; 5'd19: src = {24'd0, TVEC};
        5'd20: src = Q;    5'd21: src = Rr;   5'd22: src = {16'd0, BUSD};
        5'd23: src = DQ;   5'd24: src = DR;   5'd25: src = u_imm;
        5'd26: src = {24'd0, syscr};          5'd28: src = {24'd0, BUSD[7:0]};
        default: src = 32'd0;
        endcase
    endfunction
    wire [31:0] va = src(u_a), vb = src(u_b);
    wire [3:0]  ridx = 4'(va >> u_imm[4:0]);
    wire [31:0] rd8  = {24'd0, ridx[3] ? R[{1'b0, ridx[2:0]}][7:0] : R[{1'b0, ridx[2:0]}][15:8]};
    wire [31:0] rd16 = {16'd0, R[ridx]};
    wire [31:0] rd32 = {R[{1'b1, ridx[2:0]}], R[{1'b0, ridx[2:0]}]};

    // ---------------------------------------------------------------- the ALU (and the flag helpers on t_CCR)
    reg [7:0]  t_CCR;
    reg [31:0] alu;
    reg [31:0] ha, hb, hres; reg [5:0] hsel;
`include "h8h_helpers.svh"
    always @(*) begin
        t_CCR = CCR; ha = va; hb = (u_b == 5'd25) ? {8'd0, u_imm[23:0]} : vb; hsel = u_imm[29:24]; hres = 32'd0;
        if (u_a == 5'd25) ha = {8'd0, u_imm[23:0]};
        alu = 32'd0;
        case (u_op)
        MOV:  alu = va;
        ADD:  alu = va + vb;
        SUB:  alu = va - vb;
        AND_: alu = va & vb;
        OR_:  alu = va | vb;
        XOR_: alu = va ^ vb;
        SHL:  alu = (vb >= 32) ? 32'd0 : va << vb[4:0];
        SHR:  alu = (vb >= 32) ? 32'd0 : va >> vb[4:0];
        // MUL only ever sees 8/16-bit values, sign- or zero-extended (mulxs/mulxu,
        // vector*4): the low 32 bits of the product are those of an 18x18 one,
        // a single DSP instead of a cascade of four
        MUL:  alu = 32'($signed(va[17:0]) * $signed(vb[17:0]));
        NOT_: alu = ~va;
        LNOT: alu = {31'd0, va == 32'd0};
        NEG:  alu = -va;
        EQ:   alu = {31'd0, va == vb};
        NE:   alu = {31'd0, va != vb};
        LTU:  alu = {31'd0, va < vb};
        GTU:  alu = {31'd0, va > vb};
        LEU:  alu = {31'd0, va <= vb};
        GEU:  alu = {31'd0, va >= vb};
        LAND: alu = {31'd0, (va != 0) && (vb != 0)};
        LOR:  alu = {31'd0, (va != 0) || (vb != 0)};
        S8:   alu = {{24{va[7]}}, va[7:0]};
        S16:  alu = {{16{va[15]}}, va[15:0]};
        U8:   alu = {24'd0, va[7:0]};
        U16:  alu = {16'd0, va[15:0]};
        SLT:  alu = {31'd0, $signed(va) < $signed(vb)};
        RD8:  alu = rd8;
        RD16: alu = rd16;
        RD32: alu = rd32;
        HELP: begin
`include "uh8_help.svh"
                  alu = hres;
              end
        NZV:  case (u_imm[2:0])
                  3'd0: set_nzv8(va);
                  3'd1: set_nzv16(va);
                  3'd2: set_nzv32(va);
                  3'd3: set_nz16(va);
                  default: set_nz32(va);
              endcase
        default: ;
        endcase
    end

    // ---------------------------------------------------------------- the divider (u32 / u32, restoring)
    reg        dv_busy; reg [5:0] dv_n; reg [63:0] dv_rem; reg [31:0] dv_b;

    // ---------------------------------------------------------------- the sequencer
    localparam [2:0] P_RESET = 0, P_D1 = 1, P_D2 = 2, P_D3 = 3, P_EXEC = 4, P_BUS = 5, P_DIV = 6, P_HALT = 7;
    reg [2:0]  ph;
    reg [11:0] upc;
    reg        issued;
    // the next micro-op address (the ROM reads it at the clock edge)
    wire       op_waits = (u_op == BUS) || (u_op == DIVU) || (u_op == DIVS) || (u_op == FIN) || (u_op == ILL);
    always @(*) begin
        rom_a = upc;
        if (ph == P_D2 && !d1_q[15]) rom_a = d1_q[11:0];
        else if (ph == P_D3) rom_a = d2_q;
        else if (ph == P_EXEC && !op_waits) begin
            if (u_op == J || (u_op == BZ && va == 32'd0)) rom_a = u_imm[11:0];
            else rom_a = upc + 12'd1;
        end else if ((ph == P_BUS && b_ack) || (ph == P_DIV && !dv_busy)) rom_a = upc + 12'd1;
    end
    // decode addresses: L1 from inst_state, L2 from L1's base + the masked low bits
    function automatic [7:0] pext(input [7:0] v, input [7:0] m);
        integer i, k;
        begin pext = 8'd0; k = 0; for (i = 0; i < 8; i = i + 1) if (m[i]) begin pext[k] = v[i]; k = k + 1; end end
    endfunction
    // FIN: the next inst_state (prefetch_done's choice, the handler's own state, or the prefetched word)
    wire        fin_irq = u_imm[1] && !u_imm[0] && irq_vector != 8'd0;
    wire [31:0] fin_next = fin_irq ? 32'h00010001 : (!u_imm[1] && done_state) ? ST : {16'd0, PIR};
    wire        at_fin = (ph == P_EXEC) && (u_op == FIN);
    wire [31:0] dec_st = at_fin ? fin_next : inst_state;
    always @(*) begin
        d1_a = {pagemap(dec_st[23:16]), dec_st[15:8]};   // looked up in the FIN clock itself
        d2_a = d1_q[7:0] + pext(inst_state[7:0], decmask(d1_q[10:8]));
    end

    task automatic wr_dst(input [4:0] d, input [31:0] v);
        case (d)
        5'd0, 5'd1, 5'd2, 5'd3, 5'd4, 5'd5, 5'd6, 5'd7: T[d[2:0]] <= v;
        5'd8:  PC <= v;   5'd9:  NPC <= v;  5'd10: TMP1 <= v; 5'd11: TMP2 <= v;
        5'd12: PIR <= v[15:0]; 5'd13: IR0 <= v[15:0]; 5'd14: IR1 <= v[15:0];
        5'd15: IR2 <= v[15:0]; 5'd16: IR3 <= v[15:0]; 5'd17: IR4 <= v[15:0];
        5'd18: CCR <= v[7:0]; 5'd19: TVEC <= v[7:0];
        5'd20: Q <= v;    5'd21: Rr <= v;
        default: ;
        endcase
    endtask

    integer i;
    always @(posedge clk) begin
        irq_ack <= 1'b0; filt_upd <= 1'b0; tr_v <= 1'b0;
        if (rst) begin
            ph <= P_RESET; b_req <= 1'b0; vcyc <= 64'd0; illegal <= 1'b0; dv_busy <= 1'b0; upc <= 12'd0;
            CCR <= 8'h00; PC <= 0; NPC <= 0; TMP1 <= 0; TMP2 <= 0; PIR <= 0; Q <= 0; Rr <= 0; DQ <= 0; DR <= 0;
            IR0 <= 0; IR1 <= 0; IR2 <= 0; IR3 <= 0; IR4 <= 0; TVEC <= 0; done_state <= 1'b0; BUSD <= 0;
            for (i = 0; i < 16; i = i + 1) R[i] <= 16'd0;
            for (i = 0; i < 8; i = i + 1) T[i] <= 32'd0;
        end else begin
            if (dv_busy) begin : dstep
                reg [63:0] t;
                t = dv_rem << 1;
                if (t[63:32] >= dv_b) begin t[63:32] = t[63:32] - dv_b; t[0] = 1'b1; end
                dv_rem <= t; dv_n <= dv_n - 6'd1;
                if (dv_n == 6'd1) begin dv_busy <= 1'b0; DQ <= t[31:0]; DR <= t[63:32]; end
            end
            case (ph)
            P_RESET: begin inst_state <= 32'h00010000; ph <= P_D1; end
            P_D1: ph <= P_D2;                            // after reset: d1_a is on the L1 table
            P_D2: begin                                  // d1_q: a handler (rom_a = it), or an L2 look-up
                if (inst_state < 32'h10000) begin tr_v <= 1'b1; tr_pc <= NPC[23:0]; tr_cyc <= vcyc; end
                if (!d1_q[15]) begin upc <= d1_q[11:0]; ph <= P_EXEC; end
                else ph <= P_D3;
            end
            P_D3: begin upc <= d2_q; ph <= P_EXEC; end
            P_EXEC: begin
                upc <= rom_a;
                case (u_op)
                NOP, J, BZ: ;
                WR8: begin : w8
                    reg [3:0] k; k = 4'(va >> u_imm[4:0]);
                    if (k[3]) R[{1'b0, k[2:0]}][7:0] <= vb[7:0]; else R[{1'b0, k[2:0]}][15:8] <= vb[7:0];
                end
                WR16: R[4'(va >> u_imm[4:0])] <= vb[15:0];
                WR32: begin : w32
                    reg [3:0] k; k = 4'(va >> u_imm[4:0]);
                    R[{1'b0, k[2:0]}] <= vb[15:0]; R[{1'b1, k[2:0]}] <= vb[31:16];
                end
                HELP: begin CCR <= t_CCR; wr_dst(u_dst, alu); end
                NZV:  CCR <= t_CCR;
                BUS: begin                              // imm[3]: NPC = PC & 0xffffff first
                    if (u_imm[3]) NPC <= PC & 32'h00ffffff;
                    vcyc <= vcyc + 64'd2;
                    b_req <= 1'b1; b_kind <= u_imm[1:0]; b_addr_o <= va[23:0]; b_wdata_o <= vb[15:0];
                    ph <= P_BUS;
                end
                VCY:  vcyc <= vcyc + {32'd0, u_imm};
                DIVU: begin dv_busy <= 1'b1; dv_n <= 6'd32; dv_rem <= {32'd0, TMP1}; dv_b <= TMP2; ph <= P_DIV; end
                DIVS: begin dv_busy <= 1'b1; dv_n <= 6'd32; dv_rem <= {32'd0, TMP1[31] ? -TMP1 : TMP1};
                            dv_b <= TMP2[31] ? -TMP2 : TMP2; ph <= P_DIV; end
                STATE: begin ST <= va; done_state <= 1'b1; end
                DONE: begin                             // prefetch_done(): MAME picks the next state now
                    if (u_imm[0] == 1'b0 && irq_vector != 8'd0) begin ST <= 32'h00010001; TVEC <= irq_vector; end
                    else begin ST <= {16'd0, PIR}; IR0 <= PIR; end
                    done_state <= 1'b1;
                end
                IRQACK: begin irq_ack <= 1'b1; irq_ack_vec <= TVEC; end
                FILT: filt_upd <= 1'b1;
                IRQSETUP: CCR <= CCR | (syscr[3] ? 8'h80 : 8'hc0);
                FIN: begin                              // end of the handler; imm[1]: prefetch_done() first (imm[0]: no irq)
                    done_state <= 1'b0;
                    inst_state <= fin_next;
                    if (fin_irq) TVEC <= irq_vector;
                    else if (u_imm[1] || !done_state) IR0 <= PIR;
                    ph <= P_D2;                         // the L1 look-up ran in this clock
                end
                ILL: begin illegal <= 1'b1; ph <= P_HALT;
`ifndef SYNTHESIS
                    $display("uh8: illegal at upc %0d, inst_state %06x, PC %06x, d1_q %04x", upc, inst_state, PC, d1_q);
`endif
                end
                default: wr_dst(u_dst, alu);            // ALU ops and register reads
                endcase
            end
            P_BUS: if (b_ack) begin
                b_req <= 1'b0; BUSD <= b_rdata; upc <= rom_a; ph <= P_EXEC;
                // the data straight to dst, and imm[2]: PC += 2 (a fetch)
                if (u_dst != 5'd31) wr_dst(u_dst, b_kind == 2'd1 ? {24'd0, b_rdata[7:0]} : {16'd0, b_rdata});
                if (u_imm[2]) PC <= PC + 32'd2;
            end
            P_DIV: if (!dv_busy) begin upc <= rom_a; ph <= P_EXEC; end
            default: ;                                   // P_HALT
            endcase
        end
    end
endmodule
`default_nettype wire
