// SPDX-License-Identifier: GPL-2.0-or-later
// ===========================================================================
// h8532_cpu_jv.sv -- ext/sc55-hdl rtl/h8532_cpu.sv (submodule commit 4fc077d)
// with a third strap, `jv`, for the Roland JV-880 (Nuked-SC55 mcu_jv880):
// the mk2 part (mk2 = 1) with
//   * the gate array at 0xF000 instead of 0xE000: PCM 0xF000-0xF3FF
//     (external), latch 0xF401, trigger 0xF402, display 0xF404/0xF405
//   * page 8/9 reads 0xFF (no ROM 2 there), page 12 NVRAM (13 its mirror,
//     read only), external; page 14/15 card RAM reads 0 (Nuked's array,
//     never written in play)
//   * the gate array's lines go to IRQ0 (the mk2: IRQ1), the trigger read
//     clears IRQ0
//   * MIDI through the H8's own serial port, as on the mk1
//   * the A/D: 0x2A0 (battery) on channel 1, 0x3FF on the others
//   * port 7 reads the panel matrix selected by the latch (btn[13:0])
// Everything else is the submodule's file, unchanged. jv = 0 is that file.
// ===========================================================================
// SPDX-License-Identifier: GPL-2.0-or-later
//
// Copyright (C) 2026 Eivind Bøhler
//
// Derived from the H8/532 emulation in Nuked-SC55,
// https://github.com/jcmoyer/Nuked-SC55:
//   Copyright (C) 2021, 2024 nukeykt
//   Modified by J.C. Moyer
//
// This program is free software; you can redistribute it and/or
// modify it under the terms of the GNU General Public License
// as published by the Free Software Foundation; either version 2
// of the License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.

// ===========================================================================
// h8532_cpu.sv -- the SC-55's main processor: the CPU of h8532/isa.md and the
// on-chip device layer of h8532/devices.md, as one module.
//
// Port contract: h8532/port-contract.md.  One clock, synchronous active-low
// reset, `mk2` a constant strap selecting the generation.
//
// Organisation
//   * one always_ff and one state register.  Every multi-cycle operation is a
//     state with an explicit return state, so there is no recursion and no
//     latch anywhere.
//   * every memory access is a byte at a time through the ST_MEM engine.
//     That is what the part itself does -- devices.md 4.2's single transfer
//     latch is only describable that way -- and a word access is two byte
//     accesses at consecutive addresses.
//   * the 1 KiB internal RAM is a synchronous-read, synchronous-write array
//     so that it infers as block RAM.  The verification read-back port reads
//     it asynchronously and is excluded from synthesis.
// ===========================================================================

`default_nettype none

module h8532_cpu_jv (
    // ---- clock and reset ---------------------------------------------------
    input  wire         clk,
    input  wire         rst_n,

    // ---- generation strap --------------------------------------------------
    input  wire         mk2,
    input  wire         jv,             // JV-880 (with mk2 = 1)

    // ---- external bus ------------------------------------------------------
    output logic        xb_req,
    output logic        xb_we,
    output logic [23:0] xb_addr,
    output logic [7:0]  xb_wdata,
    input  wire  [7:0]  xb_rdata,
    input  wire         xb_ack,

    // ---- quantum pacing ----------------------------------------------------
    input  wire         step,
    output logic        busy,
    output logic        retire,
    output logic        did_exec,

    // ---- serial receive line -----------------------------------------------
    input  wire         rx_valid,
    input  wire  [7:0]  rx_data,
    output logic        rx_take,
    output logic        rx_enabled,

    // ---- the sound-generation block's interrupt line -----------------------
    input  wire         irq0_wr,
    input  wire         irq0_st,

    // ---- the eight interrupt input lines -----------------------------------
    input  wire         ga_wr,
    input  wire  [2:0]  ga_line,
    input  wire         ga_st,

    // ---- the front panel ---------------------------------------------------
    input  wire  [31:0] btn,

    // ---- state preload and read-back (verification only) -------------------
    input  wire         pre_we,
    input  wire  [15:0] pre_idx,
    input  wire  [7:0]  pre_data,
    input  wire  [15:0] dbg_idx,
    output logic [7:0]  dbg_rdata
);

    // =======================================================================
    // Architectural state (isa.md 1.1, 1.2)
    // =======================================================================
    logic [15:0] R  [0:7];
    logic [15:0] PC, SR;
    logic [7:0]  CP, DP, EP, TP, BR;
    logic        stopped, inhibit;
    logic [1:0]  eslot;
    logic [15:0] tmark;
    logic [31:0] pend;

    localparam logic [1:0] EX_NONE = 2'd0, EX_ADDR = 2'd1,
                           EX_INV  = 2'd2, EX_TRC  = 2'd3;

    localparam logic [15:0] SRMASK = 16'h870F;

    // =======================================================================
    // Device state (devices.md)
    // =======================================================================
    // The register field.  128 bytes of storage behind ONE write port, so it
    // maps to a small distributed RAM instead of 1 K of flops with a write
    // multiplexer per byte; the handful of bytes the devices consult outside
    // a field access are mirrored into registers beside it.
    logic [7:0]  fld [0:127];
    // fw_* are combinational temporaries of the sequencer, written with
    // blocking assignments so that any state can offer a field write and the
    // one write port at the bottom of the block performs it.
    logic [6:0]  fw_idx;
    logic [7:0]  fw_data;
    logic        fw_en;

    // The execute arms do not write the register file or the status register
    // themselves: they set these, and the funnels at the bottom of the
    // sequencer perform the one write.  Thirty-odd arms each driving a
    // 16-bit multiplexer tree into R and SR was the module's remaining mass.
    logic [2:0]  rw_idx;
    logic [15:0] rw_data;
    logic        rw_en, rw_byte;
    logic [15:0] pc_nxt;
    logic        pc_en;
    logic [2:0]  rw2_idx;
    logic [15:0] rw2_data;
    logic [15:0] sr_nxt;
    logic        sr_en, fl_en;
    logic        nf, zf, vf, cf;

    logic [7:4]  m_scr;              // only the four live bits of SCR
    logic [6:5]  m_p1cr;             // the two external-request gates
    logic        m_ramcr;            // RAMCR[7], the internal-RAM gate
    logic [7:0]  m_ssr, m_adcsr, m_p9ddr;
    logic [7:0]  m_ipr  [0:3];       // IPRA-D, the poll's levels
    logic [7:0]  m_addr [0:7];       // ADDRA-D, written by the analog block

    logic [7:0]  ft_tcr  [0:2];
    logic [7:0]  ft_tcsr [0:2];
    logic [15:0] ft_frc  [0:2];
    logic [15:0] ft_ocra [0:2];
    logic [15:0] ft_ocrb [0:2];
    logic [15:0] ft_icr  [0:2];
    logic [7:0]  ft_lat  [0:2];

    logic [7:0]  it_tcr, it_tcsr, it_tcora, it_tcorb, it_tcnt, it_lat;

    logic [7:0]  xlat;
    logic [7:0]  rdr_rx;
    logic [7:0]  ssr_lat;
    logic        adc_lat;
    logic [15:0] rx_iv, tx_iv, adc_iv;
    logic [15:0] dspc;
    logic [7:0]  plat;
    logic [7:0]  lena;
    logic [7:0]  ltrg;
    logic [7:0]  llvl;

    logic [9:0]  tick;

    // Block-RAM pattern: synchronous read, synchronous write.  The read
    // costs the bus engine one wait cycle, which keeps the internal RAM out
    // of the operand-to-ALU cone.
    logic [7:0]  iram [0:1023];
    logic [9:0]  ir_a;
    logic [7:0]  ir_q;

    localparam int unsigned SER_IV = 250;
    localparam int unsigned ADC_IV = 18;
    localparam int unsigned DSP_IV = 500;

    // =======================================================================
    // Register-field indices
    // =======================================================================
    localparam logic [6:0] FI_P1DDR = 7'h00, FI_P7DR = 7'h0E;
    localparam logic [6:0] FI_SCR   = 7'h5A, FI_SSR  = 7'h5C, FI_RDR = 7'h5D;
    localparam logic [6:0] FI_ADCSR = 7'h68;
    localparam logic [6:0] FI_RAMCR = 7'h79, FI_P1CR = 7'h7C;
    localparam logic [6:0] FI_P9DDR = 7'h7E, FI_P9DR = 7'h7F;

    // =======================================================================
    // Sequencer states
    // =======================================================================
    localparam int SW = 5;
    typedef logic [SW-1:0] st_t;

    localparam st_t
        ST_RST0  = 5'd0,  ST_RSTF  = 5'd1,  ST_RSTV  = 5'd2,
        ST_IDLE  = 5'd3,  ST_BUS   = 5'd4,
        ST_ENT_P = 5'd5,  ST_ENT_V = 5'd6,
        ST_FB0   = 5'd7,  ST_FEA   = 5'd8,  ST_FOP   = 5'd9,
        ST_GEXE  = 5'd10, ST_RW2   = 5'd11,
        ST_SFX   = 5'd12,
        ST_LDM   = 5'd13, ST_STM   = 5'd14,
        ST_PSH   = 5'd15, ST_POP   = 5'd16,
        ST_RTE1  = 5'd18, ST_RTE2  = 5'd19, ST_RTE3  = 5'd20,
        ST_MOVF  = 5'd21, ST_MOVL  = 5'd22,
        ST_DIV   = 5'd23, ST_DIVF  = 5'd24,
        ST_DEVT  = 5'd25;

    st_t state, acc_ret;

    // ---- the bus engine ----------------------------------------------------
    // ONE access at a time and one copy of the engine: every caller writes
    // the request registers and hands over to ST_BUS, which owns the only
    // instance of the address decode, the internal read multiplexer and the
    // internal side effects.  Inside it a byte still retires per cycle -- the
    // edge that captures byte k issues byte k+1 -- so the cost of sharing is
    // one issue cycle per access, not one per byte.  The request registers
    // are updated only at a clock edge, so nothing on the request side
    // depends combinationally on xb_ack or xb_rdata (port-contract.md 3.2).
    logic [23:0] ma_addr;
    logic [3:0]  ma_cls;             // latched class of ma_addr
    logic        ma_we;
    logic [15:0] ma_wd;              // write data, byte 0 in the high half
    logic [2:0]  ma_n;               // bytes left in this access
    logic        bus_iss;            // the current byte has been issued
    logic [23:0] acc_rd;             // bytes gathered so far

    // ---- decode / execute registers ---------------------------------------
    logic [7:0]  b0, opb;
    logic [15:0] eaext;
    logic [15:0] imm;
    logic        gsz;
    logic [3:0]  eac;
    logic [23:0] gaddr;
    logic [15:0] opv;
    logic        extpfx, imm_ph, dev_ph, opd, ldm_go, rd_r;
    logic [4:0]  sfk, opk;
    logic [2:0]  ldm_r;
    logic [2:0]  entlvl;
    logic        entisirq, entslot;
    logic [5:0]  entvec;
    logic [1:0]  ent_i;
    logic [15:0] sv_sr, sv_pc, sv_val;
    logic [7:0]  sv_cp;
    logic        i_exec;
    logic [7:0]  rlist;
    logic [3:0]  ridx;
    logic [15:0] tmp16;

    // ---- the sequential restoring divider (DIVXU) --------------------------
    // The combinational form of this was the module's one closure failure on
    // the Spartan-7: 189 logic levels, 152 carry stages, register file to
    // register file.  One restoring step per cycle leaves a single 17-bit
    // compare-and-subtract in the cone.
    logic [31:0] dv_q;               // dividend, shifted out; quotient, in
    logic [15:0] dv_r;               // running remainder (always < dv_d)
    logic [15:0] dv_d;               // divisor
    logic [5:0]  dv_n;               // steps remaining

    localparam logic [3:0]
        EA_REG = 4'd0, EA_IND = 4'd1, EA_D8  = 4'd2, EA_D16 = 4'd3,
        EA_PRE = 4'd4, EA_POST= 4'd5, EA_A8  = 4'd6, EA_A16 = 4'd7,
        EA_IMM = 4'd8;

    // the ROM's short-format classes ...
    localparam logic [4:0]
        SF_NONE  = 5'd0,  SF_SCB    = 5'd1,  SF_LDM   = 5'd2,  SF_PJSR24 = 5'd3,
        SF_TRAPA = 5'd4,  SF_BSR8   = 5'd5,  SF_JMP16 = 5'd6,  SF_G11    = 5'd7,
        SF_STM   = 5'd8,  SF_PJMP24 = 5'd9,  SF_RTD   = 5'd10, SF_JSR16  = 5'd11,
        SF_BSR16 = 5'd12, SF_BCC8   = 5'd13, SF_BCC16 = 5'd14, SF_CMPE   = 5'd15,
        SF_CMPI  = 5'd16, SF_MOVE   = 5'd17, SF_MOVI  = 5'd18, SF_MOVLS  = 5'd19,
        SF_MOVF  = 5'd20;

    // ... and its general-format execute classes
    localparam logic [4:0]
        OP_NOP   = 5'd0,  OP_CMPG  = 5'd1,  OP_MOVGI  = 5'd2,  OP_ADDQ  = 5'd3,
        OP_SWAP  = 5'd4,  OP_EXTS  = 5'd5,  OP_EXTU   = 5'd6,  OP_CLR   = 5'd7,
        OP_NEG   = 5'd8,  OP_NOT   = 5'd9,  OP_TST    = 5'd10, OP_SHIFT = 5'd11,
        OP_ARITH = 5'd12, OP_ADDS  = 5'd13, OP_LOGIC  = 5'd14, OP_ORCBIT= 5'd15,
        OP_BTSTR = 5'd16, OP_MOVGL = 5'd17, OP_LDC    = 5'd18, OP_STORE = 5'd19,
        OP_STC   = 5'd20, OP_MULXU = 5'd21, OP_DIVXU  = 5'd22, OP_BITIMM= 5'd23;

    // =======================================================================
    // The decode ROM
    // =======================================================================
    // A byte's whole decode as one word: its effective-address mode, how many
    // bytes follow it, which short format it is, the immediate length its
    // operation byte carries, whether that operation reads its operand, and
    // which arm of the execute case it belongs to.  The bus engine has every
    // byte a cycle before anything uses it, which is exactly when the ROM
    // address is available, so this costs no cycles and puts several hundred
    // LUTs of wide `casez` into one block RAM.  port-contract.md constrains
    // ports and observables, not memories.
    //
    //   [3:0]   eac    effective-address mode of a general-format prefix
    //   [5:4]   fcnt   bytes to fetch after this one
    //   [8:6]   b0k    0 general / 1 general with an EA extension /
    //                  2 short format / 3 nothing / 4 SLEEP / 5 RTE / 6 RTS
    //   [13:9]  sfk    short-format class
    //   [15:14] iml    immediate length of an operation byte
    //   [16]    rd     the operation reads its effective address
    //   [21:17] opk    execute-case arm
    //
    // Entries 0x00-0x7F carry a second, unrelated table on the ROM's other
    // port: the register field's power-on defaults, which ST_RSTF walks one
    // index per cycle and so can also read a cycle ahead.
    //
    //   [22]    rstw   this field index takes a reset default
    //   [30:23] rstv   the default it takes
    (* rom_style = "block" *)
    logic [30:0] decrom [0:255];
    logic [21:0] dec_q;
    logic [8:0]  rst_q;
    logic [6:0]  rst_a;
    logic [7:0]  dbus;

    initial begin
        decrom[8'h00]=31'h01C100C0; decrom[8'h01]=31'h704102A0; decrom[8'h02]=31'h00410490; decrom[8'h03]=31'h704106B0;
        decrom[8'h04]=31'h00434058; decrom[8'h05]=31'h00438056; decrom[8'h06]=31'h004442A0; decrom[8'h07]=31'h004482A0;
        decrom[8'h08]=31'h00470890; decrom[8'h09]=31'h784700C0; decrom[8'h0A]=31'h00470140; decrom[8'h0B]=31'h784700C0;
        decrom[8'h0C]=31'h00470068; decrom[8'h0D]=31'h00070056; decrom[8'h0E]=31'h00470A90; decrom[8'h0F]=31'h004700C0;
        decrom[8'h10]=31'h00090CA0; decrom[8'h11]=31'h000B0E90; decrom[8'h12]=31'h000D1090; decrom[8'h13]=31'h000E12B0;
        decrom[8'h14]=31'h00111490; decrom[8'h15]=31'h00130067; decrom[8'h16]=31'h001500C0; decrom[8'h17]=31'h000100C0;
        decrom[8'h18]=31'h001716A0; decrom[8'h19]=31'h00170180; decrom[8'h1A]=31'h00170100; decrom[8'h1B]=31'h001700C0;
        decrom[8'h1C]=31'h001714A0; decrom[8'h1D]=31'h00170067; decrom[8'h1E]=31'h001718A0; decrom[8'h1F]=31'h000100C0;
        decrom[8'h20]=31'h00191A90; decrom[8'h21]=31'h00191A90; decrom[8'h22]=31'h00191A90; decrom[8'h23]=31'h00191A90;
        decrom[8'h24]=31'h00191A90; decrom[8'h25]=31'h00191A90; decrom[8'h26]=31'h00191A90; decrom[8'h27]=31'h00191A90;
        decrom[8'h28]=31'h001B1A90; decrom[8'h29]=31'h001B1A90; decrom[8'h2A]=31'h001B1A90; decrom[8'h2B]=31'h001B1A90;
        decrom[8'h2C]=31'h001B1A90; decrom[8'h2D]=31'h001B1A90; decrom[8'h2E]=31'h001B1A90; decrom[8'h2F]=31'h001B1A90;
        decrom[8'h30]=31'h00191CA0; decrom[8'h31]=31'h00191CA0; decrom[8'h32]=31'h00191CA0; decrom[8'h33]=31'h00191CA0;
        decrom[8'h34]=31'h00191CA0; decrom[8'h35]=31'h00191CA0; decrom[8'h36]=31'h00191CA0; decrom[8'h37]=31'h00191CA0;
        decrom[8'h38]=31'h001B1CA0; decrom[8'h39]=31'h001B1CA0; decrom[8'h3A]=31'h001B1CA0; decrom[8'h3B]=31'h001B1CA0;
        decrom[8'h3C]=31'h001B1CA0; decrom[8'h3D]=31'h001B1CA0; decrom[8'h3E]=31'h001B1CA0; decrom[8'h3F]=31'h001B1CA0;
        decrom[8'h40]=31'h001D1E90; decrom[8'h41]=31'h001D1E90; decrom[8'h42]=31'h001D1E90; decrom[8'h43]=31'h001D1E90;
        decrom[8'h44]=31'h001D1E90; decrom[8'h45]=31'h001D1E90; decrom[8'h46]=31'h001D1E90; decrom[8'h47]=31'h001D1E90;
        decrom[8'h48]=31'h001F20A0; decrom[8'h49]=31'h001F20A0; decrom[8'h4A]=31'h001F20A0; decrom[8'h4B]=31'h001F20A0;
        decrom[8'h4C]=31'h001F20A0; decrom[8'h4D]=31'h001F20A0; decrom[8'h4E]=31'h001F20A0; decrom[8'h4F]=31'h001F20A0;
        decrom[8'h50]=31'h001D2290; decrom[8'h51]=31'h001D2290; decrom[8'h52]=31'h001D2290; decrom[8'h53]=31'h001D2290;
        decrom[8'h54]=31'h001D2290; decrom[8'h55]=31'h001D2290; decrom[8'h56]=31'h001D2290; decrom[8'h57]=31'h001D2290;
        decrom[8'h58]=31'h025F24A0; decrom[8'h59]=31'h7FDF24A0; decrom[8'h5A]=31'h065F24A0; decrom[8'h5B]=31'h7FDF24A0;
        decrom[8'h5C]=31'h43DF24A0; decrom[8'h5D]=31'h005F24A0; decrom[8'h5E]=31'h001F24A0; decrom[8'h5F]=31'h001F24A0;
        decrom[8'h60]=31'h005D2690; decrom[8'h61]=31'h005D2690; decrom[8'h62]=31'h005D2690; decrom[8'h63]=31'h005D2690;
        decrom[8'h64]=31'h005D2690; decrom[8'h65]=31'h005D2690; decrom[8'h66]=31'h005D2690; decrom[8'h67]=31'h005D2690;
        decrom[8'h68]=31'h00412690; decrom[8'h69]=31'h00012690; decrom[8'h6A]=31'h00012690; decrom[8'h6B]=31'h00012690;
        decrom[8'h6C]=31'h00012690; decrom[8'h6D]=31'h00012690; decrom[8'h6E]=31'h00012690; decrom[8'h6F]=31'h00012690;
        decrom[8'h70]=31'h00592690; decrom[8'h71]=31'h00592690; decrom[8'h72]=31'h00592690; decrom[8'h73]=31'h00592690;
        decrom[8'h74]=31'h00592690; decrom[8'h75]=31'h00592690; decrom[8'h76]=31'h00592690; decrom[8'h77]=31'h00592690;
        decrom[8'h78]=31'h79E12690; decrom[8'h79]=31'h40612690; decrom[8'h7A]=31'h00212690; decrom[8'h7B]=31'h00212690;
        decrom[8'h7C]=31'h43E12690; decrom[8'h7D]=31'h00212690; decrom[8'h7E]=31'h00612690; decrom[8'h7F]=31'h00612690;
        decrom[8'h80]=31'h00232890; decrom[8'h81]=31'h00232890; decrom[8'h82]=31'h00232890; decrom[8'h83]=31'h00232890;
        decrom[8'h84]=31'h00232890; decrom[8'h85]=31'h00232890; decrom[8'h86]=31'h00232890; decrom[8'h87]=31'h00232890;
        decrom[8'h88]=31'h00252890; decrom[8'h89]=31'h00252890; decrom[8'h8A]=31'h00252890; decrom[8'h8B]=31'h00252890;
        decrom[8'h8C]=31'h00252890; decrom[8'h8D]=31'h00252890; decrom[8'h8E]=31'h00252890; decrom[8'h8F]=31'h00252890;
        decrom[8'h90]=31'h00262890; decrom[8'h91]=31'h00262890; decrom[8'h92]=31'h00262890; decrom[8'h93]=31'h00262890;
        decrom[8'h94]=31'h00262890; decrom[8'h95]=31'h00262890; decrom[8'h96]=31'h00262890; decrom[8'h97]=31'h00262890;
        decrom[8'h98]=31'h00282890; decrom[8'h99]=31'h00282890; decrom[8'h9A]=31'h00282890; decrom[8'h9B]=31'h00282890;
        decrom[8'h9C]=31'h00282890; decrom[8'h9D]=31'h00282890; decrom[8'h9E]=31'h00282890; decrom[8'h9F]=31'h00282890;
        decrom[8'hA0]=31'h00190010; decrom[8'hA1]=31'h00190010; decrom[8'hA2]=31'h00190010; decrom[8'hA3]=31'h00190010;
        decrom[8'hA4]=31'h00190010; decrom[8'hA5]=31'h00190010; decrom[8'hA6]=31'h00190010; decrom[8'hA7]=31'h00190010;
        decrom[8'hA8]=31'h002B0010; decrom[8'hA9]=31'h002B0010; decrom[8'hAA]=31'h002B0010; decrom[8'hAB]=31'h002B0010;
        decrom[8'hAC]=31'h002B0010; decrom[8'hAD]=31'h002B0010; decrom[8'hAE]=31'h002B0010; decrom[8'hAF]=31'h002B0010;
        decrom[8'hB0]=31'h00190014; decrom[8'hB1]=31'h00190014; decrom[8'hB2]=31'h00190014; decrom[8'hB3]=31'h00190014;
        decrom[8'hB4]=31'h00190014; decrom[8'hB5]=31'h00190014; decrom[8'hB6]=31'h00190014; decrom[8'hB7]=31'h00190014;
        decrom[8'hB8]=31'h002D0014; decrom[8'hB9]=31'h002D0014; decrom[8'hBA]=31'h002D0014; decrom[8'hBB]=31'h002D0014;
        decrom[8'hBC]=31'h002D0014; decrom[8'hBD]=31'h002D0014; decrom[8'hBE]=31'h002D0014; decrom[8'hBF]=31'h002D0014;
        decrom[8'hC0]=31'h002F0015; decrom[8'hC1]=31'h002F0015; decrom[8'hC2]=31'h002F0015; decrom[8'hC3]=31'h002F0015;
        decrom[8'hC4]=31'h002F0015; decrom[8'hC5]=31'h002F0015; decrom[8'hC6]=31'h002F0015; decrom[8'hC7]=31'h002F0015;
        decrom[8'hC8]=31'h002F0015; decrom[8'hC9]=31'h002F0015; decrom[8'hCA]=31'h002F0015; decrom[8'hCB]=31'h002F0015;
        decrom[8'hCC]=31'h002F0015; decrom[8'hCD]=31'h002F0015; decrom[8'hCE]=31'h002F0015; decrom[8'hCF]=31'h002F0015;
        decrom[8'hD0]=31'h002F0011; decrom[8'hD1]=31'h002F0011; decrom[8'hD2]=31'h002F0011; decrom[8'hD3]=31'h002F0011;
        decrom[8'hD4]=31'h002F0011; decrom[8'hD5]=31'h002F0011; decrom[8'hD6]=31'h002F0011; decrom[8'hD7]=31'h002F0011;
        decrom[8'hD8]=31'h002F0011; decrom[8'hD9]=31'h002F0011; decrom[8'hDA]=31'h002F0011; decrom[8'hDB]=31'h002F0011;
        decrom[8'hDC]=31'h002F0011; decrom[8'hDD]=31'h002F0011; decrom[8'hDE]=31'h002F0011; decrom[8'hDF]=31'h002F0011;
        decrom[8'hE0]=31'h002F0052; decrom[8'hE1]=31'h002F0052; decrom[8'hE2]=31'h002F0052; decrom[8'hE3]=31'h002F0052;
        decrom[8'hE4]=31'h002F0052; decrom[8'hE5]=31'h002F0052; decrom[8'hE6]=31'h002F0052; decrom[8'hE7]=31'h002F0052;
        decrom[8'hE8]=31'h002F0052; decrom[8'hE9]=31'h002F0052; decrom[8'hEA]=31'h002F0052; decrom[8'hEB]=31'h002F0052;
        decrom[8'hEC]=31'h002F0052; decrom[8'hED]=31'h002F0052; decrom[8'hEE]=31'h002F0052; decrom[8'hEF]=31'h002F0052;
        decrom[8'hF0]=31'h002F0063; decrom[8'hF1]=31'h002F0063; decrom[8'hF2]=31'h002F0063; decrom[8'hF3]=31'h002F0063;
        decrom[8'hF4]=31'h002F0063; decrom[8'hF5]=31'h002F0063; decrom[8'hF6]=31'h002F0063; decrom[8'hF7]=31'h002F0063;
        decrom[8'hF8]=31'h002F0063; decrom[8'hF9]=31'h002F0063; decrom[8'hFA]=31'h002F0063; decrom[8'hFB]=31'h002F0063;
        decrom[8'hFC]=31'h002F0063; decrom[8'hFD]=31'h002F0063; decrom[8'hFE]=31'h002F0063; decrom[8'hFF]=31'h002F0063;
    end

    // =======================================================================
    // Pure helpers
    // =======================================================================
    function automatic logic [7:0] pagesel(input logic [2:0] n);
        if (n <= 3'd3)      pagesel = DP;
        else if (n <= 3'd5) pagesel = EP;
        else                pagesel = TP;
    endfunction

    function automatic logic [7:0] panel_scan(input logic [7:0] l);
        logic [7:0] v;
        v = 8'hFF;
        if (!l[0]) v = v & ~btn[7:0];
        if (!l[1]) v = v & ~btn[15:8];
        if (!l[2]) v = v & ~btn[23:16];
        if (!l[3]) v = v & ~btn[31:24];
        panel_scan = v;
    endfunction
    localparam logic [3:0] C_EXT = 0, C_EXTRO = 1, C_DSP = 2, C_FF = 3,
                           C_ZERO = 4, C_IRAM = 5, C_FLD = 6, C_PANEL = 7,
                           C_TRIG = 8, C_LATCH = 9;

    function automatic logic [3:0] aclass(input logic [23:0] a);
        logic [3:0]  pg;
        logic [15:0] o;
        pg = a[19:16];
        o  = a[15:0];
        aclass = C_FF;
        if (pg == 4'd0) begin
            if (o < 16'h8000)                            aclass = C_EXTRO;
            else if (o < 16'hE000)                       aclass = C_EXT;
            else if (jv) begin
                if      (o < 16'hE000)                   aclass = C_EXT;
                else if (o < 16'hF000)                   aclass = C_FF;
                else if (o < 16'hF400)                   aclass = C_EXT;    // PCM
                else if (o == 16'hF401)                  aclass = C_LATCH;
                else if (o == 16'hF402)                  aclass = C_TRIG;
                else if (o == 16'hF404 || o == 16'hF405) aclass = C_DSP;
                else if (o < 16'hFB80)                   aclass = C_FF;
                else if (o < 16'hFF80)                   aclass = C_IRAM;
                else                                     aclass = C_FLD;
            end
            else if (!mk2) begin
                if      (o < 16'hE040)                   aclass = C_EXT;
                else if (o < 16'hF000)                   aclass = C_FF;
                else if (o < 16'hF100)                   aclass = C_PANEL;
                else if (o == 16'hF104 || o == 16'hF105) aclass = C_DSP;
                else if (o == 16'hF106)                  aclass = C_TRIG;
                else if (o == 16'hF107)                  aclass = C_LATCH;
                else if (o < 16'hFB80)                   aclass = C_FF;
                else if (o < 16'hFF80)                   aclass = C_IRAM;
                else                                     aclass = C_FLD;
            end else begin
                if      (o < 16'hE400)                   aclass = C_EXT;
                else if (o == 16'hE401)                  aclass = C_LATCH;
                else if (o == 16'hE402)                  aclass = C_TRIG;
                else if (o == 16'hE404 || o == 16'hE405) aclass = C_DSP;
                else if (o < 16'hEC00)                   aclass = C_FF;
                else if (o < 16'hF000)                   aclass = C_EXT;
                else if (o < 16'hFB80)                   aclass = C_FF;
                else if (o < 16'hFF80)                   aclass = C_IRAM;
                else                                     aclass = C_FLD;
            end
        end else if (jv) begin
            case (pg)
                4'd1, 4'd2, 4'd3, 4'd4:  aclass = C_EXTRO;  // ROM 2
                4'd6, 4'd7:              aclass = C_ZERO;
                // card RAM: Nuked's array, all zero unless a card operation
                // writes it (none does in play): reads 0, writes dropped
                4'd14, 4'd15:            aclass = C_ZERO;
                4'd10, 4'd12:            aclass = C_EXT;    // SRAM, NVRAM
                4'd11, 4'd13:            aclass = C_EXTRO;  // their read-only mirrors
                default:                 aclass = C_FF;
            endcase
        end else begin
            case (pg)
                4'd1, 4'd2, 4'd3, 4'd4,
                4'd8, 4'd9, 4'd14, 4'd15: aclass = C_EXTRO;
                4'd5:       aclass = mk2 ? C_FF     : C_EXT;
                4'd6, 4'd7: aclass = C_ZERO;
                4'd10:      aclass = mk2 ? C_EXT    : C_FF;
                4'd11:      aclass = mk2 ? C_EXTRO  : C_FF;
                default:    aclass = C_FF;
            endcase
        end
    endfunction

    function automatic logic ft_hit(input logic [6:0] i);
        ft_hit = (i >= 7'h10 && i <= 7'h19) || (i >= 7'h20 && i <= 7'h29)
              || (i >= 7'h30 && i <= 7'h39);
    endfunction
    function automatic logic ft_gap(input logic [6:0] i);
        ft_gap = (i >= 7'h1A && i <= 7'h1F) || (i >= 7'h2A && i <= 7'h2F)
              || (i >= 7'h3A && i <= 7'h3F);
    endfunction

    function automatic logic [2:0] src_level(input logic [4:0] s);
        case (s)
            5'd0:                        src_level = 3'd7;
            5'd1:                        src_level = m_ipr[0][6:4];
            5'd2:                        src_level = m_ipr[0][2:0];
            5'd3, 5'd4, 5'd5, 5'd6:      src_level = m_ipr[1][6:4];
            5'd7, 5'd8, 5'd9, 5'd10:     src_level = m_ipr[1][2:0];
            5'd11, 5'd12, 5'd13, 5'd14:  src_level = m_ipr[2][6:4];
            5'd15, 5'd16, 5'd17:         src_level = m_ipr[2][2:0];
            5'd18:                       src_level = m_ipr[3][2:0];
            5'd19, 5'd20:                src_level = m_ipr[3][6:4];
            default:                     src_level = 3'd0;
        endcase
    endfunction

    function automatic logic src_ok(input logic [4:0] s);
        case (s)
            5'd1:              src_ok = m_p1cr[5];
            5'd2:              src_ok = m_p1cr[6];
            5'd3, 5'd7, 5'd11: src_ok = 1'b0;
            default:           src_ok = 1'b1;
        endcase
    endfunction

    function automatic logic [5:0] src_vec(input logic [4:0] s);
        case (s)
            5'd0:    src_vec = 6'd11;
            5'd1:    src_vec = 6'd32;
            5'd2:    src_vec = 6'd33;
            5'd4:    src_vec = 6'd37;
            5'd5:    src_vec = 6'd38;
            5'd6:    src_vec = 6'd39;
            5'd8:    src_vec = 6'd41;
            5'd9:    src_vec = 6'd42;
            5'd10:   src_vec = 6'd43;
            5'd12:   src_vec = 6'd45;
            5'd13:   src_vec = 6'd46;
            5'd14:   src_vec = 6'd47;
            5'd15:   src_vec = 6'd48;
            5'd16:   src_vec = 6'd49;
            5'd17:   src_vec = 6'd50;
            5'd18:   src_vec = 6'd56;
            5'd19:   src_vec = 6'd53;
            5'd20:   src_vec = 6'd54;
            default: src_vec = 6'd0;
        endcase
    endfunction

    function automatic logic cond_t(input logic [3:0] cc);
        logic n, z, v, c;
        n = SR[3]; z = SR[2]; v = SR[1]; c = SR[0];
        case (cc)
            4'h0:    cond_t = 1'b1;
            4'h1:    cond_t = 1'b0;
            4'h2:    cond_t = ~(c | z);
            4'h3:    cond_t = (c | z);
            4'h4:    cond_t = ~c;
            4'h5:    cond_t = c;
            4'h6:    cond_t = ~z;
            4'h7:    cond_t = z;
            4'h8:    cond_t = ~v;
            4'h9:    cond_t = v;
            4'hA:    cond_t = ~n;
            4'hB:    cond_t = n;
            4'hC:    cond_t = ~(n ^ v);
            4'hD:    cond_t = (n ^ v);
            4'hE:    cond_t = ~(z | (n ^ v));
            default: cond_t = (z | (n ^ v));
        endcase
    endfunction

    // does this operation byte read its effective address?
    function automatic logic op_reads(input logic [7:0] o);
        op_reads = 1'b1;
        if (o == 8'h06 || o == 8'h07 || o == 8'h13) op_reads = 1'b0;
        if (o[7:3] == 5'b10010 || o[7:3] == 5'b10011) op_reads = 1'b0;
    endfunction


    // =======================================================================
    // The bus engine: pure parts
    // =======================================================================

    // How many times does a counter of period `msk`+1 advance over three
    // consecutive ticks?  Never more than twice, because the shortest period
    // the part offers is two (devices.md 3.2) -- which is what keeps the one
    // shared advance chain two stages deep.
    function automatic logic [1:0] adv3(input logic [9:0] msk);
        logic [2:0]  c;
        logic [9:0]  t;
        c = 3'd0;
        for (int j = 0; j < 3; j++) begin
            t = tick + 10'(j);
            if ((t & msk) == 10'd0) c = c + 3'd1;
        end
        adv3 = c[1:0];
    endfunction

    function automatic logic [9:0] ft_msk(input logic [1:0] cks);
        case (cks)
            2'd0:    ft_msk = 10'd3;                       // o/4
            2'd1:    ft_msk = 10'd7;                       // o/8
            2'd2:    ft_msk = 10'd31;                      // o/32
            default: ft_msk = mk2 ? 10'd1 : 10'd3;         // external
        endcase
    endfunction

    function automatic logic [9:0] it_msk(input logic [2:0] cks);
        case (cks)
            3'd1:    it_msk = 10'd7;                       // o/8
            3'd2:    it_msk = 10'd63;                      // o/64
            3'd3:    it_msk = 10'd1023;                    // o/1024
            default: it_msk = mk2 ? 10'd1 : 10'd3;         // external
        endcase
    endfunction

    // does this access leave the module?
    function automatic logic bus_ext(input logic [3:0] c, input logic we);
        bus_ext = (c == C_EXT) || (c == C_EXTRO && !we) || (c == C_DSP && we);
    endfunction

    // devices.md 9.1: on the mk1, 0xF104 is display data register 1 and
    // 0xF105 is register 0, so the emitted address carries the register
    // number in bit 0 (port-contract.md 3.4).
    function automatic logic [23:0] bus_emit(input logic [3:0] c,
                                             input logic [23:0] a);
        bus_emit = (!mk2 && c == C_DSP) ? {a[23:1], ~a[0]} : a;
    endfunction
    // the byte the field stores at `fi`: the mirror where one carries a value
    // the storage array is not kept current for, the array otherwise
    function automatic logic [7:0] fld_st(input logic [6:0] fi);
        if      (fi == FI_SSR)          fld_st = m_ssr;
        else if (fi == FI_ADCSR)        fld_st = m_adcsr;
        else if (fi[6:3] == 4'b1100)    fld_st = m_addr[fi[2:0]];
        else                            fld_st = fld[fi];
    endfunction

    // the register field's read value, side effects excluded
    function automatic logic [7:0] fld_rd(input logic [6:0] fi);
        logic [1:0] ch;
        ch = 2'(fi[6:4] - 3'd1);
        if (ft_hit(fi)) begin
            case (fi[3:0])
                4'd0:    fld_rd = ft_tcr[ch];
                4'd1:    fld_rd = ft_tcsr[ch];
                4'd2:    fld_rd = ft_frc[ch][15:8];
                4'd4:    fld_rd = ft_ocra[ch][15:8];
                4'd6:    fld_rd = ft_ocrb[ch][15:8];
                4'd8:    fld_rd = ft_icr[ch][15:8];
                default: fld_rd = xlat;
            endcase
        end
        else if (ft_gap(fi))                      fld_rd = 8'hFF;
        else if (fi >= 7'h50 && fi <= 7'h54) begin
            case (fi[2:0])
                3'd0:    fld_rd = it_tcr;
                3'd1:    fld_rd = it_tcsr;
                3'd2:    fld_rd = it_tcora;
                3'd3:    fld_rd = it_tcorb;
                default: fld_rd = it_tcnt;
            endcase
        end
        else if (fi == FI_P7DR && jv) begin       // the JV-880's panel matrix
            fld_rd = 8'hFF;
            if (plat == 8'hFB) fld_rd = fld_rd & ~{3'b000, btn[4:0]};
            if (plat == 8'hF7) fld_rd = fld_rd & ~{3'b000, btn[9:5]};
            if (plat == 8'hEF) fld_rd = fld_rd & ~{4'b0000, btn[13:10]};
            fld_rd = fld_rd | 8'h80;
        end
        else if (fi == FI_P1DDR || fi == FI_P7DR) fld_rd = 8'hFF;
        else if (fi == FI_RDR)                    fld_rd = rdr_rx;
        else if (fi == FI_P9DR)
            fld_rd = ((mk2 ? 8'h02 : 8'h00) & ~m_p9ddr)
                   | (fld_st(fi) & m_p9ddr);
        else                                      fld_rd = fld_st(fi);
    endfunction

    // the byte the current access returns, this cycle
    function automatic logic [7:0] bus_dat();
        if (xb_req) bus_dat = xb_rdata;
        else case (ma_cls)
            C_ZERO:  bus_dat = 8'h00;
            C_IRAM:  bus_dat = m_ramcr ? ir_q : 8'hFF;
            C_FLD:   bus_dat = fld_rd(ma_addr[6:0]);
            C_PANEL: bus_dat = panel_scan(ma_addr[7:0]);
            C_TRIG:  bus_dat = ltrg;
            default:     bus_dat = 8'hFF;
        endcase
    endfunction


    integer ii;

    // Everything an access does inside the module, applied once, in the cycle
    // the byte completes.
    task automatic bus_effects();
        logic [6:0] fi;
        logic [7:0] wd, nb;
        logic [1:0] ch;
        fi = ma_addr[6:0];
        wd = ma_wd[15:8];
        ch = 2'(fi[6:4] - 3'd1);
        case (ma_cls)
        C_DSP: if (ma_we && !mk2) dspc <= 16'(DSP_IV);
        C_PANEL: plat <= ma_addr[7:0];
        C_TRIG: begin
            if (ma_we) begin
                if (mk2) lena <= {wd[6:0], 1'b0};   // Q35
            end else begin
                ltrg    <= 8'h00;
                if (jv) pend[1] <= 1'b0; else pend[2] <= 1'b0;
            end
        end
        C_LATCH: if (ma_we) plat <= wd;
        C_IRAM:  if (ma_we && m_ramcr)
                         iram[ma_addr[9:0] - 10'h380] <= wd;
        C_FLD: begin
            if (ma_we) begin
                if (ft_hit(fi)) begin
                    case (fi[3:0])
                    4'd0: ft_tcr[ch] <= wd;
                    4'd1: begin
                        nb = {ft_tcsr[ch][7:4], wd[3:0]};
                        for (ii = 4; ii <= 7; ii = ii + 1) begin
                            if (!wd[ii] && ft_lat[ch][ii]) begin
                                nb[ii] = 1'b0;
                                ft_lat[ch][ii] <= 1'b0;
                                case (ii)
                                  5:       pend[4*int'(ch) + 4] <= 1'b0;
                                  6:       pend[4*int'(ch) + 5] <= 1'b0;
                                  4:       pend[4*int'(ch) + 6] <= 1'b0;
                                  default: pend[4*int'(ch) + 3] <= 1'b0;
                                endcase
                            end
                        end
                        ft_tcsr[ch] <= nb;
                    end
                    4'd2: xlat <= wd;
                    4'd3: ft_frc[ch]  <= {xlat, wd};
                    4'd4: xlat <= wd;
                    4'd5: ft_ocra[ch] <= {xlat, wd};
                    4'd6: xlat <= wd;
                    4'd7: ft_ocrb[ch] <= {xlat, wd};
                    4'd8: xlat <= wd;
                    default: ft_icr[ch] <= {xlat, wd};
                    endcase
                end
                else if (ft_gap(fi)) begin
                    /* discarded */
                end
                else if (fi >= 7'h50 && fi <= 7'h54) begin
                    case (fi[2:0])
                    3'd0: it_tcr <= wd;
                    3'd1: begin
                        nb = {it_tcsr[7:5], 1'b1, wd[3:0]};
                        for (ii = 5; ii <= 7; ii = ii + 1) begin
                            if (!wd[ii] && it_lat[ii]) begin
                                nb[ii] = 1'b0;
                                it_lat[ii] <= 1'b0;
                                case (ii)
                                  7:       pend[16] <= 1'b0;
                                  6:       pend[15] <= 1'b0;
                                  default: pend[17] <= 1'b0;
                                endcase
                            end
                        end
                        it_tcsr <= nb;
                    end
                    3'd2: it_tcora <= wd;
                    3'd3: it_tcorb <= wd;
                    default: it_tcnt <= wd;
                    endcase
                end
                else if (fi == FI_SSR) begin
                    fw_en = 1'b1; fw_idx = fi; fw_data = wd;  // Q30: whole
                    if (!wd[7] && ssr_lat[7]) begin
                        pend[20] <= 1'b0;
                        tx_iv    <= 16'(SER_IV);
                    end
                    if (!wd[6] && ssr_lat[6]) begin
                        pend[19] <= 1'b0;
                        rx_iv    <= 16'(SER_IV);
                    end
                end
                else if (fi == FI_ADCSR) begin
                    nb = {m_adcsr[7], wd[6:0]};
                    if (!wd[6]) pend[18] <= 1'b0;
                    if (!wd[7] && adc_lat) begin
                        nb[7]    = 1'b0;
                        pend[18] <= 1'b0;                // Q32
                    end
                    fw_en = 1'b1; fw_idx = fi; fw_data = nb;
                end
                else begin fw_en = 1'b1; fw_idx = fi; fw_data = wd; end
            end else begin
                // reads that latch
                if (ft_hit(fi)) begin
                    case (fi[3:0])
                    4'd1: ft_lat[ch] <= ft_lat[ch] | (ft_tcsr[ch] & 8'hF0);
                    4'd2: xlat <= ft_frc[ch][7:0];
                    4'd4: xlat <= ft_ocra[ch][7:0];
                    4'd6: xlat <= ft_ocrb[ch][7:0];
                    4'd8: xlat <= ft_icr[ch][7:0];
                    default: ;
                    endcase
                end
                else if (fi == 7'h51) it_lat <= it_lat | (it_tcsr & 8'hE0);
                else if (fi == FI_SSR)   ssr_lat <= m_ssr;
                else if (fi == FI_ADCSR) adc_lat <= m_adcsr[7];
            end
        end
        default: ;   // C_EXT, C_EXTRO, C_FF, C_ZERO
        endcase
    endtask

    // hand an access to ST_BUS: `n` bytes at `a`, then continue at `ret`
    task automatic bus_req(input logic [23:0] a, input logic we,
                           input logic [15:0] wd, input logic [2:0] n,
                           input st_t ret);
        ma_addr <= a;
        ma_we   <= we;
        ma_wd   <= wd;
        ma_n    <= n;
        acc_ret <= ret;
        acc_rd  <= 24'd0;
        bus_iss <= 1'b0;
        state   <= ST_BUS;
    endtask

    // fetch `n` program bytes from CP:PC
    task automatic ifetch(input logic [2:0] n, input st_t ret);
        bus_req({CP, PC}, 1'b0, 16'h0000, n, ret);
        pc_nxt = PC + {13'd0, n}; pc_en = 1'b1;
    endtask

    // form the effective address, apply the auto-step, and start the operand
    // read where the operation wants one (isa.md 4.1)
    task automatic ea_setup(input logic rd);
        logic [2:0]  rn, stp;
        logic [15:0] eaw, a16;
        logic [7:0]  pg;
        rn   = b0[2:0];
        stp  = (rn == 3'd7) ? 3'd2 : (gsz ? 3'd2 : 3'd1);
        opd <= 1'b0;
        if (eac == EA_REG) begin
            opv   <= R[rn];
            state <= ST_GEXE;
        end else if (eac == EA_IMM) begin
            opv   <= gsz ? eaext : {8'h00, eaext[7:0]};
            state <= ST_GEXE;
        end else begin
            case (eac)
                EA_IND:  begin eaw = R[rn];                               pg = pagesel(rn); end
                EA_D8:   begin eaw = R[rn] + {{8{eaext[7]}}, eaext[7:0]}; pg = pagesel(rn); end
                EA_D16:  begin eaw = R[rn] + eaext;                       pg = pagesel(rn); end
                EA_PRE:  begin eaw = R[rn] - {13'd0, stp};
                               rw_en = 1'b1; rw_idx = rn; rw_data = eaw;
                               pg = pagesel(rn); end
                EA_POST: begin eaw = R[rn];
                               rw_en = 1'b1; rw_idx = rn;
                               rw_data = R[rn] + {13'd0, stp};
                               pg = pagesel(rn); end
                EA_A8:   begin eaw = {BR, eaext[7:0]};                    pg = 8'h00;       end
                default: begin eaw = eaext;                               pg = DP;          end
            endcase
            if (gsz && eaw[0]) eslot <= EX_ADDR;          // Q03
            a16   = gsz ? {eaw[15:1], 1'b0} : eaw;
            gaddr <= {pg, a16};
            opd <= rd;
            if (rd)
                bus_req({pg, a16}, 1'b0, 16'h0000, gsz ? 3'd2 : 3'd1, ST_GEXE);
            else
                state <= ST_GEXE;
        end
    endtask
    // =======================================================================
    // Verification read-back
    // =======================================================================
`ifndef SYNTHESIS
    always_comb begin
        logic [15:0] i;
        logic [7:0]  v;
        logic [1:0]  ch;
        logic [3:0]  k;
        i = dbg_idx;
        v = 8'h00;
        if (i >= 16'h8000 && i < 16'h8400)
            v = iram[i[9:0]];
        else if (i >= 16'h8400 && i < 16'h8480)
            v = fld_st(i[6:0]);
        else if (i >= 16'h8480 && i < 16'h84A0) begin
            case (i[4:0])
                5'd0:  v = R[0][15:8];  5'd1:  v = R[0][7:0];
                5'd2:  v = R[1][15:8];  5'd3:  v = R[1][7:0];
                5'd4:  v = R[2][15:8];  5'd5:  v = R[2][7:0];
                5'd6:  v = R[3][15:8];  5'd7:  v = R[3][7:0];
                5'd8:  v = R[4][15:8];  5'd9:  v = R[4][7:0];
                5'd10: v = R[5][15:8];  5'd11: v = R[5][7:0];
                5'd12: v = R[6][15:8];  5'd13: v = R[6][7:0];
                5'd14: v = R[7][15:8];  5'd15: v = R[7][7:0];
                5'd16: v = PC[15:8];    5'd17: v = PC[7:0];
                5'd18: v = SR[15:8];    5'd19: v = SR[7:0];
                5'd20: v = CP;          5'd21: v = DP;
                5'd22: v = EP;          5'd23: v = TP;
                5'd24: v = BR;
                5'd25: v = {7'd0, stopped};
                5'd26: v = {7'd0, inhibit};
                5'd27: v = {6'd0, eslot};
                5'd28: v = tmark[15:8]; 5'd29: v = tmark[7:0];
                default: v = 8'h00;
            endcase
        end
        else if (i >= 16'h84A0 && i < 16'h84A4) begin
            case (i[1:0])
                2'd0:    v = pend[31:24];
                2'd1:    v = pend[23:16];
                2'd2:    v = pend[15:8];
                default: v = pend[7:0];
            endcase
        end
        else if (i >= 16'h84A4 && i < 16'h84D4) begin
            ch = 2'(16'(i - 16'h84A4) >> 4);
            k  = 4'(i - 16'h84A4);
            case (k)
                4'd0:  v = ft_tcr[ch];
                4'd1:  v = ft_tcsr[ch];
                4'd2:  v = ft_frc[ch][15:8];   4'd3:  v = ft_frc[ch][7:0];
                4'd4:  v = ft_ocra[ch][15:8];  4'd5:  v = ft_ocra[ch][7:0];
                4'd6:  v = ft_ocrb[ch][15:8];  4'd7:  v = ft_ocrb[ch][7:0];
                4'd8:  v = ft_icr[ch][15:8];   4'd9:  v = ft_icr[ch][7:0];
                4'd10: v = ft_lat[ch];
                default: v = 8'h00;
            endcase
        end
        else if (i >= 16'h84D4 && i < 16'h84DC) begin
            case (3'(i - 16'h84D4))
                3'd0:    v = it_tcr;
                3'd1:    v = it_tcsr;
                3'd2:    v = it_tcora;
                3'd3:    v = it_tcorb;
                3'd4:    v = it_tcnt;
                3'd5:    v = it_lat;
                default: v = 8'h00;
            endcase
        end
        else if (i >= 16'h84DC && i < 16'h84F0) begin
            case (5'(i - 16'h84DC))
                5'd0:  v = xlat;
                5'd1:  v = rdr_rx;
                5'd2:  v = ssr_lat;
                5'd3:  v = {7'd0, adc_lat};
                5'd4:  v = rx_iv[15:8];   5'd5:  v = rx_iv[7:0];
                5'd6:  v = tx_iv[15:8];   5'd7:  v = tx_iv[7:0];
                5'd8:  v = adc_iv[15:8];  5'd9:  v = adc_iv[7:0];
                5'd10: v = dspc[15:8];    5'd11: v = dspc[7:0];
                5'd12: v = plat;
                5'd13: v = lena;
                5'd14: v = ltrg;
                5'd15: v = llvl;
                default: v = 8'h00;
            endcase
        end
        dbg_rdata = v;
    end
`else
    always_comb dbg_rdata = 8'h00;
`endif




    assign rx_enabled = m_scr[4];
    assign busy       = (state != ST_IDLE);

    // =======================================================================
    // The sequencer
    // =======================================================================
    /* verilator lint_off BLKSEQ */
    always_ff @(posedge clk) begin : seq
        logic [15:0] eaw;
        logic [7:0]  d, rv, nb, nl, nt;
        logic [23:0] sf;
        logic [15:0] va, vb, res, nsr, r7n, cv;
        logic [16:0] s17;
        logic        wrf, arith, bitv, crok, took, dv2;
        logic [31:0] prod;
        logic [15:0] mula, mulb;
        logic [16:0] dv_nr;
        logic [31:0] dv_nq;
        logic [2:0]  rn, dn;
        logic [3:0]  bn, tvn;
        logic [15:0] bmask;
        logic [4:0]  chosen;
        logic [15:0] frc_n;
        logic [7:0]  tcs;
        logic [15:0] cnv;
        logic        mA, mB;
        logic [2:0]  scb_n, adc_ch;
        logic [9:0]  adc_v;
        logic [1:0]  an;
        logic [3:0]  bcls;

        rx_take <= 1'b0;
        retire  <= 1'b0;
        fw_en   = 1'b0;
        fw_idx  = 7'h00;
        fw_data = 8'h00;
        rw_en   = 1'b0;
        rw_byte = 1'b0;
        rw_idx  = 3'd0;
        rw_data = 16'h0000;
        sr_en   = 1'b0;
        sr_nxt  = 16'h0000;
        pc_en   = 1'b0;
        pc_nxt  = 16'h0000;
        fl_en   = 1'b0;
        nf = SR[3]; zf = SR[2]; vf = SR[1]; cf = SR[0];

        // ---- the two interrupt-input strobes ------------------------------
        if (rst_n) begin
            if (irq0_wr) pend[1] <= irq0_st;
            if (ga_wr) begin
                nl = llvl;
                nl[ga_line] = ga_st;
                nt = ltrg;
                if (!llvl[ga_line] && ga_st && lena[ga_line])
                    nt = {5'd0, ga_line};
                llvl    <= nl;
                ltrg    <= nt;
                if (jv) pend[1] <= (nt != 8'h00); else pend[2] <= (nt != 8'h00);
            end
        end

        // ---- preload port -------------------------------------------------
`ifndef SYNTHESIS
        if (pre_we) begin
            logic [15:0] pi;
            logic [1:0]  pch;
            logic [3:0]  pk;
            pi = pre_idx;
            if (pi >= 16'h8000 && pi < 16'h8400) iram[pi[9:0]] <= pre_data;
            else if (pi >= 16'h8400 && pi < 16'h8480) begin
                fw_en = 1'b1; fw_idx = pi[6:0]; fw_data = pre_data;
            end
            else if (pi >= 16'h8480 && pi < 16'h84A0) begin
                case (pi[4:0])
                    5'd0:  R[0][15:8] <= pre_data;  5'd1:  R[0][7:0] <= pre_data;
                    5'd2:  R[1][15:8] <= pre_data;  5'd3:  R[1][7:0] <= pre_data;
                    5'd4:  R[2][15:8] <= pre_data;  5'd5:  R[2][7:0] <= pre_data;
                    5'd6:  R[3][15:8] <= pre_data;  5'd7:  R[3][7:0] <= pre_data;
                    5'd8:  R[4][15:8] <= pre_data;  5'd9:  R[4][7:0] <= pre_data;
                    5'd10: R[5][15:8] <= pre_data;  5'd11: R[5][7:0] <= pre_data;
                    5'd12: R[6][15:8] <= pre_data;  5'd13: R[6][7:0] <= pre_data;
                    5'd14: R[7][15:8] <= pre_data;  5'd15: R[7][7:0] <= pre_data;
                    5'd16: PC[15:8] <= pre_data;    5'd17: PC[7:0] <= pre_data;
                    5'd18: SR[15:8] <= pre_data;    5'd19: SR[7:0] <= pre_data;
                    5'd20: CP <= pre_data;          5'd21: DP <= pre_data;
                    5'd22: EP <= pre_data;          5'd23: TP <= pre_data;
                    5'd24: BR <= pre_data;
                    5'd25: stopped <= pre_data[0];
                    5'd26: inhibit <= pre_data[0];
                    5'd27: eslot   <= pre_data[1:0];
                    5'd28: tmark[15:8] <= pre_data;
                    5'd29: tmark[7:0]  <= pre_data;
                    default: ;
                endcase
            end
            else if (pi >= 16'h84A0 && pi < 16'h84A4) begin
                case (pi[1:0])
                    2'd0:    pend[31:24] <= pre_data;
                    2'd1:    pend[23:16] <= pre_data;
                    2'd2:    pend[15:8]  <= pre_data;
                    default: pend[7:0]   <= pre_data;
                endcase
            end
            else if (pi >= 16'h84A4 && pi < 16'h84D4) begin
                pch = 2'(16'(pi - 16'h84A4) >> 4);
                pk  = 4'(pi - 16'h84A4);
                case (pk)
                    4'd0:  ft_tcr[pch]        <= pre_data;
                    4'd1:  ft_tcsr[pch]       <= pre_data;
                    4'd2:  ft_frc[pch][15:8]  <= pre_data;
                    4'd3:  ft_frc[pch][7:0]   <= pre_data;
                    4'd4:  ft_ocra[pch][15:8] <= pre_data;
                    4'd5:  ft_ocra[pch][7:0]  <= pre_data;
                    4'd6:  ft_ocrb[pch][15:8] <= pre_data;
                    4'd7:  ft_ocrb[pch][7:0]  <= pre_data;
                    4'd8:  ft_icr[pch][15:8]  <= pre_data;
                    4'd9:  ft_icr[pch][7:0]   <= pre_data;
                    4'd10: ft_lat[pch]        <= pre_data;
                    default: ;
                endcase
            end
            else if (pi >= 16'h84D4 && pi < 16'h84DC) begin
                case (3'(pi - 16'h84D4))
                    3'd0:    it_tcr   <= pre_data;
                    3'd1:    it_tcsr  <= pre_data;
                    3'd2:    it_tcora <= pre_data;
                    3'd3:    it_tcorb <= pre_data;
                    3'd4:    it_tcnt  <= pre_data;
                    3'd5:    it_lat   <= pre_data;
                    default: ;
                endcase
            end
            else if (pi >= 16'h84DC && pi < 16'h84F0) begin
                case (5'(pi - 16'h84DC))
                    5'd0:  xlat          <= pre_data;
                    5'd1:  rdr_rx        <= pre_data;
                    5'd2:  ssr_lat       <= pre_data;
                    5'd3:  adc_lat       <= pre_data[0];
                    5'd4:  rx_iv[15:8]   <= pre_data;
                    5'd5:  rx_iv[7:0]    <= pre_data;
                    5'd6:  tx_iv[15:8]   <= pre_data;
                    5'd7:  tx_iv[7:0]    <= pre_data;
                    5'd8:  adc_iv[15:8]  <= pre_data;
                    5'd9:  adc_iv[7:0]   <= pre_data;
                    5'd10: dspc[15:8]    <= pre_data;
                    5'd11: dspc[7:0]     <= pre_data;
                    5'd12: plat          <= pre_data;
                    5'd13: lena          <= pre_data;
                    5'd14: ltrg          <= pre_data;
                    5'd15: llvl          <= pre_data;
                    default: ;
                endcase
            end
        end
`endif

        // ==================================================================
        if (!rst_n) begin
            state    <= ST_RST0;
            xb_req   <= 1'b0;
            xb_we    <= 1'b0;
            bus_iss  <= 1'b0;
            did_exec <= 1'b0;
        end else begin
        case (state)

        // ------------------------------------------------------------------
        // Reset (isa.md 3, devices.md 11).  Memories, the tick counter, the
        // pulse-width and watchdog registers and the unassigned field
        // indices all survive; so does the stopped state (reset.sleep.*).
        // ------------------------------------------------------------------
        ST_RST0: begin
            pc_nxt = 16'h0000; sr_nxt = 16'h0700; sr_en = 1'b1; pc_en = 1'b1;
            CP <= 8'h00; DP <= 8'h00; EP <= 8'h00; TP <= 8'h00; BR <= 8'h00;
            inhibit <= 1'b0; eslot <= EX_NONE;
            tmark <= 16'h0000; pend <= 32'h0;
            for (ii = 0; ii < 3; ii = ii + 1) begin
                ft_tcr[ii]  <= 8'h00;
                ft_tcsr[ii] <= 8'h00;
                ft_frc[ii]  <= 16'h0000;
                ft_ocra[ii] <= 16'hFFFF;
                ft_ocrb[ii] <= 16'hFFFF;
                ft_icr[ii]  <= 16'h0000;
                ft_lat[ii]  <= 8'h00;
            end
            it_tcr <= 8'h00; it_tcsr <= 8'h10; it_tcora <= 8'hFF;
            it_tcorb <= 8'hFF; it_tcnt <= 8'h00; it_lat <= 8'h00;
            xlat <= 8'h00; rdr_rx <= 8'h00; ssr_lat <= 8'h00; adc_lat <= 1'b0;
            rx_iv <= 16'd0; tx_iv <= 16'd0; adc_iv <= 16'd0;
            dspc <= 16'd0; plat <= 8'h00;
            lena <= mk2 ? 8'h00 : 8'hFF;
            ltrg <= 8'h00; llvl <= 8'h00;
            tmp16 <= 16'd0; dev_ph <= 1'b0; imm_ph <= 1'b0;
            state <= ST_RSTF;
        end

        ST_RSTF: begin
            if (tmp16 < 16'd8) begin
                rw_en = 1'b1; rw_idx = tmp16[2:0]; rw_data = 16'h0000;
            end
            if (rst_q[0]) begin
                fw_en = 1'b1; fw_idx = tmp16[6:0]; fw_data = rst_q[8:1];
            end
            if (tmp16 == 16'd127) bus_req(24'h000000, 1'b0, 16'h0000, 3'd4,
                                          ST_RSTV);
            else                  tmp16 <= tmp16 + 16'd1;
        end

        ST_RSTV: begin
            CP    <= acc_rd[23:16];
            PC    <= acc_rd[15:0];
            state <= ST_IDLE;
        end

        // ------------------------------------------------------------------
        // The one bus engine.  One instance of the address decode, of the
        // internal read multiplexer and of the internal side effects; every
        // access in the module runs through here.  A byte still retires per
        // cycle inside it -- the edge that captures byte k issues byte k+1 --
        // so sharing costs one issue cycle per access, not one per byte.
        // ------------------------------------------------------------------
        ST_BUS: begin
            if (!bus_iss) begin
                bus_iss <= 1'b1;
                bcls     = aclass(ma_addr);
                ma_cls  <= bcls;
                if (bus_ext(bcls, ma_we)) begin
                    xb_addr  <= bus_emit(bcls, ma_addr);
                    xb_we    <= ma_we;
                    xb_wdata <= ma_wd[15:8];
                    xb_req   <= 1'b1;
                end
            end else if (xb_req ? xb_ack : 1'b1) begin
                d = dbus;
                bus_effects();
                acc_rd <= {acc_rd[15:0], d};
                if (ma_n == 3'd1) begin
                    xb_req <= 1'b0;
                    state  <= acc_ret;
                end else begin
                    // the next byte goes round through the issue phase, so
                    // the address decode exists once in the whole module
                    ma_addr <= {ma_addr[23:16], ma_addr[15:0] + 16'd1};
                    ma_n    <= ma_n - 3'd1;
                    ma_wd   <= {ma_wd[7:0], 8'h00};
                    xb_req  <= 1'b0;
                    bus_iss <= 1'b0;
                end
            end
        end

        // ------------------------------------------------------------------
        // The quantum begins here: the boundary poll of isa.md 6.3, folded
        // into the cycle that accepts `step`.
        // ------------------------------------------------------------------
        ST_IDLE: if (step) begin
            i_exec <= 1'b0;
            took   = 1'b0;
            tvn    = 4'd0;
            chosen = 5'd0;
            if (inhibit) begin
                inhibit <= 1'b0;                        // isa.md 6.7
            end else begin
                for (ii = 15; ii >= 0; ii = ii - 1)
                    if (tmark[ii]) begin took = 1'b1; tvn = 4'(ii); end
                if (took) begin
                    tmark[tvn] <= 1'b0;
                    entvec     <= 6'd16 + {2'b00, tvn};
                    entisirq   <= 1'b0;
                    entslot    <= 1'b0;
                end
                else if (eslot != EX_NONE) begin
                    took     = 1'b1;
                    entvec   <= (eslot == EX_ADDR) ? 6'd8 :
                                (eslot == EX_INV)  ? 6'd2 : 6'd9;
                    entisirq <= 1'b0;
                    entslot  <= 1'b1;
                end
                else if (pend[0]) begin
                    took     = 1'b1;
                    entvec   <= 6'd11;
                    entisirq <= 1'b1;
                    entlvl   <= 3'd7;
                    entslot  <= 1'b0;
                end
                else begin
                    for (ii = 20; ii >= 1; ii = ii - 1)
                        if (pend[ii] && src_ok(5'(ii)) &&
                            (SR[10:8] < src_level(5'(ii)))) begin
                            took   = 1'b1;
                            chosen = 5'(ii);
                        end
                    if (took) begin
                        entvec   <= src_vec(chosen);
                        entisirq <= 1'b1;
                        entlvl   <= src_level(chosen);
                        entslot  <= 1'b0;
                    end
                end
            end
            if (took) begin
                // isa.md 6.4: push PC, push CP, push SR; every push is
                // implicit and so goes to page 0 whatever TP holds (Q01)
                sv_sr <= SR;
                sv_cp <= CP;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                ent_i <= 2'd0;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_ENT_P);
            end else if (stopped) begin
                state <= ST_DEVT;
            end else begin
                i_exec <= 1'b1;
                extpfx <= 1'b0;
                imm_ph <= 1'b0;
                ifetch(3'd1, ST_FB0);
            end
        end

        // ---- the exception entry's three pushes ---------------------------
        ST_ENT_P: begin
            if (ent_i == 2'd2) begin
                nsr = sv_sr;
                nsr[15] = 1'b0;                     // trace off
                if (entisirq) nsr[10:8] = entlvl;   // Q19
                sr_nxt = nsr & SRMASK; sr_en = 1'b1;
                bus_req({16'h0000, entvec, 2'b00}, 1'b0, 16'h0000, 3'd4,
                        ST_ENT_V);
            end else begin
                ent_i <= ent_i + 2'd1;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1,
                        (ent_i == 2'd0) ? {8'h00, sv_cp} : sv_sr, 3'd2,
                        ST_ENT_P);
            end
        end

        // ---- the vector, then the handler's first instruction --------------
        ST_ENT_V: begin
            CP      <= acc_rd[23:16];
            PC      <= acc_rd[15:0] + 16'd1;
            stopped <= 1'b0;
            if (entslot) eslot <= EX_NONE;          // Q20
            i_exec  <= 1'b1;
            extpfx  <= 1'b0;
            imm_ph  <= 1'b0;
            bus_req({acc_rd[23:16], acc_rd[15:0]}, 1'b0, 16'h0000, 3'd1,
                    ST_FB0);
        end

        // ------------------------------------------------------------------
        // Decode: the first byte (isa.md 4)
        // ------------------------------------------------------------------
        ST_FB0: begin
            d     = acc_rd[7:0];
            b0    <= d;
            gsz   <= d[3];
            eac   <= dec_q[3:0];
            sfk   <= dec_q[13:9];
            state <= ST_DEVT;                            // 1-byte formats
            case (dec_q[8:6])
                3'd0: ifetch(3'd1, ST_FOP);              // general format
                3'd1: ifetch({1'b0, dec_q[5:4]}, ST_FEA);
                3'd2: ifetch({1'b0, dec_q[5:4]}, ST_SFX);
                3'd4: stopped <= 1'b1;                   // SLEEP
                3'd5: begin                              // RTE
                    if (R[7][0]) eslot <= EX_ADDR;
                    rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                    bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2,
                            ST_RTE1);
                end
                3'd6: begin                              // RTS
                    if (R[7][0]) eslot <= EX_ADDR;
                    rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                    tmp16 <= 16'd1;
                    bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2,
                            ST_POP);
                end
                default: ;                               // nothing happens
            endcase
        end

        // ---- the effective-address extension ------------------------------
        ST_FEA: begin
            eaext <= acc_rd[15:0];
            ifetch(3'd1, ST_FOP);
        end

        // ---- the operation byte (isa.md 4.2, 8.2) and its immediate (Q08) --
        ST_FOP: begin
            if (imm_ph) begin
                imm    <= acc_rd[15:0];
                imm_ph <= 1'b0;
                ea_setup(rd_r);
            end else begin
                d = acc_rd[7:0];
                if (d == 8'h00 && !extpfx) begin
                    extpfx <= 1'b1;                  // the extended prefix
                    ifetch(3'd1, ST_FOP);
                end else begin
                    opb  <= d;
                    opk  <= dec_q[21:17];
                    rd_r <= dec_q[16];
                    if (dec_q[15:14] != 2'd0) begin
                        imm_ph <= 1'b1;
                        ifetch({1'b0, dec_q[15:14]}, ST_FOP);
                    end else begin
                        ea_setup(dec_q[16]);
                    end
                end
            end
        end

        // ------------------------------------------------------------------
        // The general format's operation
        // ------------------------------------------------------------------
        ST_GEXE: begin
            rn  = b0[2:0];
            dn  = opb[2:0];
            // one shifter for all six bit operations: the immediate forms
            // take the number from the operation byte, the register forms
            // from the low four bits of Rn (isa.md 5.5)
            bn    = opb[7] ? opb[3:0] : R[dn][3:0];
            bmask = 16'h0001 << bn;
            vb  = opd ? (gsz ? acc_rd[15:0] : {8'h00, acc_rd[7:0]}) : opv;
            if (!gsz) vb = {8'h00, vb[7:0]};
            va  = gsz ? R[dn] : {8'h00, R[dn][7:0]};
            res = 16'h0000;
            wrf = 1'b0;
            state <= ST_DEVT;
            case (opk)
            // ---- CMP:G / MOV:G with an immediate second operand ----------
            OP_CMPG: begin
                cv = (opb == 8'h04) ? (gsz ? {{8{imm[7]}}, imm[7:0]} : {8'h00, imm[7:0]})
                                    : (gsz ? imm : {8'h00, imm[7:0]});
                s17 = gsz ? ({1'b0, vb} - {1'b0, cv})
                          : ({9'd0, vb[7:0]} - {9'd0, cv[7:0]});
                res = s17[15:0];
                if (gsz) begin
                    cf = s17[16];
                    vf = (vb[15] != cv[15]) && (res[15] != vb[15]);
                    nf = res[15]; zf = (res == 16'h0);
                end else begin
                    cf = s17[8];
                    vf = (vb[7] != cv[7]) && (res[7] != vb[7]);
                    nf = res[7]; zf = (res[7:0] == 8'h0);
                end
                fl_en = 1'b1;
            end
            OP_MOVGI: begin
                cv = (opb == 8'h06) ? (gsz ? {{8{imm[7]}}, imm[7:0]} : {8'h00, imm[7:0]})
                                    : (gsz ? imm : {8'h00, imm[7:0]});
                res = cv; wrf = 1'b1;
                nf = gsz ? res[15] : res[7];
                zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
            end
            // ---- ADD:Q ---------------------------------------------------
            OP_ADDQ: begin
                case (opb[2:0])
                    3'd0:    cv = 16'h0001;
                    3'd1:    cv = 16'h0002;
                    3'd4:    cv = 16'hFFFF;
                    3'd5:    cv = 16'hFFFE;
                    default: cv = 16'h0000;   // Q12: malformed adds zero
                endcase
                if (!gsz) cv = {8'h00, cv[7:0]};
                s17 = gsz ? ({1'b0, vb} + {1'b0, cv})
                          : ({9'd0, vb[7:0]} + {9'd0, cv[7:0]});
                res = s17[15:0]; wrf = 1'b1;
                if (gsz) begin
                    cf = s17[16];
                    vf = (vb[15] == cv[15]) && (res[15] != vb[15]);
                    nf = res[15]; zf = (res == 16'h0);
                end else begin
                    cf = s17[8];
                    vf = (vb[7] == cv[7]) && (res[7] != vb[7]);
                    nf = res[7]; zf = (res[7:0] == 8'h0);
                end
                fl_en = 1'b1;
            end
            // ---- unary group ---------------------------------------------
            OP_SWAP: begin                                   // SWAP
                if (eac == EA_REG && !gsz) begin
                    res = {R[rn][7:0], R[rn][15:8]};
                    rw_en = 1'b1; rw_idx = rn; rw_data = res;
                    nf = res[15]; zf = (res == 16'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                end
            end
            OP_EXTS: begin                                   // EXTS -- Q09
                if (eac == EA_REG && !gsz) begin
                    res = {{8{R[rn][7]}}, R[rn][7:0]};
                    SR  <= {SR[15:4], R[rn][15], (R[rn] == 16'h0), 1'b0, SR[0]} & SRMASK;
                    rw_en = 1'b1; rw_idx = rn; rw_data = res;
                end
            end
            OP_EXTU: begin                                   // EXTU
                if (eac == EA_REG && !gsz) begin
                    res = {8'h00, R[rn][7:0]};
                    SR  <= {SR[15:4], 1'b0, (res == 16'h0), 1'b0, 1'b0} & SRMASK;
                    rw_en = 1'b1; rw_idx = rn; rw_data = res;
                end
            end
            OP_CLR: begin                                   // CLR
                res = 16'h0000; wrf = 1'b1;
                nf = 1'b0; zf = 1'b1;
                vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
            end
            OP_NEG: begin                                   // NEG
                s17 = gsz ? (17'd0 - {1'b0, vb}) : (17'd0 - {9'd0, vb[7:0]});
                res = s17[15:0]; wrf = 1'b1;
                if (gsz) begin
                    cf = s17[16];
                    vf = (1'b0 != vb[15]) && (res[15] != 1'b0);
                    nf = res[15]; zf = (res == 16'h0);
                end else begin
                    cf = s17[8];
                    vf = (1'b0 != vb[7]) && (res[7] != 1'b0);
                    nf = res[7]; zf = (res[7:0] == 8'h0);
                end
                fl_en = 1'b1;
            end
            OP_NOT: begin                                   // NOT
                res = ~vb; wrf = 1'b1;
                if (!gsz) res = {8'h00, res[7:0]};
                nf = gsz ? res[15] : res[7];
                zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
            end
            OP_TST: begin                                   // TST
                nf = gsz ? vb[15] : vb[7];
                zf = gsz ? (vb == 16'h0) : (vb[7:0] == 8'h0);
                vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
            end
            // ---- shift / rotate ------------------------------------------
            OP_SHIFT: begin
                wrf = 1'b1;
                case (opb)
                    8'h18, 8'h1A: begin                    // SHAL / SHLL
                        res = gsz ? {vb[14:0], 1'b0} : {8'h00, vb[6:0], 1'b0};
                        cf  = gsz ? vb[15] : vb[7];
                    end
                    8'h19: begin                           // SHAR
                        res = gsz ? {vb[15], vb[15:1]} : {8'h00, vb[7], vb[7:1]};
                        cf  = vb[0];
                    end
                    8'h1B: begin                           // SHLR
                        res = gsz ? {1'b0, vb[15:1]} : {8'h00, 1'b0, vb[7:1]};
                        cf  = vb[0];
                    end
                    8'h1C: begin                           // ROTL
                        res = gsz ? {vb[14:0], vb[15]} : {8'h00, vb[6:0], vb[7]};
                        cf  = gsz ? vb[15] : vb[7];
                    end
                    8'h1D: begin                           // ROTR
                        res = gsz ? {vb[0], vb[15:1]} : {8'h00, vb[0], vb[7:1]};
                        cf  = vb[0];
                    end
                    default: begin                         // ROTXL
                        res = gsz ? {vb[14:0], SR[0]} : {8'h00, vb[6:0], SR[0]};
                        cf  = gsz ? vb[15] : vb[7];
                    end
                endcase
                nf = gsz ? res[15] : res[7];
                zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                vf = 1'b0; cf = cf; fl_en = 1'b1;
            end
            // ---- ADD / SUB / ADDX / SUBX / CMP ---------------------------
            OP_ARITH: begin
                arith = (opb[7:3] == 5'b00100) || (opb[7:3] == 5'b10100);
                cv    = ((opb[7:3] == 5'b10100) || (opb[7:3] == 5'b10110)) ?
                        {15'd0, SR[0]} : 16'd0;
                if (arith)
                    s17 = gsz ? ({1'b0, va} + {1'b0, vb} + {16'd0, cv[0]})
                              : ({9'd0, va[7:0]} + {9'd0, vb[7:0]} + {16'd0, cv[0]});
                else
                    s17 = gsz ? ({1'b0, va} - {1'b0, vb} - {16'd0, cv[0]})
                              : ({9'd0, va[7:0]} - {9'd0, vb[7:0]} - {16'd0, cv[0]});
                res = s17[15:0];
                if (gsz) begin
                    cf = s17[16];
                    vf = arith ? ((va[15] == vb[15]) && (res[15] != va[15]))
                               : ((va[15] != vb[15]) && (res[15] != va[15]));
                    nf = res[15]; zf = (res == 16'h0);
                end else begin
                    cf = s17[8];
                    vf = arith ? ((va[7] == vb[7]) && (res[7] != va[7]))
                               : ((va[7] != vb[7]) && (res[7] != va[7]));
                    nf = res[7]; zf = (res[7:0] == 8'h0);
                end
                if (opb[7:3] == 5'b10100) zf = zf & SR[2];   // Q07
                fl_en = 1'b1;
                if (opb[7:3] != 5'b01110) begin              // CMP writes nothing
                    rw_en = 1'b1; rw_byte = ~gsz; rw_idx = dn; rw_data = res;
                end
            end
            // ---- ADDS / SUBS ---------------------------------------------
            OP_ADDS: begin
                cv = gsz ? vb : {{8{vb[7]}}, vb[7:0]};
                rw_en   = 1'b1;
                rw_idx  = dn;
                rw_data = (opb[7:3] == 5'b00101) ? (R[dn] + cv) : (R[dn] - cv);
            end
            // ---- OR / AND / XOR ------------------------------------------
            OP_LOGIC: begin
                case (opb[7:3])
                    5'b01000: res = va | vb;
                    5'b01010: res = va & vb;
                    default:  res = va ^ vb;
                endcase
                if (!gsz) res = {8'h00, res[7:0]};
                nf = gsz ? res[15] : res[7];
                zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                rw_en = 1'b1; rw_byte = ~gsz; rw_idx = dn; rw_data = res;
            end
            // ---- ORC / ANDC / BSET / BCLR with a register-supplied bit ----
            OP_ORCBIT: begin
                if (eac == EA_IMM) begin
                    // control-register OR / AND
                    crok = 1'b1;
                    cv   = 16'h0000;
                    if (gsz) begin
                        case (dn)
                            3'd0: cv = SR & SRMASK;
                            3'd3: cv = {BR, BR};
                            3'd4: cv = {EP, EP};
                            3'd5: cv = {DP, DP};
                            default: crok = 1'b0;
                        endcase
                    end else begin
                        case (dn)
                            3'd1: cv = {8'h00, SR[7:0]};
                            3'd3: cv = {8'h00, BR};
                            3'd4: cv = {8'h00, EP};
                            3'd5: cv = {8'h00, DP};
                            3'd7: cv = {8'h00, TP};
                            default: crok = 1'b0;
                        endcase
                    end
                    if (!opb[4]) res = cv | vb;   // 0x48-0x4F OR, 0x58-0x5F AND
                    else         res = cv & vb;
                    if (!gsz) res = {8'h00, res[7:0]};
                    if (crok) begin
                        if (gsz) begin
                            case (dn)
                                3'd0: begin sr_nxt = res & SRMASK; sr_en = 1'b1; end
                                3'd3: BR <= res[7:0];
                                3'd4: EP <= res[7:0];
                                default: DP <= res[7:0];
                            endcase
                        end else begin
                            case (dn)
                                3'd1: begin sr_nxt = {SR[15:8], res[7:0]} & SRMASK;
                                          sr_en = 1'b1; end
                                3'd3: BR <= res[7:0];
                                3'd4: EP <= res[7:0];
                                3'd5: DP <= res[7:0];
                                default: TP <= res[7:0];
                            endcase
                        end
                    end
                    if (dn >= 3'd2) begin
                        nf = gsz ? res[15] : res[7];
                        zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                        vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                    end
                    inhibit <= 1'b1;
                end else begin
                    // BSET / BCLR, bit number from the low four bits of Rn
                    bitv = vb[bn];
                    res  = opb[4] ? (vb & ~bmask) : (vb | bmask);
                    wrf  = 1'b1;
                    SR   <= {SR[15:3], ~bitv, SR[1:0]} & SRMASK;
                end
            end
            // ---- CMP -----------------------------------------------------
            // (handled above with ADD/SUB)
            // ---- BTST with a register-supplied bit -----------------------
            OP_BTSTR: begin
                bitv = vb[bn];
                SR   <= {SR[15:3], ~bitv, SR[1:0]} & SRMASK;
            end
            // ---- MOV:G <EA>,Rd -------------------------------------------
            OP_MOVGL: begin
                if (!extpfx) begin
                    res = vb;
                    nf = gsz ? res[15] : res[7];
                    zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                    rw_en = 1'b1; rw_byte = ~gsz; rw_idx = dn; rw_data = res;
                end
            end
            // ---- LDC -----------------------------------------------------
            OP_LDC: begin
                if (gsz) begin
                    case (dn)
                        3'd0: begin sr_nxt = vb & SRMASK; sr_en = 1'b1; end
                        3'd3: BR <= vb[7:0];
                        3'd4: EP <= vb[7:0];
                        3'd5: DP <= vb[7:0];
                        default: ;
                    endcase
                end else begin
                    case (dn)
                        3'd1: begin sr_nxt = {SR[15:8], vb[7:0]} & SRMASK;
                                      sr_en = 1'b1; end
                        3'd3: BR <= vb[7:0];
                        3'd4: EP <= vb[7:0];
                        3'd5: DP <= vb[7:0];
                        3'd7: TP <= vb[7:0];
                        default: ;
                    endcase
                end
                inhibit <= 1'b1;
            end
            // ---- MOV:G Rs,<EA> / XCH -------------------------------------
            OP_STORE: begin
                if (eac == EA_IMM) begin
                    eslot <= EX_INV;
                    res = gsz ? R[dn] : {8'h00, R[dn][7:0]};
                    nf = gsz ? res[15] : res[7]; zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                end else if (eac == EA_REG) begin
                    if (!extpfx) begin
                        rw_en   = 1'b1; rw_idx  = rn; rw_data = R[dn];
                        rw2_idx <= dn;  rw2_data <= R[rn];
                        state   <= ST_RW2;
                    end
                end else if (!extpfx) begin
                    res = gsz ? R[dn] : {8'h00, R[dn][7:0]};
                    wrf = 1'b1;
                    nf = gsz ? res[15] : res[7];
                    zf = gsz ? (res == 16'h0) : (res[7:0] == 8'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                end
            end
            // ---- STC -----------------------------------------------------
            OP_STC: begin
                if (eac == EA_IMM) begin
                    eslot <= EX_INV;
                end else begin
                    crok = 1'b1;
                    cv   = 16'h0000;
                    if (gsz) begin
                        case (dn)
                            3'd0: cv = SR & SRMASK;
                            3'd3: cv = {BR, BR};
                            3'd4: cv = {EP, EP};
                            3'd5: cv = {DP, DP};
                            default: crok = 1'b0;
                        endcase
                    end else begin
                        case (dn)
                            3'd1: cv = {8'h00, SR[7:0]};
                            3'd3: cv = {8'h00, BR};
                            3'd4: cv = {8'h00, EP};
                            3'd5: cv = {8'h00, DP};
                            3'd7: cv = {8'h00, TP};
                            default: crok = 1'b0;
                        endcase
                    end
                    if (crok) begin
                        res = cv;
                        wrf = 1'b1;
                    end
                end
            end
            // ---- MULXU ---------------------------------------------------
            OP_MULXU: begin
                // one 16 x 16 -> 32 product serves both sizes, so the whole
                // module holds a single DSP-shaped multiplier
                mula = gsz ? R[{dn[2:1], 1'b0}] : {8'h00, R[dn][7:0]};
                mulb = gsz ? vb                 : {8'h00, vb[7:0]};
                prod = mula * mulb;
                if (!gsz) begin
                    rw_en = 1'b1; rw_idx = dn; rw_data = prod[15:0];
                    nf = prod[15]; zf = (prod[15:0] == 16'h0);
                    vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
                end else begin
                    rw_en   = 1'b1;
                    rw_idx  = {dn[2:1], 1'b0}; rw_data = prod[31:16];
                    rw2_idx <= {dn[2:1], 1'b1}; rw2_data <= prod[15:0];
                    state   <= ST_RW2;
                    nf = prod[31]; zf = (prod == 32'h0);
                    vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
                end
            end
            // ---- DIVXU ---------------------------------------------------
            OP_DIVXU: begin
                // A zero divisor is settled here (Q13: no exception, both
                // destination registers untouched); anything else hands the
                // work to the restoring divider of ST_DIV.
                if ((gsz ? vb : {8'h00, vb[7:0]}) == 16'h0000) begin
                    nf = 1'b0; zf = 1'b1;
                    vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
                end else begin
                    dv_q  <= gsz ? {R[{dn[2:1], 1'b0}], R[{dn[2:1], 1'b1}]}
                                 : {16'h0000, R[dn]};
                    dv_r  <= 16'h0000;
                    dv_d  <= gsz ? vb : {8'h00, vb[7:0]};
                    dv_n  <= 6'd32;
                    state <= ST_DIV;
                end
            end
            // ---- immediate-bit group -------------------------------------
            OP_BITIMM: begin
                bitv = vb[bn];
                case (opb[7:4])
                    4'hC: begin res = vb |  bmask; wrf = 1'b1; end
                    4'hD: begin res = vb & ~bmask; wrf = 1'b1; end
                    4'hE: begin res = vb ^  bmask; wrf = 1'b1; end
                    default: ;
                endcase
                zf = ~bitv; fl_en = 1'b1;
            end
            default: ;   // OP_NOP: 0x00-0x03, 0x17, 0x1F, 0x68-0x6F
            endcase
            // ---- write the result back ------------------------------------
            if (wrf) begin
                if (eac == EA_REG) begin
                    rw_en = 1'b1; rw_byte = ~gsz; rw_idx = rn; rw_data = res;
                end else if (eac != EA_IMM) begin
                    bus_req(gaddr, 1'b1, gsz ? res : {res[7:0], 8'h00},
                            gsz ? 3'd2 : 3'd1, ST_DEVT);
                end
            end
        end

        // a second register result -- XCH, and the word forms of MULXU and
        // DIVXU -- goes through the same funnel on the following cycle
        ST_RW2: begin
            rw_en   = 1'b1;
            rw_idx  = rw2_idx;
            rw_data = rw2_data;
            state   <= ST_DEVT;
        end

        // ==================================================================
        // Short formats
        // ==================================================================
        ST_SFX: begin
            sf = acc_rd;
            state <= ST_DEVT;
            case (sfk)
            // ---- SCB -----------------------------------------------------
            SF_SCB: begin
                scb_n = sf[10:8];
                // isa.md 4.3 names 06 SCB/NE and 07 SCB/EQ; 5.8's table has
                // the two the other way round.  flow.scb.* decides: 06 ends
                // on Z clear, 07 ends on Z set.  0x01 never ends.
                took  = b0[2] ? (b0[0] ? SR[2] : ~SR[2]) : 1'b0;
                if (!took) begin
                    cv = R[scb_n] - 16'd1;
                    rw_en = 1'b1; rw_idx = scb_n; rw_data = cv;
                    if (cv != 16'hFFFF) begin
                        pc_nxt = PC + {{8{sf[7]}}, sf[7:0]}; pc_en = 1'b1;
                    end
                end
            end
            // ---- LDM -----------------------------------------------------
            SF_LDM: begin
                rlist  <= sf[7:0];
                ridx   <= 4'd0;
                ldm_go <= 1'b0;
                state  <= ST_LDM;
            end
            // ---- PJSR @aa:24 ---------------------------------------------
            SF_PJSR24: begin
                sv_cp  <= sf[23:16];       // the new code page
                sv_pc  <= sf[15:0];
                sv_val <= PC;                // the return address
                tmp16  <= 16'd2;             // push PC then CP
                ent_i  <= 2'd1;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_PSH);
            end
            // ---- TRAPA ---------------------------------------------------
            SF_TRAPA: if (sf[7:4] == 4'h1) tmark[sf[3:0]] <= 1'b1;
            // ---- BSR d:8 / d:16 ------------------------------------------
            SF_BSR8, SF_BSR16: begin
                sv_pc  <= (sfk == SF_BSR8) ? (PC + {{8{sf[7]}}, sf[7:0]})
                                           : (PC + sf[15:0]);
                sv_val <= PC;
                tmp16  <= 16'd1;
                ent_i  <= 2'd0;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_PSH);
            end
            // ---- JMP @aa:16 ----------------------------------------------
            SF_JMP16: begin pc_nxt = sf[15:0]; pc_en = 1'b1; end
            // ---- the register-indirect transfer group --------------------
            SF_G11: begin
                casez (sf[7:0])
                8'h19: begin                              // PRTS
                    if (R[7][0]) eslot <= EX_ADDR;
                    bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2, ST_POP);
                    rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                    tmp16    <= 16'd2;                    // pop CP then PC
                end
                8'b1101_0???: begin                       // JMP @Rn
                    pc_nxt = R[sf[2:0]]; pc_en = 1'b1;
                end
                8'b1101_1???: begin                       // JSR @Rn
                    sv_pc  <= R[sf[2:0]];
                    tmp16  <= 16'd1;
                    ent_i  <= 2'd0;
                    r7n = R[7] - 16'd2;
                    rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                    if (r7n[0]) eslot <= EX_ADDR;
                    bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_PSH);
                end
                8'b1100_1???: begin                       // PJSR @Rn -- Q16
                    sv_cp  <= R[{sf[2:1], 1'b0}][7:0];
                    sv_pc  <= R[{sf[2:1], 1'b1}];
                    tmp16  <= 16'd2;
                    ent_i  <= 2'd1;
                    r7n = R[7] - 16'd2;
                    rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                    if (r7n[0]) eslot <= EX_ADDR;
                    bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_PSH);
                end
                default: ;                                // not performed
                endcase
            end
            // ---- STM -----------------------------------------------------
            SF_STM: begin
                rlist <= sf[7:0];
                ridx  <= 4'd7;
                state <= ST_STM;
            end
            // ---- PJMP @aa:24 ---------------------------------------------
            SF_PJMP24: begin
                CP <= sf[23:16];
                pc_nxt = sf[15:0]; pc_en = 1'b1;
            end
            // ---- RTD #xx:8 / #xx:16 --------------------------------------
            SF_RTD: begin
                if (R[7][0]) eslot <= EX_ADDR;
                bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2, ST_POP);
                rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                tmp16    <= b0[3] ? 16'd1 : 16'd3;   // 3 = pop PC + adjust
                sv_val   <= {{8{sf[7]}}, sf[7:0]};
            end
            // ---- JSR @aa:16 ----------------------------------------------
            SF_JSR16: begin
                sv_pc  <= sf[15:0];
                tmp16  <= 16'd1;
                ent_i  <= 2'd0;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, PC, 3'd2, ST_PSH);
            end
            // ---- Bcc -----------------------------------------------------
            SF_BCC8: if (cond_t(b0[3:0])) begin
                pc_nxt = PC + {{8{sf[7]}}, sf[7:0]}; pc_en = 1'b1;
            end
            SF_BCC16: if (cond_t(b0[3:0])) begin
                pc_nxt = PC + sf[15:0]; pc_en = 1'b1;
            end
            // ---- CMP:E / CMP:I -------------------------------------------
            SF_CMPE: begin
                s17 = {9'd0, R[b0[2:0]][7:0]} - {9'd0, sf[7:0]};
                nf = s17[7]; zf = (s17[7:0] == 8'h0);
                vf = ((R[b0[2:0]][7] != sf[7]) && (s17[7] != R[b0[2:0]][7])); cf = s17[8]; fl_en = 1'b1;
            end
            SF_CMPI: begin
                s17 = {1'b0, R[b0[2:0]]} - {1'b0, sf[15:0]};
                nf = s17[15]; zf = (s17[15:0] == 16'h0);
                vf = ((R[b0[2:0]][15] != sf[15]) && (s17[15] != R[b0[2:0]][15])); cf = s17[16]; fl_en = 1'b1;
            end
            // ---- MOV:E / MOV:I -------------------------------------------
            SF_MOVE: begin
                rw_en = 1'b1; rw_byte = 1'b1; rw_idx = b0[2:0];
                rw_data = {8'h00, sf[7:0]};
                nf = sf[7]; zf = (sf[7:0] == 8'h0);
                vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
            end
            SF_MOVI: begin
                rw_en = 1'b1; rw_idx = b0[2:0]; rw_data = sf[15:0];
                nf = sf[15]; zf = (sf[15:0] == 16'h0);
                vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
            end
            // ---- MOV:L / MOV:S -------------------------------------------
            SF_MOVLS: begin
                eaw    = {BR, sf[7:0]};
                if (b0[3] && eaw[0]) eslot <= EX_ADDR;
                bus_req({8'h00, b0[3] ? {eaw[15:1], 1'b0} : eaw}, b0[4],
                          b0[3] ? R[b0[2:0]] : {R[b0[2:0]][7:0], 8'h00},
                          b0[3] ? 3'd2 : 3'd1, ST_MOVL);
            end
            // ---- MOV:F ---------------------------------------------------
            SF_MOVF: begin                               // 0x80-0x9F
                eaw      = R[6] + {{8{sf[7]}}, sf[7:0]};
                // load: s=0 byte, s=1 word.  store: s=0 word, s=1 byte.
                if (b0[4] == 1'b0) begin
                    if (b0[3] && eaw[0]) eslot <= EX_ADDR;
                    bus_req({TP, b0[3] ? {eaw[15:1], 1'b0} : eaw}, 1'b0,
                            16'h0000, b0[3] ? 3'd2 : 3'd1, ST_MOVF);
                end else begin
                    if (!b0[3] && eaw[0]) eslot <= EX_ADDR;
                    bus_req({TP, !b0[3] ? {eaw[15:1], 1'b0} : eaw}, 1'b1,
                            b0[3] ? {R[b0[2:0]][7:0], 8'h00} : R[b0[2:0]],
                            b0[3] ? 3'd1 : 3'd2, ST_MOVF);
                end
            end
            default: ;                                   // nothing happens
            endcase
        end

        // ---- MOV:L / MOV:S completion -------------------------------------
        ST_MOVL: begin
            cv = gsz ? acc_rd[15:0] : {8'h00, acc_rd[7:0]};
            if (!b0[4]) begin                            // load
                rw_en   = 1'b1;
                rw_byte = ~gsz;
                rw_idx  = b0[2:0];
                rw_data = cv;
            end else begin
                cv = gsz ? R[b0[2:0]] : {8'h00, R[b0[2:0]][7:0]};
            end
            nf = gsz ? cv[15] : cv[7]; zf = gsz ? (cv == 16'h0) : (cv[7:0] == 8'h0);
            vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
            state <= ST_DEVT;
        end

        // ---- MOV:F completion (Q11) ---------------------------------------
        ST_MOVF: begin
            cv = b0[3] ? acc_rd[15:0] : {8'h00, acc_rd[7:0]};
            if (!b0[4]) begin
                if (!b0[3]) begin
                    // a byte was read and the whole register replaced; the
                    // flags are word-wide
                    rw_en = 1'b1; rw_idx = b0[2:0]; rw_data = cv;
                    nf = cv[15]; zf = (cv == 16'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                end else begin
                    // a word was read and merged into a byte destination
                    rw_en = 1'b1; rw_idx = b0[2:0];
                    rw_data = (R[b0[2:0]] & 16'hFF00) | cv;
                    nf = cv[7]; zf = (cv[7:0] == 8'h0);
                    vf = 1'b0; cf = SR[0]; fl_en = 1'b1;
                end
            end else begin
                cv = R[b0[2:0]];
                nf    = b0[3] ? cv[7] : cv[15];
                zf    = b0[3] ? (cv[7:0] == 8'h0) : (cv == 16'h0);
                vf    = 1'b0;
                fl_en = 1'b1;
            end
            state <= ST_DEVT;
        end

        // ---- LDM (Q04) -----------------------------------------------------
        // One register per visit, so the pop's own R7 step and the popped
        // value never contend for the funnel.  The word popped for R7 is
        // discarded (Q04).
        ST_LDM: begin
            if (ldm_go) begin
                ldm_go <= 1'b0;
                if (ldm_r != 3'd7) begin
                    rw_en = 1'b1; rw_idx = ldm_r; rw_data = acc_rd[15:0];
                end
                state <= ST_LDM;
            end else if (ridx == 4'd8) begin
                state <= ST_DEVT;
            end else if (!rlist[ridx[2:0]]) begin
                ridx  <= ridx + 4'd1;
                state <= ST_LDM;
            end else begin
                if (R[7][0]) eslot <= EX_ADDR;
                rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                ridx   <= ridx + 4'd1;
                ldm_r  <= ridx[2:0];
                ldm_go <= 1'b1;
                bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2,
                        ST_LDM);
            end
        end

        // ---- STM (Q05) -----------------------------------------------------
        ST_STM: begin
            if (ridx == 4'd15) begin
                state <= ST_DEVT;
            end else if (!rlist[ridx[2:0]]) begin
                ridx  <= ridx - 4'd1;
                state <= ST_STM;
            end else begin
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                ridx <= ridx - 4'd1;
                // the word pushed for R7 is R7 - 2
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1,
                        (ridx == 4'd7) ? r7n : R[ridx[2:0]], 3'd2, ST_STM);
            end
        end

        // ---- the call chain: push PC, and for a page call push CP ----------
        ST_PSH: begin
            if (ent_i != 2'd0) begin
                ent_i <= 2'd0;
                r7n = R[7] - 16'd2;
                rw_en = 1'b1; rw_idx = 7; rw_data = r7n;
                if (r7n[0]) eslot <= EX_ADDR;
                bus_req({8'h00, r7n[15:1], 1'b0}, 1'b1, {8'h00, CP}, 3'd2,
                        ST_PSH);
            end else begin
                pc_nxt = sv_pc; pc_en = 1'b1;
                if (tmp16 == 16'd2) CP <= sv_cp;
                state <= ST_DEVT;
            end
        end

        // ---- the return chain ---------------------------------------------
        ST_POP: begin
            cv = acc_rd[15:0];
            case (tmp16)
                16'd2: begin                          // PRTS: CP then PC
                    CP    <= cv[7:0];
                    tmp16 <= 16'd1;
                    if (R[7][0]) eslot <= EX_ADDR;
                    rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
                    bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2,
                            ST_POP);
                end
                16'd3: begin                          // RTD #xx:8 -- Q17
                    PC    <= cv;
                    rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + sv_val;
                    state <= ST_DEVT;
                end
                default: begin
                    PC    <= cv;
                    state <= ST_DEVT;
                end
            endcase
        end

        // ---- RTE (Q06) -----------------------------------------------------
        ST_RTE1: begin
            sv_sr <= acc_rd[15:0];
            if (R[7][0]) eslot <= EX_ADDR;
            rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
            bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2, ST_RTE2);
        end

        ST_RTE2: begin
            sv_cp <= acc_rd[7:0];
            if (R[7][0]) eslot <= EX_ADDR;
            rw_en = 1'b1; rw_idx = 3'd7; rw_data = R[7] + 16'd2;
            bus_req({8'h00, R[7][15:1], 1'b0}, 1'b0, 16'h0000, 3'd2, ST_RTE3);
        end

        ST_RTE3: begin
            SR      <= sv_sr;               // unmasked -- Q06
            CP      <= sv_cp;
            PC      <= acc_rd[15:0];
            inhibit <= 1'b1;                // isa.md 6.7
            state   <= ST_DEVT;
        end

        ST_DIV: begin
            dv_nr = {dv_r, dv_q[31]};
            dv_nq = {dv_q[30:0], 1'b0};
            if (dv_nr >= {1'b0, dv_d}) begin
                dv_nr    = dv_nr - {1'b0, dv_d};
                dv_nq[0] = 1'b1;
            end
            dv_r <= dv_nr[15:0];
            dv_q <= dv_nq;
            dv_n <= dv_n - 6'd1;
            if (dv_n == 6'd1) state <= ST_DIVF;
        end

        // The quotient's width decides: too wide for the destination and
        // both registers are left untouched with V set (isa.md 5.2, Q13).
        ST_DIVF: begin
            dn  = opb[2:0];
            dv2 = 1'b0;
            if (!gsz) begin
                if (dv_q[31:8] != 24'h000000) begin
                    nf = 1'b0; zf = 1'b0;
                    vf = 1'b1; cf = 1'b0; fl_en = 1'b1;
                end else begin
                    rw_en = 1'b1; rw_idx = dn; rw_data = {dv_r[7:0], dv_q[7:0]};
                    nf = dv_q[7]; zf = (dv_q[7:0] == 8'h00);
                    vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
                end
            end else begin
                if (dv_q[31:16] != 16'h0000) begin
                    nf = 1'b0; zf = 1'b0;
                    vf = 1'b1; cf = 1'b0; fl_en = 1'b1;
                end else begin
                    rw_en   = 1'b1;
                    rw_idx  = {dn[2:1], 1'b0}; rw_data = dv_r[15:0];
                    rw2_idx <= {dn[2:1], 1'b1}; rw2_data <= dv_q[15:0];
                    nf = dv_q[15]; zf = (dv_q[15:0] == 16'h0000);
                    vf = 1'b0; cf = 1'b0; fl_en = 1'b1;
                    dv2 = 1'b1;
                end
            end
            state <= dv2 ? ST_RW2 : ST_DEVT;
        end

        // ------------------------------------------------------------------
        // The device advance and the end of the quantum.  Two visits of ONE
        // shared advance chain, three ticks each: no counter can advance more
        // than twice in three ticks, so two chained compare-and-advance steps
        // cover every prescale the part offers and the chain is built once.
        // The tail checks of devices.md 6, 7 and 9.4 and the trace check of
        // isa.md 6.6 ride the second visit.
        // ------------------------------------------------------------------
        ST_DEVT: begin
            // ---- the three free-running channels -------------------------
            for (ii = 0; ii < 3; ii = ii + 1) begin
                an    = adv3(ft_msk(ft_tcr[ii][1:0]));
                frc_n = ft_frc[ii];
                tcs   = ft_tcsr[ii];
                for (int k = 0; k < 2; k++) begin
                    if (2'(k) < an) begin
                        mA = (frc_n == ft_ocra[ii]);
                        mB = (frc_n == ft_ocrb[ii]);
                        if (tcs[0] && mA) begin          // CCLRA
                            frc_n = 16'h0000;
                        end else begin
                            frc_n = frc_n + 16'd1;
                            if (frc_n == 16'h0000) tcs[4] = 1'b1;
                        end
                        if (mA) tcs[5] = 1'b1;
                        if (mB) tcs[6] = 1'b1;
                    end
                end
                if (an != 2'd0) begin
                    ft_frc[ii]  <= frc_n;
                    ft_tcsr[ii] <= tcs;
                    if (ft_tcr[ii][5] && tcs[5]) pend[4*ii + 4] <= 1'b1;
                    if (ft_tcr[ii][6] && tcs[6]) pend[4*ii + 5] <= 1'b1;
                    if (ft_tcr[ii][4] && tcs[4]) pend[4*ii + 6] <= 1'b1;
                end
            end

            // ---- the interval timer ---------------------------------------
            an = (it_tcr[2:0] == 3'd0 || it_tcr[2:0] == 3'd4)
                 ? 2'd0 : adv3(it_msk(it_tcr[2:0]));
            rv = it_tcnt;
            nb = it_tcsr;
            for (int k = 0; k < 2; k++) begin
                if (2'(k) < an) begin
                    mA = (rv == it_tcora);
                    mB = (rv == it_tcorb);
                    if (it_tcr[4:3] == 2'b01 && mA)      rv = 8'h00;
                    else if (it_tcr[4:3] == 2'b10 && mB) rv = 8'h00;
                    else begin
                        rv = rv + 8'd1;
                        if (rv == 8'h00) nb[5] = 1'b1;
                    end
                    if (mA) nb[6] = 1'b1;
                    if (mB) nb[7] = 1'b1;
                end
            end
            if (an != 2'd0) begin
                it_tcnt <= rv;
                it_tcsr <= nb;
                if (it_tcr[6] && nb[6]) pend[15] <= 1'b1;
                if (it_tcr[7] && nb[7]) pend[16] <= 1'b1;
                if (it_tcr[5] && nb[5]) pend[17] <= 1'b1;
            end

            tick <= tick + 10'd3;

            if (!dev_ph) begin
                dev_ph <= 1'b1;
            end else begin
            dev_ph <= 1'b0;
            if (i_exec && SR[15]) eslot <= EX_TRC;        // isa.md 6.6

            // ---- serial receive [mk1] -------------------------------------
            cnv = rx_iv;
            if (cnv != 16'd0) cnv = cnv - 16'd1;
            rx_iv <= cnv;
            if ((!mk2 || jv) && m_scr[4] && rx_valid && !m_ssr[6]
                     && cnv == 16'd0) begin
                rdr_rx     <= rx_data;
                m_ssr[6]   <= 1'b1;
                pend[19]   <= m_scr[6];
                rx_take    <= 1'b1;
            end
            // ---- serial transmit [mk1] ------------------------------------
            cnv = tx_iv;
            if (cnv != 16'd0) cnv = cnv - 16'd1;
            tx_iv <= cnv;
            if ((!mk2 || jv) && m_scr[5] && !m_ssr[7] && cnv == 16'd0) begin
                m_ssr[7] <= 1'b1;
                pend[20] <= m_scr[7];
            end
            // ---- the analog block (devices.md 7) --------------------------
            cnv = adc_iv;
            if (!m_adcsr[5]) cnv = 16'd0;   // ADST clear: nothing runs
            if (cnv != 16'd0) begin
                cnv = cnv - 16'd1;
                if (cnv == 16'd0) begin
                    for (ii = 0; ii < 4; ii = ii + 1) begin
                        if (!m_adcsr[4]) adc_ch = m_adcsr[2:0];
                        else                   adc_ch = {m_adcsr[2], 2'(ii)};
                        if ((!m_adcsr[4] && ii == 0) ||
                            ( m_adcsr[4] &&
                              ii <= int'(m_adcsr[1:0]))) begin
                            adc_v = 10'h000;
                            // devices.md 7.3 gives 0x3FF for latch bits 3:2
                            // = 2; analog.mux2.mk2 records 0x000 for latch
                            // 0x08, so the low two bits qualify that row.
                            if (jv) adc_v = (adc_ch == 3'd1) ? 10'h2A0 : 10'h3FF;
                            else if (adc_ch == 3'd7) begin
                                if (!mk2) adc_v = 10'h2A0;
                                else if (plat[3:2] == 2'd0) adc_v = 10'h2A0;
                                else if (plat[3:2] == 2'd2 && plat[1:0] != 2'd0)
                                    adc_v = 10'h3FF;
                            end
                            m_addr[{adc_ch[1:0], 1'b0}] <= adc_v[9:2];
                            m_addr[{adc_ch[1:0], 1'b1}] <= {adc_v[1:0],
                                                            6'b000000};
                        end
                    end
                    if (m_adcsr[4]) begin          // SCAN: run again
                        cnv = 16'(ADC_IV) - 16'd1;
                    end else begin
                        m_adcsr[5] <= 1'b0;        // ADST clears itself
                    end
                    m_adcsr[7] <= 1'b1;            // ADF
                    if (m_adcsr[6]) pend[18] <= 1'b1;
                end
            end else if (m_adcsr[5]) begin
                cnv = 16'(ADC_IV) - 16'd1;
            end
            adc_iv <= cnv;
            // ---- the display counter [mk1] --------------------------------
            if (!mk2 && dspc != 16'd0) begin
                dspc <= dspc - 16'd1;
                if (dspc == 16'd1) begin
                    nt = ltrg;
                    if (lena[1]) nt = 8'h01;
                    llvl    <= (llvl & 8'hFD) | 8'h02;
                    ltrg    <= nt;
                    pend[2] <= (nt != 8'h00);
                end
            end

            did_exec <= i_exec;
            retire   <= 1'b1;
            state    <= ST_IDLE;
            end
        end

        default: state <= ST_IDLE;
        endcase
        end

        // ---- the program counter's one write ------------------------------
        if (pc_en) PC <= pc_nxt;

        // ---- the status register's one write ------------------------------
        if (sr_en)      SR <= sr_nxt;
        else if (fl_en) SR <= {SR[15:4], nf, zf, vf, cf} & SRMASK;

        // ---- the general register file's one write port --------------------
        if (rw_en) begin
            if (rw_byte) R[rw_idx][7:0] <= rw_data[7:0];
            else         R[rw_idx]      <= rw_data;
        end

        // ---- the register field's one write port ---------------------------
        if (fw_en) begin
            fld[fw_idx] <= fw_data;
            case (fw_idx)
                FI_SCR:     m_scr    <= fw_data[7:4];
                FI_SSR:     m_ssr    <= fw_data;
                FI_ADCSR:   m_adcsr  <= fw_data;
                FI_RAMCR:   m_ramcr  <= fw_data[7];
                FI_P1CR:    m_p1cr   <= fw_data[6:5];
                FI_P9DDR:   m_p9ddr  <= fw_data;
                default: ;
            endcase
            if (fw_idx[6:2] == 5'b11100) m_ipr[fw_idx[1:0]]  <= fw_data;
            if (fw_idx[6:3] == 4'b1100)  m_addr[fw_idx[2:0]] <= fw_data;
        end
    end

    /* verilator lint_on BLKSEQ */

    // the decode ROM's address is the byte on the bus this cycle, so its
    // word is registered and ready in the state that consumes the byte
    always_comb dbus = bus_dat();
    always_ff @(posedge clk) dec_q <= decrom[dbus][21:0];

    // the second port: the field default for the index ST_RSTF reaches next
    always_comb rst_a = (state == ST_RSTF) ? 7'(tmp16[6:0] + 7'd1) : 7'd0;
    always_ff @(posedge clk) rst_q <= decrom[{1'b0, rst_a}][30:22];

    // internal RAM read port
    always_comb ir_a = ma_addr[9:0] - 10'h380;
    always_ff @(posedge clk) ir_q <= iram[ir_a];

endmodule

`default_nettype wire
