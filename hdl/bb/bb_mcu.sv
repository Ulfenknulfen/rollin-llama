// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// bb_mcu.sv: one ATmega328P of the BeepBlaster 2.0, enough of it to run the
// BeepBlaster firmware: the avr5 instruction set with the ATmega328P's cycle
// counts, the register file, 2 KB SRAM, the I/O registers, Timer/Counter2
// (normal and CTC modes), the USART receiver and the port pins. Timer0 and
// Timer1 keep their registers but do not count: the firmware uses them only
// as PWM DACs, and the card reads their compare registers directly (ocr_*).
//
// Time. The MCU does not run off a 16 MHz clock enable. It executes on clk
// as fast as it can and counts its OWN cycles (cyc: cycles since release
// from reset, at the ATmega328P's count per instruction and 4 per interrupt
// entry). It may start a step (an instruction or an interrupt entry) while
// cyc < allow; the owner moves allow forward to pace it against real time.
// The timers and the USART run on cyc, so the MCU behaves the same however
// fast clk is and however often it stalls.
//
// Steps are atomic: a step's register, memory and I/O effects land at its
// commit, after which the peripherals advance over the step's cycles (timer
// ticks, a USART byte whose due cycle falls inside). Interrupts are taken at
// step boundaries: I set, a flag set with its enable set, and not the
// boundary right after an instruction that set I (SEI, RETI, a write to
// SREG). Flags are levels: a flag set while its enable is off interrupts
// once the enable comes on, as on the chip.
//
// Program memory is external (pm_addr/pm_rdata, one-clk read latency): the
// card's two MCUs share one dual-port ROM.
//
// Step report (audio integrator, tests): step_v pulses for one clk after
// each commit with step_n = the step's cycles, step_irq = interrupt entry,
// step_pc = where it ran. The ocr_* outputs change on the same edge, so with
// step_v high they already hold the values for the NEXT step: the integrator
// keeps the previous ones for the step just reported.
// =============================================================================
`default_nettype none

module bb_mcu (
    input  wire        clk,
    input  wire        rst,            // synchronous; holds the MCU in reset
    input  wire [31:0] allow,          // may start a step while cyc < allow (wrapping compare)
    output reg  [31:0] cyc,            // own cycles since release from reset

    output wire [13:0] pm_addr,        // program memory, word address
    input  wire [15:0] pm_rdata,       // flash[pm_addr at the previous clk edge]

    input  wire [7:0]  pind_in,        // port D pin levels where DDRD is 0
    input  wire        rx_wr,          // USART byte: its stop bit completes at cycle rx_due
    input  wire [7:0]  rx_byte,
    input  wire [31:0] rx_due,
    output wire        rx_full,        // injection FIFO full: rx_wr is dropped

    output wire [7:0]  ocr0a, ocr0b, ocr1a, ocr1b,   // PWM compare registers (low bytes)

    output reg         step_v,
    output reg  [2:0]  step_n,
    output reg         step_irq,
    output reg  [13:0] step_pc
);

    localparam C_ = 0, Z_ = 1, N_ = 2, V_ = 3, S_ = 4, H_ = 5, T_ = 6, I_ = 7;

    // =========================================================================
    // Architectural state
    // =========================================================================
    reg  [13:0] pc;
    reg  [7:0]  r [0:31];
    reg  [15:0] sp;
    reg  [7:0]  sreg;
    reg         holdoff;                // I just went 0 -> 1: the next boundary takes no interrupt
    (* ram_style = "distributed" *) reg [7:0] sram [0:2047];

    reg  [7:0]  ddrb, portb, ddrc, portc, ddrd, portd;
    reg  [7:0]  tifr0, tifr1, tifr2, timsk0, timsk1, timsk2;
    reg  [7:0]  gtccr, tccr0a, tccr0b, tcnt0, ocr0a_r, ocr0b_r;
    reg  [7:0]  tccr1a, tccr1b, tccr1c, tcnt1l, tcnt1h, icr1l, icr1h;
    reg  [7:0]  ocr1al, ocr1ah, ocr1bl, ocr1bh, temp16;
    reg  [7:0]  tccr2a, tccr2b, tcnt2, ocr2a, ocr2b, assr;
    reg  [7:0]  ucsr0b, ucsr0c, ubrr0l, ubrr0h;
    reg  [1:0]  u0a_lo;                 // UCSR0A U2X0, MPCM0
    reg         dor0;
    reg  [7:0]  rxbuf0, rxbuf1;         // the USART's two-level receive buffer
    reg  [1:0]  rxcnt;
    (* ram_style = "distributed" *) reg [7:0] io_gen [0:255];   // every other I/O register: storage

    assign ocr0a = ocr0a_r; assign ocr0b = ocr0b_r;
    assign ocr1a = ocr1al;  assign ocr1b = ocr1bl;

    // =========================================================================
    // FSM. S_DEC: pm_rdata holds flash[pc], latched into ir_l. S_EXEC: decode
// and execute ir_l. Two clks per simple instruction (the MCU needs about
// 1.9 clks per 16 MHz cycle on average; clk_sys gives 2.56).
    // =========================================================================
    localparam [3:0] S_EXEC = 4'd0, S_W2 = 4'd1, S_LPM = 4'd2, S_SKIP = 4'd3,
                     S_PUSH2 = 4'd4, S_POP2 = 4'd5, S_IRQ2 = 4'd6, S_INIT = 4'd7, S_DEC = 4'd8;
    reg  [3:0]  st;
    reg  [15:0] ir_l;
    reg  [7:0]  ret_hi;
    reg  [13:0] call_tgt, irq_vec_l;
    reg  [2:0]  irq_src_l;              // one-hot: [0] T2 COMPA, [1] T2 COMPB, [2] T2 OVF

    // S_DEC latches the fetched word; every step then decodes from ir_l, so
    // the block RAM's output never feeds the decoder in the same clk
    wire [15:0] ir = ir_l;
    wire [31:0] ahead = allow - cyc;
    wire        may_run = !ahead[31] && ahead != 32'd0;

    function automatic is2w(input [15:0] w);
        is2w = ((w & 16'hFC0F) == 16'h9000) || ((w & 16'hFE0C) == 16'h940C);
    endfunction

    wire [4:0]  f_d   = ir[8:4];
    wire [4:0]  f_r   = {ir[9], ir[3:0]};
    wire [4:0]  f_dh  = {1'b1, ir[7:4]};
    wire [7:0]  f_k8  = {ir[11:8], ir[3:0]};
    wire [5:0]  f_q   = {ir[13], ir[11:10], ir[2:0]};
    wire [15:0] f_io6 = 16'h0020 + {10'd0, ir[10:9], ir[3:0]};   // IN/OUT
    wire [15:0] f_io5 = 16'h0020 + {11'd0, ir[7:3]};             // SBI/CBI/SBIC/SBIS
    wire [2:0]  f_b   = ir[2:0];

    wire [7:0]  Rd  = r[f_d];
    wire [7:0]  Rr  = r[f_r];
    wire [7:0]  Rdh = r[f_dh];
    wire [15:0] X = {r[27], r[26]}, Y = {r[29], r[28]}, Z = {r[31], r[30]};

    // =========================================================================
    // Data space read (combinational)
    // =========================================================================
    reg  [15:0] da;
    reg  [7:0]  io_rd_val;
    wire [7:0]  pind   = (ddrd & portd) | (~ddrd & pind_in);
    wire [7:0]  ucsr0a = {rxcnt != 2'd0, 1'b0, 1'b1, 1'b0, dor0, 1'b0, u0a_lo};
    always @* begin
        case (da[7:0])
            8'h23: io_rd_val = ddrb & portb;  8'h24: io_rd_val = ddrb;  8'h25: io_rd_val = portb;
            8'h26: io_rd_val = ddrc & portc;  8'h27: io_rd_val = ddrc;  8'h28: io_rd_val = portc;
            8'h29: io_rd_val = pind;          8'h2A: io_rd_val = ddrd;  8'h2B: io_rd_val = portd;
            8'h35: io_rd_val = tifr0; 8'h36: io_rd_val = tifr1; 8'h37: io_rd_val = tifr2;
            8'h43: io_rd_val = gtccr; 8'h44: io_rd_val = tccr0a; 8'h45: io_rd_val = tccr0b;
            8'h46: io_rd_val = tcnt0; 8'h47: io_rd_val = ocr0a_r; 8'h48: io_rd_val = ocr0b_r;
            8'h5D: io_rd_val = sp[7:0]; 8'h5E: io_rd_val = sp[15:8]; 8'h5F: io_rd_val = sreg;
            8'h6E: io_rd_val = timsk0; 8'h6F: io_rd_val = timsk1; 8'h70: io_rd_val = timsk2;
            8'h80: io_rd_val = tccr1a; 8'h81: io_rd_val = tccr1b; 8'h82: io_rd_val = tccr1c;
            8'h84: io_rd_val = tcnt1l; 8'h85: io_rd_val = tcnt1h;
            8'h86: io_rd_val = icr1l;  8'h87: io_rd_val = icr1h;
            8'h88: io_rd_val = ocr1al; 8'h89: io_rd_val = ocr1ah;
            8'h8A: io_rd_val = ocr1bl; 8'h8B: io_rd_val = ocr1bh;
            8'hB0: io_rd_val = tccr2a; 8'hB1: io_rd_val = tccr2b; 8'hB2: io_rd_val = tcnt2;
            8'hB3: io_rd_val = ocr2a;  8'hB4: io_rd_val = ocr2b;  8'hB6: io_rd_val = assr;
            8'hC0: io_rd_val = ucsr0a; 8'hC1: io_rd_val = ucsr0b; 8'hC2: io_rd_val = ucsr0c;
            8'hC4: io_rd_val = ubrr0l; 8'hC5: io_rd_val = ubrr0h; 8'hC6: io_rd_val = rxbuf0;
            default: io_rd_val = io_gen[da[7:0]];
        endcase
    end
    wire [7:0] dmem_rd  = (da < 16'h0020) ? r[da[4:0]] :
                          (da < 16'h0100) ? io_rd_val  : sram[da[10:0] - 11'h100];
    wire [7:0] sram_sp1 = sram[(sp[10:0] + 11'd1) - 11'h100];
    wire [7:0] sram_sp2 = sram[(sp[10:0] + 11'd2) - 11'h100];

    // =========================================================================
    // Interrupts (vector word addresses: 2 words per vector on the 328P)
    // =========================================================================
    wire        irq_t2a = tifr2[1] & timsk2[1];   // TIMER2_COMPA  vector 7
    wire        irq_t2b = tifr2[2] & timsk2[2];   // TIMER2_COMPB  vector 8
    wire        irq_t2o = tifr2[0] & timsk2[0];   // TIMER2_OVF    vector 9
    wire        irq_rx  = (rxcnt != 2'd0) & ucsr0b[7];   // USART_RX vector 18
    wire        irq_any = irq_t2a | irq_t2b | irq_t2o | irq_rx;
    wire [13:0] irq_vec = irq_t2a ? 14'h000E : irq_t2b ? 14'h0010 : irq_t2o ? 14'h0012 : 14'h0024;
    wire [2:0]  irq_src = irq_t2a ? 3'b001 : irq_t2b ? 3'b010 : irq_t2o ? 3'b100 : 3'b000;
    wire        take_irq = sreg[I_] && !holdoff && irq_any;

    // =========================================================================
    // ALU helpers
    // =========================================================================
    function automatic [15:0] f_add(input [7:0] a, input [7:0] b, input c, input [7:0] s);
        reg [7:0] res, fl; begin
            res = a + b + {7'd0, c};
            fl = s;
            fl[H_] = (a[3]&b[3]) | (b[3]&~res[3]) | (~res[3]&a[3]);
            fl[V_] = (a[7]&b[7]&~res[7]) | (~a[7]&~b[7]&res[7]);
            fl[N_] = res[7];
            fl[Z_] = res == 8'd0;
            fl[C_] = (a[7]&b[7]) | (b[7]&~res[7]) | (~res[7]&a[7]);
            fl[S_] = fl[N_] ^ fl[V_];
            f_add = {fl, res};
        end
    endfunction
    function automatic [15:0] f_sub(input [7:0] a, input [7:0] b, input c, input keepz, input [7:0] s);
        reg [7:0] res, fl; begin
            res = a - b - {7'd0, c};
            fl = s;
            fl[H_] = (~a[3]&b[3]) | (b[3]&res[3]) | (res[3]&~a[3]);
            fl[V_] = (a[7]&~b[7]&~res[7]) | (~a[7]&b[7]&res[7]);
            fl[N_] = res[7];
            fl[Z_] = keepz ? ((res == 8'd0) & s[Z_]) : (res == 8'd0);
            fl[C_] = (~a[7]&b[7]) | (b[7]&res[7]) | (res[7]&~a[7]);
            fl[S_] = fl[N_] ^ fl[V_];
            f_sub = {fl, res};
        end
    endfunction
    function automatic [7:0] f_logic(input [7:0] res, input [7:0] s);
        begin f_logic = s; f_logic[V_] = 1'b0; f_logic[N_] = res[7]; f_logic[Z_] = res == 8'd0; f_logic[S_] = res[7]; end
    endfunction

    // =========================================================================
    // Execute (combinational)
    // =========================================================================
    reg  [13:0] npc;
    reg  [2:0]  ncyc;
    reg  [3:0]  nst;
    reg         commit, step_clk;       // step_clk: a clk that belongs to a step (may write SRAM)
    reg  [7:0]  nsreg;
    reg         wb_en;  reg [4:0] wb_idx; reg [7:0]  wb_val;     // register byte write
    reg         ww_en;  reg [3:0] ww_idx; reg [15:0] ww_val;     // register pair write
    reg         dw_en;  reg [15:0] dw_addr; reg [7:0] dw_val;    // data space write
    reg         sp_en;  reg [15:0] sp_val;
    reg         rd_udr;
    reg  [13:0] pm_a;

    reg  [15:0] ar, pr, t16, ptr, ptr_new;
    reg  [7:0]  t8;
    reg         skipc;
    always @* begin
        npc = pc + 14'd1; ncyc = 3'd1; nst = S_DEC; commit = 1'b0; step_clk = 1'b0;
        nsreg = sreg;
        wb_en = 1'b0; wb_idx = f_d; wb_val = 8'h00;
        ww_en = 1'b0; ww_idx = 4'd0; ww_val = 16'h0000;
        dw_en = 1'b0; dw_addr = 16'h0000; dw_val = 8'h00;
        sp_en = 1'b0; sp_val = sp;
        rd_udr = 1'b0;
        da = 16'h0000;
        pm_a = pc;
        ar = 16'h0; pr = 16'h0; t16 = 16'h0; ptr = 16'h0; ptr_new = 16'h0; t8 = 8'h00; skipc = 1'b0;

        case (st)
        // ---------------------------------------------------------------------
        S_EXEC: if (may_run) begin
            step_clk = 1'b1;
            if (take_irq) begin
                dw_en = 1'b1; dw_addr = sp; dw_val = pc[7:0];      // return address, low byte
                nst = S_IRQ2; pm_a = irq_vec;
            end else begin
                commit = 1'b1;
                casez (ir)
                16'b0000_0000_0000_0000: ;                                                   // NOP
                16'b0000_0001_????_????: begin                                               // MOVW
                    ww_en = 1'b1; ww_idx = ir[7:4]; ww_val = {r[{ir[3:0], 1'b1}], r[{ir[3:0], 1'b0}]}; end
                16'b0000_0010_????_????: begin                                               // MULS
                    pr = 16'($signed(r[{1'b1, ir[7:4]}]) * $signed(r[{1'b1, ir[3:0]}]));
                    ww_en = 1'b1; ww_val = pr; nsreg[C_] = pr[15]; nsreg[Z_] = pr == 16'h0; ncyc = 3'd2; end
                16'b0000_0011_????_????: begin                                               // MULSU FMUL FMULS FMULSU
                    case ({ir[7], ir[3]})
                    2'b00:   pr = 16'($signed(r[{2'b10, ir[6:4]}]) * $signed({1'b0, r[{2'b10, ir[2:0]}]}));
                    2'b01:   pr = 16'(r[{2'b10, ir[6:4]}] * r[{2'b10, ir[2:0]}]);
                    2'b10:   pr = 16'($signed(r[{2'b10, ir[6:4]}]) * $signed(r[{2'b10, ir[2:0]}]));
                    default: pr = 16'($signed(r[{2'b10, ir[6:4]}]) * $signed({1'b0, r[{2'b10, ir[2:0]}]}));
                    endcase
                    nsreg[C_] = pr[15];
                    if ({ir[7], ir[3]} != 2'b00) pr = pr << 1;
                    nsreg[Z_] = pr == 16'h0;
                    ww_en = 1'b1; ww_val = pr; ncyc = 3'd2; end
                16'b0000_01??_????_????: begin ar = f_sub(Rd, Rr, sreg[C_], 1'b1, sreg); nsreg = ar[15:8]; end                        // CPC
                16'b0000_10??_????_????: begin ar = f_sub(Rd, Rr, sreg[C_], 1'b1, sreg); nsreg = ar[15:8]; wb_en = 1'b1; wb_val = ar[7:0]; end // SBC
                16'b0000_11??_????_????: begin ar = f_add(Rd, Rr, 1'b0, sreg); nsreg = ar[15:8]; wb_en = 1'b1; wb_val = ar[7:0]; end   // ADD
                16'b0001_00??_????_????: skipc = Rd == Rr;                                                                         // CPSE
                16'b0001_01??_????_????: begin ar = f_sub(Rd, Rr, 1'b0, 1'b0, sreg); nsreg = ar[15:8]; end                         // CP
                16'b0001_10??_????_????: begin ar = f_sub(Rd, Rr, 1'b0, 1'b0, sreg); nsreg = ar[15:8]; wb_en = 1'b1; wb_val = ar[7:0]; end // SUB
                16'b0001_11??_????_????: begin ar = f_add(Rd, Rr, sreg[C_], sreg); nsreg = ar[15:8]; wb_en = 1'b1; wb_val = ar[7:0]; end // ADC
                16'b0010_00??_????_????: begin t8 = Rd & Rr; nsreg = f_logic(t8, sreg); wb_en = 1'b1; wb_val = t8; end           // AND
                16'b0010_01??_????_????: begin t8 = Rd ^ Rr; nsreg = f_logic(t8, sreg); wb_en = 1'b1; wb_val = t8; end           // EOR
                16'b0010_10??_????_????: begin t8 = Rd | Rr; nsreg = f_logic(t8, sreg); wb_en = 1'b1; wb_val = t8; end           // OR
                16'b0010_11??_????_????: begin wb_en = 1'b1; wb_val = Rr; end                                                    // MOV
                16'b0011_????_????_????: begin ar = f_sub(Rdh, f_k8, 1'b0, 1'b0, sreg); nsreg = ar[15:8]; end                     // CPI
                16'b0100_????_????_????: begin ar = f_sub(Rdh, f_k8, sreg[C_], 1'b1, sreg); nsreg = ar[15:8];
                                               wb_en = 1'b1; wb_idx = f_dh; wb_val = ar[7:0]; end                               // SBCI
                16'b0101_????_????_????: begin ar = f_sub(Rdh, f_k8, 1'b0, 1'b0, sreg); nsreg = ar[15:8];
                                               wb_en = 1'b1; wb_idx = f_dh; wb_val = ar[7:0]; end                               // SUBI
                16'b0110_????_????_????: begin t8 = Rdh | f_k8; nsreg = f_logic(t8, sreg); wb_en = 1'b1; wb_idx = f_dh; wb_val = t8; end // ORI
                16'b0111_????_????_????: begin t8 = Rdh & f_k8; nsreg = f_logic(t8, sreg); wb_en = 1'b1; wb_idx = f_dh; wb_val = t8; end // ANDI
                16'b10?0_????_????_????: begin                                               // LDD/STD Y+q, Z+q
                    ptr = (ir[3] ? Y : Z) + {10'd0, f_q}; ncyc = 3'd2;
                    if (ir[9]) begin dw_en = 1'b1; dw_addr = ptr; dw_val = Rd; end
                    else begin da = ptr; wb_en = 1'b1; wb_val = dmem_rd; rd_udr = ptr == 16'h00C6; end
                end
                16'b1001_00??_????_0000: begin commit = 1'b0; nst = S_W2; pm_a = pc + 14'd1; end    // LDS / STS
                16'b1001_000?_????_01??: begin commit = 1'b0; nst = S_LPM; pm_a = Z[14:1]; end      // LPM/ELPM Rd,Z(+)
                16'b1001_000?_????_1111: begin                                               // POP
                    da = sp + 16'd1; wb_en = 1'b1; wb_val = dmem_rd; rd_udr = da == 16'h00C6;
                    sp_en = 1'b1; sp_val = sp + 16'd1; ncyc = 3'd2; end
                16'b1001_001?_????_1111: begin                                               // PUSH
                    dw_en = 1'b1; dw_addr = sp; dw_val = Rd; sp_en = 1'b1; sp_val = sp - 16'd1; ncyc = 3'd2; end
                16'b1001_00??_????_????: begin                                               // LD/ST X, X+, -X, Y+, -Y, Z+, -Z
                    case (ir[3:2])
                    2'b11:   begin ptr = X; ww_idx = 4'd13; end
                    2'b10:   begin ptr = Y; ww_idx = 4'd14; end
                    default: begin ptr = Z; ww_idx = 4'd15; end
                    endcase
                    ptr_new = ptr;
                    if (ir[1:0] == 2'b01) ptr_new = ptr + 16'd1;
                    if (ir[1:0] == 2'b10) begin ptr_new = ptr - 16'd1; ptr = ptr_new; end
                    if (ir[1:0] != 2'b00) begin ww_en = 1'b1; ww_val = ptr_new; end
                    ncyc = 3'd2;
                    if (ir[9]) begin dw_en = 1'b1; dw_addr = ptr; dw_val = Rd; end
                    else begin da = ptr; wb_en = 1'b1; wb_val = dmem_rd; rd_udr = ptr == 16'h00C6; end
                end
                16'b1001_010?_????_0000: begin t8 = ~Rd; nsreg = f_logic(t8, sreg); nsreg[C_] = 1'b1; wb_en = 1'b1; wb_val = t8; end // COM
                16'b1001_010?_????_0001: begin                                               // NEG
                    t8 = 8'h00 - Rd; wb_en = 1'b1; wb_val = t8;
                    nsreg[H_] = t8[3] | Rd[3]; nsreg[V_] = t8 == 8'h80; nsreg[C_] = t8 != 8'h00;
                    nsreg[N_] = t8[7]; nsreg[Z_] = t8 == 8'h00; nsreg[S_] = t8[7] ^ (t8 == 8'h80); end
                16'b1001_010?_????_0010: begin wb_en = 1'b1; wb_val = {Rd[3:0], Rd[7:4]}; end   // SWAP
                16'b1001_010?_????_0011: begin                                               // INC
                    t8 = Rd + 8'd1; wb_en = 1'b1; wb_val = t8;
                    nsreg[V_] = Rd == 8'h7F; nsreg[N_] = t8[7]; nsreg[Z_] = t8 == 8'h00; nsreg[S_] = t8[7] ^ (Rd == 8'h7F); end
                16'b1001_010?_????_0101,                                                     // ASR
                16'b1001_010?_????_0110,                                                     // LSR
                16'b1001_010?_????_0111: begin                                               // ROR
                    t8 = {(ir[1:0] == 2'b01) ? Rd[7] : (ir[1:0] == 2'b10) ? 1'b0 : sreg[C_], Rd[7:1]};
                    wb_en = 1'b1; wb_val = t8;
                    nsreg[C_] = Rd[0]; nsreg[N_] = t8[7]; nsreg[Z_] = t8 == 8'h00;
                    nsreg[V_] = t8[7] ^ Rd[0]; nsreg[S_] = Rd[0]; end                       // S = N ^ V = C
                16'b1001_010?_????_1010: begin                                               // DEC
                    t8 = Rd - 8'd1; wb_en = 1'b1; wb_val = t8;
                    nsreg[V_] = Rd == 8'h80; nsreg[N_] = t8[7]; nsreg[Z_] = t8 == 8'h00; nsreg[S_] = t8[7] ^ (Rd == 8'h80); end
                16'b1001_010?_????_11??: begin commit = 1'b0; nst = S_W2; pm_a = pc + 14'd1; end    // JMP / CALL
                16'b1001_0100_0???_1000: nsreg[ir[6:4]] = 1'b1;                                      // BSET
                16'b1001_0100_1???_1000: nsreg[ir[6:4]] = 1'b0;                                      // BCLR
                16'b1001_0101_000?_1000: begin commit = 1'b0; nst = S_POP2; end                       // RET / RETI
                16'b1001_0101_110?_1000: begin commit = 1'b0; nst = S_LPM; pm_a = Z[14:1]; end      // LPM / ELPM (R0)
                16'b1001_0100_0000_1001: begin npc = Z[13:0]; ncyc = 3'd2; end                       // IJMP
                16'b1001_0101_0000_1001: begin                                               // ICALL
                    commit = 1'b0; nst = S_PUSH2; dw_en = 1'b1; dw_addr = sp; dw_val = pc[7:0] + 8'd1; end
                16'b1001_011?_????_????: begin                                               // ADIW / SBIW
                    t16 = {r[{2'b11, ir[5:4], 1'b1}], r[{2'b11, ir[5:4], 1'b0}]};
                    pr  = ir[8] ? t16 - {10'd0, ir[7:6], ir[3:0]} : t16 + {10'd0, ir[7:6], ir[3:0]};
                    ww_en = 1'b1; ww_idx = {2'b11, ir[5:4]}; ww_val = pr;
                    nsreg[N_] = pr[15]; nsreg[Z_] = pr == 16'h0;
                    nsreg[V_] = ir[8] ? (t16[15] & ~pr[15]) : (~t16[15] & pr[15]);
                    nsreg[C_] = ir[8] ? (pr[15] & ~t16[15]) : (~pr[15] & t16[15]);
                    nsreg[S_] = nsreg[N_] ^ nsreg[V_];
                    ncyc = 3'd2; end
                16'b1001_10?0_????_????: begin                                               // CBI / SBI
                    da = f_io5; dw_en = 1'b1; dw_addr = f_io5; dw_val = dmem_rd; dw_val[f_b] = ir[9];
                    if (f_io5 == 16'h0023 || f_io5 == 16'h0026 || f_io5 == 16'h0029)      // PINx: write-1 toggles that bit only
                        dw_val = ir[9] ? (8'h01 << f_b) : 8'h00;
                    ncyc = 3'd2; end
                16'b1001_10?1_????_????: begin da = f_io5; skipc = dmem_rd[f_b] == ir[9]; end   // SBIC / SBIS
                16'b1001_11??_????_????: begin                                               // MUL
                    pr = 16'(Rd * Rr); ww_en = 1'b1; ww_val = pr; nsreg[C_] = pr[15]; nsreg[Z_] = pr == 16'h0; ncyc = 3'd2; end
                16'b1011_0???_????_????: begin                                               // IN
                    da = f_io6; wb_en = 1'b1; wb_val = dmem_rd; end
                16'b1011_1???_????_????: begin dw_en = 1'b1; dw_addr = f_io6; dw_val = Rd; end  // OUT
                16'b1100_????_????_????: begin npc = pc + 14'd1 + {{2{ir[11]}}, ir[11:0]}; ncyc = 3'd2; end   // RJMP
                16'b1101_????_????_????: begin                                               // RCALL
                    commit = 1'b0; nst = S_PUSH2; dw_en = 1'b1; dw_addr = sp; dw_val = pc[7:0] + 8'd1; end
                16'b1110_????_????_????: begin wb_en = 1'b1; wb_idx = f_dh; wb_val = f_k8; end  // LDI
                16'b1111_0???_????_????: if (sreg[ir[2:0]] ^ ir[10]) begin                    // BRBS / BRBC
                    npc = pc + 14'd1 + {{7{ir[9]}}, ir[9:3]}; ncyc = 3'd2; end
                16'b1111_100?_????_0???: begin wb_en = 1'b1; wb_val = Rd; wb_val[f_b] = sreg[T_]; end   // BLD
                16'b1111_101?_????_0???: nsreg[T_] = Rd[f_b];                                           // BST
                16'b1111_11??_????_0???: skipc = Rd[f_b] == ir[9];                                       // SBRC / SBRS
                default: ;                                                                   // SLEEP WDR BREAK reserved: 1 cycle
                endcase
                if (skipc) begin commit = 1'b0; nst = S_SKIP; pm_a = pc + 14'd1; end
                else if (commit) pm_a = npc;
            end
        end
        // ---------------------------------------------------------------------
        S_W2: begin                                                                  // pm_rdata = second word
            step_clk = 1'b1;
            if (ir_l[10]) begin                                                      // JMP / CALL (1001 010x), else LDS/STS (1001 00xx)
                npc = pm_rdata[13:0];
                if (ir_l[1]) begin                                                   // CALL: low byte of pc + 2
                    nst = S_PUSH2; dw_en = 1'b1; dw_addr = sp; dw_val = pc[7:0] + 8'd2;
                end else begin commit = 1'b1; ncyc = 3'd3; end
            end else begin                                                           // LDS / STS
                commit = 1'b1; npc = pc + 14'd2; ncyc = 3'd2;
                if (ir_l[9]) begin dw_en = 1'b1; dw_addr = pm_rdata; dw_val = r[ir_l[8:4]]; end
                else begin da = pm_rdata; wb_en = 1'b1; wb_idx = ir_l[8:4]; wb_val = dmem_rd; rd_udr = pm_rdata == 16'h00C6; end
            end
            pm_a = npc;
        end
        // ---------------------------------------------------------------------
        S_LPM: begin                                                                 // pm_rdata = flash word at Z
            step_clk = 1'b1; commit = 1'b1; ncyc = 3'd3;
            wb_en = 1'b1; wb_val = Z[0] ? pm_rdata[15:8] : pm_rdata[7:0];
            wb_idx = (ir_l[11:9] == 3'b000) ? ir_l[8:4] : 5'd0;                      // 1001 000d dddd 01xx or R0 form
            if (ir_l[11:9] == 3'b000 && ir_l[0]) begin ww_en = 1'b1; ww_idx = 4'd15; ww_val = Z + 16'd1; end
            pm_a = npc;
        end
        // ---------------------------------------------------------------------
        S_SKIP: begin                                                                // pm_rdata = the skipped word
            step_clk = 1'b1; commit = 1'b1;
            if (is2w(pm_rdata)) begin npc = pc + 14'd3; ncyc = 3'd3; end
            else                begin npc = pc + 14'd2; ncyc = 3'd2; end
            pm_a = npc;
        end
        // ---------------------------------------------------------------------
        S_PUSH2: begin                                                               // high byte of the return address
            step_clk = 1'b1; commit = 1'b1;
            sp_en = 1'b1; sp_val = sp - 16'd2; dw_en = 1'b1; dw_addr = sp - 16'd1;
            if (ir_l[15:12] == 4'b1101) begin                                        // RCALL
                t16 = {2'b00, pc + 14'd1}; npc = pc + 14'd1 + {{2{ir_l[11]}}, ir_l[11:0]}; ncyc = 3'd3;
            end else if (ir_l == 16'h9509) begin                                     // ICALL
                t16 = {2'b00, pc + 14'd1}; npc = Z[13:0]; ncyc = 3'd3;
            end else begin                                                           // CALL
                t16 = {2'b00, pc + 14'd2}; npc = call_tgt; ncyc = 3'd4;
            end
            dw_val = t16[15:8];
            pm_a = npc;
        end
        // ---------------------------------------------------------------------
        S_POP2: begin                                                                // RET / RETI
            step_clk = 1'b1; commit = 1'b1; ncyc = 3'd4;
            npc = {ret_hi[5:0], sram_sp2};
            sp_en = 1'b1; sp_val = sp + 16'd2;
            if (ir_l[4]) nsreg[I_] = 1'b1;
            pm_a = npc;
        end
        // ---------------------------------------------------------------------
        S_IRQ2: begin                                                                // interrupt entry, second clk
            step_clk = 1'b1; commit = 1'b1; ncyc = 3'd4;
            dw_en = 1'b1; dw_addr = sp - 16'd1; dw_val = {2'b00, pc[13:8]};
            sp_en = 1'b1; sp_val = sp - 16'd2;
            nsreg[I_] = 1'b0;
            npc = irq_vec_l;
            pm_a = npc;
        end
        S_DEC: pm_a = pc;                                                            // hold: ir_l <= flash[pc]
        default: pm_a = 14'd0;                                                       // S_INIT
        endcase
    end
    assign pm_addr = pm_a;

    // =========================================================================
    // Peripherals over the step's cycles (cyc, cyc + ncyc]
    // =========================================================================
    wire [31:0] cyc_new = cyc + {29'd0, ncyc};
    reg  [3:0]  sh;
    always @* case (tccr2b[2:0])
        3'd1: sh = 4'd0;  3'd2: sh = 4'd3;  3'd3: sh = 4'd5;  3'd4: sh = 4'd6;
        3'd5: sh = 4'd7;  3'd6: sh = 4'd8;  default: sh = 4'd10;
    endcase
    wire [31:0] tk_d   = (cyc_new >> sh) - (cyc >> sh);
    wire [2:0]  ticks  = (tccr2b[2:0] == 3'd0) ? 3'd0 : tk_d[2:0];          // 0..4
    wire        t2_ctc = {tccr2b[3], tccr2a[1:0]} == 3'b010;

    // injection queue: bytes wait here for their due cycle (up to the card's
    // MIDI latency ahead: 128 holds 41 ms of a full-rate DIN stream)
    (* ram_style = "distributed" *) reg [7:0]  q_byte [0:127];
    (* ram_style = "distributed" *) reg [31:0] q_due  [0:127];
    reg  [7:0]  q_wp, q_rp;
    wire        q_empty = q_wp == q_rp;
    assign rx_full = (q_wp - q_rp) == 8'd128;
    wire [31:0] q_dd   = cyc_new - q_due[q_rp[6:0]];
    wire        q_take = !q_empty && !q_dd[31];

    // =========================================================================
    // State update
    // =========================================================================
    integer i;
    reg [7:0] t2c, t2f, sreg_nx;
    reg [1:0] rc;
    always @(posedge clk) begin
        step_v <= 1'b0;
        if (rx_wr && !rx_full) begin
            q_byte[q_wp[6:0]] <= rx_byte; q_due[q_wp[6:0]] <= rx_due; q_wp <= q_wp + 8'd1;
        end
        if (rst) begin
            st <= S_INIT; pc <= 14'd0; cyc <= 32'd0; sp <= 16'h08FF; sreg <= 8'h00; holdoff <= 1'b0;
            for (i = 0; i < 32; i = i + 1) r[i] <= 8'h00;
            ddrb <= 0; portb <= 0; ddrc <= 0; portc <= 0; ddrd <= 0; portd <= 0;
            tifr0 <= 0; tifr1 <= 0; tifr2 <= 0; timsk0 <= 0; timsk1 <= 0; timsk2 <= 0;
            gtccr <= 0; tccr0a <= 0; tccr0b <= 0; tcnt0 <= 0; ocr0a_r <= 0; ocr0b_r <= 0;
            tccr1a <= 0; tccr1b <= 0; tccr1c <= 0; tcnt1l <= 0; tcnt1h <= 0; icr1l <= 0; icr1h <= 0;
            ocr1al <= 0; ocr1ah <= 0; ocr1bl <= 0; ocr1bh <= 0; temp16 <= 0;
            tccr2a <= 0; tccr2b <= 0; tcnt2 <= 0; ocr2a <= 0; ocr2b <= 0; assr <= 0;
            ucsr0b <= 0; ucsr0c <= 8'h06; ubrr0l <= 0; ubrr0h <= 0; u0a_lo <= 0; dor0 <= 0; rxcnt <= 0;
            q_rp <= q_wp;
        end else if (st == S_INIT) begin
            st <= S_DEC;
        end else if (st == S_DEC) begin
            ir_l <= pm_rdata; st <= S_EXEC;
        end else begin
            // SRAM writes happen on any clk of a step (the first push of a call)
            if (dw_en && step_clk && dw_addr >= 16'h0100) sram[dw_addr[10:0] - 11'h100] <= dw_val;

            if (!commit) begin
                if (step_clk) begin                     // a multi-clk step continues
                    st <= nst;
                    if (st == S_EXEC) begin
                        if (take_irq) begin irq_vec_l <= irq_vec; irq_src_l <= irq_src; end
                        else ret_hi <= sram_sp1;        // used by RET/RETI only
                    end
                    if (st == S_W2) call_tgt <= pm_rdata[13:0];
                end
            end else begin
                st <= S_DEC;
                pc <= npc;
                cyc <= cyc_new;
                step_v <= 1'b1; step_n <= ncyc; step_irq <= st == S_IRQ2; step_pc <= pc;
                sreg_nx = nsreg;
                if (ww_en) begin r[{ww_idx, 1'b0}] <= ww_val[7:0]; r[{ww_idx, 1'b1}] <= ww_val[15:8]; end
                if (wb_en) r[wb_idx] <= wb_val;
                if (sp_en) sp <= sp_val;
                // timer2: the serviced flag clears at entry, then the step's ticks
                t2c = tcnt2; t2f = tifr2;
                if (st == S_IRQ2) t2f = t2f & ~{5'd0, irq_src_l[1], irq_src_l[0], irq_src_l[2]};
                for (i = 0; i < 4; i = i + 1) if (i < {29'd0, ticks}) begin
                    if (t2c == ocr2b) t2f[2] = 1'b1;
                    if (t2c == ocr2a) t2f[1] = 1'b1;
                    if (t2_ctc && t2c == ocr2a) t2c = 8'h00;
                    else begin
                        if (t2c == 8'hFF) t2f[0] = 1'b1;
                        t2c = t2c + 8'd1;
                    end
                end
                tcnt2 <= t2c; tifr2 <= t2f;
                // USART: reading UDR0 pops; a due byte lands in the two-level buffer
                rc = rxcnt;
                if (rd_udr && rc != 2'd0) begin rxbuf0 <= rxbuf1; rc = rc - 2'd1; end
                if (rd_udr) dor0 <= 1'b0;
                if (q_take) begin
                    q_rp <= q_rp + 8'd1;
                    if (ucsr0b[4]) begin
                        if (rc == 2'd2) dor0 <= 1'b1;
                        else begin
                            if (rc == 2'd0) rxbuf0 <= q_byte[q_rp[6:0]];
                            else            rxbuf1 <= q_byte[q_rp[6:0]];
                            rc = rc + 2'd1;
                        end
                    end
                end
                rxcnt <= rc;
                // data-space writes to the register file and the I/O space
                if (dw_en && dw_addr < 16'h0020) r[dw_addr[4:0]] <= dw_val;
                if (dw_en && dw_addr >= 16'h0020 && dw_addr < 16'h0100) begin
                    case (dw_addr[7:0])
                    8'h23: portb <= portb ^ dw_val;  8'h24: ddrb <= dw_val;  8'h25: portb <= dw_val;
                    8'h26: portc <= portc ^ dw_val;  8'h27: ddrc <= dw_val;  8'h28: portc <= dw_val;
                    8'h29: portd <= portd ^ dw_val;  8'h2A: ddrd <= dw_val;  8'h2B: portd <= dw_val;
                    8'h35: tifr0 <= tifr0 & ~dw_val; 8'h36: tifr1 <= tifr1 & ~dw_val;
                    8'h37: tifr2 <= t2f & ~dw_val;
                    8'h43: gtccr <= dw_val & 8'h80;  // PSRSYNC/PSRASY clear themselves
                    8'h44: tccr0a <= dw_val; 8'h45: tccr0b <= dw_val; 8'h46: tcnt0 <= dw_val;
                    8'h47: ocr0a_r <= dw_val; 8'h48: ocr0b_r <= dw_val;
                    8'h5D: sp[7:0] <= dw_val; 8'h5E: sp[15:8] <= dw_val;
                    8'h5F: sreg_nx = dw_val;
                    8'h6E: timsk0 <= dw_val; 8'h6F: timsk1 <= dw_val; 8'h70: timsk2 <= dw_val;
                    8'h80: tccr1a <= dw_val; 8'h81: tccr1b <= dw_val; 8'h82: tccr1c <= dw_val;
                    8'h84: begin tcnt1l <= dw_val; tcnt1h <= temp16; end
                    8'h86: begin icr1l  <= dw_val; icr1h  <= temp16; end
                    8'h88: begin ocr1al <= dw_val; ocr1ah <= temp16; end
                    8'h8A: begin ocr1bl <= dw_val; ocr1bh <= temp16; end
                    8'h85, 8'h87, 8'h89, 8'h8B: temp16 <= dw_val;
                    8'hB0: tccr2a <= dw_val; 8'hB1: tccr2b <= dw_val; 8'hB2: tcnt2 <= dw_val;
                    8'hB3: ocr2a <= dw_val;  8'hB4: ocr2b <= dw_val;  8'hB6: assr <= dw_val;
                    8'hC0: u0a_lo <= dw_val[1:0];
                    8'hC1: ucsr0b <= dw_val; 8'hC2: ucsr0c <= dw_val;
                    8'hC4: ubrr0l <= dw_val; 8'hC5: ubrr0h <= dw_val;
                    8'hC6: ;                         // the transmitter is not modelled
                    default: io_gen[dw_addr[7:0]] <= dw_val;
                    endcase
                end
                sreg <= sreg_nx;
                holdoff <= !sreg[I_] && sreg_nx[I_];    // this step set I: skip the next boundary
            end
        end
    end

endmodule

`default_nettype wire
