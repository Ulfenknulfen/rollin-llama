// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mcs96_core.sv -- Intel MCS-96 (first-generation 8x9x) CPU core.
//
// Semantics and timing come from Intel material ONLY: sim/mcs96/isa/NOTES.md
// and the decode table generated from mcs96_isa.tsv (mcs96_decode_pkg.sv).
// No emulator source is a dependency of this file or of that package; the
// MAME-derived oracle lives in the test harness, where it referees.
//
// Structure:
//   * multi-cycle FSM, exactly one instruction in flight.  Fabric cycles per
//     instruction are unconstrained; the *architectural* cost accumulates
//     separately in st_cycles from the generated Intel state-time table.
//     spends that freedom: MUL is a DSP48 and DIV is a 33-step iterative unit.
//   * register file 0x18-0xFF in core, stored as two byte-banked distributed
//     RAMs (even/odd on address bit 0) rather than 2048 flops; 0x02-0x17
//     routed to an external SFR port; 0x00-0x01 (ZERO) and 0x08
//     (INT_MASK == PSW[7:0]) serviced in core.
//   * one shared EA unit for all six addressing modes; the mode variant is
//     bit 0 of the second instruction byte (NOTES.md 3.1).
//   * honest halt: any encoding the table marks invalid, and any valid
//     encoding this core does not implement, lands in S_HALT with
//     dbg_unimpl latched.  Never a silent no-op.
//
// Instruction scope:
//   spine  LD LDB ST STB ADD(2/3-op) ADDB(2/3-op) CMP CMPB SJMP DJNZ
//   G-ALU  ADDC ADDCB SUB SUBB (2- and 3-op) SUBC SUBCB
//          INC INCB DEC DECB NEG NEGB CLR CLRB EXT EXTB NOT NOTB
//          AND ANDB (2- and 3-op) OR ORB XOR XORB  LDBSE LDBZE
//   G-FLOW LJMP BR[ ] the 16 conditional jumps JBC JBS
//          SCALL LCALL RET PUSH POP PUSHF POPF TRAP
//          SKIP NOP RST EI DI SETC CLRC CLRVT
//   G-SMD  SHR SHRB SHRL SHL SHLB SHLL SHRA SHRAB SHRAL NORML
//          MULU MULUB DIVU DIVUB (and the FE/SIGND page MUL MULB DIV DIVB)
// over all addressing modes, plus interrupt entry.  With G-SMD the
// first-generation instruction set is COMPLETE: everything that still halts
// is undefined (26 rows), XCH/XCHB, the bare FE prefix, or an unused FE-page
// slot.  `op_implemented` and the S_EXEC / S_WB cases remain the extension
// points documented at the sites below.

module mcs96_core
    import mcs96_decode_pkg::*;
#(
    // External bus width.  1 = the 16-bit-bus 8X9X every figure in
    // mcs96_isa.tsv is measured on (C8095-90, old MT-32 board).  0 = the
    // P8098's permanently 8-bit bus (CM-32L / LAPC-I), which charges the same
    // base figures PLUS the per-row operand/stack penalties in
    // mcs96_isa_bus8.tsv PLUS fetch starvation out of a MODELLED prefetch
    // queue.  ARCHITECTURAL SEMANTICS ARE IDENTICAL IN BOTH MODES: this
    // parameter reaches st_cycles and nothing else.
    // isa/NOTES.md section 9.
    parameter bit BUS16 = 1'b1,
    // Intel AO 13.2 (p.1-47): PC = 2080H out of reset.
    parameter logic [15:0] RESET_PC = 16'h2080,
    // Intel AO 4.1 (p.1-6): interrupt vectors at 2000H + 2*level.
    parameter logic [15:0] VECTOR_BASE = 16'h2000,
    // ---- the BH-era reset sequence ---------------
    // The 809X-**90** on the gen-1 MT-32 board has no Chip Configuration
    // Register at all; the BH/JF/98 generation does, and loads it from the
    // Chip Configuration Byte at VECTOR_BASE+18H before the first instruction
    // fetch.  Intel, HW p.1-4 / AO p.1-47, verbatim:
    //
    //   "After the RESET pin is brought high, a ten state reset sequence is
    //    executed.  During this time, the Chip Configuration Byte (CCB) is
    //    read from location 2018H and written to the 8X9X Chip Configuration
    //    Register (CCR). ... If the voltage on the EA pin selects the external
    //    execution only mode the CCB is read from external memory."
    //
    // and, from the CCR description on the same page: "The 8X9X will correctly
    // read this location in every bus mode."  The CM-32L's P8098 is ROMless
    // (/EA = 0), so on that board the read is a real external byte cycle -- the
    // very first thing the part puts on the bus.  Modelled here as one ordinary
    // byte load, so the board sees it exactly as the silicon would.
    //
    // Nothing downstream *consumes* the byte: every field of the CCR
    // (bus width, ready control, ALE/ADV, WR/WRL, lock bits) describes bus
    // behaviour this core models by parameter rather than at run time.  It is
    // latched into `dbg_ccb` so the harness can check that the ROM's byte
    // agrees with the parameters -- an emergent cross-check, not a control
    // input.  DEFAULT 0 keeps the -90 behaviour unchanged.
    parameter bit CCB_RESET_READ = 1'b0,
    // State times the reset sequence itself costs, charged before the first
    // instruction.  10 on the BH generation (the sentence above), 0 on the -90,
    // for which Intel prints no such figure.
    parameter int RESET_STATES = 0
) (
    input  logic        clk,
    input  logic        rst_n,

    // ---- program / data bus: synchronous, single port, little-endian ------
    // Byte accesses carry data in bits [7:0] regardless of address parity.
    output logic [15:0] bus_addr,
    output logic        bus_rd,
    output logic        bus_wr,
    output logic        bus_size,     // 0 = byte, 1 = word
    output logic [15:0] bus_wdata,
    input  logic [15:0] bus_rdata,
    input  logic        bus_rdy,      // wait-state handshake; tie 1 if none

    // ---- SFR window 0x02-0x17 --------------------------------------------
    output logic [7:0]  sfr_addr,
    output logic        sfr_rd,
    output logic        sfr_wr,
    output logic        sfr_size,     // 0 = byte, 1 = word
    output logic [15:0] sfr_wdata,
    input  logic [15:0] sfr_rdata,

    // ---- interrupts -------------------------------------------------------
    input  logic [7:0]  irq_pending,  // INT_PENDING, driven by the controller
    output logic        irq_ack,      // 1-cycle pulse when an entry is taken
    output logic [2:0]  irq_ack_level,

    // ---- force-in: full architectural state load for test setup ----------
    input  logic        force_valid,      // pulse: load pc/psw/st_cycles and
                                          //   restart the FSM at S_FETCH0
    input  logic [15:0] force_pc,
    input  logic [15:0] force_psw,
    input  logic [31:0] force_st_cycles,
    input  logic        force_reg_we,     // independent regfile byte write
    input  logic [7:0]  force_reg_addr,
    input  logic [7:0]  force_reg_data,

    // ---- lockstep / debug -------------------------------------------------
    output logic [15:0] dbg_pc,       // PC *after* the retired instruction
    output logic        dbg_unimpl,   // latched: undefined / unimplemented
    output logic        dbg_halt,
    output logic [31:0] st_cycles,    // architectural Intel state times

    // The Chip Configuration Byte this part read out of VECTOR_BASE+18H at
    // reset, and a flag saying it really did read it.  Both are constant for
    // the whole run.  CCB_RESET_READ = 0 leaves them 00 / 0.
    output logic [7:0]  dbg_ccb,
    output logic        dbg_ccb_v
);

    // =====================================================================
    // Architectural state
    // =====================================================================
    // 0x00-0x17 is the SFR window and is NOT stored here; those bytes stay 0
    // and are never read by the access engine.  0x18-0xFF is the register
    // file proper, 0x18-0x19 being SP (Intel AO p.1-7: SP is an ordinary
    // register, not an SFR).
    // The file is stored as TWO 128 x 8 byte banks split on address bit 0, so
    // that it is a distributed RAM (one write port, async read) instead of
    // 2048 flops behind three 256:1 byte muxes.  MEASURED: the flop form
    // at ~5000 LUTs out of mcs96_core's 10.2k on the XC7S50; the banks are
    // ~100.
    //
    // The split is exact, not approximate, and it works because of ONE
    // property of the access engine: `acc_ea` masks bit 0 off every WORD
    // access (AO p.1-17), so `a_reg[0]` is always 0
    // when `acc_word` is set.  Therefore the one place that touches two bytes
    // at once -- `regfile[a_reg]` together with `regfile[a_reg+1]` -- always
    // touches the EVEN byte of a pair and the ODD byte of the SAME pair, i.e.
    // one byte in each bank AT THE SAME INDEX.  One write port per bank, one
    // shared index, covers every architectural write; a BYTE write picks its
    // bank with a_reg[0] at that same index.
    (* ram_style = "distributed" *) logic [7:0] rf_e [0:127];   // 0x00,02,04..
    (* ram_style = "distributed" *) logic [7:0] rf_o [0:127];   // 0x01,03,05..

`ifdef VERILATOR
    // READ-ONLY flat view of the banks for the harnesses, which reach into
    // `regfile` directly.  They only ever
    // READ it -- every harness WRITE goes through the force_reg_* port -- so a
    // mirror is a faithful stand-in.  It is written from exactly the same
    // rf_we_*/rf_widx/rf_wd_* signals as the banks themselves, in the same
    // always_ff, so it cannot drift from them.  Absent in synthesis.
    logic [7:0] regfile [0:255] /*verilator public_flat_rd*/;
`endif

    // SP shadow.  dbg_sp reads regfile[0x18]/[0x19] at a CONSTANT address,
    // which out of a distributed RAM would cost a whole extra replicated read
    // port; a 16-bit shadow written by the same write port is cheaper and
    // exact.  0x18/0x19 is bank index 0x0C, even and odd byte.
    logic [15:0] sp_shadow;

    logic [15:0] pc, ppc, psw;
    logic [31:0] st_acc;

    // PSW bit positions, Intel AO Figure 16 (p.1-20) / HW p.2-57.
    localparam int PSW_ST = 8, PSW_I = 9, PSW_C = 11,
                   PSW_VT = 12, PSW_V = 13, PSW_N = 14, PSW_Z = 15;

    assign dbg_pc       = pc;
    assign st_cycles    = st_acc;

    // =====================================================================
    // Access engine: one data or program access at a time
    // =====================================================================
    typedef enum logic [1:0] { AC_IDLE, AC_SFR, AC_BUS } acc_state_e;
    acc_state_e  acc_st;

    logic        acc_req;      // FSM -> engine, held until acc_done
    logic        acc_we;
    logic        acc_word;
    logic        acc_prog;     // force the program bus (instruction fetch)
    logic [15:0] acc_addr;
    logic [15:0] acc_wdata;
    logic [15:0] acc_rdata;
    logic        acc_done;
    logic        imask_we;     // engine -> FSM: a store hit INT_MASK (08H)
    logic [7:0]  imask_d;

    // Effective address after Intel's word-alignment rule.  AO p.1-17: "the
    // address of a word is the address of its least significant byte ... word
    // operations to odd addresses are not guaranteed to operate in a
    // consistent manner".  We resolve that ambiguity by masking down; see
    //
    wire [15:0] acc_ea    = acc_word ? {acc_addr[15:1], 1'b0} : acc_addr;
    wire        a_lo      = (acc_ea[15:8] == 8'h00) && !acc_prog;
    wire [7:0]  a_reg     = acc_ea[7:0];
    wire        a_isrf    = a_lo && (a_reg >= 8'h18);
    wire        a_zero    = a_lo && (a_reg <= 8'h01);        // ZERO register
    wire        a_imask_b = a_lo && !acc_word && (a_reg == 8'h08);
    wire        a_imask_w = a_lo &&  acc_word && (a_reg == 8'h08);
    wire        a_intern  = a_isrf || a_zero || a_imask_b;
    wire        a_sfrport = a_lo && !a_isrf && !a_zero && !a_imask_b;
    wire        acc_go    = acc_req && !acc_done;

    // ---- register-file bank ports (see the declaration for the split) -----
    // ONE write port per bank, shared by the FSM's architectural write and the
    // test force-in port.  Force has priority, exactly as the two statements
    // this replaces did: the force-in assignment sat AFTER the case, so it
    // already won a same-cycle tie.  The two can no longer BOTH land in one
    // cycle, which the VERILATOR guard below turns into a hard error; in the
    // card build force_reg_we is tied 0 (mt32_board) and the mux vanishes.
    wire       rf_fsm_wr = (acc_st == AC_IDLE) && acc_go && a_intern
                           && acc_we && a_isrf;
    wire       rf_force  = force_reg_we && (force_reg_addr >= 8'h18);
    wire [6:0] rf_widx   = rf_force ? force_reg_addr[7:1] : a_reg[7:1];
    wire       rf_we_e   = rf_force ? ~force_reg_addr[0]
                                    : (rf_fsm_wr && (acc_word || !a_reg[0]));
    wire       rf_we_o   = rf_force ?  force_reg_addr[0]
                                    : (rf_fsm_wr && (acc_word ||  a_reg[0]));
    wire [7:0] rf_wd_e   = rf_force ? force_reg_data : acc_wdata[7:0];
    wire [7:0] rf_wd_o   = rf_force ? force_reg_data
                                    : (acc_word ? acc_wdata[15:8]
                                                : acc_wdata[7:0]);
    // Async reads.  Both halves of a word share ONE index because acc_ea has
    // already forced a_reg[0] to 0 whenever acc_word is set.
    wire [7:0] rf_rd_e   = rf_e[a_reg[7:1]];        // regfile[a_reg & ~1]
    wire [7:0] rf_rd_o   = rf_o[a_reg[7:1]];        // regfile[a_reg |  1]
    wire [7:0] rf_rd_b   = a_reg[0] ? rf_rd_o : rf_rd_e;   // regfile[a_reg]

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            acc_st    <= AC_IDLE;
            acc_done  <= 1'b0;
            acc_rdata <= 16'h0;
            bus_rd    <= 1'b0;
            bus_wr    <= 1'b0;
            bus_addr  <= 16'h0;
            bus_size  <= 1'b0;
            bus_wdata <= 16'h0;
            sfr_rd    <= 1'b0;
            sfr_wr    <= 1'b0;
            sfr_addr  <= 8'h0;
            sfr_size  <= 1'b0;
            sfr_wdata <= 16'h0;
            imask_we  <= 1'b0;
            imask_d   <= 8'h0;
        end else begin
            acc_done <= 1'b0;
            sfr_rd   <= 1'b0;
            sfr_wr   <= 1'b0;
            imask_we <= 1'b0;
            case (acc_st)
                AC_IDLE: begin
                    bus_rd <= 1'b0;
                    bus_wr <= 1'b0;
                    if (acc_go) begin
                        if (a_intern) begin
                            // ---- serviced inside the core ----------------
                            // the architectural regfile write itself is
                            // issued through the shared bank port below
                            // ZERO: write discarded (AO p.1-20, "fixed at
                            // zero by hardware").
                            if (a_zero)
                                acc_rdata <= 16'h0000;
                            else if (a_imask_b)
                                acc_rdata <= {8'h00, psw[7:0]};
                            else
                                acc_rdata <= acc_word
                                    ? {rf_rd_o, rf_rd_e}
                                    : {8'h00, rf_rd_b};
                            acc_done <= 1'b1;
                        end else if (a_sfrport) begin
                            sfr_addr  <= a_reg;
                            sfr_size  <= acc_word;
                            sfr_wdata <= acc_wdata;
                            sfr_rd    <= ~acc_we;
                            sfr_wr    <=  acc_we;
                            acc_st    <= AC_SFR;
                        end else begin
                            bus_addr  <= acc_ea;
                            bus_size  <= acc_word;
                            bus_wdata <= acc_wdata;
                            bus_rd    <= ~acc_we;
                            bus_wr    <=  acc_we;
                            acc_st    <= AC_BUS;
                        end
                        // PSW[7:0] IS the interrupt mask register, also
                        // addressable as byte SFR 08H (AO Figure 16).  Any
                        // store that covers 08H updates it.
                        if (acc_we && a_lo && (a_reg == 8'h08)) begin
                            imask_we <= 1'b1;
                            imask_d  <= acc_wdata[7:0];
                        end
                    end
                end
                AC_SFR: begin
                    // A word access at 08H spans INT_MASK (== PSW low byte)
                    // and INT_PENDING; the port supplies the high half, the
                    // core the low half.
                    acc_rdata <= a_imask_w
                        ? {sfr_rdata[15:8], psw[7:0]} : sfr_rdata;
                    acc_done  <= 1'b1;
                    acc_st    <= AC_IDLE;
                end
                AC_BUS: begin
                    if (bus_rdy) begin
                        acc_rdata <= acc_word ? bus_rdata
                                              : {8'h00, bus_rdata[7:0]};
                        acc_done  <= 1'b1;
                        bus_rd    <= 1'b0;
                        bus_wr    <= 1'b0;
                        acc_st    <= AC_IDLE;
                    end
                end
                default: acc_st <= AC_IDLE;
            endcase
        end
    end

    // ---- the one register-file write port ---------------------------------
    // Serves both the FSM's architectural write and the force-in test port;
    // the mux that picks between them is beside acc_go above.
    //
    // THIS BLOCK IS DELIBERATELY OUTSIDE THE ASYNC-RESET always_ff ABOVE, and
    // must stay outside it.  Vivado refuses distributed- or block-RAM
    // inference for any array written in a block that has an asynchronous
    // reset in its sensitivity list ("RAM is sensitive to asynchronous reset
    // signal. this RTL style is not supported", Synth 8-4767) -- the array
    // itself needing no reset does not save it.  Written this way the banks
    // infer as RAM128X1S; written inside the block above they are 2048 flops
    // behind muxes, which would cost ~5000 LUTs.
    //
    // The synchronous `if (rst_n)` keeps the original semantics exactly: the
    // writes must not sit in the else-branch of the reset, or none of them
    // happened while rst_n was low.  It costs nothing -- it just ANDs into the
    // RAM's write enable.
    // SYNCASYNCNET is expected here and is the whole point: rst_n is used
    // ASYNCHRONOUSLY by every other block in this file and SYNCHRONOUSLY by
    // this one, because an array written under an async reset cannot infer as
    // RAM (see above).  Waived deliberately so a genuinely accidental one
    // elsewhere still shows up.
    /* verilator lint_off SYNCASYNCNET */
    always_ff @(posedge clk) begin
        if (rst_n) begin
            if (rf_we_e) begin
                rf_e[rf_widx] <= rf_wd_e;
                if (rf_widx == 7'h0C) sp_shadow[7:0]  <= rf_wd_e;  // 0x18
            end
            if (rf_we_o) begin
                rf_o[rf_widx] <= rf_wd_o;
                if (rf_widx == 7'h0C) sp_shadow[15:8] <= rf_wd_o;  // 0x19
            end
`ifdef VERILATOR
            // flat mirror for the harnesses -- same signals, same cycle
            if (rf_we_e) regfile[{rf_widx, 1'b0}] <= rf_wd_e;
            if (rf_we_o) regfile[{rf_widx, 1'b1}] <= rf_wd_o;
            if (rf_force && rf_fsm_wr)
                $error("mcs96_core: force-in and architectural regfile writes collided");
`endif
        end
    end
    /* verilator lint_on SYNCASYNCNET */

    // =====================================================================
    // Instruction registers and decode
    // =====================================================================
    logic        ir_fe;
    logic [7:0]  ir_op;
    logic [7:0]  ob [0:4];       // operand bytes, in stream order
    logic [2:0]  ob_i;           // next operand byte index
    logic [2:0]  ob_n;           // total operand bytes to fetch
    logic [2:0]  ea_n;           // of which, EA bytes

    dec_t d;                     // latched decode entry

    wire         var_b = ((d.mf == MF_INDIRECT) || (d.mf == MF_INDEXED))
                         && ob[0][0];

    /* verilator lint_off UNUSEDSIGNAL */
    // The operand type an immediate follows.  Normally that is sz_src, but the
    // one-operand class (FC_EA1) has no separate source: its single operand IS
    // the destination and sz_src is SZ_NONE.  `PUSH #data16` (C9, len 3) is the
    // only FC_EA1 immediate in the set, and reading sz_src there would make it
    // a one-byte immediate.
    function automatic sz_e opnd_sz(input dec_t e);
        opnd_sz = (e.fc == FC_EA1) ? e.sz_dst : e.sz_src;
    endfunction

    // Number of EA operand bytes.  `first` is ob[0] once it has been read.
    function automatic logic [2:0] ea_bytes(input dec_t e,
                                            input logic [7:0] first);
        case (e.fc)
            FC_NONE:   ea_bytes = 3'd0;
            FC_IGN8:   ea_bytes = 3'd1;
            FC_REL8:   ea_bytes = 3'd1;
            FC_REL11:  ea_bytes = 3'd1;
            FC_REL16:  ea_bytes = 3'd2;
            FC_SHIFT:  ea_bytes = 3'd2;
            FC_RREL8:  ea_bytes = 3'd2;
            default:   // FC_EA1 / FC_EA2 / FC_EA3
                case (e.mf)
                    MF_DIRECT:   ea_bytes = 3'd1;
                    MF_IMM:      ea_bytes = (opnd_sz(e) == SZ_WORD) ? 3'd2
                                                                    : 3'd1;
                    MF_INDIRECT: ea_bytes = 3'd1;
                    MF_INDEXED:  ea_bytes = first[0] ? 3'd3 : 3'd2;
                    default:     ea_bytes = 3'd0;
                endcase
        endcase
    endfunction

    function automatic logic [2:0] reg_bytes(input dec_t e);
        case (e.fc)
            FC_EA3:  reg_bytes = 3'd2;      // Breg, Dreg
            FC_EA2:  reg_bytes = 3'd1;      // Dreg
            default: reg_bytes = 3'd0;
        endcase
    endfunction

    // Scope gate: widened together with the S_EXEC / S_WB cases below.
    function automatic logic op_implemented(input dec_t e);
        if (!e.valid) return 1'b0;
        case (e.eu)
            // G-LDST spine plus the G-ALU two- and three-operand group.
            // The format class -- not the mnemonic -- decides: EU_SUB also
            // backs SUBB, EU_AND also backs ANDB, and so on.
            EU_LD,   EU_ST,   EU_ADD,  EU_CMP,
            EU_ADDC, EU_SUB,  EU_SUBC,
            EU_AND,  EU_OR,   EU_XOR,
            EU_LDBSE, EU_LDBZE:
                op_implemented = (e.fc == FC_EA2) || (e.fc == FC_EA3);
            // G-ALU single-register group (CLR/NOT/NEG/DEC/EXT/INC + B forms).
            // FC_EA1 is shared with PUSH/POP/BR, which stay out of scope, so
            // the class test is what keeps them halting.
            EU_CLR, EU_NOT, EU_NEG, EU_INC, EU_DEC, EU_EXT:
                op_implemented = (e.fc == FC_EA1);
            EU_SJMP:  op_implemented = (e.fc == FC_REL11);
            EU_DJNZ:  op_implemented = (e.fc == FC_RREL8);
            // ---- G-FLOW ------------------------------------------------
            // Jumps.  FC_REL8 is the sixteen conditional jumps (D0-DF); the
            // condition itself is opcode[3:0], the only place Intel encodes
            // it.  BR shares FC_EA1 with PUSH/POP and the single-operand ALU,
            // so the EU -- not the class -- is what selects it.
            EU_LJMP:  op_implemented = (e.fc == FC_REL16);
            EU_JCC:   op_implemented = (e.fc == FC_REL8);
            EU_JBC, EU_JBS:
                      op_implemented = (e.fc == FC_RREL8);
            EU_BR:    op_implemented = (e.fc == FC_EA1);
            // Calls and the stack.  PUSH/POP carry the full mode matrix.
            EU_SCALL: op_implemented = (e.fc == FC_REL11);
            EU_LCALL: op_implemented = (e.fc == FC_REL16);
            EU_PUSH, EU_POP:
                      op_implemented = (e.fc == FC_EA1);
            EU_RET, EU_PUSHF, EU_POPF, EU_TRAP:
                      op_implemented = (e.fc == FC_NONE);
            // Misc one-byte control.  SKIP is the lone FC_IGN8 encoding.
            EU_NOP, EU_RST, EU_EI, EU_DI, EU_SETC, EU_CLRC, EU_CLRVT:
                      op_implemented = (e.fc == FC_NONE);
            EU_SKIP:  op_implemented = (e.fc == FC_IGN8);
            // ---- G-SHIFT-MULDIV ----------------------------------------
            // The nine shifts and NORML are the whole FC_SHIFT class.
            EU_SHR, EU_SHL, EU_SHRA, EU_NORML:
                      op_implemented = (e.fc == FC_SHIFT);
            // MULU/MUL carry BOTH the 2-operand (FC_EA2) and the 3-operand
            // (FC_EA3) row; DIVU/DIV only the 2-operand one, so the class
            // test is what keeps a hypothetical 3-operand divide halting.
            EU_MULU, EU_MUL:
                      op_implemented = (e.fc == FC_EA2) || (e.fc == FC_EA3);
            EU_DIVU, EU_DIV:
                      op_implemented = (e.fc == FC_EA2);
            default: op_implemented = 1'b0;
        endcase
    endfunction

    /* verilator lint_on UNUSEDSIGNAL */

    // ---- decoded operand fields (valid once ob[] is complete) ------------
    wire [7:0]  f_breg = ob[ea_n];
    wire [7:0]  f_dreg = ob[ea_n + (d.three_op ? 3'd1 : 3'd0)];
    wire [7:0]  f_ptr  = {ob[0][7:1], 1'b0};
    wire [15:0] f_disp = var_b ? {ob[2], ob[1]}            // long: 16-bit
                               : {{8{ob[1][7]}}, ob[1]};   // short: sign-ext
    // SJMP / SCALL: opcode[2:0] are the three high bits of an 11-bit
    // 2's-complement displacement (HB p.3-55: "where xxx holds the three high
    // order bits").
    wire [15:0] f_rel11 = {{5{ir_op[2]}}, ir_op[2:0], ob[0]};
    // FC_REL8  (the sixteen conditional jumps): the sign-extended byte that
    // follows the opcode.  FC_RREL8 (DJNZ/JBC/JBS) puts its displacement one
    // byte later, after the register byte.
    wire [15:0] f_rel8_0 = {{8{ob[0][7]}}, ob[0]};
    wire [15:0] f_rel8   = {{8{ob[1][7]}}, ob[1]};
    // FC_REL16 (LJMP / LCALL): low byte first.
    wire [15:0] f_disp16 = {ob[1], ob[0]};
    wire        f_wsrc  = (d.sz_src == SZ_WORD) || (d.sz_src == SZ_LONG);
    wire        f_wdst  = (d.sz_dst == SZ_WORD) || (d.sz_dst == SZ_LONG);

    // ---- FC_EA1: one register operand, read-modify-write ------------------
    // The single operand byte IS the destination; there is no Dreg byte and
    // sz_src is SZ_NONE, so both the operand read and the write-back follow
    // sz_dst.  EXT is the only SZ_LONG member: its operand is a double-word,
    // which AO pp.1-18/1-25 require to sit at an address "evenly divisible by
    // 4", so its register byte is masked to mod 4 and the sign half it stores
    // goes to +2.
    wire        is_ea1  = (d.fc == FC_EA1);
    wire [7:0]  ea1_reg = (d.sz_dst == SZ_LONG) ? {ob[0][7:2], 2'b00} : ob[0];
    wire [15:0] ea1_hi  = (d.sz_dst == SZ_LONG) ? 16'd2 : 16'd0;
    // Operand-read width.  EA2/EA3 read the source at sz_src; EA1 has none, so
    // its single operand -- immediate, register or memory -- follows sz_dst.
    // This is also the auto-increment step selector (AO 3.2: +1 for BYTE, +2
    // for WORD): reading f_wsrc there would step an FC_EA1 pointer by 1,
    // because sz_src is SZ_NONE for the whole class.
    wire        src_word = is_ea1 ? f_wdst : f_wsrc;
    wire [15:0] f_imm    = src_word ? {ob[1], ob[0]} : {8'h00, ob[0]};

    // ---- FC_SHIFT: [count-or-register byte][operand register] -------------
    // NOTES.md UNCERTAIN-6, transcribed from HB p.3-1: the first operand byte
    // is a LITERAL count when it is 0-15 and the address of a byte register
    // holding the count when it is >= 16 ("indirect"), truncated to its five
    // least significant bits.  NORML's first byte is not a count at all -- it
    // is the byte register the shift count is WRITTEN to -- so it never takes
    // the indirect path.  The second byte is the operand register; a
    // double-word operand is masked to mod 4, which is what the referee does
    // for SHRL/SHLL/SHRAL/NORML too.
    wire        is_shift = (d.fc == FC_SHIFT);
    wire [7:0]  sh_reg   = (d.sz_dst == SZ_LONG) ? {ob[1][7:2], 2'b00} : ob[1];
    wire        sh_ind   = (d.eu != EU_NORML) && (ob[0] >= 8'h10);

    // ---- MUL / DIV destination -------------------------------------------
    // A double-word destination (MULU/MUL 16x16->32, DIVU/DIV 32/16) is mod-4
    // masked, exactly as EXT's operand is; a word destination (MULUB/MULB,
    // DIVUB/DIVB) only gets the ordinary even-address masking the access
    // engine already applies.
    wire        dst_long = (d.sz_dst == SZ_LONG);
    wire [7:0]  md_dreg  = dst_long ? {f_dreg[7:2], 2'b00} : f_dreg;

    // =====================================================================
    // Main FSM
    // =====================================================================
    typedef enum logic [5:0] {
        S_FETCH0, S_FETCH1, S_DECODE, S_OPF,
        S_EA_RD, S_SRC_RD, S_B_RD, S_D_RD,
        S_EXEC, S_WB, S_WB2, S_WB3, S_AINC, S_DRAIN, S_RETIRE,
        // G-SMD operand plumbing: the shift count (which may itself live in a
        // register), the second half of a double-word shift operand, and the
        // second half of a 32-bit dividend.
        S_SH_CNT, S_SH_LO, S_SH_HI, S_MD_HI, S_MD_HI2,
        // G-FLOW stack engine, shared by PUSH/PUSHF/SCALL/LCALL/TRAP and by
        // POP/POPF/RET.  One access per state, in Intel's own order:
        // SP is read, then written, and only then is the stack word moved.
        S_STK_RSP, S_STK_WSP, S_STK_VAL, S_STK_VAL2, S_STK_WR,
        S_STK_RD,  S_STK_RD2, S_STK_DST, S_TRAP_VEC, S_TRAP_VEC2,
        S_STK_FIN,
        S_IRQ_RDSP, S_IRQ_WRSP, S_IRQ_PUSH, S_IRQ_DRAIN, S_IRQ_VEC,
        // BH-era reset sequence: read the CCB, then fetch.  Unreachable when
        // CCB_RESET_READ = 0 (the reset branch goes straight to S_FETCH0).
        S_CCB, S_CCB_W,
        S_HALT
    } state_e;
    state_e cs;

    logic [15:0] ea;         // effective address of the data operand
    logic [15:0] srcv;       // source operand value
    logic [15:0] bregv;      // 3-operand SRC1
    logic [15:0] dstv;       // destination's prior value
    logic [15:0] resv;       // result (low half)
    logic [15:0] resv_hi;    // result, high half of a 32-bit one
    logic [15:0] srchi;      // high half of a double-word shift operand
    logic [15:0] dsthi;      // high half of a 32-bit dividend
    logic [4:0]  shcnt;      // shift count, already truncated to 5 bits
    logic [4:0]  nrmcnt;     // NORML's normalisation count
    logic [15:0] ptrv;       // indirect / index register value
    logic        taken;      // branch taken (state-time selection)
    logic [15:0] sp_new;     // SP after the push / pop update
    logic [15:0] stk_a;      // stack word address this instruction touches
    logic [15:0] stkv;       // value pushed, or value popped
    logic        sp_ext;     // SP pointed outside the register file at entry
    logic [2:0]  irq_lvl;
    logic [15:0] irq_sp;
    logic        irq_inh;    // AO 4.4: previous instruction inhibits ack

    // Which half of the stack engine an EU uses.  PUSH-side: SP down, then the
    // word out.  POP-side: the word in, then SP up.
    wire eu_push_fam = (d.eu == EU_PUSH)  || (d.eu == EU_PUSHF) ||
                       (d.eu == EU_SCALL) || (d.eu == EU_LCALL) ||
                       (d.eu == EU_TRAP);
    wire eu_pop_fam  = (d.eu == EU_POP)   || (d.eu == EU_POPF)  ||
                       (d.eu == EU_RET);

    // Conditional-jump condition.  Intel encodes it in opcode[3:0] and nowhere
    // else, so it is read from the opcode exactly as SJMP's high displacement
    // bits and JBC/JBS's bit number are.  Low three bits pick the predicate,
    // bit 3 inverts it -- D0-D7 are the "not" forms of D8-DF, term for term
    // (mcs96_isa.tsv states_notes, D0-DF):
    //   D8 JST  ST=1        D0 JNST ST=0
    //   D9 JH   C=1 & Z=0   D1 JNH  C=0 | Z=1
    //   DA JLE  N=1 | Z=1   D2 JGT  N=0 & Z=0
    //   DB JC   C=1         D3 JNC  C=0
    //   DC JVT  VT=1        D4 JNVT VT=0
    //   DD JV   V=1         D5 JNV  V=0
    //   DE JLT  N=1         D6 JGE  N=0
    //   DF JE   Z=1         D7 JNE  Z=0
    logic cc_base;
    always_comb begin
        case (ir_op[2:0])
            3'd0:    cc_base = psw[PSW_ST];
            3'd1:    cc_base = psw[PSW_C] & ~psw[PSW_Z];
            3'd2:    cc_base = psw[PSW_N] | psw[PSW_Z];
            3'd3:    cc_base = psw[PSW_C];
            3'd4:    cc_base = psw[PSW_VT];
            3'd5:    cc_base = psw[PSW_V];
            3'd6:    cc_base = psw[PSW_N];
            default: cc_base = psw[PSW_Z];
        endcase
    end
    wire cc_true = ir_op[3] ? cc_base : ~cc_base;

    // JBC / JBS: the bit number is opcode[2:0], the operand a BYTE register.
    wire [7:0] jb_src  = srcv[7:0];
    wire       jb_bit  = jb_src[ir_op[2:0]];
    wire       jb_take = (d.eu == EU_JBS) ? jb_bit : ~jb_bit;

    // pending interrupt: highest enabled+pending level, global I set
    wire [7:0]  irq_live = psw[7:0] & irq_pending;
    wire        irq_req  = (|irq_live) && psw[PSW_I] && !irq_inh;
    logic [2:0] irq_top;
    always_comb begin
        irq_top = 3'd0;
        for (int i = 0; i < 8; i++)
            if (irq_live[i]) irq_top = i[2:0];    // priority 7 highest
    end

    // architectural state-time charge for the instruction in flight; added
    // on the way INTO S_RETIRE so st_cycles is final at the retire pulse
    // Architectural charge.  st_a/st_b are Intel's INTERNAL-stack figures.
    // STV_SHIFT is Intel's "7 + 1 per shift, at least 8 states even for a zero
    // shift" (DS note 7): st_a carries the 7, st_min the floor.  STV_NORML is
    // "11 + 1 per shift", st_max = 42 being the derived ceiling (UNCERTAIN-7).
    // Both consume the variable part exactly the way STV_BRANCH consumes
    // `taken` -- a register the execute stage has already settled.
    wire [7:0] st_shift = (shcnt == 5'd0) ? d.st_min
                                          : (d.st_a + {3'd0, shcnt});
    wire [7:0] st_norml = d.st_a + {3'd0, nrmcnt};
    wire [7:0] st_int = (d.stv == STV_MODEBIT) ? (var_b ? d.st_b : d.st_a)
                      : (d.stv == STV_BRANCH)  ? (taken ? d.st_a : d.st_nt)
                      : (d.stv == STV_SHIFT)   ? st_shift
                      : (d.stv == STV_NORML)   ? st_norml
                                               : d.st_a;
    // Intel prints the external-stack figures two different ways (NOTES.md
    // 2.2): note 5 puts them in the states_external column (SCALL/LCALL/RET/
    // TRAP, extk == EXTK_STACK), while PUSH/POP/PUSHF/POPF keep that column
    // for the external-OPERAND surcharge and print the external-stack table in
    // the notes, which the generator lifts into xs_a/xs_b.  Rows that carry
    // neither fall through to st_int, so sp_ext is a don't-care for every
    // instruction that never touches the stack.
    wire [7:0] st_xstk = (d.extk == EXTK_STACK) ? (var_b ? d.st_x_b : d.st_x_a)
                       : d.has_xstack           ? (var_b ? d.xs_b   : d.xs_a)
                                                : st_int;
    wire [7:0] st_now  = sp_ext ? st_xstk : st_int;

    // =====================================================================
    // BUS8: the P8098 8-bit-bus charge.  Full derivation, and both of its
    // documented approximations; the Intel material
    // it rests on is isa/NOTES.md section 9.
    //
    // Everything below is DEAD when BUS16 = 1 -- `st_chg` folds to `st_now`
    // and the queue register is never written -- so the 16-bit build (and the
    // MT-32 card that is built from it) is bit-identical to before.
    // =====================================================================
    // AO p.1-10: "the memory controller contains a 4 byte queue".  The refill
    // THRESHOLD is not published for the 8X9X (NOTES.md BUS8-3); 2 is imported
    // from the 80C196KB guide as our documented model, and it is why the
    // modelled occupancy saturates at 3 of the 4 bytes.
    localparam int          BUS8_Q_DEPTH  = 4;
    localparam int          BUS8_Q_THRESH = 2;
    localparam logic [2:0]  BUS8_Q_SAT    =
        3'((BUS8_Q_THRESH + 1 < BUS8_Q_DEPTH) ? BUS8_Q_THRESH + 1
                                              : BUS8_Q_DEPTH);
    // State times one byte-wide external bus cycle occupies.  Not a printed
    // Intel number either: it is the smallest CLKOUT-integral cycle the
    // published AC timings allow (TAVDV nominally 5 Tosc, TCHCH = 3 Tosc =
    // one state time), so the model fetches at the fastest rate the datasheet
    // permits and its starvation figure is a LOWER bound.
    localparam logic [7:0]  BUS8_CYC_STATES = 8'd2;

    logic [2:0] q_occ;          // modelled queue occupancy, in bytes

    wire [3:0] i_len   = var_b ? d.len_b        : d.len_a;
    wire [1:0] b8_opp  = var_b ? d.b8_op_pen_b  : d.b8_op_pen_a;
    wire [1:0] b8_opc  = var_b ? d.b8_op_cyc_b  : d.b8_op_cyc_a;
    wire [1:0] b8_stp  = var_b ? d.b8_stk_pen_b : d.b8_stk_pen_a;
    wire [1:0] b8_stc  = var_b ? d.b8_stk_cyc_b : d.b8_stk_cyc_a;
    wire [2:0] b8_fmax = var_b ? d.b8_fmax_b    : d.b8_fmax_a;

    // "External" in Intel's note-1 sense: reached through the memory
    // controller, i.e. above the register file.  On the ROMless 8098 that is
    // exactly off-chip (NOTES.md BUS8-6).  `ea` holds the data operand's
    // address at the charge point on every row whose operand penalty is
    // non-zero (they are all INDIRECT / INDEXED rows); everywhere else the
    // penalty is 0 and this test is a don't-care.  The stack test is the same
    // one the external-stack path already uses.
    wire       b8_op_ext = (ea[15:8] != 8'h00);
    wire [7:0] b8_pen    = (b8_op_ext ? {6'd0, b8_opp} : 8'd0)
                         + (sp_ext    ? {6'd0, b8_stp} : 8'd0);

    // Clause 3 (AO p.1-13): +1 state per instruction byte that has to be
    // acquired externally, "worst case is the number of bytes in the
    // instruction minus one" -- which is exactly b8_fmax.
    wire [3:0] b8_miss   = ({1'b0, q_occ} >= i_len) ? 4'd0
                                                    : (i_len - {1'b0, q_occ});
    wire [3:0] b8_starve = (b8_miss > {1'b0, b8_fmax}) ? {1'b0, b8_fmax}
                                                       : b8_miss;
    wire [7:0] st_now8   = st_now + b8_pen + {4'd0, b8_starve};
    wire [7:0] st_chg    = BUS16 ? st_now : st_now8;

    // Refill: one byte per FREE bus cycle while occupancy <= BUS8_Q_THRESH.
    // The instruction's window holds st_now8 / BUS8_CYC_STATES bus cycles; its
    // own data traffic (HW 7.6: a word is two byte cycles) and the starvation
    // fetches already counted above take theirs first.
    wire [7:0] b8_bcyc = st_now8 / BUS8_CYC_STATES;
    wire [7:0] b8_used = {6'd0, (b8_op_ext ? b8_opc : 2'd0)}
                       + {6'd0, (sp_ext    ? b8_stc : 2'd0)}
                       + {4'd0, b8_miss};
    wire [7:0] b8_free = (b8_bcyc > b8_used) ? (b8_bcyc - b8_used) : 8'd0;
    wire [3:0] b8_left = ({1'b0, q_occ} >= i_len) ? ({1'b0, q_occ} - i_len)
                                                  : 4'd0;
    wire [8:0] b8_fill = {5'd0, b8_left} + {1'b0, b8_free};
    wire [2:0] b8_qref = (b8_fill > {6'd0, BUS8_Q_SAT}) ? BUS8_Q_SAT
                                                        : b8_fill[2:0];

    // A taken control transfer empties the queue.  AO p.1-10 says the slave PC
    // is reloaded and the FIRST BYTE of the new stream fetched, and that this
    // costs the 4 state times already inside Intel's taken figures -- so the
    // queue is left holding that one byte.  (1 and 0 are indistinguishable
    // here: Intel's bytes-1 ceiling absorbs the difference on the very next
    // instruction.)
    wire b8_is_rel = (d.fc == FC_REL8)  || (d.fc == FC_REL11)
                  || (d.fc == FC_REL16) || (d.fc == FC_RREL8);
    // SCALL and LCALL are relative control transfers that are ALWAYS taken --
    // and they never reach S_EXEC's branch case at all (they are eu_push_fam
    // and go through the stack engine), so `taken` says nothing about them: it
    // still holds whatever the last CONDITIONAL branch left in it.  Naming
    // them here rather than writing `taken` from the stack engine is
    // deliberate: the timing model is stated as "a taken branch, jump,
    // CALL, return, TRAP, RST or interrupt entry flushes the queue", so the
    // flush predicate is the thing that should say so, and `taken` stays what
    // it is everywhere else -- the state-time selector for STV_BRANCH rows.
    // (`d.pcabs` already covers BR / RET / TRAP / RST.)
    wire b8_uncond_call = (d.eu == EU_SCALL) || (d.eu == EU_LCALL);
    wire b8_flush  = d.pcabs || b8_uncond_call || (b8_is_rel && taken);
    wire [2:0] q_next = b8_flush ? 3'd1 : b8_qref;

    // Interrupt entry (AO 4.4's 21 / 24) on an 8-bit bus: the return-address
    // push is a word WRITE (clause 1, +2) when the stack is external, and the
    // vector fetch is a word READ (clause 2, +1) whenever the vector table is
    // reached through the memory controller.
    // Only the page byte of the vector address matters: >= 0100H is the
    // memory controller, below it the register file (NOTES.md BUS8-6).
    wire [7:0]  irq_vec_hi = 8'((VECTOR_BASE + {12'h0, irq_lvl, 1'b0}) >> 8);
    wire [7:0]  irq_b8     = (sp_ext ? 8'd2 : 8'd0)
                           + ((irq_vec_hi != 8'h00) ? 8'd1 : 8'd0);

    // operand-fetch length bookkeeping
    wire [2:0] opf_n_first = ea_bytes(d, acc_rdata[7:0]) + reg_bytes(d);
    wire [2:0] opf_n       = (ob_i == 3'd0) ? opf_n_first : ob_n;

    assign dbg_halt   = (cs == S_HALT);


    // ---- flag update helper ---------------------------------------------
    function automatic logic apply_fx(input fx_e sym, input logic cur,
                                      input logic val);
        case (sym)
            FX_RESULT:  apply_fx = val;
            FX_CLR:     apply_fx = 1'b0;
            FX_SET:     apply_fx = 1'b1;
            FX_STICKY:  apply_fx = cur | val;    // '^' set, never cleared
            FX_CLRONLY: apply_fx = cur & val;    // 'v' cleared, never set
            default:    apply_fx = cur;          // FX_NONE, FX_UNDEF
        endcase
    endfunction

    // ---- one architectural access ---------------------------------------
    task automatic issue_store(input logic [15:0] a, input logic word,
                               input logic [15:0] v);
        acc_req   <= 1'b1;
        acc_we    <= 1'b1;
        acc_word  <= word;
        acc_prog  <= 1'b0;
        acc_addr  <= a;
        acc_wdata <= v;
    endtask

    task automatic issue_load(input logic [15:0] a, input logic word,
                              input logic prog);
        acc_req  <= 1'b1;
        acc_we   <= 1'b0;
        acc_word <= word;
        acc_prog <= prog;
        acc_addr <= a;
    endtask

    // ---- combinational ALU ------------------------------------------------
    // 2-operand: DEST op SRC.  3-operand: SRC1 op SRC2, result to DEST
    // (Intel HB object code [aa][waop = SRC2][Swreg = SRC1][Dwreg = DEST]).
    // FC_EA1 arithmetic feeds the same adder: NEG is 0 - operand, INC and DEC
    // are operand +/- 1 (AO Table 3 p.1-24 operation column).
    wire [15:0] alu_u = is_ea1 ? ((d.eu == EU_NEG) ? 16'h0000 : srcv)
                      : d.three_op ? bregv : dstv;
    wire [15:0] alu_v = is_ea1 ? ((d.eu == EU_NEG) ? srcv : 16'h0001)
                      : srcv;
    // Carry-propagating forms.  AO 3.3 p.1-21: "C -- carry out of the msb of
    // the ALU ... after a subtract, borrow is the complement of C", so SUBC
    // subtracts NOT-C as the incoming borrow.
    wire        alu_cin = (d.eu == EU_ADDC) &&  psw[PSW_C];
    wire        alu_bin = (d.eu == EU_SUBC) && !psw[PSW_C];
    wire [16:0] sum17 = {1'b0, alu_u} + {1'b0, alu_v} + {16'h0, alu_cin};
    wire [16:0] dif17 = {1'b0, alu_u} - {1'b0, alu_v} - {16'h0, alu_bin};
    wire [8:0]  sum9  = {1'b0, alu_u[7:0]} + {1'b0, alu_v[7:0]} + {8'h0, alu_cin};
    wire [8:0]  dif9  = {1'b0, alu_u[7:0]} - {1'b0, alu_v[7:0]} - {8'h0, alu_bin};

    // Adder result and its four computed flag values.  Byte operands always
    // arrive zero-extended (a byte access returns {8'h0, data}), so the low
    // half of the 17-bit result is the byte result bit for bit.
    logic        ar_z, ar_n, ar_c, ar_v;
    logic [15:0] alu_res;
    always_comb begin
        if (d.fcls == FCLS_SUB) begin
            alu_res = dif17[15:0];
            if (f_wdst) begin
                ar_z = (dif17[15:0] == 16'h0);
                ar_n = dif17[15];
                ar_c = ~dif17[16];                      // C = NOT borrow
                ar_v = (alu_u[15] ^ alu_v[15]) & (alu_u[15] ^ dif17[15]);
            end else begin
                ar_z = (dif9[7:0] == 8'h0);
                ar_n = dif9[7];
                ar_c = ~dif9[8];
                ar_v = (alu_u[7] ^ alu_v[7]) & (alu_u[7] ^ dif9[7]);
            end
        end else begin
            alu_res = sum17[15:0];
            if (f_wdst) begin
                ar_z = (sum17[15:0] == 16'h0);
                ar_n = sum17[15];
                ar_c = sum17[16];
                ar_v = ~(alu_u[15] ^ alu_v[15]) & (alu_u[15] ^ sum17[15]);
            end else begin
                ar_z = (sum9[7:0] == 8'h0);
                ar_n = sum9[7];
                ar_c = sum9[8];
                ar_v = ~(alu_u[7] ^ alu_v[7]) & (alu_u[7] ^ sum9[7]);
            end
        end
    end

    // ---- result / flag-value mux ------------------------------------------
    // Every implemented EU lands here; the flag *policy* (which of these four
    // values actually reaches the PSW) stays in d.fu and apply_fx().  An EU
    // whose whole d.fu row is '-' (LD/ST/LDBSE/LDBZE) supplies values that are
    // then discarded, which is why they need no special case.
    logic [15:0] resv_c;
    logic        f_z, f_n, f_c, f_v;
    always_comb begin
        resv_c = srcv;                       // EU_LD / EU_ST
        f_z = ar_z;  f_n = ar_n;  f_c = ar_c;  f_v = ar_v;
        case (d.eu)
            EU_ADD, EU_ADDC, EU_SUB, EU_SUBC, EU_CMP,
            EU_INC, EU_DEC,  EU_NEG:  resv_c = alu_res;
            EU_AND:                   resv_c = alu_u & alu_v;
            EU_OR:                    resv_c = alu_u | alu_v;
            EU_XOR:                   resv_c = alu_u ^ alu_v;
            EU_NOT:                   resv_c = ~srcv;
            EU_CLR:                   resv_c = 16'h0000;
            EU_LDBZE:                 resv_c = {8'h00, srcv[7:0]};
            EU_LDBSE:                 resv_c = {{8{srcv[7]}}, srcv[7:0]};
            // EXT sign-extends its operand into the half above it: SZ_LONG
            // stores the sign word at reg+2, SZ_WORD (EXTB) the sign-extended
            // byte over the whole word at reg.
            EU_EXT:                   resv_c = (d.sz_dst == SZ_LONG)
                                                 ? {16{srcv[15]}}
                                                 : {{8{srcv[7]}}, srcv[7:0]};
            // 16x16 -> 32 (MULU/MUL) or 8x8 -> 16 (MULUB/MULB); the high half
            // of the double-word product goes out through resv_hi_c.
            EU_MULU, EU_MUL:          resv_c = mul_res[15:0];
            // AO Table 3 p.1-23: "D <- (D,D+2)/A, D+2 <- remainder"; the byte
            // forms pack quotient and remainder into the two halves of one
            // word instead.
            EU_DIVU, EU_DIV:          resv_c = md_byte
                                                 ? {dv_r16[7:0], dv_q16[7:0]}
                                                 : dv_q16;
            default: ;
        endcase
        if (d.fcls == FCLS_LOGIC) begin
            // Whole family carries C=0 V=0 in the TSV; the values are only
            // supplied so apply_fx() never sees an undriven bit.
            f_c = 1'b0;
            f_v = 1'b0;
            if (d.eu == EU_EXT) begin
                // EXT's Z/N describe the *extended* value, i.e. the operand
                // half -- not the sign half it happens to store.
                f_z = (d.sz_dst == SZ_LONG) ? (srcv == 16'h0000)
                                            : (srcv[7:0] == 8'h00);
                f_n = (d.sz_dst == SZ_LONG) ? srcv[15] : srcv[7];
            end else begin
                f_z = f_wdst ? (resv_c == 16'h0000) : (resv_c[7:0] == 8'h00);
                f_n = f_wdst ? resv_c[15] : resv_c[7];
            end
        end
    end

    // High half of a 32-bit result: the product's top word, or the divide's
    // remainder.  Only consumed when d.sz_dst is SZ_LONG.
    wire [15:0] resv_hi_c = ((d.eu == EU_DIVU) || (d.eu == EU_DIV))
                              ? dv_r16 : mul_res[31:16];

    // DJNZ counts down the byte it read into srcv

    // =====================================================================
    // G-SHIFT-MULDIV datapath
    // =====================================================================
    // The barrel shifter is still BEHAVIOURAL and single-cycle -- it is a mux
    // tree, which is what the fabric would build anyway.  The multiplier and
    // the divider are NOT: the multiplier is one 17x17 signed
    // product in a DSP48 and the divider is a 33-step iterative unit that
    // holds S_EXEC while it runs, and
    // it is safe for the reason that section gives: the architectural cost is
    // a separate, table-driven counter (st_int above), so the number of fabric
    // cycles between two dbg_retire pulses is not something the architecture,
    // the lockstep gate or the write log can see.
    //
    // The shift operand is presented three ways, all 32 bits wide, so one set
    // of expressions covers BYTE, WORD and DOUBLE-WORD:
    //   sh_zx  zero-extended, right-justified  (right shifts, ST, right C)
    //   sh_sx  sign-extended,  right-justified  (SHRA family)
    //   sh_al  left-justified into bit 31       (left C, the SHL V predicate)
    wire [31:0] sh_zx = (d.sz_dst == SZ_LONG) ? {srchi, srcv}
                      : (d.sz_dst == SZ_WORD) ? {16'h0000, srcv}
                                              : {24'h000000, srcv[7:0]};
    wire [31:0] sh_sx = (d.sz_dst == SZ_LONG) ? {srchi, srcv}
                      : (d.sz_dst == SZ_WORD) ? {{16{srcv[15]}}, srcv}
                                              : {{24{srcv[7]}}, srcv[7:0]};
    wire [31:0] sh_al = (d.sz_dst == SZ_LONG) ? {srchi, srcv}
                      : (d.sz_dst == SZ_WORD) ? {srcv, 16'h0000}
                                              : {srcv[7:0], 24'h000000};

    // Arithmetic right shift written out longhand rather than with >>>, so the
    // operation can never be re-interpreted by the signedness of whatever
    // context the expression lands in.
    wire [31:0] sh_asr = (sh_sx >> shcnt)
                       | (sh_sx[31] ? ~(32'hFFFFFFFF >> shcnt) : 32'h00000000);
    wire [31:0] sh_out = (d.eu == EU_SHL)  ? (sh_zx << shcnt)
                       : (d.eu == EU_SHRA) ? sh_asr
                                           : (sh_zx >> shcnt);

    wire [5:0]  sh_cm1 = {1'b0, shcnt} - 6'd1;   // only used when shcnt != 0

    // C.  AO 3.3: "carry out of the msb of the ALU"; for a shift that is the
    // LAST bit to leave the operand.  Right shifts take bit (count-1); left
    // shifts take the bit that ends up just above bit 31 of the left-justified
    // operand, which for a count past the operand width automatically lands in
    // the zero fill -- i.e. C = 0, which is what Intel's own "count > width"
    // case degenerates to.
    wire sh_c_r = (shcnt != 5'd0) && ((sh_zx >> sh_cm1) & 32'h1) != 32'h0;
    wire sh_c_l = (shcnt != 5'd0)
                  && ((sh_al >> (6'd32 - {1'b0, shcnt})) & 32'h1) != 32'h0;
    wire sh_c   = (d.eu == EU_SHL) ? sh_c_l : sh_c_r;

    // ST.  AO 3.3: "set when, during a right shift, a 1 was shifted first into
    // C and then out of it" -- i.e. the OR of every bit that left below the
    // one C ended up holding.  A left shift never writes it,
    // which the table's '-' already enforces.
    wire [31:0] sh_stm = (shcnt >= 5'd2) ? ((32'h1 << sh_cm1) - 32'h1)
                                         : 32'h00000000;
    wire sh_st = (sh_zx & sh_stm) != 32'h00000000;

    // V for the left shifts.  AO 3.3 / HB p.3-1: "the V flag will be set if
    // the most significant bit of the operand changes at any time during the
    // shift".  Left-justify, then ask whether any of the `count` bits that
    // pass through bit 31 differs from the bit that started there; the zero
    // fill below the operand is modelled for free by the justification.
    wire [31:0] sh_vd = sh_al ^ {32{sh_al[31]}};
    wire [31:0] sh_vm = (32'hFFFFFFFF << (6'd31 - {1'b0, shcnt})) & 32'h7FFFFFFF;
    wire sh_v = (sh_vd & sh_vm) != 32'h00000000;

    wire sh_z = (d.sz_dst == SZ_LONG) ? (sh_out          == 32'h0)
              : (d.sz_dst == SZ_WORD) ? (sh_out[15:0]    == 16'h0)
                                      : (sh_out[7:0]     == 8'h0);
    wire sh_n = (d.sz_dst == SZ_LONG) ? sh_out[31]
              : (d.sz_dst == SZ_WORD) ? sh_out[15]
                                      : sh_out[7];

    // NORML.  AO Table 3 p.1-24: "left shift till msb = 1; D <- shift count",
    // capped at 31 shifts (AO 4.4's "42 state times" = 11 + 31).  A zero
    // operand can never normalise and therefore takes the full 31.
    logic [4:0] nrm_c;
    logic       nrm_f;
    always_comb begin
        nrm_c = 5'd31;
        nrm_f = 1'b0;
        for (int i = 0; i < 31; i++)
            if (!nrm_f && sh_zx[31 - i]) begin
                nrm_c = 5'(i);
                nrm_f = 1'b1;
            end
    end
    wire [31:0] nrm_out = sh_zx << nrm_c;

    // ---- multiply --------------------------------------------------------
    // 2-operand: the multiplicand is the destination's own low half (a WORD
    // out of the double-word for MULU, the low BYTE of the word for MULUB);
    // 3-operand: it is SRC1, the Breg.  The multiplier is always the effective
    // -address operand.  `d.fe` selects Intel's SIGND page.
    //
    // ONE 17x17 SIGNED multiplier rather than a pair of
    // 32x32 expressions -- a signed one and an unsigned one, both evaluated
    // every cycle, of which synthesis put one in a DSP48 and the other in
    // fabric.  Extending each operand to 17 bits, with sign extension on
    // Intel's SIGND page and zero extension off it, makes a single signed
    // multiply produce BOTH products exactly:
    //     unsigned   {1'b0,a} * {1'b0,b}   is the exact unsigned product
    //     signed     sext(a)  * sext(b)    is the exact signed product
    // and in both cases the whole product fits inside the 34-bit result, so
    // its low 32 bits -- all mul_res ever exposed -- are bit-identical to what
    // the two expressions produced.  17x17 signed is one DSP48E1 (25x18), so
    // the cost is one DSP and no fabric at all.  This is COMBINATIONAL: the
    // multiply costs no extra cycles, unlike the divide below.
    wire        md_byte = (d.sz_dst == SZ_WORD);   // MULUB/MULB, DIVUB/DIVB
    wire [15:0] mul_a   = d.three_op ? bregv : dstv;
    wire [16:0] mul_ax  = md_byte ? {{9{d.fe & mul_a[7]}},  mul_a[7:0]}
                                  : { (d.fe & mul_a[15]),   mul_a};
    wire [16:0] mul_bx  = md_byte ? {{9{d.fe & srcv[7]}},   srcv[7:0]}
                                  : { (d.fe & srcv[15]),    srcv};
    (* use_dsp = "yes" *)
    /* verilator lint_off UNUSEDSIGNAL */   // [33:32]: the product is carried
    wire signed [33:0] mul_p =              // at full width so nothing can
                     $signed(mul_ax) * $signed(mul_bx);   // silently truncate;
    /* verilator lint_on UNUSEDSIGNAL */    // only [31:0] is architectural.
    wire [31:0] mul_res = mul_p[31:0];

    // ---- divide ----------------------------------------------------------
    // DIVU/DIV: 32 / 16 -> quotient in the low word, remainder in the high
    // word.  DIVUB/DIVB: 16 / 8 -> quotient in the low byte, remainder in the
    // high byte.  A zero divisor writes NOTHING and leaves the destination
    // alone; V is still cleared.
    wire        dv_zero = md_byte ? (srcv[7:0] == 8'h00) : (srcv == 16'h0000);

    // ITERATIVE, 33 restoring steps, ONE datapath for both of Intel's
    // pages, replacing four combinational expressions -- a 32-bit unsigned
    // `/` and `%` AND a 33-bit signed `/` and `%`, i.e. two full division
    // arrays evaluated on every single cycle of every single instruction.
    //
    // `st_cycles` is charged from the
    // decode table's STV fields on the way into S_RETIRE and has never had
    // any relationship to the number of fabric cycles the FSM spends, so a
    // divide costs Intel's 25-29 state times whether the fabric took one
    // cycle or thirty-four.  Nothing the lockstep gate compares -- result,
    // flags, write log, state times -- can see the difference.  On silicon
    // the state-time THROTTLE in rl_top_mt32 (bus_stall) is what fixes real
    // time, and at 49.152 MHz one state time is 12.288 fabric cycles, so a
    // divide's own 25-state charge already buys ~307 cycles of budget: the 33
    // steps are spent out of slack the CPU was stalling away regardless.
    //
    // ONE magnitude divide serves both pages because Verilog's `/` truncates
    // toward zero and `%` takes the dividend's sign: divide |N| by |D|, then
    // negate the quotient if the operand signs differ and the remainder if
    // the dividend was negative.  The width stays 33 bits, which is what
    // keeps the one degenerate case -- the most negative dividend over -1,
    // whose quotient does not fit the dividend's own width -- an ordinary
    // in-range +2^31 that dv_ovf below then catches, rather than a trap.
    //
    // Operands (sign-extended on the SIGND page, zero-extended off it).
    wire [32:0] dv_n33 = md_byte
        ? (d.fe ? {{17{dstv[15]}}, dstv}      : {17'h0, dstv})
        : (d.fe ? {dsthi[15], dsthi, dstv}    : {1'b0, dsthi, dstv});
    wire [32:0] dv_d33 = md_byte
        ? (d.fe ? {{25{srcv[7]}},  srcv[7:0]} : {25'h0, srcv[7:0]})
        : (d.fe ? {{17{srcv[15]}}, srcv}      : {17'h0, srcv});
    wire        dv_nneg = d.fe & dv_n33[32];
    wire        dv_dneg = d.fe & dv_d33[32];
    wire [32:0] dv_na   = dv_nneg ? (~dv_n33 + 33'd1) : dv_n33;   // |N|
    wire [32:0] dv_da   = dv_dneg ? (~dv_d33 + 33'd1) : dv_d33;   // |D|

    // The sequencer.  S_EXEC holds (dv_stall) until dv_valid; dv_valid is
    // dropped the moment the FSM leaves S_EXEC, so each divide starts clean.
    logic [32:0] dv_q, dv_num, dv_dr;
    // dv_rem is 34 bits because the shifted partial remainder needs one bit
    // above a 33-bit divisor; bit 33 is only ever a carry-in to the compare,
    // never part of the result.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [33:0] dv_rem;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [5:0]  dv_cnt;
    logic        dv_busy, dv_valid, dv_qneg_r, dv_rneg_r;

    wire         dv_is    = (d.eu == EU_DIVU) || (d.eu == EU_DIV);
    wire         dv_start = (cs == S_EXEC) && !acc_req && !acc_done
                            && dv_is && !dv_busy && !dv_valid;
    wire         dv_stall = dv_is && !dv_valid;
    wire [33:0]  dv_rsh   = {dv_rem[32:0], dv_num[32]};
    wire         dv_sub   = (dv_rsh >= {1'b0, dv_dr});

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dv_q <= '0; dv_num <= '0; dv_dr <= '0; dv_rem <= '0;
            dv_cnt <= 6'd0; dv_busy <= 1'b0; dv_valid <= 1'b0;
            dv_qneg_r <= 1'b0; dv_rneg_r <= 1'b0;
        end else if (cs != S_EXEC) begin
            dv_busy  <= 1'b0;
            dv_valid <= 1'b0;
        end else if (dv_start) begin
            dv_q      <= '0;
            dv_rem    <= '0;
            dv_num    <= dv_na;
            dv_dr     <= dv_da;
            dv_qneg_r <= dv_nneg ^ dv_dneg;
            dv_rneg_r <= dv_nneg;
            dv_cnt    <= 6'd0;
            dv_busy   <= 1'b1;
        end else if (dv_busy) begin
            dv_rem <= dv_sub ? (dv_rsh - {1'b0, dv_dr}) : dv_rsh;
            dv_q   <= {dv_q[31:0], dv_sub};
            dv_num <= {dv_num[31:0], 1'b0};
            dv_cnt <= dv_cnt + 6'd1;
            if (dv_cnt == 6'd32) begin
                dv_busy  <= 1'b0;
                dv_valid <= 1'b1;
            end
        end
    end

    // Magnitudes out, then Intel's signs back on.  The dv_zero forcing is the
    // same one the behavioural block carried: a zero divisor writes nothing
    // (S_WB skips the store), and this keeps the unused result defined.
    wire [32:0] dv_qm = dv_zero ? 33'd0 : dv_q;
    wire [32:0] dv_rm = dv_zero ? 33'd0 : dv_rem[32:0];
    /* verilator lint_off UNUSEDSIGNAL */
    wire signed [32:0] dvs_q = dv_qneg_r ? -$signed(dv_qm) : $signed(dv_qm);
    wire signed [32:0] dvs_r = dv_rneg_r ? -$signed(dv_rm) : $signed(dv_rm);
    wire        [31:0] dvu_q = dv_qm[31:0];
    wire        [31:0] dvu_r = dv_rm[31:0];
    /* verilator lint_on UNUSEDSIGNAL */
    // V: AO 3.3 -- "a result which is outside the range that can be expressed
    // in the destination data type", the destination being one WORD (or one
    // BYTE) of quotient.
    wire dv_ovf = dv_zero ? 1'b0
                : d.fe    ? (md_byte ? (dvs_q > 33'sd127   || dvs_q < -33'sd128)
                                     : (dvs_q > 33'sd32767 || dvs_q < -33'sd32768))
                          : (md_byte ? (dvu_q > 32'd255)   : (dvu_q > 32'd65535));
    wire [15:0] dv_q16 = d.fe ? dvs_q[15:0] : dvu_q[15:0];
    wire [15:0] dv_r16 = d.fe ? dvs_r[15:0] : dvu_r[15:0];

    wire [7:0] djnz_res = srcv[7:0] - 8'd1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cs         <= CCB_RESET_READ ? S_CCB : S_FETCH0;
            pc         <= RESET_PC;
            ppc        <= RESET_PC;
            psw        <= 16'h0000;
            st_acc     <= 32'(RESET_STATES);
            dbg_ccb    <= 8'h00;
            dbg_ccb_v  <= 1'b0;
            acc_req    <= 1'b0;
            acc_we     <= 1'b0;
            acc_word   <= 1'b0;
            acc_prog   <= 1'b0;
            acc_addr   <= 16'h0;
            acc_wdata  <= 16'h0;
            dbg_unimpl <= 1'b0;
            irq_ack    <= 1'b0;
            irq_ack_level <= 3'd0;
            irq_inh    <= 1'b0;
            ir_fe      <= 1'b0;
            ir_op      <= 8'h00;
            taken      <= 1'b0;
            sp_ext     <= 1'b0;
            shcnt      <= 5'd0;
            nrmcnt     <= 5'd0;
            q_occ      <= 3'd0;   // BUS8 only: nothing has been fetched yet
        end else begin
            irq_ack    <= 1'b0;
            if (acc_done) acc_req <= 1'b0;
            if (imask_we) psw[7:0] <= imask_d;

            if (force_valid) begin
                pc         <= force_pc;
                ppc        <= force_pc;
                psw        <= force_psw;
                st_acc     <= force_st_cycles;
                cs         <= S_FETCH0;
                acc_req    <= 1'b0;
                dbg_unimpl <= 1'b0;
                irq_inh    <= 1'b0;
                q_occ      <= 3'd0;   // a force-in restarts the fetch stream
            end else begin
            case (cs)

            // ------------- BH-era reset sequence (CCB_RESET_READ) ------
            // One byte read of VECTOR_BASE+18H before anything else.  It is
            // an ordinary data load: `prog = 0`, so it does not enter the
            // BUS8 prefetch queue (q_occ stays 0 and the first instruction is
            // still charged its full post-flush fetch penalty, which is what a
            // machine that has fetched no instruction bytes yet deserves).
            // The 10 state times the sequence costs are already in st_acc.
            S_CCB: begin
                issue_load(VECTOR_BASE + 16'h0018, 1'b0, 1'b0);
                cs <= S_CCB_W;
            end
            S_CCB_W: if (acc_done) begin
                dbg_ccb   <= acc_rdata[7:0];
                dbg_ccb_v <= 1'b1;
                cs        <= S_FETCH0;
            end

            // ---------------- instruction fetch -----------------------
            S_FETCH0: if (!acc_req) begin
                if (irq_req) begin
                    // Intel AO 4.4 (p.1-30): "the interrupt pending bit is
                    // cleared, and a call is forced to the location indicated
                    // by the specified interrupt vector."  No PSW bit is
                    // cleared -- 4.3 documents PUSHF as the *software* way to
                    // do that at the head of a handler.
                    irq_lvl       <= irq_top;
                    irq_ack       <= 1'b1;
                    irq_ack_level <= irq_top;
                    issue_load(16'h0018, 1'b1, 1'b0);   // read SP
                    cs <= S_IRQ_RDSP;
                end else begin
                    ppc     <= pc;
                    ir_fe   <= 1'b0;
                    irq_inh <= 1'b0;
                    issue_load(pc, 1'b0, 1'b1);
                    cs <= S_FETCH1;
                end
            end

            S_FETCH1: if (acc_done) begin
                pc <= pc + 16'd1;
                if (!ir_fe && acc_rdata[7:0] == 8'hFE) begin
                    // SIGND prefix (NOTES.md 5).  Fetch the real opcode; an
                    // interrupt can never be taken between the two bytes.
                    ir_fe <= 1'b1;
                    issue_load(pc + 16'd1, 1'b0, 1'b1);
                end else begin
                    ir_op <= acc_rdata[7:0];
                    cs    <= S_DECODE;
                end
            end

            S_DECODE: begin
                d    <= mcs96_decode(ir_fe, ir_op);
                ob_i <= 3'd0;
                if (!op_implemented(mcs96_decode(ir_fe, ir_op))) begin
                    dbg_unimpl <= 1'b1;
                    cs         <= S_HALT;
                end else begin
                    // provisional; corrected once ob[0] is in (MF_INDEXED)
                    ea_n <= ea_bytes(mcs96_decode(ir_fe, ir_op), 8'h00);
                    ob_n <= ea_bytes(mcs96_decode(ir_fe, ir_op), 8'h00)
                          + reg_bytes(mcs96_decode(ir_fe, ir_op));
                    // FC_NONE (RET/PUSHF/POPF/TRAP/NOP/RST/EI/DI/SETC/CLRC/
                    // CLRVT) has no operand byte at all -- fetching one anyway
                    // would step PC past a byte that belongs to the NEXT
                    // instruction.  Skip the operand-fetch loop outright.
                    if ((ea_bytes(mcs96_decode(ir_fe, ir_op), 8'h00)
                         + reg_bytes(mcs96_decode(ir_fe, ir_op))) == 3'd0)
                        cs <= S_EA_RD;
                    else begin
                        issue_load(pc, 1'b0, 1'b1);
                        cs <= S_OPF;
                    end
                end
            end

            // ---------------- operand-byte fetch ----------------------
            S_OPF: if (acc_done) begin
                ob[ob_i] <= acc_rdata[7:0];
                pc       <= pc + 16'd1;
                // MF_INDEXED length is only known once the mode byte is in
                // (NOTES.md 3.1: bit 0 of the second byte selects the variant)
                if (ob_i == 3'd0) begin
                    ea_n <= ea_bytes(d, acc_rdata[7:0]);
                    ob_n <= opf_n_first;
                end
                if ((ob_i + 3'd1) >= opf_n) begin
                    cs <= S_EA_RD;
                end else begin
                    ob_i <= ob_i + 3'd1;
                    issue_load(pc + 16'd1, 1'b0, 1'b1);
                end
            end

            // ---------------- effective address -----------------------
            S_EA_RD: if (!acc_req) begin
                if (d.mf == MF_INDIRECT || d.mf == MF_INDEXED) begin
                    issue_load({8'h00, f_ptr}, 1'b1, 1'b0);
                    cs <= S_SRC_RD;      // the pointer word arrives there
                end else begin
                    // register-direct.  FC_EA1 folds in the mod-4 mask its
                    // double-word operand needs, and FC_SHIFT names its
                    // operand in the SECOND byte (the first is the count);
                    // every other class uses the byte as written.
                    ea   <= {8'h00, is_ea1  ? ea1_reg
                                  : is_shift ? sh_reg : ob[0]};
                    ptrv <= 16'h0;
                    cs   <= S_SRC_RD;
                end
            end

            // ---------------- source operand --------------------------
            S_SRC_RD: begin
                if (acc_done) begin
                    ptrv <= acc_rdata;
                    ea   <= (d.mf == MF_INDIRECT) ? acc_rdata
                                                  : (acc_rdata + f_disp);
                end else if (!acc_req) begin
                    case (d.eu)
                        EU_ST: begin       // source is the register operand
                            issue_load({8'h00, f_dreg}, f_wdst, 1'b0);
                            cs <= S_B_RD;
                        end
                        // DJNZ / JBC / JBS all read one BYTE register named by
                        // the first operand byte; the displacement is the next.
                        EU_DJNZ, EU_JBC, EU_JBS: begin
                            issue_load({8'h00, ob[0]}, 1'b0, 1'b0);
                            cs <= S_B_RD;
                        end
                        // No operand at all: the jumps that take their target
                        // from the instruction (or, for BR, from the pointer
                        // word S_EA_RD has already fetched into `ea`), and the
                        // one-byte control instructions.
                        EU_SJMP, EU_LJMP, EU_JCC, EU_BR, EU_SKIP, EU_NOP,
                        EU_RST, EU_EI, EU_DI, EU_SETC, EU_CLRC, EU_CLRVT:
                            cs <= S_EXEC;
                        // CLR / CLRB is "0 -> destination" (AO Table 3
                        // p.1-23): it OVERWRITES its operand and never uses
                        // the prior value -- `resv_c` is the constant 0 and
                        // Z/N come from it, not from `srcv`.  Every other
                        // FC_EA1 encoding (NOT NEG INC DEC EXT PUSH BR) does
                        // read, which is why they stay in the default arm.
                        // Reading anyway is invisible on memory but NOT on a
                        // read-sensitive SFR: `CLRB IOS1` would clear IOS1's
                        // bits 0-5 on the way past (AO 11.4), and `CLRB
                        // SP_STAT` would eat TI/RI -- found by
                        // the real control ROM, whose second instruction is
                        // `CLRB INT_PENDING` at 21A9.
                        EU_CLR: cs <= S_B_RD;
                        // The stack engine.  Intel AO Table 3 p.1-23 writes
                        // PUSH as "SP <- SP - 2; (SP) <- A" and POP as
                        // "(A) <- (SP); SP <- SP + 2", so SP is read first in
                        // both, and the SP write is ordered before the stack
                        // word moves.
                        EU_PUSH, EU_PUSHF, EU_SCALL, EU_LCALL, EU_TRAP,
                        EU_POP,  EU_POPF,  EU_RET: begin
                            issue_load(16'h0018, 1'b1, 1'b0);
                            cs <= S_STK_RSP;
                        end
                        // The shift group runs its own operand chain: the
                        // count first (which may itself be a register read),
                        // then the operand, then -- for a double-word -- its
                        // high half.  NORML's first byte is a destination,
                        // never a count, so it takes the literal path with a
                        // count of zero and never reads a register for it.
                        EU_SHR, EU_SHL, EU_SHRA, EU_NORML: begin
                            if (sh_ind) begin
                                // HB p.3-1: 10H-17H is the SFR window and an
                                // indirect shift through it is an Intel-
                                // ILLEGAL operation.  Nothing is special-
                                // cased here: the address goes through the
                                // ordinary access path, so 10H-17H reaches
                                // the SFR port exactly as any other data
                                // reference to it would.
                                issue_load({8'h00, ob[0]}, 1'b0, 1'b0);
                            end else begin
                                shcnt <= ob[0][4:0];
                            end
                            cs <= S_SH_CNT;
                        end
                        default: begin
                            if (d.mf == MF_IMM) begin
                                srcv <= f_imm;
                                cs   <= S_B_RD;
                            end else begin
                                // FC_EA1 reads its own destination here
                                issue_load(ea, src_word, 1'b0);
                                cs <= S_B_RD;
                            end
                        end
                    endcase
                end
            end

            S_B_RD: begin
                if (acc_done) srcv <= acc_rdata;
                else if (!acc_req) begin
                    if (d.three_op) begin
                        // SRC1 has the SOURCE operand's width, not the
                        // destination's.  They differ only where a 3-operand
                        // instruction widens -- MULUB's BYTE sources into a
                        // WORD product, MULU's WORD sources into a DOUBLE-WORD
                        // one -- so every pre-G-SMD row is unaffected.
                        //
                        issue_load({8'h00, f_breg}, src_word, 1'b0);
                        cs <= S_D_RD;
                    end else begin
                        cs <= S_D_RD;
                    end
                end
            end

            S_D_RD: begin
                if (acc_done) bregv <= acc_rdata;
                else if (!acc_req) begin
                    // 2-operand ALU needs the destination's prior value; the
                    // 3-operand forms take SRC1 from Breg instead, and the
                    // load / extend forms overwrite the destination outright.
                    if (!d.three_op &&
                        (d.eu == EU_ADD  || d.eu == EU_ADDC ||
                         d.eu == EU_SUB  || d.eu == EU_SUBC ||
                         d.eu == EU_CMP  || d.eu == EU_AND  ||
                         d.eu == EU_OR   || d.eu == EU_XOR)) begin
                        issue_load({8'h00, f_dreg}, f_wdst, 1'b0);
                    end
                    // The 2-operand multiply reads its multiplicand out of the
                    // destination, and every divide reads its dividend there;
                    // both are always at least a WORD wide, and a double-word
                    // one needs a second read.
                    if (!d.three_op &&
                        (d.eu == EU_MULU || d.eu == EU_MUL ||
                         d.eu == EU_DIVU || d.eu == EU_DIV)) begin
                        issue_load({8'h00, md_dreg}, 1'b1, 1'b0);
                    end
                    cs <= (dst_long && (d.eu == EU_DIVU || d.eu == EU_DIV))
                            ? S_MD_HI : S_EXEC;
                end
            end

            // ---------------- G-SMD operand plumbing ------------------
            // Issue in one state, consume in the next -- the handshake rule in
            // S_SH_CNT is entered either with the count-register
            // read already in flight (indirect count) or with nothing pending
            // at all (literal count, and NORML).
            S_SH_CNT: begin
                // HB p.3-1: "count values above [31] will be truncated to the
                // 5 least significant bits".
                if (acc_done) shcnt <= acc_rdata[4:0];
                else if (!acc_req) begin
                    issue_load(ea, f_wdst, 1'b0);
                    cs <= S_SH_LO;
                end
            end

            S_SH_LO: begin
                if (acc_done) srcv <= acc_rdata;
                else if (!acc_req) begin
                    if (dst_long) begin
                        issue_load(ea + 16'd2, 1'b1, 1'b0);
                        cs <= S_SH_HI;
                    end else begin
                        cs <= S_EXEC;
                    end
                end
            end

            S_SH_HI: begin
                if (acc_done) srchi <= acc_rdata;
                else if (!acc_req) cs <= S_EXEC;
            end

            // The 32-bit dividend.  AO 3.5 / p.1-18: a double-word is "two
            // adjacent 16-bit words, least-significant word at the lower
            // address"; the low one arrives here from the read S_D_RD issued.
            S_MD_HI: begin
                if (acc_done) dstv <= acc_rdata;
                else if (!acc_req) begin
                    issue_load({8'h00, md_dreg + 8'd2}, 1'b1, 1'b0);
                    cs <= S_MD_HI2;
                end
            end

            S_MD_HI2: begin
                if (acc_done) dsthi <= acc_rdata;
                else if (!acc_req) cs <= S_EXEC;
            end

            // ---------------- execute ---------------------------------
            S_EXEC: begin
                if (acc_done) dstv <= acc_rdata;
                // dv_stall: the iterative divider is still running.  Holding
                // here is invisible to the architecture -- st_cycles comes
                // from the decode table, not from cycles spent.
                else if (!acc_req && !dv_stall) begin
                    taken <= 1'b0;
                    case (d.eu)
                        EU_DJNZ: begin
                            resv  <= {8'h00, djnz_res};
                            taken <= (djnz_res != 8'h00);
                            if (djnz_res != 8'h00) pc <= pc + f_rel8;
                        end
                        EU_SJMP: begin
                            taken <= 1'b1;
                            pc    <= pc + f_rel11;
                        end
                        EU_LJMP: begin
                            taken <= 1'b1;
                            pc    <= pc + f_disp16;
                        end
                        // BR [wreg]: the pointer word S_EA_RD read IS the
                        // target.  Bit 0 of the operand byte is masked off by
                        // f_ptr, and the TSV gives BR no INDIRECT_AI row, so
                        // it never auto-increments (see S_AINC).
                        EU_BR: begin
                            taken <= 1'b1;
                            pc    <= ea;
                        end
                        // The sixteen conditional jumps.  Only JVT (DC) and
                        // JNVT (D4) touch a flag, and their TSV cell is a flat
                        // "VT=0" -- unconditional, which is exact: the taken
                        // path of JNVT only runs when VT is already 0 and the
                        // not-taken path of JVT likewise.  JST/JNST carry '-'
                        // and must leave VT alone (oracle-fixed PATCH 2).
                        EU_JCC: begin
                            taken <= cc_true;
                            if (cc_true) pc <= pc + f_rel8_0;
                            psw[PSW_VT] <= apply_fx(d.fu.vt, psw[PSW_VT], 1'b0);
                        end
                        // JBC / JBS test the bit and branch; unlike DJNZ they
                        // write nothing back.
                        EU_JBC, EU_JBS: begin
                            taken <= jb_take;
                            if (jb_take) pc <= pc + f_rel8;
                        end
                        // RST: AO Table 3 row RST plus AO 13.2 -- PC <- 2080H
                        // and the WHOLE PSW clears, the interrupt mask in its
                        // low byte included.
                        EU_RST: begin
                            psw <= 16'h0000;
                            pc  <= RESET_PC;
                        end
                        EU_EI: psw[PSW_I] <= 1'b1;
                        EU_DI: psw[PSW_I] <= 1'b0;
                        // ---- G-SMD: the nine shifts --------------------
                        // Every flag but N comes from the table.  N is '?' in
                        // the TSV for SHR/SHRB/SHRL and SHL/SHLB/SHLL, and
                        // only for those; resolved to the
                        // result's msb -- which is exactly what SHRA's '*'
                        // already means, so one expression covers all nine.
                        EU_SHR, EU_SHL, EU_SHRA: begin
                            resv        <= sh_out[15:0];
                            resv_hi     <= sh_out[31:16];
                            psw[PSW_Z]  <= apply_fx(d.fu.z,  psw[PSW_Z], sh_z);
                            psw[PSW_N]  <= sh_n;
                            psw[PSW_C]  <= apply_fx(d.fu.c,  psw[PSW_C], sh_c);
                            psw[PSW_V]  <= apply_fx(d.fu.v,  psw[PSW_V], sh_v);
                            psw[PSW_VT] <= apply_fx(d.fu.vt, psw[PSW_VT], sh_v);
                            psw[PSW_ST] <= apply_fx(d.fu.st, psw[PSW_ST], sh_st);
                        end
                        // NORML: Z describes the normalised value, C is '0',
                        // N is '?' -- resolved to 0 (NOTES.md UNCERTAIN-5).  V, VT and ST are
                        // '-' and must survive untouched.
                        EU_NORML: begin
                            resv        <= nrm_out[15:0];
                            resv_hi     <= nrm_out[31:16];
                            nrmcnt      <= nrm_c;
                            psw[PSW_Z]  <= apply_fx(d.fu.z, psw[PSW_Z],
                                                    nrm_out == 32'h00000000);
                            psw[PSW_N]  <= 1'b0;
                            psw[PSW_C]  <= apply_fx(d.fu.c, psw[PSW_C], 1'b0);
                        end
                        // DIVU prints V='*' VT='^'; the SIGND page's DIV
                        // prints V='?', which resolves to the same rule.
                        // Written out rather than left to the table so the two
                        // pages cannot drift apart.
                        EU_DIVU, EU_DIV: begin
                            resv        <= resv_c;
                            resv_hi     <= resv_hi_c;
                            psw[PSW_V]  <= dv_ovf;
                            psw[PSW_VT] <= psw[PSW_VT] | dv_ovf;
                        end
                        // Everything else: one result, flags straight from
                        // the table.  A row whose d.fu is all '-' updates
                        // nothing, so LD/ST/LDBSE/LDBZE need no exception.
                        default: begin
                            resv        <= resv_c;
                            resv_hi     <= resv_hi_c;
                            psw[PSW_Z]  <= apply_fx(d.fu.z,  psw[PSW_Z],  f_z);
                            psw[PSW_N]  <= apply_fx(d.fu.n,  psw[PSW_N],  f_n);
                            psw[PSW_C]  <= apply_fx(d.fu.c,  psw[PSW_C],  f_c);
                            psw[PSW_V]  <= apply_fx(d.fu.v,  psw[PSW_V],  f_v);
                            psw[PSW_VT] <= apply_fx(d.fu.vt, psw[PSW_VT], f_v);
                            psw[PSW_ST] <= apply_fx(d.fu.st, psw[PSW_ST], 1'b0);
                        end
                    endcase
                    cs <= S_WB;
                end
            end

            // ---------------- write back ------------------------------
            S_WB: if (!acc_req) begin
                cs <= S_AINC;
                case (d.eu)
                    // destination is the Dreg byte
                    EU_LD,   EU_ADD,  EU_ADDC, EU_SUB, EU_SUBC,
                    EU_AND,  EU_OR,   EU_XOR,
                    EU_LDBSE, EU_LDBZE:
                        issue_store({8'h00, f_dreg}, f_wdst, resv);
                    // destination is the effective address itself: ST's
                    // operand, or the FC_EA1 read-modify-write register
                    EU_ST, EU_CLR, EU_NOT, EU_NEG, EU_INC, EU_DEC:
                        issue_store(ea, f_wdst, resv);
                    // EXT stores only the extension half (ea+2 for SZ_LONG,
                    // the whole word at ea for EXTB); the operand half is
                    // already in place, and is NOT rewritten.
                    EU_EXT:
                        issue_store(ea + ea1_hi, f_wdst, resv);
                    EU_DJNZ:
                        issue_store({8'h00, ob[0]}, 1'b0, resv);
                    // ---- G-SMD ------------------------------------------
                    // A shift writes its operand back where it found it; a
                    // double-word one needs a second store for the high half.
                    EU_SHR, EU_SHL, EU_SHRA: begin
                        issue_store(ea, f_wdst, resv);
                        if (dst_long) cs <= S_WB2;
                    end
                    // NORML stores the COUNT first and the normalised operand
                    // after it.  The order is observable whenever the count
                    // register aliases one of the operand's halves, and it is
                    // the order Intel's own "D <- shift count" phrasing --
                    // count into the byte operand, value back into the
                    // double-word one -- is written in.
                    EU_NORML: begin
                        issue_store({8'h00, ob[0]}, 1'b0, {11'h0, nrmcnt});
                        cs <= S_WB2;
                    end
                    EU_MULU, EU_MUL: begin
                        issue_store({8'h00, md_dreg}, 1'b1, resv);
                        if (dst_long) cs <= S_WB2;
                    end
                    // A zero divisor writes nothing at all --
                    EU_DIVU, EU_DIV: if (!dv_zero) begin
                        issue_store({8'h00, md_dreg}, 1'b1, resv);
                        if (dst_long) cs <= S_WB2;
                    end
                    default: ;   // CMP / SJMP write nothing
                endcase
            end

            // Second and third architectural stores.  Only a 32-bit result
            // needs them: the high half of a shifted or multiplied
            // double-word, the divide's remainder, and -- after NORML's count
            // byte -- both halves of the normalised operand.
            S_WB2: if (!acc_req) begin
                if (d.eu == EU_NORML) begin
                    issue_store(ea, 1'b1, resv);
                    cs <= S_WB3;
                end else begin
                    issue_store(is_shift ? (ea + 16'd2)
                                         : {8'h00, md_dreg + 8'd2},
                                1'b1, resv_hi);
                    cs <= S_AINC;
                end
            end

            S_WB3: if (!acc_req) begin
                issue_store(ea + 16'd2, 1'b1, resv_hi);
                cs <= S_AINC;
            end

            // ---------------- auto-increment writeback ----------------
            // AO 3.2: "the pointer WORD is incremented after use -- by 1 for
            // BYTE/SHORT-INTEGER operations, by 2 for WORD/INTEGER".  It is
            // charged after the destination write;
            S_AINC: if (!acc_req) begin
                // BR is the one MF_INDIRECT encoding with no INDIRECT_AI row
                // in the TSV: E3 with bit 0 set is still a plain BR [wreg].
                if (var_b && d.mf == MF_INDIRECT && d.eu != EU_BR) begin
                    issue_store({8'h00, f_ptr}, 1'b1,
                                ptrv + (src_word ? 16'd2 : 16'd1));
                    cs <= S_DRAIN;
                end else begin
                    st_acc <= st_acc + 32'(st_chg);
                    if (!BUS16) q_occ <= q_next;
                    cs     <= S_RETIRE;
                end
            end

            S_DRAIN: if (!acc_req) begin
                st_acc <= st_acc + 32'(st_chg);
                if (!BUS16) q_occ <= q_next;
                cs     <= S_RETIRE;
            end

            S_RETIRE: begin
                irq_inh <= d.irq_inhibit;
                cs      <= S_FETCH0;
            end

            // ---------------- stack engine ----------------------------
            // AO p.1-7/1-20: SP is the ordinary register word at 18H, the
            // stack builds DOWN, and a word is two bytes little-endian.
            // Whether Intel's internal- or external-stack state times apply is
            // decided here, from the SP the instruction starts with; see
            //
            S_STK_RSP: if (acc_done) begin
                sp_ext <= (acc_rdata[15:8] != 8'h00);
                sp_new <= eu_pop_fam ? (acc_rdata + 16'd2)
                                     : (acc_rdata - 16'd2);
                stk_a  <= eu_pop_fam ? acc_rdata : (acc_rdata - 16'd2);
                cs     <= S_STK_WSP;
            end

            S_STK_WSP: if (!acc_req) begin
                issue_store(16'h0018, 1'b1, sp_new);
                cs <= eu_push_fam ? S_STK_VAL : S_STK_RD;
            end

            // ---- push side -------------------------------------------
            // The pushed value is sampled AFTER the SP write, which is the
            // order AO Table 3 prints ("SP <- SP - 2; (SP) <- A") and is what
            // makes PUSH SP push the decremented SP.  The effective ADDRESS of
            // an indirect/indexed operand was resolved before any of this, so
            // PUSH [SP] still duplicates the top of stack (NOTES.md 3.4).
            //
            // Each read is issued in one state and consumed in the next: a
            // state entered on `acc_done` must not itself test `acc_done`, or
            // it latches the completion of the access that got it there.
            S_STK_VAL: if (!acc_req) begin
                if (d.eu == EU_PUSHF) begin
                    stkv <= psw;
                    cs   <= S_STK_WR;
                end else if (d.eu != EU_PUSH) begin
                    stkv <= pc;              // SCALL / LCALL / TRAP: return PC
                    cs   <= S_STK_WR;
                end else if (d.mf == MF_IMM) begin
                    stkv <= f_imm;
                    cs   <= S_STK_WR;
                end else begin
                    issue_load(ea, 1'b1, 1'b0);
                    cs   <= S_STK_VAL2;
                end
            end

            S_STK_VAL2: if (acc_done) begin
                stkv <= acc_rdata;
                cs   <= S_STK_WR;
            end

            S_STK_WR: if (!acc_req) begin
                issue_store(stk_a, 1'b1, stkv);
                cs <= (d.eu == EU_TRAP) ? S_TRAP_VEC : S_STK_FIN;
            end

            // AO Figure 5 p.1-6: the software TRAP vector is 2010H-2011H.
            S_TRAP_VEC: if (!acc_req) begin
                issue_load(VECTOR_BASE + 16'h0010, 1'b1, 1'b0);
                cs <= S_TRAP_VEC2;
            end

            S_TRAP_VEC2: if (acc_done) begin
                pc <= acc_rdata;
                cs <= S_STK_FIN;
            end

            // ---- pop side --------------------------------------------
            S_STK_RD: if (!acc_req) begin
                issue_load(stk_a, 1'b1, 1'b0);
                cs <= S_STK_RD2;
            end

            S_STK_RD2: if (acc_done) begin
                stkv <= acc_rdata;
                cs   <= S_STK_DST;
            end

            S_STK_DST: if (!acc_req) begin
                if (d.eu == EU_POP) issue_store(ea, 1'b1, stkv);
                cs <= S_STK_FIN;
            end

            // ---- common tail -----------------------------------------
            // PSW / PC updates land here, after every store has been issued,
            // so the write log stays in Intel's order.  S_AINC then does the
            // auto-increment write-back and the state-time charge.
            S_STK_FIN: begin
                case (d.eu)
                    // AO 4.3: PUSHF "saves the PSW and also clears the
                    // interrupt enable flags" -- the whole word, mask and all.
                    EU_PUSHF: psw <= 16'h0000;
                    EU_POPF:  psw <= stkv;
                    EU_RET:   pc  <= stkv;
                    EU_SCALL: pc  <= pc + f_rel11;
                    EU_LCALL: pc  <= pc + f_disp16;
                    default: ;               // PUSH / POP / TRAP
                endcase
                cs <= S_AINC;
            end

            // ---------------- interrupt entry -------------------------
            // AO 4.4: "The procedure of getting the vector and forcing the
            // call requires 21 state times.  If the stack is in external RAM
            // an additional 3 state times are required."  The stack-location
            // test is the same one the stack engine uses.
            S_IRQ_RDSP: if (acc_done) begin
                irq_sp <= acc_rdata - 16'd2;
                sp_ext <= (acc_rdata[15:8] != 8'h00);
                cs     <= S_IRQ_WRSP;
            end
            S_IRQ_WRSP: if (!acc_req) begin
                issue_store(16'h0018, 1'b1, irq_sp);
                cs <= S_IRQ_PUSH;
            end
            S_IRQ_PUSH: if (!acc_req) begin
                issue_store(irq_sp, 1'b1, pc);
                cs <= S_IRQ_DRAIN;
            end
            S_IRQ_DRAIN: if (!acc_req) begin
                issue_load(VECTOR_BASE + {12'h0, irq_lvl, 1'b0}, 1'b1, 1'b0);
                cs <= S_IRQ_VEC;
            end
            // On an 8-bit bus the entry's own word traffic pays Intel's
            // clauses 1 and 2 like any other: +2 for the word push when the
            // stack is external, +1 for the word vector read (the vector table
            // is always above the register file).  The queue is left holding
            // one byte, exactly as after a taken call.
            S_IRQ_VEC: if (acc_done) begin
                pc     <= acc_rdata;
                st_acc <= st_acc + (sp_ext ? 32'd24 : 32'd21)
                                 + (BUS16 ? 32'd0 : 32'(irq_b8));
                if (!BUS16) q_occ <= 3'd1;
                cs     <= S_FETCH0;
            end

            S_HALT: ;   // terminal, by design

            default: cs <= S_HALT;
            endcase
            end
        end
    end

endmodule
