// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// cm32l_board.sv -- the CM-32L / LAPC-I / MT-32 "new board" (3rd Ed. service
// notes) around mcs96_top, i.e. the SECOND-GENERATION machine.
//
// Two modules, deliberately parallel to hdl/mcs96/mt32_board.sv:
//
//   cm32l_gatearray  HG61H15B72F + the memories it decodes: the same 6-bit
//                    bank latch, SO output latch, switch-matrix scanner and
//                    LCD serialiser sink as the gen-1 board -- but ONE byte-wide
//                    64 KiB control ROM and ONE byte-wide 32 KiB SRAM behind a
//                    BYTE-WIDE BUS, because the CPU beside it is a P8098.
//   cm32l_board      mcs96_top #(BUS16 = 0, CCB_RESET_READ = 1, AD_STATES = 88)
//                    + the gate array + the pins the 3rd Ed. notes wire.
//
// WHY A SIBLING FILE AND NOT A `GEN2` PARAMETER ON mt32_board.
// The two boards share their DECODE and differ in their MEMORY ORGANISATION
// and their BUS SHAPE, which are exactly the two things a parameter cannot
// share cheaply:
//   * the gen-1 board's memories are two byte-wide halves indexed by the WORD
//     address (`rom_e`/`rom_o`, /WRL vs /WRH); this one's are single arrays
//     indexed by the BYTE address.  A generate-guarded union would either
//     leave the unused pair in the elaborated netlist of both builds, or move
//     every hierarchical path the sims already reach into
//     (`u_ga__DOT__rom_e`) -- for no gain, since not one line of the memory
//     block is common.
//   * a word access is ONE bus cycle there and TWO here, so the read path is a
//     different state machine, not a wider mux.
// What IS common, the address map, is written the same way in both files.
//
// SOURCES.  Same tagging as mt32_board.sv:
//   [SVC3] Roland MT-32 Service Notes, 3rd Edition, Oct 1988 -- the NEW
//          board: P8098 (15179286), HG61H15B72F gate array (15239106),
//          16.384 MHz for the LA/reverb chips, HG61H20R36F reverb.  The gate
//          array pin list on p.8 still carries BANK0/BANK1/AUXB2/AUXB3,
//          A14-A17, SO0-7, SI0-7 -- the -72F is a superset of the -59F and
//          the ADDRESS DECODER IS THE SAME BLOCK.
//   [MAME] src/mame/roland/roland_d10.cpp, the **d110** variant -- the closest
//          public second-generation LA-synthesis machine (P8098 + -72F class
//          gate array + 20-char LCD + the same 021A/021C switch columns).
//          Corroboration only; no code from it is used here.
//   [AO]/[HW] Intel 8X9X User's Manual -- the CCB/reset sequence, 18.2.
//
// CPU-VISIBLE MAP.  IDENTICAL to the gen-1 board, and independently
// corroborated by [MAME] d110_map, which decodes
//   0100 W bank | 0200 W SO | 021A R SC0 | 021C R SC1 | 0300 W LCD data
//   0380 RW LCD ctrl | 1000-7FFF ROM direct | 8000-BFFF banked | C000-FFFF fixed
// -- the same six ports, the same three windows, at the same addresses as
// mt32_map.  The one thing that changes between the two drivers is the width
// of the bank device (`amap16` on the D-10, **`amap8` on the D-110**), which is
// this board's whole story.
//
// BANK REGISTER SEMANTICS FOR A SINGLE 64 KiB ROM.  Unchanged, and that is a
// finding rather than an assumption.  [MAME]'s D-110 bank device is a 16 KiB
// window whose entry is the raw byte written to 0100, so entry N addresses
// N*4000H of a flat space in which `00000-0FFFF` is the control ROM and
// `40000-47FFF` is the SRAM -- i.e. bank[5:4] picks the device (/BANK0,
// /BANK1) and bank[3:0] are A17..A14, exactly as on the gen-1 board.  A 64 KiB
// single ROM is four 16 KiB pages, so the ROM device uses entries 00-03, and
// 32 KiB of SRAM uses 10-11, with the C000-FFFF fixed window aliasing SRAM
// page 0 (`fixed_r` reads `0x40000 + offset`).  Byte-for-byte the gen-1 board's
// arithmetic; the ROM being one part rather than an interleaved pair is
// invisible above the /WRL /WRH boundary.
//   The D-110 additionally stuffs /AUXB2 (preset ROM) and /AUXB3 (memory-card
// RAM); the CM-32L has neither, so those two device codes stay unpopulated
// here and read as open bus, exactly as on the gen-1 board.
//
// THE 8-BIT BUS AT THE BOARD BOUNDARY.  The model treats the P8098's bus
// width inside the CPU as a STATE-TIME charge and nothing else; the core still
// presents `bus_size` = word for a word access.  This module is where the
// other half of that model lives: the board presents BYTE-WIDE memory, so a
// word access is split into two byte cycles here, low byte first, at A and
// A+1.  [HW] 7.6 p.2-27: "When a word operation is requested, the bus
// controller performs two byte-wide bus cycles."
//   MODELLED vs FABRIC, said plainly: the two beats are two CLOCK CYCLES of
// this module, not two Intel state times.  The state-time cost of the extra
// cycle is charged by mcs96_core's BUS8 model (17.1's clause 1/clause 2
// penalties) and by nothing here -- the harness's `bus_stall` is what converts
// state times into fabric time.  Counting a beat twice would double-charge.
// What the split DOES buy is address fidelity: every byte the gate array
// decodes is decoded at its own address, which is why the observability
// strobes below fire PER BEAT.
//
// AND THAT MATTERS FOR THE LA32 WINDOW.  The LA32 is the same chip on both
// boards with the same 512-byte register file, but on the gen-1 board it hangs
// off the low half of a 16-bit bus, so its A0-A8 are the CPU's A1-A9 and the
// window occupies 1024 bytes of CPU space AT EVEN ADDRESSES ONLY.  Here the CPU's A0 is a real address line, so the same
// 512 registers occupy 512 CONSECUTIVE CPU bytes.  Nothing in this file
// asserts where that window is -- it stays undecoded and instrumented, exactly
// as the gen-1 board's -- but the probe log's shape is the test: an
// all-even histogram would falsify the paragraph above, and consecutive
// addresses confirm it.
//   HAS_LA32 = 1 turns that instrumented hole into a real
// slave at 0C00-0DFF, 512 consecutive bytes, routed to the LA32 window
// with BYTE_WINDOW = 1.  The base and the span are read off
// the window probe log and nothing else: the boot's very first window act is
// 64 byte writes of FF at 0CC0-0CFF, which under `reg = addr - 0x0C00` is
// registers 192-255 = the whole pitch bank parked at FFFF -- the boot
// init, the same 64 bytes the gen-1 firmware writes to 0D80-0DFE.
// The four 6-register groups at 0D40/0D50/0D60/0D70 land on registers
// 320/336/352/368 with values 00 00 00 80 FF FF, exactly the gen-1
// `0E80 + 0x20*g` row, and 0DC0-0DC3 land on 448-451, the `0F80-0F86` row.
// Three independent register groups, one mapping.
//   The window is decoded on the BEAT address, so a CPU WORD store into it is
// two register writes at r and r+1, in order -- which is what v1.02's
// `ST D0,0CC0[D2]` park loop and every 0E00-bank pair need.  On the gen-1
// board the same store would have been one 16-bit write to one register; here
// it is genuinely two, and the window's commit rule (latch the
// +0 lane, commit on the +2) is what makes the two shapes come out the same.
//
// SRAM POWER-UP.  As on the gen-1 board: no battery, and the model fills
// the constant SRAM_FILL.

/* verilator lint_off DECLFILENAME */
module cm32l_gatearray #(
    // The single 64 KiB control ROM image, one byte per line.  Empty on
    // the card, where the ROM arrives over the bulk link.
    parameter string ROM_HEX = "",
    parameter logic [7:0] SRAM_FILL = 8'h00,
    // Decode the LA32's 512-register window at 0C00-0DFF (BYTE-strided on
    // this board) and route it to an external slave.  Default 0 keeps the
    // no-LA32 machine -- the window stays undecoded and instrumented, so
    // the window probe log and the boot trace regenerate byte for byte.
    parameter bit HAS_LA32 = 1'b0
) (
    input  logic        clk,
    input  logic        rst_n,

    // ---- CPU bus (mcs96_top's bus_* group) --------------------------------
    // bus_size is still the CPU's access size; this module turns a word into
    // two byte cycles and holds bus_rdy low until the second one.
    input  logic [15:0] bus_addr,
    input  logic        bus_rd,
    input  logic        bus_wr,
    input  logic        bus_size,      // 0 = byte, 1 = word
    input  logic [15:0] bus_wdata,
    output logic [15:0] bus_rdata,
    output logic        bus_rdy,
    input  logic        bus_stall,     // harness state-time pacing

    // ---- front panel ------------------------------------------------------
    // The CM-32L and the LAPC-I ship with no panel at all, but the control ROM
    // still scans one (for the service-centre test mode, with a panel wired
    // to the main board).  Released
    // reads 1, pressed reads 0, so an unfitted panel is FF.
    input  logic [7:0]  sw_col0,       // 021A
    input  logic [7:0]  sw_col1,       // 021C

    // ---- latched gate-array outputs, for the harness ----------------------
    output logic [5:0]  bank_latch,
    output logic [7:0]  so_latch,

    // ---- LCD serialiser: acknowledge and discard --------------------------
    output logic        lcd_v,         // one-cycle strobe, one per BUS BEAT
    output logic        lcd_ctrl,      // 0 = data (0300), 1 = control (0380)
    output logic [7:0]  lcd_byte,

    // ---- LA32 window slave (HAS_LA32 only) --------------------------------
    // Same shape as unm_v: ONE STROBE PER BUS BEAT, so a CPU word store into
    // the window produces two, at A and A+1.  `la32_rdata` must be valid
    // combinationally on the launch cycle, as the switch columns are.
    output logic        la32_v,
    output logic        la32_we,
    output logic [15:0] la32_addr,
    output logic [7:0]  la32_wdata,
    input  logic [7:0]  la32_rdata,

    // ---- control-ROM fill port --------------------------------------------
    // Same shape as mt32_gatearray's, so the card's bulk-link loader does not
    // change: one 16-bit word per write, {ROM[2i+1], ROM[2i]}.  The array is
    // byte-wide here, so the word lands as two bytes.
    input  logic        crom_we,
    input  logic [15:0] crom_addr,
    input  logic [15:0] crom_data,
    // 128 KiB control ROM (MT-32 2.0x: one 128 K x 8 ROM on the same board):
    // bank[3] is then A17 = 0 and bank[2:0] = A16..A14. 0: the CM-32L's 64 KiB.
    input  logic        rom128,

    // ---- unmapped-access probe -------------------------------------------
    // ONE STROBE PER BUS BEAT: `unm_addr` is the byte address actually on the
    // bus, and `unm_size` says whether that byte belonged to a CPU word
    // access.  (The old board emitted one strobe per CPU access because a word
    // access there WAS one bus cycle.)
    output logic        unm_v,
    output logic [15:0] unm_addr,
    output logic        unm_we,
    output logic        unm_size,      // the CPU access this beat belongs to
    output logic [7:0]  unm_wdata,     // the byte on the bus
    output logic        wdir_v,
    output logic [15:0] wdir_addr,
    output logic        wdir_we
);

    // ---------------------------------------------------------------- memory
    // One 64 KiB ROM (the 3rd Ed. board's single mask ROM) and one 32 KiB
    // SRAM, both byte-wide, both indexed by the byte address.  ram_style for
    // the same reason as the gen-1 board's: 96 KiB of LUTRAM is the whole part.
    (* ram_style = "block" *) logic [7:0] rom  [0:131071] /*verilator public_flat_rd*/;
    (* ram_style = "block" *) logic [7:0] sram [0:32767] /*verilator public_flat_rw*/;

    initial begin
        int i;
        for (i = 0; i < 32768; i++) sram[i] = SRAM_FILL;
        if (ROM_HEX != "") $readmemh(ROM_HEX, rom);
    end

    // ------------------------------------------------------------ bus beats
    // A word access is two byte cycles.  `beat` is 0 for the low byte at A and
    // 1 for the high byte at A+1; a byte access only ever has beat 0.
    localparam logic [1:0] RS_IDLE = 2'd0,   // nothing in flight
                           RS_B1   = 2'd1,   // beat 0's data is on the array
                                             // output; launch beat 1
                           RS_DONE = 2'd2;   // the last beat's data is valid

    logic [1:0] rd_st;
    logic       wr_beat;

    wire rd_launch = bus_rd && ((rd_st == RS_IDLE) || (rd_st == RS_B1));
    // One byte is written per cycle bus_wr is up and the harness is not
    // stalling; the write completes (bus_rdy) on the last beat.
    wire wr_cyc = bus_wr && !bus_stall;
    wire wr_fin = bus_wr && (!bus_size || wr_beat);

    assign bus_rdy = !bus_stall && (wr_fin || (rd_st == RS_DONE));

    // The address of the beat that is on the bus THIS cycle.  bus_rd and
    // bus_wr are mutually exclusive (mcs96_core's AC_IDLE drives exactly one).
    wire        beat_ix = bus_wr ? wr_beat : (rd_st == RS_B1);
    wire [15:0] a_beat  = bus_addr + {15'd0, beat_ix};
    wire [7:0]  d_beat  = beat_ix ? bus_wdata[15:8] : bus_wdata[7:0];

    // ---------------------------------------------------------------- decode
    // Decoded on the BEAT address -- which is what the gate array's address
    // decoder sees.  (On the gen-1 board the decode ran on the base address
    // because a word really was one cycle there.)
    localparam logic [3:0] R_NONE = 4'd0,
                           R_ROM  = 4'd1,
                           R_SRAM = 4'd2,
                           R_BANK = 4'd3,   // 0100 W
                           R_SO   = 4'd4,   // 0200 W
                           R_SW0  = 4'd5,   // 021A R
                           R_SW1  = 4'd6,   // 021C R
                           R_LCD  = 4'd7,   // 0300 W / 0380 RW
                           R_LA32 = 4'd8;   // 0C00-0DFF, HAS_LA32 only

    logic [3:0]  region;
    logic        lcd_is_ctrl;
    logic [16:0] rom_off;
    logic [14:0] sram_off;

    // bank[5:4] = device, bank[3:0] = A17..A14.  See the header: [MAME]'s
    // D-110 bank device says the same thing for the second-generation board.
    wire bank_is_rom  = (bank_latch[5:4] == 2'b00) && (rom128 ? !bank_latch[3] : (bank_latch[3:2] == 2'b00));
    wire bank_is_sram = (bank_latch[5:4] == 2'b01) && (bank_latch[3:1] == 3'b000);

    always_comb begin
        region      = R_NONE;
        lcd_is_ctrl = 1'b0;
        rom_off     = 17'h00000;
        sram_off    = 15'h0000;

        if (a_beat >= 16'hC000) begin
            region   = R_SRAM;                      // fixed window = page 0
            sram_off = {1'b0, a_beat[13:0]};
        end else if (a_beat >= 16'h8000) begin      // banked 16 KiB window
            if (bank_is_rom) begin
                region  = R_ROM;
                rom_off = {rom128 & bank_latch[2], bank_latch[1:0], a_beat[13:0]};
            end else if (bank_is_sram) begin
                region   = R_SRAM;
                sram_off = {bank_latch[0], a_beat[13:0]};
            end
        end else if (a_beat >= 16'h1000) begin      // ROM direct
            region  = R_ROM;
            rom_off = {1'b0, a_beat};
        end else if (HAS_LA32 && a_beat >= 16'h0C00 && a_beat <= 16'h0DFF) begin
            region = R_LA32;                        // 512 consecutive bytes
        end else begin
            case (a_beat)
                16'h0100: region = R_BANK;
                16'h0200: region = R_SO;
                16'h021A: region = R_SW0;
                16'h021C: region = R_SW1;
                16'h0300: begin region = R_LCD; lcd_is_ctrl = 1'b0; end
                16'h0380: begin region = R_LCD; lcd_is_ctrl = 1'b1; end
                default:  region = R_NONE;
            endcase
        end
    end

    wire ok_rd = (region == R_ROM) || (region == R_SRAM) ||
                 (region == R_SW0) || (region == R_SW1) ||
                 (region == R_LA32) ||
                 ((region == R_LCD) && lcd_is_ctrl);
    wire ok_wr = (region == R_ROM)  ||   // ROM ignores writes; not a surprise
                 (region == R_SRAM) || (region == R_BANK) ||
                 (region == R_SO)   || (region == R_LCD) ||
                 (region == R_LA32);

    // Non-memory read sources, combinational at the beat's launch cycle.  LCD
    // control reads 00: the M5238's /RD is tied high ([MAME] lcd_ctrl_r on the
    // MT-32 says the same; the D-110's returns a busy flag from a different
    // controller and is not this board).
    logic [7:0] nm_now;
    always_comb begin
        case (region)
        R_SW0:   nm_now = sw_col0;
        R_SW1:   nm_now = sw_col1;
        R_LA32:  nm_now = la32_rdata;
        default: nm_now = 8'h00;
        endcase
    end

    // ---------------------------------------------------------- the memories
    // Registered, enable-gated reads -- a block RAM with a read enable, the
    // same shape as mt32_gatearray.  No reset in
    // these blocks: the arrays must accept crom writes while rst_n is LOW.
    logic [7:0] rom_q, sram_q;
    wire        sram_wr = wr_cyc && (region == R_SRAM);

    always_ff @(posedge clk) begin
        if (crom_we) begin
            rom[{crom_addr, 1'b0}] <= crom_data[7:0];
            rom[{crom_addr, 1'b1}] <= crom_data[15:8];
        end
        if (rd_launch) rom_q <= rom[rom_off];
    end
    always_ff @(posedge clk) begin
        if (sram_wr)   sram[sram_off] <= d_beat;
        if (rd_launch) sram_q <= sram[sram_off];
    end

    // ------------------------------------------------- completion-cycle mux
    // `rg_q` / `nm_q` describe the beat whose data is on rom_q/sram_q NOW.
    logic [3:0] rg_q;
    logic [7:0] nm_q;
    logic [7:0] lo_q;          // byte 0 of a word read, held for one cycle

    logic [7:0] fetched;
    always_comb begin
        case (rg_q)
        R_ROM:   fetched = rom_q;
        R_SRAM:  fetched = sram_q;
        default: fetched = nm_q;
        endcase
    end
    // a byte always travels in bits [7:0] regardless of parity.
    assign bus_rdata = bus_size ? {fetched, lo_q} : {8'h00, fetched};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_st      <= RS_IDLE;
            wr_beat    <= 1'b0;
            rg_q       <= R_NONE;
            nm_q       <= 8'h00;
            lo_q       <= 8'h00;
            // Power-up state of the two latches: Intel resets the CPU, not the
            // gate array, so silicon is undefined here; 00 puts the banked
            // window on control-ROM page 0, which is where [MAME]'s bank
            // device starts too.  v1.02 writes 0100 before it uses the window.
            bank_latch <= 6'h00;
            so_latch   <= 8'h00;
        end else begin
            // ---- reads ----------------------------------------------------
            if (rd_launch) begin
                rg_q <= region;
                nm_q <= nm_now;
            end
            case (rd_st)
            RS_IDLE: if (bus_rd) rd_st <= bus_size ? RS_B1 : RS_DONE;
            RS_B1:   begin lo_q <= fetched; rd_st <= RS_DONE; end
            default: if (!bus_rd || bus_rdy) rd_st <= RS_IDLE;
            endcase

            // ---- writes ---------------------------------------------------
            if (!bus_wr)     wr_beat <= 1'b0;
            else if (wr_cyc) wr_beat <= bus_size && !wr_beat;

            if (wr_cyc) begin
                case (region)
                R_BANK: bank_latch <= d_beat[5:0];
                R_SO:   so_latch   <= d_beat;
                default: ;   // SRAM above; ROM/LCD/switches/undecoded: nothing
                endcase
            end
        end
    end

    // --------------------------------------------------------- observability
    // Per beat: a write on the cycle it commits, a read on the cycle it is
    // launched.  A word access therefore produces two records, at A and A+1,
    // which is the point (see the header's note on the LA32 window).
    always_comb begin
        lcd_v     = wr_cyc && (region == R_LCD);
        lcd_ctrl  = lcd_is_ctrl;
        lcd_byte  = d_beat;

        la32_v     = (region == R_LA32) && (wr_cyc || rd_launch);
        la32_we    = bus_wr;
        la32_addr  = a_beat;
        la32_wdata = d_beat;

        unm_v     = (region == R_NONE) && (wr_cyc || rd_launch);
        unm_addr  = a_beat;
        unm_we    = bus_wr;
        unm_size  = bus_size;
        unm_wdata = d_beat;

        wdir_v    = (region != R_NONE) &&
                    ((wr_cyc && !ok_wr) || (rd_launch && !ok_rd));
        wdir_addr = a_beat;
        wdir_we   = bus_wr;
    end

endmodule
/* verilator lint_on DECLFILENAME */


// ---------------------------------------------------------------------------
// cm32l_board -- P8098 + HG61H15B72F + the pins the 3rd Ed. notes wire.
// ---------------------------------------------------------------------------
module cm32l_board #(
    parameter string       ROM_HEX     = "",
    parameter logic [7:0]  SRAM_FILL   = 8'h00,
    // P8098: 88 state times per A/D conversion (AO p.1-36, quoted in
    // mcs96_sfr.sv), against the 809X-90's 168.
    parameter int          AD_STATES   = 88,
    // Static level presented on the Port-0 pins this board does not otherwise
    // drive.  P0.4 is the sample-slot square and is generated below; the
    // 8098 has no P0.0-P0.3 at all (DS8 p.7-57 difference list), and
    // [MAME]'s D-10 puts a "battery ok" sense on P0.7 -- which the CM-32L,
    // having no battery-backed RAM, does not have.  Default 00; the harness
    // reports what the firmware actually reads from 0EH so a hidden
    // dependence on this constant cannot pass unnoticed.
    parameter logic [7:0]  P0_STATIC   = 8'h00,
    // Decode the LA32 window and export it (see cm32l_gatearray).  Also
    // routes the LA32 interrupt onto P2.2, which on the 8098 is the SAME PIN
    // as EXTINT -- the ISR at 5C01 tests the port bit before it touches the
    // window, so a real LA32 needs both.  With HAS_LA32 = 0 the pin stays at
    // the pull-up so the EXTINT perturbation probe is unchanged.
    parameter bit          HAS_LA32    = 1'b0
) (
    input  logic        clk,
    // ACH7: the front-panel volume knob's A/D level (10 bits). From the card's
    // bulk-link register 0xFFFF08 (rl_bulk_rx knob, reset full scale = the
    // sign-on's vol:100; mid-scale, vol:50, is ~6.5 dB quieter than the
    // SC-55 family).
    input  logic [9:0]  ach7_level,
    input  logic        rst_n,
    input  logic        st_tick,       // Intel state time; see mcs96_pacer.sv
    input  logic        bus_stall,
    input  logic [7:0]  sw_col0,
    input  logic [7:0]  sw_col1,

    input  logic        crom_we,
    input  logic [15:0] crom_addr,
    input  logic [15:0] crom_data,
    input  logic        rom128,        // 128 KiB control ROM (MT-32 2.0x)

    // MIDI in, byte level
    input  logic        ser_rx_stb,
    input  logic [7:0]  ser_rx_byte,

    // LA32 interrupt at EXTINT.  With HAS_LA32 = 0 no LA32 is decoded -- the
    // window is instrumented, not implemented -- so this is the harness's
    // perturbation probe, as on the gen-1 board.  With
    // HAS_LA32 = 1 it is the front end's own line (OR-ed with the probe by the
    // top level), and it also drives P2.2.
    input  logic        la32_int,

    // ---- LA32 window slave (HAS_LA32 only) --------------------------------
    output logic        la32_v,
    output logic        la32_we,
    output logic [15:0] la32_addr,
    output logic [7:0]  la32_wdata,
    input  logic [7:0]  la32_rdata,

    // ---- board observability ---------------------------------------------
    output logic [5:0]  bank_latch,
    output logic [7:0]  so_latch,
    output logic        lcd_v,
    output logic        lcd_ctrl,
    output logic [7:0]  lcd_byte,
    output logic        unm_v,
    output logic [15:0] unm_addr,
    output logic        unm_we,
    output logic        unm_size,
    output logic [7:0]  unm_wdata,
    output logic        wdir_v,
    output logic [15:0] wdir_addr,
    output logic        wdir_we,
    output logic        p0_sample_clk,
    output logic        wdt_reset,

    // ---- PWM -> VCA volume CV ("new board only") --------------------------
    // The gen-2 machine's master volume is not purely digital: the control
    // ROM's amplitude-subtraction table is the MT-32's CLAMPED AT 8, and
    // the 8 units (3.01 dB) it does not subtract are
    // given back in an ANALOGUE VCA whose control voltage is this pin's duty
    // cycle through an RC filter.  v1.02 drives it 43 k times over a boot and
    // parks it at 45 = 27.1 %; the MT-32 firmware writes its
    // (unconnected) PWM once.  Exported rather than dropped so a card persona
    // can turn the duty into a digital gain.
    output logic        pwm_out,

    // ---- CPU observability, passed straight through -----------------------
    output logic        dbg_unimpl,
    output logic        dbg_halt,
    output logic [31:0] st_cycles,
    output logic [7:0]  dbg_ccb,
    output logic        dbg_ccb_v
);

    // CPU external bus (internal)
    logic [15:0] bus_addr;
    logic        bus_rd, bus_wr;

    logic        bus_size, bus_rdy;
    logic [15:0] bus_wdata, bus_rdata;

    // ---- P0.4: the sample-slot square -------------------------------------
    // Identical to the gen-1 board's, and deliberately so.  The service notes put a
    // 32 kHz square on P0.4 on BOTH generations ([MAME]'s d10 samples_timer is
    // the same `attotime::from_hz(32000*2)` toggle as mt32's), and the LA32's
    // sample rate does not change with the new board's 16.384 MHz LA clock --
    // 16.384 MHz / 512 = 32 kHz, where the gen-1 board's 32.768 MHz / 1024 is
    // the same 32 kHz.  Bresenham: add 2 per state time, toggle at 125, i.e.
    // every 62.5 state times exactly, at 4.000 M states/s.
    localparam int SAMP_NUM = 2;
    localparam int SAMP_DEN = 125;

    logic [7:0] samp_acc;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            samp_acc      <= 8'd0;
            p0_sample_clk <= 1'b0;
        end else if (st_tick) begin
            if (samp_acc + 8'(SAMP_NUM) >= 8'(SAMP_DEN)) begin
                samp_acc      <= samp_acc + 8'(SAMP_NUM) - 8'(SAMP_DEN);
                p0_sample_clk <= ~p0_sample_clk;
            end else begin
                samp_acc <= samp_acc + 8'(SAMP_NUM);
            end
        end
    end

    wire [7:0]  p0_in = (P0_STATIC & 8'hEF) | {3'b000, p0_sample_clk, 4'b0000};
    wire [79:0] ach   = {ach7_level, 70'd0};    // channel 7 only
    // P2.2 IS the EXTINT pin.  The ISR at 5C01 guards its status read with
    // `jbs port2, 2`, so a real LA32 must present the level
    // there as well as at the interrupt input.
    wire [7:0]  p2_in = HAS_LA32 ? {5'b11111, la32_int, 2'b11} : 8'hFF;

    /* verilator lint_off UNUSEDSIGNAL */
    wire [5:0] hso_out, hso_oe;
    wire [7:0] p1_out, p2_out;
    wire       txd;
    wire       ser_rx_overrun, hsi_overflow, ser_mode_unimpl;
    /* verilator lint_on UNUSEDSIGNAL */

    mcs96_top #(
        // The whole point of the persona: the P8098's permanently 8-bit bus.
        .BUS16          (1'b0),
        .AD_STATES      (AD_STATES),
        // 8098: no Port 1 at all, and no P0.0-P0.3 (DS8 p.7-57).  Masking the
        // four absent A/D-shared port bits to 0 states that in the model.
        .HAS_P1         (1'b0),
        .P0_MASK        (8'hF0),
        // BH-generation reset sequence: read the CCB at 2018H, charge 10
        // states.
        .CCB_RESET_READ (1'b1),
        .RESET_STATES   (10)
    ) u_cpu (
        .clk            (clk),
        .rst_n          (rst_n),
        .bus_addr       (bus_addr),
        .bus_rd         (bus_rd),
        .bus_wr         (bus_wr),
        .bus_size       (bus_size),
        .bus_wdata      (bus_wdata),
        .bus_rdata      (bus_rdata),
        .bus_rdy        (bus_rdy),
        .st_tick        (st_tick),
        .p0_in          (p0_in),
        .ach            (ach),
        .extint         (la32_int),
        .t2_clk         (1'b0),          // 8098: P2.3/T2CLK not bonded
        .t2_rst         (1'b0),          // 8098: P2.4/T2RST not bonded
        .hsi_in         (4'b0000),
        .hso_out        (hso_out),
        .hso_oe         (hso_oe),
        .pwm_out        (pwm_out),
        .p1_in          (8'hFF),
        .p1_out         (p1_out),
        .p2_in          (p2_in),
        .p2_out         (p2_out),
        .rxd            (1'b1),          // MIDI idle
        .txd            (txd),
        .wdt_reset      (wdt_reset),
        .ser_rx_stb     (ser_rx_stb),
        .ser_rx_byte    (ser_rx_byte),
        .ser_rx_overrun (ser_rx_overrun),
        .hsi_overflow   (hsi_overflow),
        .ser_mode_unimpl(ser_mode_unimpl),
        .force_valid    (1'b0),
        .force_pc       (16'h0000),
        .force_psw      (16'h0000),
        .force_st_cycles(32'h0),
        .force_reg_we   (1'b0),
        .force_reg_addr (8'h00),
        .force_reg_data (8'h00),
        .dbg_unimpl     (dbg_unimpl),
        .dbg_halt       (dbg_halt),
        .st_cycles      (st_cycles),
        .dbg_ccb        (dbg_ccb),
        .dbg_ccb_v      (dbg_ccb_v)
    );

    cm32l_gatearray #(
        .ROM_HEX   (ROM_HEX),
        .SRAM_FILL (SRAM_FILL),
        .HAS_LA32  (HAS_LA32)
    ) u_ga (
        .clk        (clk),
        .rst_n      (rst_n),
        .bus_addr   (bus_addr),
        .bus_rd     (bus_rd),
        .bus_wr     (bus_wr),
        .bus_size   (bus_size),
        .bus_wdata  (bus_wdata),
        .bus_rdata  (bus_rdata),
        .bus_rdy    (bus_rdy),
        .bus_stall  (bus_stall),
        .crom_we    (crom_we),
        .crom_addr  (crom_addr),
        .crom_data  (crom_data),
        .rom128     (rom128),
        .sw_col0    (sw_col0),
        .sw_col1    (sw_col1),
        .bank_latch (bank_latch),
        .so_latch   (so_latch),
        .lcd_v      (lcd_v),
        .lcd_ctrl   (lcd_ctrl),
        .lcd_byte   (lcd_byte),
        .la32_v     (la32_v),
        .la32_we    (la32_we),
        .la32_addr  (la32_addr),
        .la32_wdata (la32_wdata),
        .la32_rdata (la32_rdata),
        .unm_v      (unm_v),
        .unm_addr   (unm_addr),
        .unm_we     (unm_we),
        .unm_size   (unm_size),
        .unm_wdata  (unm_wdata),
        .wdir_v     (wdir_v),
        .wdir_addr  (wdir_addr),
        .wdir_we    (wdir_we)
    );

endmodule
