// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// DSP48E1 — behavioral model for funcsim netlists, covering exactly the
// subset our synthesized designs use (verified by instantiation inventory;
// tb_dsp48e1.sv checks it against plain arithmetic):
//   USE_MULT=MULTIPLY, USE_SIMD=ONE48, no pattern detect, A_INPUT DIRECT,
//   ALUMODE 0000/0001/0010/0011 (add/sub forms, ALUMODEREG 0/1), CARRYIN as given, X/Y = M (OPMODE[3:0] = 0101),
//   Z from OPMODE[6:4]: 0, PCIN, P, C, PCIN>>>17, P>>>17 — the >>>17 forms are
//     the wide-multiply cascade the sc55mk2 netlist uses (5 instances),
//   B_INPUT DIRECT or CASCADE (BCIN), BREG 0/1/2 (INMODE[4] picks B1),
//   BCOUT per BCASCREG, pre-adder via USE_DPORT + INMODE[2] (AD = D + A2),
//   AREG 0/1/2 (INMODE[0] picks A1), ADREG/DREG/CREG/MREG/PREG each 0 or 1. OPMODE/ALUMODE/INMODE are
//   constants in our netlists, so their registers are not modelled.
// The stock Xilinx model produced wrong products under Verilator (mt32
// gate-level hash mismatch with structure exact); this model is plain
// two's-complement 25x18 -> 48 arithmetic with the register pipeline.
// =============================================================================
`timescale 1 ps / 1 ps

module DSP48E1 #(
    parameter integer ACASCREG = 1,
    parameter integer ADREG = 1,
    parameter integer ALUMODEREG = 1,
    parameter AUTORESET_PATDET = "NO_RESET",
    parameter A_INPUT = "DIRECT",
    parameter integer AREG = 1,
    parameter integer BCASCREG = 1,
    parameter integer BREG = 1,
    parameter B_INPUT = "DIRECT",
    parameter integer CARRYINREG = 1,
    parameter integer CARRYINSELREG = 1,
    parameter integer CREG = 1,
    parameter integer DREG = 1,
    parameter integer INMODEREG = 0,
    parameter [47:0] MASK = 48'h3FFFFFFFFFFF,
    parameter integer MREG = 1,
    parameter integer OPMODEREG = 0,
    parameter [47:0] PATTERN = 48'h000000000000,
    parameter integer PREG = 1,
    parameter SEL_MASK = "MASK",
    parameter SEL_PATTERN = "PATTERN",
    parameter USE_DPORT = "FALSE",
    parameter USE_MULT = "MULTIPLY",
    parameter USE_PATTERN_DETECT = "NO_PATDET",
    parameter USE_SIMD = "ONE48"
) (
    output [29:0] ACOUT,
    output [17:0] BCOUT,
    output        CARRYCASCOUT,
    output [3:0]  CARRYOUT,
    output        MULTSIGNOUT,
    output        OVERFLOW,
    output     [47:0] P,
    output        PATTERNBDETECT,
    output        PATTERNDETECT,
    output [47:0] PCOUT,
    output        UNDERFLOW,
    input  [29:0] A,
    input  [29:0] ACIN,
    input  [3:0]  ALUMODE,
    input  [17:0] B,
    input  [17:0] BCIN,
    input         CARRYCASCIN,
    input         CARRYIN,
    input  [2:0]  CARRYINSEL,
    input         CEA1, CEA2, CEAD, CEALUMODE, CEB1, CEB2, CEC,
    input         CECARRYIN, CECTRL, CED, CEINMODE, CEM, CEP,
    input         CLK,
    input  [47:0] C,
    input  [24:0] D,
    input  [4:0]  INMODE,
    input         MULTSIGNIN,
    input  [6:0]  OPMODE,
    input  [47:0] PCIN,
    input         RSTA, RSTALLCARRYIN, RSTALUMODE, RSTB, RSTC,
    input         RSTCTRL, RSTD, RSTINMODE, RSTM, RSTP
);
    // ---- A path: DIRECT input, AREG 0/1/2 (INMODE[0] picks A1) --------------
    // Mirrors the B path: A1 is the first register (CEA1), A2 the second
    // (CEA2; with AREG == 1 it is the only one and takes A directly). The
    // pre-adder input and ACOUT (per ACASCREG) come off the same stage.
    reg  [29:0] a1_reg = 30'b0, a2_reg = 30'b0;
    always @(posedge CLK)
        if (RSTA) begin a1_reg <= 30'b0; a2_reg <= 30'b0; end
        else begin
            if (CEA1) a1_reg <= A;
            if (CEA2) a2_reg <= (AREG == 2) ? a1_reg : A;
        end
    wire [29:0] a2 = (AREG == 0) ? A : a2_reg;
    wire [29:0] a1 = (AREG == 2) ? a1_reg : a2;
    wire [29:0] a_mux = INMODE[0] ? a1 : a2;         // to the pre-adder / multiplier

    reg  [24:0] d_reg = 25'b0;
    wire [24:0] d1 = (DREG == 0) ? D : d_reg;
    always @(posedge CLK)
        if (RSTD) d_reg <= 25'b0;
        else if (CED) d_reg <= D;

    // INMODE[3:0] (UG479 table 2-4): [0] A1/A2 select (above), [1] A -> 0,
    // [2] D enable, [3] subtract: AD = (INMODE[2] ? D : 0) -/+ (INMODE[1] ? 0 : A).
    // With USE_DPORT = FALSE the pre-adder is bypassed and only [1:0] apply.
    wire signed [24:0] a_sel = INMODE[1] ? 25'sd0 : $signed(a_mux[24:0]);
    wire signed [24:0] d_sel = INMODE[2] ? $signed(d1) : 25'sd0;
    wire signed [24:0] pre_sum =
        (USE_DPORT == "TRUE") ? (INMODE[3] ? (d_sel - a_sel) : (d_sel + a_sel)) : a_sel;
    reg  signed [24:0] ad_reg = 25'sb0;
    wire signed [24:0] mult_a =
        ((USE_DPORT == "TRUE") && ADREG == 1) ? ad_reg : pre_sum;
    always @(posedge CLK)
        if (RSTD) ad_reg <= 25'sb0;
        else if (CEAD) ad_reg <= pre_sum;

    // ---- B path: DIRECT or CASCADE input, BREG 0/1/2 -------------------------
    wire [17:0] b_in = (B_INPUT == "CASCADE") ? BCIN : B;
    reg  [17:0] b1_reg = 18'b0, b2_reg = 18'b0;
    always @(posedge CLK)
        if (RSTB) begin b1_reg <= 18'b0; b2_reg <= 18'b0; end
        else begin
            if (CEB1) b1_reg <= b_in;
            if (CEB2) b2_reg <= (BREG == 2) ? b1_reg : b_in;
        end
    wire [17:0] b2 = (BREG == 0) ? b_in : b2_reg;
    wire [17:0] b1 = (BREG == 2) ? b1_reg : b2;
    wire signed [17:0] mult_b = $signed(INMODE[4] ? b1 : b2);

    // ---- C path -----------------------------------------------------------------
    reg  [47:0] c_reg = 48'b0;
    wire [47:0] c_val = (CREG == 0) ? C : c_reg;
    always @(posedge CLK)
        if (RSTC) c_reg <= 48'b0;
        else if (CEC) c_reg <= C;

    // ---- multiply + M/P pipeline -------------------------------------------
    wire signed [47:0] m_comb = mult_a * mult_b;    // 25x18 -> 43, sign-extends
    reg  signed [47:0] m_reg = 48'sb0;
    wire signed [47:0] m_val = (MREG == 0) ? m_comb : m_reg;
    always @(posedge CLK)
        if (RSTM) m_reg <= 48'sb0;
        else if (CEM) m_reg <= m_comb;

    // X/Y = M; Z per OPMODE[6:4]; ALUMODE 0000: P = Z + M + CIN
    reg  signed [47:0] p_reg = 48'sb0;
    reg  signed [47:0] z_val;
    always @* case (OPMODE[6:4])
        3'b000:  z_val = 48'sd0;
        3'b001:  z_val = $signed(PCIN);
        3'b010:  z_val = $signed(P);
        3'b011:  z_val = $signed(c_val);
        3'b101:  z_val = $signed(PCIN) >>> 17;
        3'b110:  z_val = $signed(P) >>> 17;
        default: z_val = 48'sd0;
    endcase
    // ---- ALU: ALUMODE (UG479 table 2-7, USE_SIMD = ONE48), ALUMODEREG 0/1 ----
    reg  [3:0] alumode_reg = 4'b0;
    always @(posedge CLK)
        if (RSTALUMODE) alumode_reg <= 4'b0;
        else if (CEALUMODE) alumode_reg <= ALUMODE;
    wire [3:0] alumode = (ALUMODEREG == 0) ? ALUMODE : alumode_reg;
    wire signed [47:0] xy_cin = m_val + {47'b0, CARRYIN};
    reg  signed [47:0] p_comb;
    always @* case (alumode)
        4'b0000: p_comb = z_val + xy_cin;                 // Z + (X + Y + CIN)
        4'b0001: p_comb = -z_val + xy_cin - 48'sd1;       // -Z + (X + Y + CIN) - 1  (= (X+Y) - Z when CIN = 1)
        4'b0010: p_comb = -(z_val + xy_cin) - 48'sd1;     // -(Z + X + Y + CIN) - 1
        4'b0011: p_comb = z_val - xy_cin;                 // Z - (X + Y + CIN)
        default: begin p_comb = 48'sd0;
            $display("DSP48E1 model: ALUMODE %b (logic op) not modelled", alumode); $finish; end
    endcase
    always @(posedge CLK)
        if (RSTP) p_reg <= 48'sb0;
        else if (CEP) p_reg <= p_comb;
    assign P = (PREG == 0) ? p_comb : p_reg;

    assign PCOUT = P;
    assign ACOUT = (AREG == 2 && ACASCREG == 1) ? a1 : a2;
    assign BCOUT = (BREG == 2 && BCASCREG == 1) ? b1 : b2;
    assign CARRYCASCOUT = 1'b0;
    assign CARRYOUT = 4'b0;
    assign MULTSIGNOUT = 1'b0;
    assign OVERFLOW = 1'b0;
    assign UNDERFLOW = 1'b0;
    assign PATTERNDETECT = 1'b0;
    assign PATTERNBDETECT = 1'b0;
endmodule
