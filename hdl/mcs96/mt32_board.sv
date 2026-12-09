// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// mt32_board.sv -- the MT-32 "old board" (1st Ed. schematic) around mcs96_top.
//
// Two modules:
//
//   mt32_gatearray  HG61H15B59F + the memories it decodes: the 6-bit bank
//                   latch, the SO output latch, the switch-matrix scanner,
//                   the LCD serialiser sink, 64 KiB of control ROM and
//                   32 KiB of SRAM.  Pure board -- no CPU inside.
//   mt32_board      mcs96_top + mt32_gatearray + the pin wiring the 1st Ed.
//                   schematic gives the C8095-90 (P0.4 sample-slot square,
//                   ACH7 volume knob, EXTINT from the LA32, MIDI on the
//                   serial port).
//
// SOURCES.  The map and peripheral wiring come from the Roland service
// notes, corroborated against MAME's roland_mt32.cpp address map (which is
// byte-identical; corroboration only, no code from it).  Citations below:
//   [SVC]  Roland MT-32 Service Notes, 1st Edition
//   [MAME] src/mame/roland/roland_mt32.cpp -- corroboration only; no code from
//          it is used here, and MAME has no LA32 at all.
//
// CPU-VISIBLE MAP [07]:
//
//   0000-00FF  register file / SFR window   -- never reaches this bus
//   0100    W  bank latch: bank[5:4] = device, bank[3:0] = A17..A14
//   0200    W  SO output latch (bit0 = MIDI MESSAGE LED, bits 1-2 = reverb
//              ROM bank, bit5 = BOSS X1, bits 6-7 = LCD CS/CLK)
//   021A    R  switch column SC0        021C  R  switch column SC1
//   0300    W  LCD data byte (into the gate array's 20-byte FIFO)
//   0380    W  LCD control/flush        0380  R  reads 0 (LCD /RD tied high)
//   0400-0FFF  NOT DECODED BY ANY DEVICE MODELLED HERE.  The LA32's 512-byte
//              register window lives somewhere in this space (schematic:
//              A0-A8, D0-7, /CS /RD /WR, INT out) and its base is the one
//              thing no public source records -- MAME has no LA32, so its map
//              is silent here too.  Every access is logged (see the
//              `unm_*` port group); reads return 00.
//              register-map RE seed.
//   1000-7FFF  control ROM, direct (ROM offset == CPU address)
//   8000-BFFF  banked 16 KiB window
//   C000-FFFF  fixed 16 KiB window == SRAM page 0
//
// ROM INTERLEAVE.  The old board carries two 32 KiB ROMs on a 16-bit bus
// (IC26/IC27), even bytes in one and odd bytes in the other, and the gate
// array's /WRH+/WRL pair is the write-side counterpart.  The model keeps that
// shape -- `rom_e`/`rom_o` and `sram_e`/`sram_o` are byte-wide halves indexed
// by the word address -- so a word access is one cycle and a byte access
// enables exactly one half, which is what the silicon does.  The 64 KiB
// linear file in roms/mt32/ is the already-merged image every emulator uses, so
// loading it means de-interleaving it again; the
// physical split is transparent to the firmware either way.
//
// SRAM POWER-UP.  Neither MT-32 board has a battery [07], so the 32 KiB of
// SRAM comes up with whatever the chips happen to hold and the firmware must
// initialise everything it depends on.  The model fills 00 -- a deterministic
// choice, not a claim about silicon.  A firmware that read an uninitialised
// location would still be reading a *defined* value here, so a boot that only
// works because of it would pass unnoticed; that is the price of determinism
// and it is why SRAM_FILL is a parameter (an FF fill re-runs the same boot
// against a different power-up state).

/* verilator lint_off DECLFILENAME */
module mt32_gatearray #(
    // De-interleaved control ROM halves. Empty on the card (bulk link).
    parameter string ROM_E_HEX = "",   // even bytes: ROM[0], ROM[2], ...
    parameter string ROM_O_HEX = "",   // odd  bytes: ROM[1], ROM[3], ...
    parameter logic [7:0] SRAM_FILL = 8'h00,
    // Decode the LA32's 512-register window at 0C00-0FFE and route it to
    // an external slave (the card top's LA32 window).  Default 0 keeps the
    // no-LA32 board -- the window stays undecoded and
    // every access shows up in the `unm_*` probe (which is how the LA32
    // register map was recovered).
    parameter bit HAS_LA32 = 1'b0
) (
    input  logic        clk,
    input  logic        rst_n,

    // ---- CPU bus (mcs96_top's bus_* group) --------------------------------
    input  logic [15:0] bus_addr,
    input  logic        bus_rd,
    input  logic        bus_wr,
    input  logic        bus_size,      // 0 = byte, 1 = word
    input  logic [15:0] bus_wdata,
    output logic [15:0] bus_rdata,
    output logic        bus_rdy,
    input  logic        bus_stall,     // harness state-time pacing

    // ---- front panel ------------------------------------------------------
    // The scanner's two sense columns, straight from the panel.  A button is
    // a diode between a scan line the gate array drives low and a sense line
    // held up, so RELEASED reads 1 and PRESSED reads 0
    // and the harness's `--sw` switch.  Bits 5-7 of each column are unused on
    // the MT-32 panel and idle at the same level.
    input  logic [7:0]  sw_col0,       // 021A: 1,2,3,SOUND GROUP,VOLUME
    input  logic [7:0]  sw_col1,       // 021C: 4,5,RHYTHM,SOUND,MASTER VOLUME

    // ---- latched gate-array outputs, for the harness ----------------------
    output logic [5:0]  bank_latch,
    output logic [7:0]  so_latch,

    // ---- LCD serialiser: acknowledge and discard --------------------------
    // The gate array buffers up to 20 data bytes written at 0300 and shifts
    // them out to the M5238 when 0380 is written.  Nothing here stores a
    // frame buffer: the panel is not modelled, the bytes ARE the observable.
    output logic        lcd_v,         // one-cycle strobe
    output logic        lcd_ctrl,      // 0 = data (0300), 1 = control (0380)
    output logic [7:0]  lcd_byte,

    // ---- control-ROM fill port --------------------------------------------
    // On the card there is no $readmemh: the RP2040 pushes MT32_CONTROL.ROM
    // over the bulk link at boot and it lands here, one 16-bit ROM word per
    // write, BEFORE the CPU is released.  Deliberately outside the rst_n
    // branch below -- the board is held in reset for the whole fill.  The
    // sim gates leave this tied off and keep using ROM_E_HEX/ROM_O_HEX, so
    input  logic        crom_we,
    input  logic [14:0] crom_addr,    // 16-bit word index into the 64 KiB image
    input  logic [15:0] crom_data,    // {odd byte, even byte} -- ROM[2i+1], ROM[2i]

    // ---- LA32 window slave (HAS_LA32 only) --------------------------------
    // `la32_v` is the same shape as `unm_v`: a write on the cycle it commits,
    // a read on the cycle it is launched (exactly one per CPU access, so the
    // status port's one-event-per-read contract holds).
    output logic        la32_v,
    output logic        la32_we,
    output logic [15:0] la32_addr,
    output logic [7:0]  la32_wdata,
    input  logic [7:0]  la32_rdata,

    // ---- unmapped-access probe --------------------------------------------
    output logic        unm_v,         // one-cycle strobe
    output logic [15:0] unm_addr,
    output logic        unm_we,
    output logic        unm_size,
    output logic [15:0] unm_wdata,
    // A claimed address touched in the direction it does not implement --
    // e.g. a read of the write-only bank latch.  Reported separately so the
    // unmapped histogram stays a clean picture of undecoded space.
    output logic        wdir_v,
    output logic [15:0] wdir_addr,
    output logic        wdir_we
);

    // ---------------------------------------------------------------- memory
    // 32768 x 8 twice = the 64 KiB control ROM; 16384 x 8 twice = 32 KiB SRAM.
    //
    // ram_style = "block" is not decoration.  96 KiB as distributed RAM is
    // ~12 k LUTs -- the whole XC7S50 -- and Vivado picking LUTRAM would show
    // up as a fit failure with no obvious cause, or (worse, on the card build
    // where the ROM has no $readmemh to anchor it) as a memory it decides is
    // constant.  The read path below is registered and enable-gated precisely
    // so these infer as block RAM; say so as well.  Verilator ignores the
    // attribute, so the gates are unaffected.
    (* ram_style = "block" *) logic [7:0] rom_e  [0:32767] /*verilator public_flat_rd*/;
    (* ram_style = "block" *) logic [7:0] rom_o  [0:32767] /*verilator public_flat_rd*/;
    (* ram_style = "block" *) logic [7:0] sram_e [0:16383] /*verilator public_flat_rw*/;
    (* ram_style = "block" *) logic [7:0] sram_o [0:16383] /*verilator public_flat_rw*/;

    initial begin
        int i;
        for (i = 0; i < 16384; i++) begin
            sram_e[i] = SRAM_FILL;
            sram_o[i] = SRAM_FILL;
        end
        if (ROM_E_HEX != "") $readmemh(ROM_E_HEX, rom_e);
        if (ROM_O_HEX != "") $readmemh(ROM_O_HEX, rom_o);
    end

    // ---------------------------------------------------------------- decode
    // Region of the *base* address.  Every boundary here is 16 KiB aligned
    // and every word access is even, so a word can never
    // straddle two regions and the base decode covers both bytes -- which is
    // also literally true of the 16-bit bus this models.
    localparam logic [3:0] R_NONE = 4'd0,  // undecoded: log it, read 00
                           R_ROM  = 4'd1,  // control ROM
                           R_SRAM = 4'd2,  // SRAM
                           R_BANK = 4'd3,  // 0100 W
                           R_SO   = 4'd4,  // 0200 W
                           R_SW0  = 4'd5,  // 021A R
                           R_SW1  = 4'd6,  // 021C R
                           R_LCD  = 4'd7,  // 0300 W / 0380 RW
                           R_LA32 = 4'd8;  // 0C00-0FFE even, HAS_LA32 only

    logic [3:0]  region;
    logic        lcd_is_ctrl;
    // Bit 0 of each offset is A0.  It is carried for readability -- the offset
    // means "byte address inside the device" -- but the even/odd split means
    // the arrays are indexed by [.. :1] and the half is chosen from bus_addr[0]
    // directly, exactly as /WRL and /WRH do.
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] rom_off;      // byte offset into the 64 KiB ROM image
    logic [14:0] sram_off;     // byte offset into the 32 KiB SRAM
    /* verilator lint_on UNUSEDSIGNAL */

    // bank[5:4] selects the device the address decoder enables:
    //   00 = control ROM   (/BANK0)      10 = /AUXB2  -- not populated
    //   01 = SRAM          (/BANK1)      11 = /AUXB3  -- not populated
    // bank[3:0] are A17..A14, i.e. the 16 KiB page inside that device.  The
    // control ROM has four pages (64 KiB) and the SRAM two (32 KiB); any
    // other combination selects a device or a page that is not stuffed, so
    // the window reads as open bus.  [MAME] would fatalerror on those instead
    // (`membank::set_entry`), which is the same statement about the firmware.
    wire       bank_is_rom  = (bank_latch[5:4] == 2'b00) && (bank_latch[3:2] == 2'b00);
    wire       bank_is_sram = (bank_latch[5:4] == 2'b01) && (bank_latch[3:1] == 3'b000);

    always_comb begin
        region      = R_NONE;
        lcd_is_ctrl = 1'b0;
        rom_off     = 16'h0000;
        sram_off    = 15'h0000;

        if (bus_addr >= 16'hC000) begin
            region   = R_SRAM;                      // fixed window = page 0
            sram_off = {1'b0, bus_addr[13:0]};
        end else if (bus_addr >= 16'h8000) begin    // banked 16 KiB window
            if (bank_is_rom) begin
                region  = R_ROM;
                rom_off = {bank_latch[1:0], bus_addr[13:0]};
            end else if (bank_is_sram) begin
                region   = R_SRAM;
                sram_off = {bank_latch[0], bus_addr[13:0]};
            end
        end else if (bus_addr >= 16'h1000) begin    // ROM direct
            region  = R_ROM;
            rom_off = bus_addr;
        end else if (HAS_LA32 && bus_addr >= 16'h0C00 && !bus_addr[0]) begin
            region = R_LA32;                        // 0C00-0FFE, even only
        end else begin
            case (bus_addr)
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

    // Which directions each region implements.  A claimed address touched the
    // other way round is not "unmapped" -- the gate array decodes it -- but it
    // is a firmware surprise worth surfacing, so it gets its own strobe.
    wire ok_rd = (region == R_ROM) || (region == R_SRAM) ||
                 (region == R_SW0) || (region == R_SW1) ||
                 (region == R_LA32) ||
                 ((region == R_LCD) && lcd_is_ctrl);
    wire ok_wr = (region == R_ROM)  ||   // ROM ignores writes; not a surprise
                 (region == R_SRAM) || (region == R_BANK) ||
                 (region == R_SO)   || (region == R_LCD) ||
                 (region == R_LA32);

    // ------------------------------------------------------------ read path
    // One cycle of latency -- the shape a block RAM gives on silicon.  The
    // access is launched on the first cycle bus_rd is seen and completed on
    // the next, unless the harness is holding bus_stall (state-time
    // pacing), in which case the data simply waits.
    //
    // Cycle-exact structure note: a shape that reads
    // the arrays COMBINATIONALLY and registered the muxed result, which is a
    // distributed-RAM description: 64 KiB of ROM plus 32 KiB of SRAM as
    // LUTRAM is ~12 k LUTs, i.e. the whole XC7S50.  Here each array has a
    // REGISTERED read enabled by rd_launch -- a block RAM with a read enable
    // -- and the byte/word/region mux moved downstream of that register.  The
    // data still appears on the cycle bus_rdy rises, and holding bus_stall
    // still holds it, because rd_launch is the only thing that can update the
    // output registers.
    logic        rd_pend;

    wire         rd_launch = bus_rd && !rd_pend;
    wire         wr_go     = bus_wr && bus_rdy;

    assign bus_rdy   = !bus_stall && (bus_wr || rd_pend);

    // Non-memory sources, combinational at the launch cycle.  The switch
    // scanner presents one column on the data bus; the other half of a
    // (never-generated) word read is open bus.  The LA32 is on the low byte
    // lane only; its window is even-address, so a byte read takes o_e.  (The
    // firmware only ever byte-reads it.)  LCD control reads 00: the M5238's
    // /RD is tied high, so nothing ever drives the bus back.  [MAME]'s
    // lcd_ctrl_r says exactly this.
    logic [7:0] o_e, o_o;
    always_comb begin
        o_e = 8'h00;
        o_o = 8'h00;
        case (region)
        R_SW0:  begin o_e = sw_col0;    o_o = sw_col0; end
        R_SW1:  begin o_e = sw_col1;    o_o = sw_col1; end
        R_LA32: begin o_e = la32_rdata; o_o = 8'h00;   end
        default: ;
        endcase
    end

    // ----------------------------------------------------------- write path
    wire [7:0] wr_lo = bus_wdata[7:0];
    wire [7:0] wr_hi = bus_wdata[15:8];
    // The byte a byte-write puts on the bus, routed to the half A0 selects.
    wire       wr_e_en = bus_size || !bus_addr[0];
    wire       wr_o_en = bus_size ||  bus_addr[0];
    wire [7:0] wr_e_d  = bus_size ? wr_lo : wr_lo;
    wire [7:0] wr_o_d  = bus_size ? wr_hi : wr_lo;
    wire       sram_wr = wr_go && (region == R_SRAM);

    // ---------------------------------------------------------- the memories
    // No reset in these blocks: a reset on the output register would push it
    // out of the block RAM into fabric, and the arrays themselves must accept
    // crom writes while rst_n is LOW (the card fills the ROM with the CPU held
    // in reset).  GSR/`initial` gives them their power-up contents.
    logic [7:0] rom_q_e, rom_q_o;
    logic [7:0] sram_q_e, sram_q_o;
    wire [14:0] rom_ix  = rom_off[15:1];
    wire [13:0] sram_ix = sram_off[14:1];

    always_ff @(posedge clk) begin
        if (crom_we)   rom_e[crom_addr] <= crom_data[7:0];
        if (rd_launch) rom_q_e <= rom_e[rom_ix];
    end
    always_ff @(posedge clk) begin
        if (crom_we)   rom_o[crom_addr] <= crom_data[15:8];
        if (rd_launch) rom_q_o <= rom_o[rom_ix];
    end
    always_ff @(posedge clk) begin
        if (sram_wr && wr_e_en) sram_e[sram_ix] <= wr_e_d;
        if (rd_launch)          sram_q_e <= sram_e[sram_ix];
    end
    always_ff @(posedge clk) begin
        if (sram_wr && wr_o_en) sram_o[sram_ix] <= wr_o_d;
        if (rd_launch)          sram_q_o <= sram_o[sram_ix];
    end

    // ---------------------------------------------- completion-cycle mux
    logic [3:0] rd_region;
    logic       rd_a0, rd_size;
    logic [7:0] rd_o_e, rd_o_o;

    logic [7:0] f_e, f_o;
    always_comb begin
        case (rd_region)
        R_ROM:   begin f_e = rom_q_e;  f_o = rom_q_o;  end
        R_SRAM:  begin f_e = sram_q_e; f_o = sram_q_o; end
        default: begin f_e = rd_o_e;   f_o = rd_o_o;   end
        endcase
    end
    // Byte accesses take the half the address selects -- /WRL vs /WRH, and
    // the same mux on the read side.  A byte always travels in
    // bits [7:0] regardless of address parity.
    wire [7:0] f_byte = rd_a0 ? f_o : f_e;
    assign bus_rdata = rd_size ? {f_o, f_e} : {8'h00, f_byte};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_pend    <= 1'b0;
            rd_region  <= R_NONE;
            rd_a0      <= 1'b0;
            rd_size    <= 1'b0;
            rd_o_e     <= 8'h00;
            rd_o_o     <= 8'h00;
            // Power-up state of the two latches.  Intel resets the CPU, not
            // the gate array, so silicon comes up undefined here; 00 puts the
            // window on control-ROM page 0, which is also where [MAME]'s
            // membank starts.  The firmware writes 0100 before it uses the
            // window (reset path: 21C4, `stb d0, 0100` with D0 = 11H).
            bank_latch <= 6'h00;
            so_latch   <= 8'h00;
        end else begin
            if (bus_rd) begin
                if (!rd_pend) begin
                    rd_region <= region;
                    rd_a0     <= bus_addr[0];
                    rd_size   <= bus_size;
                    rd_o_e    <= o_e;
                    rd_o_o    <= o_o;
                    rd_pend   <= 1'b1;
                end else if (bus_rdy) begin
                    rd_pend <= 1'b0;
                end
            end else begin
                rd_pend <= 1'b0;
            end

            if (wr_go) begin
                case (region)
                R_BANK: bank_latch <= wr_lo[5:0];
                R_SO:   so_latch   <= wr_lo;
                default: ;   // SRAM above, ROM/LCD/switches/undecoded: nothing
                endcase
            end
        end
    end

    // --------------------------------------------------------- observability
    // Strobes are emitted where the access actually happens: a write on the
    // cycle it commits, a read on the cycle it is launched.
    always_comb begin
        lcd_v     = wr_go && (region == R_LCD);
        lcd_ctrl  = lcd_is_ctrl;
        lcd_byte  = wr_lo;

        la32_v     = (region == R_LA32) && (wr_go || rd_launch);
        la32_we    = bus_wr;
        la32_addr  = bus_addr;
        la32_wdata = wr_lo;

        unm_v     = (region == R_NONE) && (wr_go || rd_launch);
        unm_addr  = bus_addr;
        unm_we    = bus_wr;
        unm_size  = bus_size;
        unm_wdata = bus_wdata;

        wdir_v    = (region != R_NONE) &&
                    ((wr_go && !ok_wr) || (rd_launch && !ok_rd));
        wdir_addr = bus_addr;
        wdir_we   = bus_wr;
    end

endmodule
/* verilator lint_on DECLFILENAME */


// ---------------------------------------------------------------------------
// mt32_board -- CPU + gate array + the pins the 1st Ed. schematic wires.
// ---------------------------------------------------------------------------
module mt32_board #(
    parameter string       ROM_E_HEX   = "",
    parameter string       ROM_O_HEX   = "",
    parameter logic [7:0]  SRAM_FILL   = 8'h00,
    // C8095-90 on the gen-1 board: 168 state times per conversion
    //.
    parameter int          AD_STATES   = 168,
    // Decode the LA32 window and export it (see mt32_gatearray).  Also
    // routes the LA32 interrupt onto P2.2, which on the 8095 is the SAME PIN
    // as EXTINT -- the ISR's guard at 5C01 reads it as a port bit.  With
    // HAS_LA32 = 0 the pin stays at the pull-up so the EXTINT
    // perturbation probe still gets through the guard.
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

    // Control-ROM fill (card path; tie off in sim -- see mt32_gatearray)
    input  logic        crom_we,
    input  logic [14:0] crom_addr,
    input  logic [15:0] crom_data,

    // MIDI in, byte level (the PC910 opto + the serial port's own divider)
    input  logic        ser_rx_stb,
    input  logic [7:0]  ser_rx_byte,

    // LA32 interrupt, active high at the CPU's EXTINT pin (the schematic puts
    // an inverter between the LA32's INT output and EXTINT).  Tied inactive
    // when there is no LA32.
    input  logic        la32_int,

    // ---- board observability ---------------------------------------------
    output logic [5:0]  bank_latch,
    output logic [7:0]  so_latch,
    output logic        lcd_v,
    output logic        lcd_ctrl,
    output logic [7:0]  lcd_byte,
    output logic        la32_v,
    output logic        la32_we,
    output logic [15:0] la32_addr,
    output logic [7:0]  la32_wdata,
    input  logic [7:0]  la32_rdata,
    output logic        unm_v,
    output logic [15:0] unm_addr,
    output logic        unm_we,
    output logic        unm_size,
    output logic [15:0] unm_wdata,
    output logic        wdir_v,
    output logic [15:0] wdir_addr,
    output logic        wdir_we,
    output logic        p0_sample_clk, // P0.4, the 32 kHz sample-slot square
    output logic        wdt_reset,

    // ---- CPU observability, passed straight through -----------------------
    output logic        dbg_unimpl,
    output logic        dbg_halt,
    output logic [31:0] st_cycles
);

    // CPU external bus (internal)
    logic [15:0] bus_addr;
    logic        bus_rd, bus_wr;

    logic        bus_size, bus_rdy;
    logic [15:0] bus_wdata, bus_rdata;

    // ---- P0.4: the sample-slot square -------------------------------------
    // [07]: P0.4 carries a 32 kHz square; [MAME] models it as a 64 kHz
    // toggle of port0 bit 4, i.e. a 32 kHz waveform, which is the LA32's
    // sample rate.  In state times a half period is
    //
    //   4.000 M states/s / 64 kHz = 62.5 state times
    //
    // -- not an integer, so a plain counter cannot do it.  A two-term
    // Bresenham accumulator can: add 2 per state time and toggle when the
    // accumulator reaches 125, i.e. every 125/2 = 62.5 ticks EXACTLY, with
    // alternate half periods of 62 and 63 states and no long-term drift.
    // (Same idea as mcs96_pacer.sv, one level up in the divider chain.)
    localparam int SAMP_NUM = 2;     // added per state time
    localparam int SAMP_DEN = 125;   // half period = DEN/NUM state times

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

    wire [7:0]  p0_in = {3'b000, p0_sample_clk, 4'b0000};   // P0.4 only
    wire [79:0] ach   = {ach7_level, 70'd0};                // channel 7 only
    // P2.2 == the EXTINT pin.  The ISR's spurious-edge guard reads it as a
    // port bit before it touches the LA32 (5C01), so with a real LA32
    // attached it has to carry the same level the interrupt line does.
    wire [7:0]  p2_in = HAS_LA32 ? {5'b11111, la32_int, 2'b11} : 8'hFF;

    /* verilator lint_off UNUSEDSIGNAL */
    wire [5:0] hso_out, hso_oe;
    wire [7:0] p1_out, p2_out;
    wire       pwm_out, txd;
    wire       ser_rx_overrun, hsi_overflow, ser_mode_unimpl;
    // The C8095-90 has no Chip Configuration Register, so
    // mcs96_top is left at CCB_RESET_READ = 0 here and these read 00 / 0.
    wire [7:0] unused_ccb;
    wire       unused_ccb_v;
    /* verilator lint_on UNUSEDSIGNAL */

    mcs96_top #(
        .AD_STATES (AD_STATES)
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
        .t2_clk         (1'b0),
        .t2_rst         (1'b0),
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
        .dbg_ccb        (unused_ccb),
        .dbg_ccb_v      (unused_ccb_v)
    );

    mt32_gatearray #(
        .ROM_E_HEX (ROM_E_HEX),
        .ROM_O_HEX (ROM_O_HEX),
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
