// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
`timescale 1ps/1ps
// =============================================================================
// tb_dsp48e1.sv — the own-written DSP48E1 model against plain arithmetic, for
// every configuration our netlists instantiate (make dsp-check; seconds).
//   1. plain products at each register depth (A/B/M/P reg combinations)
//   2. the two-stage B register with separate CEB1 / CEB2
//   3. the pre-adder (USE_DPORT, INMODE[2])
//   4. the WIDE MULTIPLY the sc55mk2 netlist builds from two blocks: low block
//      P = {0,a[16:0]} * b, high block P = a[41:17] * b + (PCIN >>> 17), B of
//      the high block taken from the low block's BCOUT (B_INPUT = CASCADE).
//      {P_hi, P_lo[16:0]} must equal the true a * b — this checks the >>>17
//      cascade against mathematics, not against a reading of the datasheet.
// =============================================================================
module tb_dsp48e1;
    logic clk = 0; always #5000 clk = ~clk;
    int errors = 0;
    logic signed [24:0] a; logic signed [17:0] b; logic signed [24:0] d;
    logic ce1 = 1, ce2 = 1;

    `define DSP_PINS(AA, BB, BCI, DD, PCI, OPM, INM, PP, BCO, PCO) \
        (.A({{5{AA[24]}}, AA}), .ACIN(30'b0), .ALUMODE(4'b0), .B(BB), .BCIN(BCI), .CARRYCASCIN(1'b0), \
         .CARRYIN(1'b0), .CARRYINSEL(3'b0), .CEA1(1'b1), .CEA2(1'b1), .CEAD(1'b1), .CEALUMODE(1'b1), \
         .CEB1(ce1), .CEB2(ce2), .CEC(1'b1), .CECARRYIN(1'b1), .CECTRL(1'b1), .CED(1'b1), .CEINMODE(1'b1), \
         .CEM(1'b1), .CEP(1'b1), .CLK(clk), .C(48'b0), .D(DD), .INMODE(INM), .MULTSIGNIN(1'b0), .OPMODE(OPM), \
         .PCIN(PCI), .RSTA(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTB(1'b0), .RSTC(1'b0), \
         .RSTCTRL(1'b0), .RSTD(1'b0), .RSTINMODE(1'b0), .RSTM(1'b0), .RSTP(1'b0), .P(PP), .BCOUT(BCO), .PCOUT(PCO), \
         .ACOUT(), .CARRYCASCOUT(), .CARRYOUT(), .MULTSIGNOUT(), .OVERFLOW(), .PATTERNBDETECT(), .PATTERNDETECT(), .UNDERFLOW())

    // 1. register-depth variants (the netlists' configs): latency = AREG|BREG + MREG + PREG
    wire signed [47:0] p_c, p_ab, p_b, p_bmp;
    DSP48E1 #(.AREG(0), .BREG(0), .MREG(0), .PREG(0)) u_c   `DSP_PINS(a, b, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_c, , );
    DSP48E1 #(.AREG(1), .BREG(1), .MREG(0), .PREG(0)) u_ab  `DSP_PINS(a, b, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_ab, , );
    DSP48E1 #(.AREG(0), .BREG(1), .MREG(1), .PREG(1)) u_bmp `DSP_PINS(a, b, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_bmp, , );
    // 2. BREG = 2
    wire signed [47:0] p_b2;
    DSP48E1 #(.AREG(0), .BREG(2), .BCASCREG(2), .MREG(0), .PREG(0)) u_b2 `DSP_PINS(a, b, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_b2, , );
    // 2b. AREG = 2 (the LA netlists' wg_l0/wg_r0 multipliers), CEA1/CEA2 as the netlist drives
    //     them: two independent enables, B a constant, A must flow A -> A1 (CEA1) -> A2 (CEA2) -> mult
    logic cea1 = 1, cea2 = 1;
    logic signed [24:0] ref_a1 = 0, ref_a2 = 0;
    wire signed [47:0] p_a2e;
    DSP48E1 #(.AREG(2), .ACASCREG(2), .BREG(0), .MREG(0), .PREG(0)) u_a2e (
        .A({{5{a[24]}}, a}), .ACIN(30'b0), .ALUMODE(4'b0), .B(18'sd174), .BCIN(18'b0), .CARRYCASCIN(1'b0),
        .CARRYIN(1'b0), .CARRYINSEL(3'b0), .CEA1(cea1), .CEA2(cea2), .CEAD(1'b1), .CEALUMODE(1'b1),
        .CEB1(1'b1), .CEB2(1'b1), .CEC(1'b1), .CECARRYIN(1'b1), .CECTRL(1'b1), .CED(1'b1), .CEINMODE(1'b1),
        .CEM(1'b1), .CEP(1'b1), .CLK(clk), .C(48'b0), .D(25'b0), .INMODE(5'b0), .MULTSIGNIN(1'b0), .OPMODE(7'b0000101),
        .PCIN(48'b0), .RSTA(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTB(1'b0), .RSTC(1'b0),
        .RSTCTRL(1'b0), .RSTD(1'b0), .RSTINMODE(1'b0), .RSTM(1'b0), .RSTP(1'b0), .P(p_a2e), .BCOUT(), .PCOUT(),
        .ACOUT(), .CARRYCASCOUT(), .CARRYOUT(), .MULTSIGNOUT(), .OVERFLOW(), .PATTERNBDETECT(), .PATTERNDETECT(), .UNDERFLOW());
    always @(posedge clk) begin                 // the reference: what silicon's A1/A2 hold
        if (cea2) ref_a2 <= ref_a1;
        if (cea1) ref_a1 <= a;
    end
    wire signed [47:0] p_a2;
    DSP48E1 #(.AREG(2), .ACASCREG(2), .BREG(0), .MREG(0), .PREG(0)) u_a2 `DSP_PINS(a, b, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_a2, , );

    // 2c. the LA netlists' fused "t_p - base" DSP: A1/B1 (own CEs), M1 (own CE), P = C + M + 1, C combinational
    logic cea_f = 1, ceb_f = 1, cem_f = 1;
    logic signed [24:0] fa1 = 0; logic signed [17:0] fb1 = 0; logic signed [47:0] fm = 0; logic [47:0] fc = 0;
    wire signed [47:0] p_fus;
    DSP48E1 #(.AREG(1), .BREG(1), .MREG(1), .PREG(0), .CREG(0), .CARRYINREG(0)) u_fus (
        .A({{5{a[24]}}, a}), .ACIN(30'b0), .ALUMODE(4'b0), .B(b), .BCIN(18'b0), .CARRYCASCIN(1'b0),
        .CARRYIN(1'b1), .CARRYINSEL(3'b0), .CEA1(1'b0), .CEA2(cea_f), .CEAD(1'b1), .CEALUMODE(1'b1),
        .CEB1(1'b0), .CEB2(ceb_f), .CEC(1'b0), .CECARRYIN(1'b1), .CECTRL(1'b1), .CED(1'b1), .CEINMODE(1'b1),
        .CEM(cem_f), .CEP(1'b0), .CLK(clk), .C(fc), .D(25'b0), .INMODE(5'b0), .MULTSIGNIN(1'b0), .OPMODE(7'b0110101),
        .PCIN(48'b0), .RSTA(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTB(1'b0), .RSTC(1'b0),
        .RSTCTRL(1'b0), .RSTD(1'b0), .RSTINMODE(1'b0), .RSTM(1'b0), .RSTP(1'b0), .P(p_fus), .BCOUT(), .PCOUT(),
        .ACOUT(), .CARRYCASCOUT(), .CARRYOUT(), .MULTSIGNOUT(), .OVERFLOW(), .PATTERNBDETECT(), .PATTERNDETECT(), .UNDERFLOW());
    always @(posedge clk) begin                 // reference pipeline
        if (cem_f) fm <= fa1 * fb1;
        if (cea_f) fa1 <= a;
        if (ceb_f) fb1 <= b;
    end

    // 2d. ALUMODE 0001 with CARRYIN = 1: P = M - C (the LA netlists' fused "t_p - base" subtract), and 0011: P = C - M - CIN
    logic [47:0] sc = 0;
    wire signed [47:0] p_sub1, p_sub3;
    DSP48E1 #(.AREG(0), .BREG(0), .MREG(0), .PREG(0), .CREG(0), .CARRYINREG(0)) u_sub1 (
        .A({{5{a[24]}}, a}), .ACIN(30'b0), .ALUMODE(4'b0001), .B(b), .BCIN(18'b0), .CARRYCASCIN(1'b0),
        .CARRYIN(1'b1), .CARRYINSEL(3'b0), .CEA1(1'b1), .CEA2(1'b1), .CEAD(1'b1), .CEALUMODE(1'b1),
        .CEB1(1'b1), .CEB2(1'b1), .CEC(1'b1), .CECARRYIN(1'b1), .CECTRL(1'b1), .CED(1'b1), .CEINMODE(1'b1),
        .CEM(1'b1), .CEP(1'b1), .CLK(clk), .C(sc), .D(25'b0), .INMODE(5'b0), .MULTSIGNIN(1'b0), .OPMODE(7'b0110101),
        .PCIN(48'b0), .RSTA(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTB(1'b0), .RSTC(1'b0),
        .RSTCTRL(1'b0), .RSTD(1'b0), .RSTINMODE(1'b0), .RSTM(1'b0), .RSTP(1'b0), .P(p_sub1), .BCOUT(), .PCOUT(),
        .ACOUT(), .CARRYCASCOUT(), .CARRYOUT(), .MULTSIGNOUT(), .OVERFLOW(), .PATTERNBDETECT(), .PATTERNDETECT(), .UNDERFLOW());
    DSP48E1 #(.AREG(0), .BREG(0), .MREG(0), .PREG(0), .CREG(0), .CARRYINREG(0)) u_sub3 (
        .A({{5{a[24]}}, a}), .ACIN(30'b0), .ALUMODE(4'b0011), .B(b), .BCIN(18'b0), .CARRYCASCIN(1'b0),
        .CARRYIN(1'b0), .CARRYINSEL(3'b0), .CEA1(1'b1), .CEA2(1'b1), .CEAD(1'b1), .CEALUMODE(1'b1),
        .CEB1(1'b1), .CEB2(1'b1), .CEC(1'b1), .CECARRYIN(1'b1), .CECTRL(1'b1), .CED(1'b1), .CEINMODE(1'b1),
        .CEM(1'b1), .CEP(1'b1), .CLK(clk), .C(sc), .D(25'b0), .INMODE(5'b0), .MULTSIGNIN(1'b0), .OPMODE(7'b0110101),
        .PCIN(48'b0), .RSTA(1'b0), .RSTALLCARRYIN(1'b0), .RSTALUMODE(1'b0), .RSTB(1'b0), .RSTC(1'b0),
        .RSTCTRL(1'b0), .RSTD(1'b0), .RSTINMODE(1'b0), .RSTM(1'b0), .RSTP(1'b0), .P(p_sub3), .BCOUT(), .PCOUT(),
        .ACOUT(), .CARRYCASCOUT(), .CARRYOUT(), .MULTSIGNOUT(), .OVERFLOW(), .PATTERNBDETECT(), .PATTERNDETECT(), .UNDERFLOW());
    // 3. pre-adder
    wire signed [47:0] p_pre;
    DSP48E1 #(.AREG(0), .BREG(0), .DREG(0), .ADREG(0), .MREG(0), .PREG(0), .USE_DPORT("TRUE")) u_pre
        `DSP_PINS(a, b, 18'b0, d, 48'b0, 7'b0000101, 5'b00100, p_pre, , );
    // 3b. pre-adder SUBTRACT, registered like the LA netlists' t_psv2 (AREG/BREG/DREG 1, ADREG 0, INMODE 01100)
    wire signed [47:0] p_psub;
    DSP48E1 #(.AREG(1), .BREG(1), .DREG(1), .ADREG(0), .MREG(0), .PREG(0), .USE_DPORT("TRUE")) u_psub
        `DSP_PINS(a, b, 18'b0, d, 48'b0, 7'b0000101, 5'b01100, p_psub, , );
    // 3c. A gated to zero through the pre-adder (INMODE 00110 -> AD = D)
    wire signed [47:0] p_donly;
    DSP48E1 #(.AREG(0), .BREG(0), .DREG(0), .ADREG(0), .MREG(0), .PREG(0), .USE_DPORT("TRUE")) u_donly
        `DSP_PINS(a, b, 18'b0, d, 48'b0, 7'b0000101, 5'b00110, p_donly, , );
    // 4. wide multiply, as the netlist wires it
    logic signed [41:0] wa; logic signed [17:0] wb;
    wire [24:0] wa_lo = {8'b0, wa[16:0]};
    wire signed [24:0] wa_hi = wa[41:17];
    wire signed [47:0] p_lo, p_hi; wire [47:0] pc_lo; wire [17:0] bc_lo;
    DSP48E1 #(.AREG(1), .BREG(1), .BCASCREG(1), .ACASCREG(1), .MREG(0), .PREG(0)) u_lo
        `DSP_PINS(wa_lo, wb, 18'b0, 25'b0, 48'b0, 7'b0000101, 5'b0, p_lo, bc_lo, pc_lo);
    DSP48E1 #(.AREG(1), .BREG(0), .BCASCREG(0), .ACASCREG(1), .MREG(0), .PREG(0), .B_INPUT("CASCADE")) u_hi
        `DSP_PINS(wa_hi, 18'b0, bc_lo, 25'b0, pc_lo, 7'b1010101, 5'b0, p_hi, , );

    int nchk = 0;
    task automatic chk(input string what, input logic signed [63:0] got, input logic signed [63:0] want);
        nchk++;
        if (got !== want) begin errors++; if (errors <= 10) $display("FAIL %s: got %0d want %0d", what, got, want); end
    endtask

    logic signed [24:0] a_q [0:3]; logic signed [17:0] b_q [0:3]; logic signed [41:0] wa_q; logic signed [17:0] wb_q;
    initial begin
        for (int i = 0; i < 4; i++) begin a_q[i] = 0; b_q[i] = 0; end
        for (int n = 0; n < 20000; n++) begin
            @(negedge clk);
            a = 25'($urandom); b = 18'($urandom); d = 25'($urandom) >> 2;                        // D + A stays inside the 25-bit pre-adder
            if (n % 7 == 0) a = (n % 14 == 0) ? 25'sh1000000 : 25'sh0FFFFFF;      // extremes
            if (n % 11 == 0) b = (n % 22 == 0) ? 18'sh20000 : 18'sh1FFFF;
            a = a >>> 1;                                   // keep D + A inside 25 bits for the pre-adder case
            cea1 = $urandom_range(0, 3) != 0; cea2 = $urandom_range(0, 3) != 0;   // random, often both
            cea_f = $urandom_range(0, 3) != 0; ceb_f = $urandom_range(0, 3) != 0; cem_f = $urandom_range(0, 3) != 0; fc = {$urandom, $urandom};
            wa = {$urandom, $urandom}; wb = 18'($urandom);
            #1;
            sc = {$urandom, $urandom}; #1;
            chk("comb", p_c, a * b);
            chk("ALUMODE 0001, CIN 1: M - C", p_sub1, $signed(48'(a * b - $signed(sc))));
            chk("ALUMODE 0011: C - M", p_sub3, $signed(48'($signed(sc) - a * b)));
            chk("pre-adder", p_pre, (d + a) * b);
            chk("pre-adder D only", p_donly, d * b);
            @(posedge clk); #1;
            chk("AREG1/BREG1", p_ab, a * b);
            chk("AREG2 with independent CEA1/CEA2", p_a2e, ref_a2 * 25'sd174);
            chk("fused C + M + 1 with gated A/B/M", p_fus, $signed(48'($signed(fc) + fm + 48'sd1)));
            chk("pre-adder D-A, registered", p_psub, (d - a) * b);
            chk("wide multiply", {p_hi, p_lo[16:0]}, wa * wb);
            a_q[3] = a_q[2]; a_q[2] = a_q[1]; a_q[1] = a_q[0]; a_q[0] = a;
            b_q[3] = b_q[2]; b_q[2] = b_q[1]; b_q[1] = b_q[0]; b_q[0] = b;
            if (n > 4) begin
                chk("BREG2 (A direct)", p_b2, a * b_q[1]);             // B two edges old, A combinational
                chk("AREG2 (B direct)", p_a2, a_q[1] * b);             // A two edges old, B combinational
            end
        end
        // latency of the B1/M/P pipeline: hold inputs, the product must appear and stay
        @(negedge clk); a = 25'sd1234; b = -18'sd77;
        repeat (4) @(posedge clk); #1;
        chk("BREG1+MREG+PREG settled", p_bmp, 25'sd1234 * -18'sd77);
        // CEB1 / CEB2 gating on BREG = 2: with CEB2 low the product must not move
        @(negedge clk); ce2 = 0; b = 18'sd5; repeat (3) @(posedge clk); #1;
        chk("CEB2 low holds B2", p_b2, a * -18'sd77);
        @(negedge clk); ce2 = 1; repeat (2) @(posedge clk); #1;
        chk("CEB2 high passes B1", p_b2, a * 18'sd5);
        if (errors == 0) $display("tb_dsp48e1: ALL PASS (%0d checks)", nchk);
        else             $display("tb_dsp48e1: %0d FAIL(S)", errors);
        $finish;
    end
endmodule
