// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_top_mt32.sv — Rollin' Llama card top, REAL-ROM MT-32 persona ("mt32").
// =============================================================================
// Same card shell as the sc55 tops (rl_clkgen, rl_bulk_rx push-boot, the
// rl_psram_bridge, the crystal-native audio path, rl_uart telemetry) around a
// completely different machine: ROLAND'S OWN
// CONTROL ROM on our MCS-96 (hdl/mcs96), through Roland's own board (bank
// latch, SO latch, panel scanner, LCD, 64 KiB ROM + 32 KiB SRAM), through the
// LA32 register window — into the LA32
// engine, reverb and DAC mix.
//
//   bulk link ──► control ROM BRAM ─┐
//                                   ▼
//   mcs96_top ──bus──► mt32_gatearray ──0C00-0FFE──► mt32_la32 (window side)
//     ▲ st_tick (mcs96_pacer)              ▲ EXTINT        │
//     │                                    └───────────────┘
//   clk_ctrl 49.152 ═══════════════ mt32_xing ═══════════════ clk_root 24.576
//                                                              ▼
//              mt32_la32 (la32_chip + breverb_chip + mix) ─► mt32_fetch ─► PSRAM
//                                                       └─► hash / I2S
//
// LICENSING PROPERTY. Nothing Roland wrote is in the bitstream. The control
// ROM arrives over the bulk link at boot and lands in a BRAM that synthesises
// with no initialisation data (ROM_E_HEX/ROM_O_HEX are empty here); the PCM
// ROM is in PSRAM, pushed the same way. build/mt32/build_mt32.tcl stages no
// ROM-derived file at all. The user supplies the ROMs at run time, as for the
// sc55 personas.
//
// -----------------------------------------------------------------------------
// CLOCKING
// -----------------------------------------------------------------------------
// The card has two domains and the machine straddles them:
//
//   clk_ctrl 49.152 (XO x2)   MCS-96 + board + front end + pacer, PSRAM
//                             bridge/mux, bulk fill, replayer, telemetry
//   clk_root 24.576 (XO)      LA32 engine, prefetch, BReverb, dacmix, audio
//                             hash, I2S — the crystal-native domain
//
// A single-clock build of this machine could take the engine's 32 kHz
// sample tick from P0.4 — the sample-slot square the gate array generates for
// the CPU, which on the real board is literally the wire the CPU and the LA32
// share. THAT IS NOT POSSIBLE HERE, and not because of the domain crossing:
// the release gate below waits for an engine tick before letting the CPU out
// of reset, so an engine tick derived from the CPU would deadlock. The engine
// therefore runs from a free-running 768-cycle divider on clk_root.
//
// The two 32 kHz clocks are nevertheless PHASE-LOCKED BY CONSTRUCTION, not
// merely rate-matched:
//   * engine tick period = 768 clk_root = 1536 clk_ctrl;
//   * the pacer emits 125 state times per 1536 clk_ctrl (exactly), and P0.4's
//     half period is 62.5 state times, so P0.4's period is 125 state times =
//     1536 clk_ctrl — the same period, exactly, with no rounding term;
//   * the pacer is held at accumulator phase 0 until the CPU is released, and
//     the release itself is aligned to an engine tick.
// So P0.4 and the engine tick start at a fixed offset and keep it forever.
// The offset is a constant of this design; it is not a constant of the real
// MT-32, which is why the mt32 golden is its own thing (see below).
//
// -----------------------------------------------------------------------------
// DETERMINISM
// -----------------------------------------------------------------------------
// The tick divider free-runs from fabric reset, and boot_done tracks the
// RP2040's push length, so a release at boot_done gives an arbitrary
// CPU-vs-tick phase every boot. Engine parameter writes apply mid-tick against
// a TDM burst that renders all 32 slots in the first ~96 MCLK of the tick, so
// that phase decides which tick a boundary write lands in, and the hash
// differs between boots. The release therefore waits for the tick pulse, and
// everything downstream of the release is pinned to that one event:
//
//   1. the CPU/board reset release waits for soc_tick (arstate 1);
//   2. the pacer's `en` is the board's reset release, so the state-time
//      timebase starts at accumulator phase 0 on that same edge;
//   3. MIDI ingestion is counted in STATE TIMES, not fabric cycles: bytes
//      leave the pacing FIFO only on an st_tick, MIDI_GAP_STATES apart;
//   4. in acceptance mode the midi_replayer retires by soc_tick, so the .evt
//      stream is a function of engine ticks alone;
//   5. the replayer's anchor is the LCD sign-on, a firmware event, not a
//      wall-clock delay.
// Gate (c) in sim/mt32top proves it: a 5-point +bootphase sweep collapses to
// one hash.
//
// PSRAM map (halfword addresses; identical to rl_top_cm32l so one RP2040
// pusher serves both personas):
//   0x000000  PCM ROM (512 KB, bit-permuted layout)           [PCM_BASE]
//   0x200000  event slots (6 scenes x 32K words: 4-word header
//             {ev_count LE32, target LE32} + 8-byte events)    [EV_BASE]
//   0xFFFF06  piece-select register in rl_bulk_rx ([2:0] piece, [3] demo, [4] LIVE;
//             reset LIVE).
//   0x700000  CONTROL ROM fill window, decoded here and never stored in PSRAM.
//             One bulk halfword per 16-bit ROM word: word i = {ROM[2i+1],
//             ROM[2i]}, i.e. exactly the even/odd split mt32_gatearray keeps.
//             (a 32-bit-wide control ROM would pack PAIRS of halfwords per
//             word; the board's ROM is a 16-bit bus, so no pairing is
//             needed.)
//
// Telemetry payload (40 bytes, low byte first; fmt 0x33, 0x35 instrumented):
//   [0] 0x33  [1] piece  [2] arstate  [3] res_valid_sticky
//   [4] {signon_sticky,signon}  [5:8] frames_ctrl LE32
//   [9:16] hash LE64 (the push hash until boot_done)  [17:20] injected LE32
//   [21] stuck episodes  [22] stuck pitch-high  [23:26] dbg_ar LE32
//   [27] 0 (pw drops, unused)  [28] MIDI-FIFO drops  [29:30] window-write FIFO
//   overflows LE16  [31] {5'b0, halt, unimpl, wdt} sticky  [32] sweep-race refetches
//   [33] bulk err_cnt  [34:35] bulk wr_cnt LE16  [36] uart ferr  [37] boot_done
//   [38:39] dropped sample ticks LE16
// (bytes 33-37 match the sc55 frames so the RP2040 decoder shares that tail.)
// =============================================================================
`default_nettype none

module rl_top_mt32 #(
    parameter integer TELEM_PERIOD_CLKS = 4_915_200,  // 100 ms @ 49.152
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency in clk_ps cycles: 3 on the card (STA: the
                                                      // pad round trip lands the nibble 1.5 cycles after its launch edge;
                                                      // pairs with the XDC multicycle), 2 in zero-delay sims
    parameter integer PS_INIT_WAIT = 20000,           // PSRAM tPU in clk_ps cycles (>= 150 us); sims shorten it
    // 0 = production telemetry (fmt 0x33, what the firmware expects);
    // 1 = the performance-profiler layout (fmt 0x35). A build with this set
    // is a MEASUREMENT build and must not be shipped.
    parameter bit     TELEM_INSTR = 1'b0,
    // PSRAM latency study: extra clk_ctrl cycles on every PCM-fetch read (0 = off;
    // `-tclargs instr missdelay=N` into a <persona>-missdelay<N>-run dir, never a release)
    parameter integer MEM_MISS_DELAY = 0,
    parameter integer DAC_MODE = 1,                   // 1 = GEN1 (MT-32)
    // C8095-90 on the gen-1 board: 168 state times per A/D conversion.
    parameter integer AD_STATES = 168,
    // State times between MIDI start bits. 31250 baud = 10 bit times = 1280
    // state times; 1288 is the fixture floor — mcs96_sfr's byte-level
    // injector holds inj_act for the full 10 bit times and ignores a strobe
    // while it is up, so a back-to-back 1280 stream loses every second byte.
    // 322 us is 0.6% slow, far inside what a MIDI receiver tolerates.
    parameter integer MIDI_GAP_STATES = 1288
) (
    input  wire        clk24m,

    // bulk link (RP2040-mastered)
    input  wire        bl_clk,
    input  wire        bl_cs,
    input  wire [3:0]  bl_d,

    // service UART (RP2040 UART1; net names are RP2040-centric).
    // uart_rx_i is also the LIVE MIDI path: bytes go through the same pacing
    // FIFO the replayer feeds, so live and acceptance share one ingestion.
    input  wire        uart_rx_i,
    output wire        uart_tx_o,

    // PSRAM pair (2 x APS6404L-SQN, quad-SPI, own pins per chip; LVCMOS18 bank)
    output wire [1:0]  ps_clk,
    output wire [1:0]  ps_ce_n,
    inout  wire [3:0]  ps0_sio,
    inout  wire [3:0]  ps1_sio,

    // I2S (PCM5102A, SCK grounded — no MCLK pin)
    output wire        i2s_bck,
    output wire        i2s_lrck,
    output wire        i2s_din
);

    localparam logic [23:0] PCM_BASE = 24'h000000;
    localparam logic [23:0] EV_BASE  = 24'h200000;
    localparam int          N_PIECES = 6;

    // =========================================================================
    // Clocks + reset: clk_ctrl 49.152 (CPU/board/PSRAM), clk_root 24.576
    // =========================================================================
    wire clk_ctrl, clk_ps, clk_ps_cap, clk_root;
    wire pll_locked, ctrl_rst, root_rst;

    rl_clkgen #(.VCO_MULT(32.0), .SYS_DIV(16), .PS_DIV(8), .PS_CAP_PHASE_DEG(22.5)) u_clkgen (
        .clk_24576_pin(clk24m),
        .clk_sys(clk_ctrl), .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .clk_mclk(clk_root), .clk_aud(),
        .pll_locked(pll_locked), .rst_sys(ctrl_rst), .rst_mclk(root_rst),
        .rst_aud()
    );

    // =========================================================================
    // Push-boot: bulk link -> bl_hi_* (PSRAM regions + the ctlrom window)
    // =========================================================================
    wire        bl_hi_req;
    wire [23:0] bl_hi_addr;
    wire [15:0] bl_hi_wdata;
    logic       bl_hi_ack;
    wire        boot_done;
    wire [7:0]  blk_err_cnt;
    wire [15:0] blk_wr_cnt;
    // Bulk-push content hash: the link has no CRC and no readback, so wr_cnt
    // proving the right COUNT of halfwords arrived says nothing about the
    // bytes. Reported in the hash field while boot_done is low (see below).
    wire [63:0] blk_push_hash;

    wire [6:0]  vol_idx_sys;       // DAC volume register (rl_bulk_rx)
    wire        vol_tgl_sys;
    wire [6:0]  ps_base_sys;       // PSRAM base register (resident map): rl_bulk_rx -> bridge
    wire [1:0]  an_mode_sys;       // vintage output stage register (design/analog-stage.md)
    wire [7:0]  sel_sys;           // piece-select register (rl_bulk_rx 0xFFFF06, reset LIVE)
    wire [9:0]  knob_sys;          // the VOLUME knob's A/D level (rl_bulk_rx 0xFFFF08, reset full scale)
    wire        an_tgl_sys;
    rl_bulk_rx u_bulk (
        .bl_clk(bl_clk), .bl_cs(bl_cs), .bl_d(bl_d),
        .clk(clk_ctrl), .rst(ctrl_rst),
        .bl_hi_req(bl_hi_req), .bl_hi_addr(bl_hi_addr),
        .bl_hi_wdata(bl_hi_wdata), .bl_hi_ack(bl_hi_ack),
        .boot_done(boot_done), .err_cnt(blk_err_cnt), .drop_cnt(),
        .vol_idx(vol_idx_sys), .vol_tgl(vol_tgl_sys), .ps_base(ps_base_sys),
        .an_mode(an_mode_sys), .an_tgl(an_tgl_sys), .sel(sel_sys), .knob(knob_sys),
        .wr_cnt(blk_wr_cnt), .push_hash(blk_push_hash)
    );

    // =========================================================================
    // PSRAM bridge (clk_ctrl clients; the quad-SPI engine runs on clk_ps = 2 x clk_ctrl)
    // =========================================================================
    logic [24:0] br_addr;
    logic [15:0] br_wdata;
    wire  [15:0] br_rdata;
    logic        br_wreq, br_rreq, br_enref;
    wire         br_wflag, br_rflag;

    rl_psram_bridge #(.RD_LAT(PS_RD_LAT), .INIT_WAIT_CLKS(PS_INIT_WAIT)) u_bridge (
        .clock(clk_ctrl), .reset(ctrl_rst),
        .address(br_addr), .base(ps_base_sys),
        .data_in(br_wdata), .data_out(br_rdata),
        .write_request(br_wreq), .read_request(br_rreq),
        .enable_refresh(br_enref),
        .write_flag(br_wflag), .read_flag(br_rflag),
        .refresh_mode(br_refresh_mode), .idle(),
        .wvb_rd_req(1'b0), .wvb_rd_addr(24'd0),
        .wvb_rd_gnt(), .wvb_rd_rvalid(), .wvb_rd_rdata(), .wvb_rd_word(),
        .wvb_wdog_cnt(wvb_wdog_cnt),
        .gsb_rd_req(1'b0), .gsb_rd_addr(23'd0), .gsb_rd_blen(4'd0), .gsb_rd_gnt(), .gsb_rd_rvalid(), .gsb_rd_word(),   // burst port: gs2k only
        .mem_ready(),
        .clk_ps(clk_ps), .clk_ps_cap(clk_ps_cap),
        .ps_clk(ps_clk), .ps_ce_n(ps_ce_n), .ps0_sio(ps0_sio), .ps1_sio(ps1_sio)
    );


    // =========================================================================
    // Control-ROM boot fill (the 0x700000 window; one halfword per 16-bit
    // ROM word — see the map in the header)
    // =========================================================================
    wire         bl_is_ctl = (bl_hi_addr[23:20] == 4'h7);
    logic        crom_we;
    logic [14:0] crom_addr;
    logic [15:0] crom_data;
    always_ff @(posedge clk_ctrl) begin
        crom_we <= 1'b0;
        if (bl_hi_req && !bl_hi_ack && bl_is_ctl) begin
            crom_we   <= 1'b1;
            crom_addr <= bl_hi_addr[14:0];
            crom_data <= bl_hi_wdata;
        end
    end

    // =========================================================================
    // Engine sample tick (clk_root) — free-running 768-cycle divider, and the
    // thing the CPU release is aligned to. See the CLOCKING note in the header
    // for why this is not P0.4.
    // =========================================================================
    logic [9:0] tickcnt;
    logic       tick;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin tickcnt <= '0; tick <= 1'b0; end
        else if (tickcnt == 10'd767) begin tickcnt <= '0; tick <= 1'b1; end
        else begin tickcnt <= tickcnt + 10'd1; tick <= 1'b0; end
    end

    // =========================================================================
    // Autorun / piece FSM (clk_ctrl). State 2 waits for the sign-on: the
    // real machine spends ~899 ms booting before the LCD sign-on, and the
    // replayer's .evt ticks are anchored on that, not on the release.
    // =========================================================================
    logic [3:0]  arstate;
    logic [2:0]  piece;
    logic        brd_run, demo, live;
    logic [23:0] ar_base;
    logic [31:0] ar_count, ar_target;
    logic        sl_req, sl_ack;
    logic [15:0] sl_data;
    logic [1:0]  hb;
    logic [15:0] hdr [0:3];

    logic        soc_tick;      // engine tick, in the ctrl domain (mt32_xing)
    logic        signon;        // LCD sign-on seen (the replayer's anchor)
    logic        hash_valid;
    logic [63:0] hash_lat_ctrl;
    logic [31:0] frames_ctrl;

    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            arstate <= 4'd0; piece <= 3'd0; brd_run <= 1'b0; demo <= 1'b0;
            live <= 1'b0; sl_req <= 1'b0; hb <= 2'd0;
            ar_base <= '0; ar_count <= '0; ar_target <= '0;
        end else case (arstate)
            4'd0: if (boot_done) arstate <= 4'd6;
            4'd6: begin                          // piece-select byte
                sl_req <= 1'b1;
                if (sl_ack) begin
                    sl_req <= 1'b0;
                    piece  <= sl_data[2:0] < 3'(N_PIECES) ? sl_data[2:0] : 3'd0;
                    demo   <= sl_data[3];
                    live   <= sl_data[4];
                    // live: no slot header — arm directly with count/target 0
                    arstate <= sl_data[4] ? 4'd1 : 4'd7; hb <= 2'd0;
                end
            end
            4'd7: begin                          // read the 4-word slot header
                sl_req <= 1'b1;
                if (sl_ack) begin
                    sl_req <= 1'b0;
                    hdr[hb] <= sl_data;
                    hb <= hb + 2'd1;
                    if (hb == 2'd3) arstate <= 4'd1;
                end
            end
            // THE RELEASE GATE. The 768-cycle tick divider free-runs from
            // fabric reset while boot_done tracks the RP2040's push, so an
            // ungated release starts the CPU at an arbitrary tick phase, and
            // the whole render is a function of that phase. Aligning to the
            // tick pulse pins it every boot, and it also quantizes the tb's
            // push-length arbitrariness, so sim and hardware land on the same
            // alignment by construction.
            4'd1: if (!hash_valid && soc_tick) begin
                ar_base   <= EV_BASE + {6'b0, piece, 15'd4};
                ar_count  <= live ? 32'd0 : {hdr[1], hdr[0]};
                ar_target <= live ? 32'd0 : {hdr[3], hdr[2]};
                brd_run   <= 1'b1;               // CPU out of reset HERE
                arstate   <= 4'd2;
            end
            4'd2: if (signon) arstate <= 4'd3;   // ~899 ms of firmware boot
            4'd3: if (hash_valid) arstate <= 4'd4;
            4'd4: begin                          // done: loop in demo mode
                brd_run <= 1'b0;                 // full machine re-boot per loop
                arstate <= demo ? 4'd1 : 4'd5;
            end
            4'd5: ;                              // idle done
            default: arstate <= 4'd0;
        endcase
    end

    // Board reset release, one cycle behind brd_run so the release edge is a
    // plain clk_ctrl register (mt32_board takes an async-asserted rst_n).
    logic brd_rst_n;
    always_ff @(posedge clk_ctrl) brd_rst_n <= !ctrl_rst && brd_run;
    wire  brd_rst = ~brd_rst_n;

    // =========================================================================
    // State-time pacer: 49.152 MHz * 125/1536 = 4.000000 M
    // state times/s, exactly — the MT-32's 12.000 MHz crystal / 3.
    // `en` is the board's own reset release, so the accumulator is frozen at
    // phase 0 until the CPU starts: the state-time grid, the engine tick grid
    // and the instruction stream all begin on the same edge.
    // =========================================================================
    wire st_tick;
    // TURBO BOOT (live only): one state time per clk_ctrl until the LCD
    // sign-on — the ready signal the LED gates on. The firmware's boot is
    // dominated by state-time-calibrated delay loops (traced),
    // and every peripheral rides the same grid, so the whole boot compresses
    // ~12x coherently. The engine's 32 kHz tick is clock-derived (not
    // pacer-derived): no frame flood, nothing to drop. Acceptance (!live)
    // never turbos — the sign-on-anchored goldens stand.
    wire pace_turbo = live && !signon_sticky && brd_rst_n;
    mcs96_pacer #(.ADD_NUM(125), .ACC_DEN(1536)) u_pacer (
        .clk(clk_ctrl), .rst_n(~ctrl_rst), .en(brd_rst_n),
        .turbo(pace_turbo), .st_tick(st_tick)
    );

    // =========================================================================
    // The board: mcs96_top + gate array (ROM/SRAM BRAM, panel, LCD, MIDI)
    // =========================================================================
    wire        lcd_v, lcd_ctrl;
    wire [7:0]  lcd_byte;
    wire        la32_v, la32_we;
    wire [15:0] la32_addr;
    wire [7:0]  la32_wdata, la32_rdata;
    wire        unm_v, unm_we, unm_size;
    wire [15:0] unm_addr, unm_wdata;
    wire        wdir_v;
    wire [15:0] wdir_addr;
    wire        wdir_we;
    wire [5:0]  bank_latch;
    wire [7:0]  so_latch;
    wire        p0_sample_clk, wdt_reset;
    wire        dbg_unimpl, dbg_halt;
    wire        fe_int;
    logic       mi_stb;
    logic [7:0] mi_byte;

    wire [31:0] b_st_cycles;   // charged Intel state times (see the throttle)


    // -------------------------------------------------------------------------
    // STATE-TIME THROTTLE — the other half of the bus_stall handoff
    // -------------------------------------------------------------------------
    // The pacer fixes the PERIPHERALS' timebase. Nothing in it fixes the CPU's:
    // mcs96_core retires at fabric speed, and at 49.152 MHz that is about four
    // times a real MT-32. Unthrottled, the LCD sign-on lands at ~220 ms
    // instead of 899 ms.
    //
    // The rule: hold bus_rdy low while the core
    // has charged more state times than have been paid
    // (`debt = st_paid < st_cycles`), with the free-running pacer as the
    // payer — the only degree of freedom is WHERE the ticks
    // come from, not whether the CPU is allowed to outrun them. The result is
    // an MCS-96 executing at 4.000000 M state times/s, i.e. Intel's 12.000 MHz
    // part, out of a 49.152 MHz fabric clock, with all the headroom spent as
    // stall rather than as speed.
    //
    // st_cycles is a free-running 32-bit architectural counter (§8) and wraps
    // every ~18 minutes, so the comparison is a wrap-safe SIGNED difference,
    // never a magnitude compare.
    logic [31:0] st_paid;
    always_ff @(posedge clk_ctrl) begin
        if (brd_rst)      st_paid <= 32'd0;
        else if (st_tick) st_paid <= st_paid + 32'd1;
    end
    wire bus_stall = ($signed(b_st_cycles - st_paid) > 32'sd0);

    mt32_board #(
        .ROM_E_HEX  (""),          // NO Roland data in the bitstream: the ROM
        .ROM_O_HEX  (""),          // arrives over the bulk link (crom_* below)
        .SRAM_FILL  (8'h00),
        .AD_STATES  (AD_STATES),
        .HAS_LA32   (1'b1)
    ) u_board (
        .clk           (clk_ctrl),
        .ach7_level    (knob_sys),     // the VOLUME knob (rl_bulk_rx register 0xFFFF08)
        .rst_n         (brd_rst_n),
        .st_tick       (st_tick),
        .bus_stall     (bus_stall), // the state-time throttle, above
        .crom_we       (crom_we),
        .crom_addr     (crom_addr),
        .crom_data     (crom_data),
        .sw_col0       (8'hFF),     // panel: every button released
        .sw_col1       (8'hFF),
        .ser_rx_stb    (mi_stb),
        .ser_rx_byte   (mi_byte),
        .la32_int      (fe_int),
        .bank_latch    (bank_latch),
        .so_latch      (so_latch),
        .lcd_v         (lcd_v),
        .lcd_ctrl      (lcd_ctrl),
        .lcd_byte      (lcd_byte),
        .la32_v        (la32_v),
        .la32_we       (la32_we),
        .la32_addr     (la32_addr),
        .la32_wdata    (la32_wdata),
        .la32_rdata    (la32_rdata),
        .unm_v         (unm_v),
        .unm_addr      (unm_addr),
        .unm_we        (unm_we),
        .unm_size      (unm_size),
        .unm_wdata     (unm_wdata),
        .wdir_v        (wdir_v),
        .wdir_addr     (wdir_addr),
        .wdir_we       (wdir_we),
        .p0_sample_clk (p0_sample_clk),
        .wdt_reset     (wdt_reset),
        .dbg_unimpl    (dbg_unimpl),
        .dbg_halt      (dbg_halt),
        .st_cycles     (b_st_cycles)
    );

    // =========================================================================
    // LCD SIGN-ON DETECTOR
    // =========================================================================
    // The replayer's anchor is the firmware's own statement that it has
    // finished booting: the sign-on it draws on the panel.
    //
    // THE RULE. The gate array's LCD port is a 20-byte FIFO at 0300 flushed by
    // a control write at 0380. The MT-32 v1.07 boot draws, in
    // order: "** Roland", " MT-32 ** " at ~37.9 ms, then at ~899 ms the idle
    // screen in three flushes — "1 2 3 4 5 ", then "R <cg>vol:", then " 50".
    // The detector watches the DATA byte stream for the ASCII sequence
    // 'v','o','l',':' (76 6F 6C 3A) and latches on the CONTROL write that
    // flushes it, i.e. the second of those three. The matcher resets at every
    // flush, so it cannot span frames; "Roland" contains 'o','l' but never
    // 'v','o','l', and no earlier frame carries "vol:" at all.
    //
    // This is a claim about ONE control ROM. A different ROM version (or a
    // CM-32L) draws a different sign-on and needs its own rule — which is why
    // the LCD stream is summarised in dbg_boot (last byte + flush count, read
    // by the tb):
    // a machine that boots to a different screen shows a plausible count and a
    // plausible last byte with signon low, and that is enough to write the new
    // rule from a telemetry capture alone.
    logic [2:0] sg;
    logic [6:0] lcd_cnt;
    logic [7:0] lcd_last;
    logic       signon_sticky;
    always_ff @(posedge clk_ctrl) begin
        if (brd_rst) begin
            sg <= 3'd0; signon <= 1'b0;
        end else if (lcd_v) begin
            if (!lcd_ctrl) begin
                case (sg)
                    3'd0: sg <= (lcd_byte == 8'h76) ? 3'd1 : 3'd0;   // 'v'
                    3'd1: sg <= (lcd_byte == 8'h6F) ? 3'd2 :
                                (lcd_byte == 8'h76) ? 3'd1 : 3'd0;   // 'o'
                    3'd2: sg <= (lcd_byte == 8'h6C) ? 3'd3 :
                                (lcd_byte == 8'h76) ? 3'd1 : 3'd0;   // 'l'
                    3'd3: sg <= (lcd_byte == 8'h3A) ? 3'd4 :
                                (lcd_byte == 8'h76) ? 3'd1 : 3'd0;   // ':'
                    default: sg <= (lcd_byte == 8'h76) ? 3'd1 : 3'd4;
                endcase
            end else begin
                if (sg == 3'd4) signon <= 1'b1;
                sg <= 3'd0;
            end
        end
    end
    // `signon` above is RUN-SCOPED because it gates the replayer's anchor, and
    // a demo-loop re-arm must re-wait for the next boot. But the counters --
    // and a sticky copy of the flag -- must NOT reset per run: at arstate 5
    // the board is back in reset and anything run-scoped reads zero, which
    // would hide whether the machine ever booted at all. On hardware the
    // telemetry frame is the only window into the machine, so the
    // diagnostic copy survives.
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            lcd_cnt <= '0; lcd_last <= '0; signon_sticky <= 1'b0;
        end else begin
            if (signon) signon_sticky <= 1'b1;
            if (lcd_v) begin
                lcd_last <= lcd_byte;
                lcd_cnt  <= lcd_cnt + 7'd1;
            end
        end
    end
    wire [15:0] dbg_boot = {signon_sticky, lcd_cnt, lcd_last};

    // =========================================================================
    // LA32 front end (clk_ctrl) — the CPU's 0C00-0FFE window into engine
    // parameter writes. Held off by pw_hold when the crossing FIFO is full.
    // =========================================================================
    logic        fe_pwv;
    logic [4:0]  fe_pws;
    logic [3:0]  fe_pwr;
    logic [15:0] fe_pwd;
    wire         pw_full;
    logic [31:0] x_amp, x_cut, x_act;
    wire [15:0]  fe_job_ovf, fe_evq_ovf;

    /* verilator lint_off UNUSEDSIGNAL */
    wire        f_unk_v, f_unk_we;
    wire [15:0] f_unk_addr, f_evq_lvl;
    wire [7:0]  f_unk_data;
    wire [31:0] f_ev_amp, f_ev_cut, f_ev_end, f_st_reads, f_pcm_port1;
    /* verilator lint_on UNUSEDSIGNAL */

    // LA32-wrapper telemetry counters and the wrapper's fetch channel
    wire [15:0] la32d_wfifo_ovf, la32d_st_dry, la32d_tick_drop, la32d_race_retry;
    wire [15:0] la32d_frame_rep;
    wire [7:0]  la32d_stuck_dur, la32d_stuck_pith, la32d_stuck_ep;
    wire [4:0]  la32d_stuck_slot;
    wire [31:0] la32d_st_reads;
    wire [7:0]  la32d_tick_defer;         // instrumented-build taps (pruned
    wire        la32d_busy;               // when TELEM_INSTR=0)
    wire        br_refresh_mode;
    wire [7:0]  wvb_wdog_cnt;
    logic [7:0] pw_hold_cnt;

    // The LA32 wrapper owns the window (instantiated in the engine section
    // below, where the fetch channel lives); xing's pw lane idles and the
    // frontend-shaped telemetry maps to the wrapper's counters.
    assign fe_pwv  = 1'b0;
    assign fe_pws  = 5'd0;
    assign fe_pwr  = 4'd0;
    assign fe_pwd  = 16'd0;
    assign fe_job_ovf = la32d_wfifo_ovf;
    assign fe_evq_ovf = la32d_st_dry;
    assign f_unk_v = 1'b0; assign f_unk_we = 1'b0;
    assign f_unk_addr = 16'd0; assign f_unk_data = 8'd0;
    assign f_evq_lvl = 16'd0;
    assign f_ev_amp = 32'd0; assign f_ev_cut = 32'd0;
    assign f_ev_end = 32'd0; assign f_pcm_port1 = 32'd0;
    assign f_st_reads = la32d_st_reads;
    assign x_amp = 32'd0; assign x_cut = 32'd0; assign x_act = 32'd0;
    always_comb pw_hold_cnt = 8'd0;

    // =========================================================================
    // Domain crossing (mt32_xing): parameter writes ctrl -> root, status and
    // the sample tick root -> ctrl. Depth 6 (64 entries): the producer here is
    // the front end's job sequencer at up to one write per clk_ctrl cycle,
    // draining at one per clk_root cycle — half the rate — and a KEYON job
    // alone is 8 writes.
    // =========================================================================
    logic        e_pwv;
    logic [4:0]  e_pws;
    logic [3:0]  e_pwr;
    logic [15:0] e_pwd;
    wire [31:0]  amp_irq, cut_irq, active_vec;
    wire         out_valid;

    mt32_xing #(.PW_LOG2DEPTH(6)) u_xing (
        .clk_soc(clk_ctrl), .rst_soc(brd_rst),
        .soc_pw_valid(fe_pwv), .soc_pw_slot(fe_pws),
        .soc_pw_reg(fe_pwr), .soc_pw_data(fe_pwd),
        .soc_pw_full(pw_full),
        // The front end issues its own ER_AMP_ACK/ER_CUT_ACK writes through
        // the parameter port, so the xing's W1C serializer is idle.
        .soc_clr_amp(32'd0), .soc_clr_cut(32'd0),
        .soc_amp_irq(x_amp), .soc_cut_irq(x_cut), .soc_active(x_act),
        .soc_tick(soc_tick),
        .soc_fw_req_valid(1'b0), .soc_fw_req_ready(), .soc_fw_we(1'b0),
        .soc_fw_addr(24'd0), .soc_fw_wdata(16'd0),
        .soc_fw_resp_valid(), .soc_fw_resp_data(), .soc_fw_resp_pop(1'b1),
        .clk_mclk(clk_root), .rst_mclk(root_rst),
        .eng_pw_valid(e_pwv), .eng_pw_slot(e_pws),
        .eng_pw_reg(e_pwr), .eng_pw_data(e_pwd),
        .eng_pw_hold(1'b0),
        .eng_amp_irq(amp_irq), .eng_cut_irq(cut_irq), .eng_active(active_vec),
        .eng_tick(out_valid),
        .mclk_fw_req_valid(), .mclk_fw_req_ready(1'b0), .mclk_fw_we(),
        .mclk_fw_addr(), .mclk_fw_wdata(),
        .mclk_fw_resp_valid(1'b0), .mclk_fw_resp_data(16'd0),
        .mclk_fw_resp_pop()
    );

    // =========================================================================
    // MIDI ingestion — ONE tick-locked path for both modes
    // =========================================================================
    // Acceptance: midi_replayer retires .evt events by engine tick (soc_tick),
    // anchored on the LCD sign-on.
    // Live: bytes off the service UART.
    // Both push into the same 64-deep pacing FIFO, and the FIFO is drained
    // only on st_tick, MIDI_GAP_STATES state times apart. That is what makes
    // the injection instants a function of the state-time grid alone — and the
    // grid starts at the release edge — so nothing about a byte's arrival in
    // fabric time can reach the render. It is also what makes the stimulus
    // honest: the real machine receives MIDI at 31250 baud, so an 11-byte
    // SysEx takes 3.5 ms to arrive and a 3-byte note-on takes 1 ms, and the
    // firmware sees them spread out exactly as on a real MIDI cable.
    // =========================================================================
    wire        rx_valid;
    wire [7:0]  rx_byte;

    logic        mr_req, mr_ack;
    logic [23:0] mr_addr;
    logic [15:0] mr_data;
    wire         mr_midi_v;
    wire [7:0]   mr_midi_b;
    wire [31:0]  injected;

    midi_replayer u_replay (
        .clk(clk_ctrl), .rst_n(brd_rst_n & signon),
        .base_addr(ar_base), .ev_count(ar_count),
        .retire(soc_tick),
        .uart_wr(mr_midi_v), .uart_wdata(mr_midi_b),
        .rd_req(mr_req), .rd_addr(mr_addr), .rd_data(mr_data), .rd_ack(mr_ack),
        .dbg_injected(injected)
    );

    localparam int MQD = 64;
    logic [7:0] mq [0:MQD-1];
    logic [6:0] mq_wp, mq_rp;
    wire        mq_empty = (mq_wp == mq_rp);
    wire        mq_full  = (mq_wp[5:0] == mq_rp[5:0]) && (mq_wp[6] != mq_rp[6]);
    logic [7:0] mq_drop;

    // ext (live UART) byte skid; the replayer has priority
    logic       ext_pend;
    logic [7:0] ext_pend_b;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) ext_pend <= 1'b0;
        else if (rx_valid) begin ext_pend <= 1'b1; ext_pend_b <= rx_byte; end
        else if (ext_pend && !mr_midi_v && !mq_full) ext_pend <= 1'b0;
    end
    wire       ext_fire = ext_pend && !mr_midi_v && !mq_full;
    wire       mq_push  = (mr_midi_v && !mq_full) || ext_fire;
    wire [7:0] mq_din   = mr_midi_v ? mr_midi_b : ext_pend_b;

    always_ff @(posedge clk_ctrl) begin
        if (brd_rst) begin
            mq_wp <= '0; mq_drop <= '0;
        end else begin
            if (mq_push) begin
                mq[mq_wp[5:0]] <= mq_din;
                mq_wp <= mq_wp + 7'd1;
            end
            // Two ways a byte can be lost, both counted here and both
            // FAILURES in the acceptance gate: the pacing FIFO was full when
            // the replayer produced, or a live UART byte arrived while the
            // 1-deep ext skid still held the previous one (the RP2040 can
            // deliver at 1 Mbaud; MIDI is 31250 baud, so this only fires if
            // the sender ignores the drain rate).
            if (((mr_midi_v && mq_full) || (rx_valid && ext_pend))
                && mq_drop != 8'hFF)
                mq_drop <= mq_drop + 8'd1;
        end
    end

    logic [11:0] mi_gap;
    always_ff @(posedge clk_ctrl) begin
        mi_stb <= 1'b0;
        if (brd_rst) begin
            mq_rp <= '0; mi_gap <= '0; mi_byte <= '0;
        end else if (st_tick) begin
            if (mi_gap != 12'd0) mi_gap <= mi_gap - 12'd1;
            else if (!mq_empty) begin
                mi_stb  <= 1'b1;
                mi_byte <= mq[mq_rp[5:0]];
                mq_rp   <= mq_rp + 7'd1;
                mi_gap  <= 12'(MIDI_GAP_STATES);
            end
        end
    end

    // injected snapshot at the hash latch (the live counter wipes with the
    // replayer when the board drops back into reset)
    logic [23:0] inj_lat;
    logic        hv_d;
    always_ff @(posedge clk_ctrl) begin
        hv_d <= hash_valid;
        if (ctrl_rst) inj_lat <= '0;
        else if (hash_valid && !hv_d) inj_lat <= injected[23:0];
    end
    // Instrument parity with rl_top_cm32l — [26]=stuck duration (1/8 s,
    // session max), [25]=its slot, [24:23]=frame repeats.
    wire [31:0] dbg_ar = {la32d_stuck_dur, {3'b000, la32d_stuck_slot}, la32d_frame_rep};

    // =========================================================================
    // Engine + prefetch + PCM fetch + reverb + dacmix (clk_root)
    // =========================================================================

    wire        creq_v, creq_r, crsp_v, crsp_p;
    wire [23:0] caddr;
    wire [15:0] crsp_d;

    // the LA32 wrapper below drives creq/crsp and mixes internally; xing's
    // engine-side irq/active lanes idle at zero
    assign amp_irq = 32'd0; assign cut_irq = 32'd0;
    assign active_vec = 32'd0;

    wire        mt_req, mt_we;
    logic       mt_ack;
    wire [23:0] mt_addr;
    wire [15:0] mt_wdata;
    logic [15:0] mt_rdata;

    mt32_fetch u_fetch (
        .clk_sys(clk_ctrl), .rst_sys(ctrl_rst),
        .mt_req(mt_req), .mt_we(mt_we), .mt_addr(mt_addr),
        .mt_wdata(mt_wdata), .mt_rdata(mt_rdata), .mt_ack(mt_ack),
        .clk_mclk(clk_root), .rst_mclk(root_rst),
        .pcm_req_valid(creq_v), .pcm_req_ready(creq_r), .pcm_addr(caddr),
        .pcm_resp_valid(crsp_v), .pcm_resp_data(crsp_d), .pcm_resp_pop(crsp_p),
        .fw_req_valid(1'b0), .fw_req_ready(), .fw_we(1'b0),
        .fw_addr(24'd0), .fw_wdata(16'd0),
        .fw_resp_valid(), .fw_resp_data(), .fw_resp_pop(1'b1)
    );

    wire signed [15:0] mix_l, mix_r;

    mt32_la32 #(
        .GEN2     (DAC_MODE == 2),
        .CM32L    (DAC_MODE == 2),
        .PCM_BASE (PCM_BASE)
    ) u_la32 (
        .clk_ctrl (clk_ctrl), .ctrl_rst (ctrl_rst),
        .cw_v     (la32_v),  .cw_we (la32_we),
        .cw_addr  (la32_addr), .cw_wdata (la32_wdata),
        .cw_rdata (la32_rdata),
        .aux_v    (unm_v), .aux_we (unm_we),
        .aux_addr (unm_addr), .aux_wdata (unm_wdata[7:0]),
        .so_rev_bank (so_latch[2:1]),
        .rev_mt32    (1'b0),
        .la32_int (fe_int),
        .clk_root (clk_root), .root_rst (root_rst),
        .tick     (tick),
        .pcm_req_valid (creq_v), .pcm_req_ready (creq_r),
        .pcm_addr      (caddr),
        .pcm_resp_valid(crsp_v), .pcm_resp_data (crsp_d),
        .pcm_resp_pop  (crsp_p),
        .out_valid (out_valid),
        .mix_l (mix_l), .mix_r (mix_r),
        .dbg_wfifo_ovf (la32d_wfifo_ovf),
        .dbg_st_reads  (la32d_st_reads),
        .dbg_st_dry    (la32d_st_dry),
        .dbg_tick_drop (la32d_tick_drop),
        .dbg_race_retry(la32d_race_retry),
        .dbg_frame_rep (la32d_frame_rep),
        .dbg_stuck_dur (la32d_stuck_dur),
        .dbg_stuck_slot(la32d_stuck_slot),
        .dbg_stuck_pith(la32d_stuck_pith),
        .dbg_stuck_ep  (la32d_stuck_ep),
        .dbg_tick_defer(la32d_tick_defer),
        .dbg_busy      (la32d_busy)
    );

    wire        aud_tick = out_valid;
    wire signed [15:0] aud_l = mix_l;
    wire signed [15:0] aud_r = mix_r;

    // =========================================================================
    // Acceptance hash (clk_root) + the ctrl-domain latch
    // =========================================================================
    wire [63:0] hash;
    wire [31:0] frames;

    // Anchored at the first nonzero sample: the silent boot prefix's length
    // (here ~899 ms of firmware boot, and it can shift by a tick between sim
    // and hardware at the CDC) never enters the fold, so tb hashes are valid
    // hardware references.
    logic heard;
    always_ff @(posedge clk_root) begin
        if (root_rst) heard <= 1'b0;
        else if (out_valid && ((mix_l | mix_r) != 16'd0)) heard <= 1'b1;
    end
    wire hash_clear = !heard && !(out_valid && ((mix_l | mix_r) != 16'd0));

    audio_hash u_hash (
        .clk(clk_root), .rst_n(~root_rst), .clear(hash_clear),
        .samp_tick(out_valid), .samp_n(2'd1),
        .samp_l0({{16{mix_l[15]}}, mix_l}), .samp_r0({{16{mix_r[15]}}, mix_r}),
        .samp_l1(32'd0), .samp_r1(32'd0),
        .hash(hash), .frame_count(frames)
    );

    // Always-on audio capture stream: the same frames the hash sees, packetised
    // for rl_uart (interleaved with telemetry). Pure observer.
    wire [7:0] cap_byte;
    wire       cap_valid, cap_boundary, cap_ready;
    // Vintage output stage (rl_analog_stage, in the I2S clock domain, below):
    // its outputs, and the capture tap select (register bit 1).
    wire signed [15:0] st_l, st_r;
    wire st_valid, st_post_tgl, st_en, st_tap;
    rl_audio_stream u_cap (
        .aclk(clk_root), .arst(root_rst),
        .atick(st_tap ? st_valid : out_valid), .al(st_tap ? st_l : mix_l), .ar(st_tap ? st_r : mix_r),
        .sclk(clk_ctrl), .srst(ctrl_rst),
        .s_byte(cap_byte), .s_valid(cap_valid), .s_ready(cap_ready),
        .s_boundary(cap_boundary), .overrun_cnt()
    );

    // Front-panel display stream: the control CPU's LCD port writes (mt32_board lcd_*),
    // packetised (0xA9) by rl_disp_stream and merged with the capture packets
    // at packet granularity (rl_aux_mux) for rl_uart. Pure observer.
    wire [7:0] dsp_byte, aux_byte;
    wire       dsp_valid, dsp_boundary, dsp_ready;
    wire       aux_valid, aux_boundary, aux_ready;
    rl_disp_stream #(.CLK_HZ(49_152_000)) u_disp (
        .clk(clk_ctrl), .rst(ctrl_rst),
        .dv(lcd_v), .drs(!lcd_ctrl), .ddata(lcd_byte),
        .s_byte(dsp_byte), .s_valid(dsp_valid), .s_ready(dsp_ready),
        .s_boundary(dsp_boundary), .overrun_cnt()
    );
    rl_aux_mux u_aux (
        .clk(clk_ctrl), .rst(ctrl_rst),
        .a_byte(cap_byte), .a_valid(cap_valid), .a_boundary(cap_boundary), .a_ready(cap_ready),
        .b_byte(dsp_byte), .b_valid(dsp_valid), .b_boundary(dsp_boundary), .b_ready(dsp_ready),
        .m_byte(aux_byte), .m_valid(aux_valid), .m_boundary(aux_boundary), .m_ready(aux_ready)
    );

    // ASYNC_REG on both stages so the placer keeps each synchronizer pair in
    // one slice (report_cdc otherwise flags the pair).
    (* ASYNC_REG = "TRUE" *) logic [31:0] target_root_m, target_root;
    (* ASYNC_REG = "TRUE" *) logic        run_root_m, run_root;
    always_ff @(posedge clk_root) begin
        target_root_m <= ar_target;  target_root <= target_root_m;
        run_root_m    <= brd_run;    run_root    <= run_root_m;
    end
    logic        latched;
    logic [63:0] hash_lat;
    logic [31:0] frames_lat;
    always_ff @(posedge clk_root) begin
        if (!run_root) latched <= 1'b0;
        else if (!latched && target_root != 32'd0 && frames >= target_root) begin
            hash_lat <= hash; frames_lat <= frames; latched <= 1'b1;
        end
    end
    (* ASYNC_REG = "TRUE" *) logic lat_m, lat_c;
    always_ff @(posedge clk_ctrl) begin
        lat_m <= latched; lat_c <= lat_m;
        hash_valid <= lat_c;
        if (lat_c) begin hash_lat_ctrl <= hash_lat; frames_ctrl <= frames_lat; end
    end

    // =========================================================================
    // Audio out, 32 kHz NATIVE: engine frames -> small sync FIFO -> one pop
    // per I2S frame (LRCK = MCLK/768 = exactly the engine rate on the same
    // crystal) -> rl_i2s_tx. Verbatim from rl_top_mt32, priming included.
    // =========================================================================
    logic [31:0] afifo [0:7];
    logic [3:0]  awp, arp;
    logic [7:0]  afifo_drop;
    wire         aempty = (awp == arp);
    wire [3:0]   aocc = awp - arp;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            awp <= '0; afifo_drop <= '0;
        end else if (aud_tick) begin
            if (aocc != 4'd8) begin
                afifo[awp[2:0]] <= {aud_l, aud_r}; awp <= awp + 4'd1;
            end else
                afifo_drop <= afifo_drop + 8'd1;
        end
    end

    wire         frame_tick;
    logic [15:0] y_l, y_r;
    wire [31:0]  afq = afifo[arp[2:0]];

    // 2-frame priming: the engine's tick lands wherever slot processing
    // finishes inside its 768-cycle window, so popping from occupancy 0/1
    // intermittently hits empty-at-pop = a duplicated frame = audible
    // micro-stutter.
    // Clear on root_rst (PLL relock), never on brd_rst — that would click
    // every piece start.
    logic aprimed;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            arp <= '0; aprimed <= 1'b0; y_l <= '0; y_r <= '0;
        end else if (frame_tick) begin
            if (!aprimed) begin
                if (aocc >= 4'd2) aprimed <= 1'b1;
            end else if (!aempty) begin
                y_l <= afq[31:16]; y_r <= afq[15:0];
                arp <= arp + 4'd1;
            end
        end
    end

    // Vintage output stage (design/analog-stage.md): a model of the original
    // unit's analog output path, OFF by default (bit-exact bypass, re-timed
    // only). Register from the bulk link; the capture stream can tap after it.
    rl_analog_stage #(.PERSONA("mt32")) u_stage (
        .clk(clk_root), .reset(root_rst), .frame_tick(frame_tick),
        .in_l(y_l), .in_r(y_r),
        .mode_sys(an_mode_sys), .mode_tgl_sys(an_tgl_sys),
        .out_l(st_l), .out_r(st_r), .out_valid(st_valid), .post_tgl(st_post_tgl),
        .enabled(st_en), .tap_post(st_tap)
    );

    // DAC volume stage: s16 x Q1.15 -> full-slot 32-bit words (unity = the
    // pre-volume {s16, 16'b0} pattern, bit-exact). Volume from the bulk-link
    // register, ramped per frame. The capture stream / hashes tap upstream.
    wire signed [31:0] dac_l, dac_r;
    rl_dac_gain u_gain (
        .clk(clk_root), .reset(root_rst), .frame_tick(frame_tick),
        .sample_l(st_l), .sample_r(st_r),
        .vol_sys(vol_idx_sys), .vol_tgl_sys(vol_tgl_sys),
        .word_l(dac_l), .word_r(dac_r),
        .coef_applied(), .vol_applied()
    );

    rl_i2s_tx u_i2s (                        // defaults = 32 kHz card config
        .mclk(clk_root), .reset(root_rst),
        .sample_l(dac_l), .sample_r(dac_r),
        .bclk(i2s_bck), .lrck(i2s_lrck), .din(i2s_din),
        .frame_tick(frame_tick)
    );

    // =========================================================================
    // PSRAM client mux (clk_ctrl): boot writes > PCM fetch > replayer > slot
    // (flag protocol; the fetch/replayer are req/ack clients)
    // =========================================================================
    typedef enum logic [2:0] { MI, MBW, MFT, MMD, MSL, MFL, MFX } mux_e;
    mux_e mstate;
    logic [7:0] miss_dly_cnt;                 // MEM_MISS_DELAY: injected PCM-fetch wait (state MFX)
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            mstate <= MI; br_wreq <= 1'b0; br_rreq <= 1'b0; br_enref <= 1'b0;
            bl_hi_ack <= 1'b0; mt_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
        end else begin
            bl_hi_ack <= 1'b0; mt_ack <= 1'b0; mr_ack <= 1'b0; sl_ack <= 1'b0;
            br_enref  <= 1'b0;
            case (mstate)
                MI: begin
                    if (bl_hi_req && !bl_hi_ack) begin
                        if (bl_is_ctl) bl_hi_ack <= 1'b1;   // ctlrom window
                        else begin
                            br_addr <= {1'b0, bl_hi_addr}; br_wdata <= bl_hi_wdata;
                            br_wreq <= 1'b1; mstate <= MBW;
                        end
                    end else if (mt_req && !mt_ack) begin
                        br_addr <= {1'b0, mt_addr}; br_wdata <= mt_wdata;
                        if (mt_we) br_wreq <= 1'b1; else br_rreq <= 1'b1;
                        mstate <= MFT;
                    end else if (mr_req && !mr_ack) begin
                        br_addr <= {1'b0, mr_addr};
                        br_rreq <= 1'b1; mstate <= MMD;
                    end else if (sl_req && !sl_ack && arstate == 4'd6) begin
                        // arstate 6 -> the select byte: rl_bulk_rx's register,
                        // answered at once (no PSRAM access)
                        sl_data <= {8'd0, sel_sys}; sl_ack <= 1'b1;
                    end else if (sl_req && !sl_ack) begin
                        // arstate 7 -> slot header word hb of the selected piece
                        br_addr <= {1'b0, EV_BASE + {6'b0, piece, 13'b0, hb}};
                        br_rreq <= 1'b1; mstate <= MSL;
                    end else br_enref <= 1'b1;
                end
                MBW: if (br_wflag) begin
                    br_wreq <= 1'b0; bl_hi_ack <= 1'b1; mstate <= MFL;
                end
                MFT: if (mt_we ? br_wflag : br_rflag) begin
                    br_wreq <= 1'b0; br_rreq <= 1'b0;
                    mt_rdata <= br_rdata;
                    if (MEM_MISS_DELAY != 0 && !mt_we) begin
                        // PSRAM latency study: hold the PCM-fetch ack back
                        miss_dly_cnt <= 8'(MEM_MISS_DELAY - 1); mstate <= MFX;
                    end else begin
                        mt_ack <= 1'b1; mstate <= MFL;
                    end
                end
                MFX: if (miss_dly_cnt != 8'd0) miss_dly_cnt <= miss_dly_cnt - 8'd1;
                     else begin mt_ack <= 1'b1; mstate <= MFL; end
                MMD: if (br_rflag) begin
                    br_rreq <= 1'b0; mr_data <= br_rdata; mr_ack <= 1'b1;
                    mstate <= MFL;
                end
                MSL: if (br_rflag) begin
                    br_rreq <= 1'b0; sl_data <= br_rdata; sl_ack <= 1'b1;
                    mstate <= MFL;
                end
                MFL: if (!br_wflag && !br_rflag) mstate <= MI;
                default: mstate <= MI;
            endcase
        end
    end

    // =========================================================================
    // Telemetry (rl_uart TX @ 49.152; layout in the header)
    // =========================================================================
    wire       tx_busy;
    wire [7:0] rx_ferr_cnt;

    // hash_valid from the FSM is effectively a pulse (the autorun drops
    // brd_run right after latching, which clears the root-domain latch flag).
    // Telemetry needs a sticky "a result has been latched since reset" flag so
    // the 100 ms frames cannot miss the window.
    logic res_valid_sticky;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst)        res_valid_sticky <= 1'b0;
        else if (hash_valid) res_valid_sticky <= 1'b1;
    end

    // Machine-health stickies: a watchdog reset, an unimplemented opcode or a
    // halt on a real-ROM boot is a failure signal, and on
    // hardware this frame is the only place it can show up.
    logic sticky_wdt, sticky_unimpl, sticky_halt;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin
            sticky_wdt <= 1'b0; sticky_unimpl <= 1'b0; sticky_halt <= 1'b0;
        end else begin
            if (wdt_reset)  sticky_wdt    <= 1'b1;
            if (dbg_unimpl) sticky_unimpl <= 1'b1;
            if (dbg_halt)   sticky_halt   <= 1'b1;
        end
    end

    // ---- performance instruments (TELEM_INSTR builds only) ------------------
    // CPU headroom is `bus_stall` integrated: the state-time throttle holds
    // the MCS-96 whenever it is AHEAD of the 4.000 M state-times/s pacer, so
    // stalled cycles / elapsed cycles IS the unused CPU capacity. Engine
    // headroom is the LA32's busy level integrated against its 768-cycle
    // tick. Both are counted in clk_ctrl: busy is level-synchronized from
    // clk_root (a duty ratio survives resampling), the tick crosses as a
    // toggle. The refresh-gap slot reads 0 (the PSRAM refreshes itself).
    wire [15:0] ref_gap_max;
    wire [31:0] perf_clk, perf_stall, perf_busy;
    wire [23:0] perf_tick;
    generate if (TELEM_INSTR) begin : g_perf
        assign ref_gap_max = 16'd0;            // nothing to refresh on the PSRAM
        logic tick_tog;
        always_ff @(posedge clk_root)
            if (root_rst) tick_tog <= 1'b0; else if (tick) tick_tog <= ~tick_tog;
        (* ASYNC_REG = "true" *) logic [2:0] tog_s;
        (* ASYNC_REG = "true" *) logic [1:0] busy_s;
        logic [31:0] clk_q, stall_q, busy_q;
        logic [23:0] tick_q;
        always_ff @(posedge clk_ctrl) begin
            if (ctrl_rst) begin
                tog_s <= '0; busy_s <= '0;
                clk_q <= '0; stall_q <= '0; busy_q <= '0; tick_q <= '0;
            end else begin
                tog_s  <= {tog_s[1:0], tick_tog};
                busy_s <= {busy_s[0], la32d_busy};
                clk_q  <= clk_q + 32'd1;
                if (bus_stall)            stall_q <= stall_q + 32'd1;
                if (busy_s[1])            busy_q  <= busy_q  + 32'd1;
                if (tog_s[2] != tog_s[1]) tick_q  <= tick_q  + 24'd1;
            end
        end
        assign perf_clk = clk_q;   assign perf_stall = stall_q;
        assign perf_busy = busy_q; assign perf_tick  = tick_q;
    end else begin : g_noperf
        assign ref_gap_max = '0;
        assign perf_clk = '0; assign perf_stall = '0;
        assign perf_busy = '0; assign perf_tick = '0;
    end endgenerate

    // muxed AFTER its inputs are declared: forward-referencing a 64-bit wire
    // would infer a 1-bit implicit net and silently truncate the hash.
    wire [63:0] rep_hash = boot_done ? hash_lat_ctrl : blk_push_hash;

    // fmt 0x35 = the INSTRUMENTED performance layout.
    // Firmware contract bytes keep their production positions: [4] bit1
    // signon_sticky (fw-ready), [9:16] push hash, [33] constant (status.c's
    // bulk-err baseline), [37] bit0 boot_done.
    wire [8*40-1:0] telem_instr = {
        fe_job_ovf[15:8], fe_job_ovf[7:0],     // [39:38] LE16 window-write FIFO overflows
        {7'b0, boot_done},                     // [37]
        ref_gap_max[15:8], ref_gap_max[7:0],   // [36:35] LE16 refresh max gap (clk_ctrl)
        wvb_wdog_cnt,                          // [34] aborted PCM reads
        8'h00,                                 // [33] stable (status.c baseline)
        rx_ferr_cnt,                           // [32]
        la32d_tick_defer,                      // [31] ticks that found the chip busy (sat)
        la32d_tick_drop[15:8], la32d_tick_drop[7:0], // [30:29] LE16 dropped ticks
        mq_drop,                               // [28] MIDI pacing-FIFO drops (sat)
        st_paid[23:16], st_paid[15:8], st_paid[7:0],  // [27:25] LE24 pacer state times
        perf_stall[31:24], perf_stall[23:16],
        perf_stall[15:8],  perf_stall[7:0],    // [24:21] LE32 CPU-stalled clk_ctrl cycles
        perf_busy[31:24], perf_busy[23:16],
        perf_busy[15:8],  perf_busy[7:0],      // [20:17] LE32 engine-busy clk_ctrl cycles
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],
                                               // [16:9] LE64
        perf_clk[31:24], perf_clk[23:16],
        perf_clk[15:8],  perf_clk[7:0],        // [8:5] LE32 free-running clk_ctrl
        {6'b0, signon_sticky, signon},         // [4]
        perf_tick[23:16], perf_tick[15:8], perf_tick[7:0], // [3:1] LE24 engine ticks
        8'h35                                  // [0] fmt id
    };

    wire [8*40-1:0] telem_prod = {
        // [39:38]: dropped sample ticks (tick while the LA32 chip was
        // still busy) LE16.
        {la32d_tick_drop[15:8], la32d_tick_drop[7:0]},
        {7'b0, boot_done},                     // [37]
        rx_ferr_cnt,                           // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],     // [35:34] LE16
        blk_err_cnt,                           // [33]
        la32d_race_retry[7:0],                    // [32] sweep-race refetches
        {5'b0, sticky_halt, sticky_unimpl, sticky_wdt},  // [31]
        fe_job_ovf[15:8], fe_job_ovf[7:0],     // [30:29] LE16
        mq_drop,                               // [28]
        pw_hold_cnt,                           // [27]
        dbg_ar[31:24], dbg_ar[23:16],
        dbg_ar[15:8],  dbg_ar[7:0],            // [26:23] LE32
        la32d_stuck_pith,
        la32d_stuck_ep,                           // [22:21] stuck pith/ep
        injected[31:24], injected[23:16],
        injected[15:8],  injected[7:0],        // [20:17] LE32
        rep_hash[63:56], rep_hash[55:48], rep_hash[47:40], rep_hash[39:32],
        rep_hash[31:24], rep_hash[23:16], rep_hash[15:8],  rep_hash[7:0],
                                               // [16:9] LE64
        frames_ctrl[31:24], frames_ctrl[23:16],
        frames_ctrl[15:8],  frames_ctrl[7:0],  // [8:5] LE32
        {6'b0, signon_sticky, signon},         // [4]
        {7'b0, res_valid_sticky},              // [3] sticky (see above)
        {4'b0, arstate},                       // [2]
        {5'b0, piece},                         // [1]
        8'h33                                  // [0] fmt id
    };

    wire [8*40-1:0] telem_payload = TELEM_INSTR ? telem_instr : telem_prod;

    // Fast telemetry during boot: an extra
    // frame every 10 ms from reset until 1 s after the firmware-ready latch,
    // so the RP2040's boot waits (push hash, boot_done, ready) end within
    // 10 ms of the event instead of up to one TELEM_PERIOD; the periodic
    // frame continues underneath and is all that remains afterwards. 4 KB/s
    // on the 4.096 M link while fast.
    localparam integer TELEM_FAST_CLKS = 49152000 / 100;
    localparam integer TELEM_TAIL_CLKS = 49152000;
    reg [$clog2(TELEM_FAST_CLKS)-1:0]   telem_fast_cnt = '0;
    reg [$clog2(TELEM_TAIL_CLKS+1)-1:0] telem_tail_cnt = '0;
    reg                                 telem_fast_tick = 1'b0;
    wire telem_fast = !(signon_sticky && telem_tail_cnt == TELEM_TAIL_CLKS);
    always @(posedge clk_ctrl) begin
        telem_fast_tick <= 1'b0;
        if (ctrl_rst) begin
            telem_fast_cnt <= '0; telem_tail_cnt <= '0;
        end else begin
            if (signon_sticky && telem_tail_cnt != TELEM_TAIL_CLKS) telem_tail_cnt <= telem_tail_cnt + 1'b1;
            if (telem_fast) begin
                if (telem_fast_cnt == TELEM_FAST_CLKS - 1) begin
                    telem_fast_cnt <= '0; telem_fast_tick <= 1'b1;
                end else
                    telem_fast_cnt <= telem_fast_cnt + 1'b1;
            end else
                telem_fast_cnt <= '0;
        end
    end

    rl_uart #(
        .CLK_HZ(49_152_000), .BAUD(4_096_000),
        .TX_PAYLOAD_BYTES(40), .TX_PERIOD_CLKS(TELEM_PERIOD_CLKS)
    ) u_uart (
        .clk(clk_ctrl), .rst(ctrl_rst),
        .uart_rx(uart_rx_i), .uart_tx(uart_tx_o),
        .rx_byte(rx_byte), .rx_valid(rx_valid), .rx_ferr_cnt(rx_ferr_cnt),
        .tx_payload(telem_payload), .tx_trig(telem_fast_tick), .tx_busy(tx_busy),
        .aux_byte(aux_byte), .aux_valid(aux_valid), .aux_boundary(aux_boundary),
        .aux_ready(aux_ready)
    );

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused = tx_busy & pll_locked & p0_sample_clk
                 & unm_size & wdir_v & wdir_we
                 & (|wdir_addr) & (|bank_latch) & (|fe_evq_ovf)
                 & la32d_busy & (|la32d_tick_defer)
                 & br_refresh_mode & (|wvb_wdog_cnt);
    /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
