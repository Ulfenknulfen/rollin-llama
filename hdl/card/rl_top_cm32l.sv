// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_top_cm32l.sv — Rollin' Llama card top, REAL-ROM CM-32L persona ("cm32l").
// =============================================================================
// The SECOND-GENERATION Roland LA machine inside the production card shell.
// Same shell as rl_top_mt32 (rl_clkgen, rl_bulk_rx push-boot, the
// rl_psram_bridge, the crystal-native audio path, rl_uart telemetry) around
// a different machine: ROLAND'S OWN v1.02 CONTROL
// ROM on our MCS-96 in its P8098 8-bit-bus configuration, through Roland's own
// gen-2 board (HG61H15B72F, ONE byte-wide 64 KiB ROM, 32 KiB SRAM, panel, LCD,
// MIDI), through the LA32 register window — 512 CONSECUTIVE bytes here, not
// 1024 even ones — into the same LA32 engine, the CM-32L reverb tables and the
// gen-2 DAC transform.
//
//   bulk link ──► control ROM BRAM (one flat byte-wide 64 KiB array) ─┐
//                                                                     ▼
//   mcs96_top #(BUS16=0) ──bus──► cm32l_gatearray ──0C00-0DFF──► mt32_la32
//     ▲ st_tick (mcs96_pacer)              ▲ EXTINT/P2.2       │ (byte window)
//     │                                    └────────────────────┘
//   clk_ctrl 49.152 ═══════════════ mt32_xing ═══════════════ clk_root 24.576
//                                                              ▼
//     mt32_la32 (la32_chip GEN2 + breverb_chip CM32L + mix) ─► mt32_fetch ─► PSRAM
//                                                        └─► VCA ─► hash / I2S
//
// WHAT IS DIFFERENT FROM mt32, AND WHY (every one of them is measured):
//
//   1. cm32l_board instead of mt32_board: BUS16 = 0, one 64 KiB ROM instead of
//      an even/odd pair, CCB read from 2018H in the reset sequence, AD_STATES
//      88 (P8098) instead of 168, and a word access is two byte bus beats.
//   2. The byte-wide LA32 window (GEN2 in mt32_la32). The LA32 is the SAME
//      chip with the same 512 registers; only the bus under it changed, so
//      `w_reg = w_off[8:0]` instead of `w_off[9:1]` is the whole of it. A
//      CPU word store into the window is two register writes at r and r+1.
//   3. GEN2/CM32L reverb personality: the gen-2 table set and mode-0
//      geometry.
//   4. DAC_MODE = 2 (GEN2): the gen-2 output bit shuffle, no second-stage
//      conversion.
//
// AND ONE THING THAT IS THIS FILE'S OWN: THE VCA. See the block comment at the
// gain stage below. The gen-2 machine's master volume is not purely digital;
// the control ROM keeps 8 amplitude units (3.01 dB) of headroom the MT-32
// gives away and hands them to an analogue VCA driven by PWM duty. v1.02 parks
// that duty at 45H = 69 and holds it. THE DUTY IS AN ATTENUATION, NOT A GAIN:
// the firmware's own volume sweep runs it 255 (silent) to 0 (wide open) as a
// straight line in the volume setting, and the gain law implemented here --
// (250 - duty)/250 -- is what Roland's clamped amplitude table says the VCA
// has to supply, fitted to 0.1 dB rms. mt32 has no such stage.
//
// LICENSING PROPERTY. Nothing Roland wrote is in the bitstream. The control
// ROM arrives over the bulk link at boot and lands in a BRAM that synthesises
// with no initialisation data (ROM_HEX is empty here); the two 512 KiB PCM
// banks are in PSRAM, pushed the same way. build/cm32l/build_cm32l.tcl
// stages no ROM-derived file at all. The user supplies the ROMs at run time,
// as for the other personas.
//
// -----------------------------------------------------------------------------
// CLOCKING
// -----------------------------------------------------------------------------
// The card has two domains and the machine straddles them:
//
//   clk_ctrl 49.152 (XO x2)   MCS-96 + board + front end + pacer, PSRAM
//                             bridge/mux, bulk fill, replayer, telemetry
//   clk_root 24.576 (XO)      LA32 engine, prefetch, BReverb, dacmix, the VCA
//                             gain, audio hash, I2S — the crystal-native domain
//
// A single-clock build of this machine could take the engine's 32 kHz
// sample tick from P0.4 — the sample-slot square the gate array generates for
// the CPU, which on the real board is literally the wire the CPU and the LA32
// share (on this board 16.384 MHz / 512 rather than the gen-1 32.768 MHz /
// 1024; the same 32 kHz and the same 62.5 state times per half period). THAT
// IS NOT POSSIBLE HERE, and not because of the domain crossing: the release
// gate below waits for an engine tick before letting the CPU out of reset, so
// an engine tick derived from the CPU would deadlock. The engine therefore
// runs from a free-running 768-cycle divider on clk_root.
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
// CM-32L, which is why the cm32l golden is its own thing (see below).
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
//      wall-clock delay, and the pacing FIFO's DRAIN is armed a fixed number
//      of engine ticks after that anchor (see THE MIDI ARM below; the
//      release gate does not reach this event);
//   6. the VCA gain is measured on the STATE-TIME grid and handed to the audio
//      domain by a toggle handshake, so it too is a function of the release
//      edge and not of fabric phase.
// Gate (c) in sim/cm32ltop proves it: a 5-point +bootphase sweep collapses to
// one hash.
//
// PSRAM map (halfword addresses; identical to rl_top_mt32 so one RP2040
// pusher serves both personas):
//   0x000000  PCM ROM (CM-32L: 1 MB = BOTH 512 KiB banks, bit-permuted
//             layout, contiguous — an 8-bit page byte reaches sample 522240
//             and the 19-bit ER_PCM_BASE/HI pair spans all of it) [PCM_BASE]
//   0x200000  event slots (6 scenes x 32K words: 4-word header
//             {ev_count LE32, target LE32} + 8-byte events)        [EV_BASE]
//   0xFFFF06  piece-select register in rl_bulk_rx ([2:0] piece, [3] demo, [4] LIVE;
//             reset LIVE).
//   0x700000  CONTROL ROM fill window, decoded here and never stored in PSRAM.
//             One bulk halfword per PAIR of ROM bytes: word i = {ROM[2i+1],
//             ROM[2i]}. cm32l_gatearray's ROM is ONE FLAT BYTE-WIDE ARRAY
//             (there is no even/odd split on this board), so the fill writes
//             rom[2i] and rom[2i+1] from the two halves of each halfword —
//             which makes the wire format bit-identical to mt32's and lets
//             the same pusher serve both personas.
//
// Telemetry payload (40 bytes, low byte first; fmt 0x34, 0x36 instrumented,
// 0x33 is mt32):
//   [0] 0x34  [1] piece  [2] arstate  [3] res_valid_sticky
//   [4] {signon_sticky,signon}  [5:8] frames_ctrl LE32
//   [9:16] hash LE64 (the push hash until boot_done)  [17:20] injected LE32
//   [21] stuck episodes  [22] stuck pitch-high  [23:26] dbg_ar LE32
//   [27] LA32 live wedge probe  [28] MIDI-FIFO drops
//   [29:30] window-write FIFO overflows LE16  [31] {5'b0, halt, unimpl, wdt} sticky
//   [32] VCA DUTY (the PWM duty this machine is currently running its analogue
//        volume control at; 45H = 69 = 27.1 % is v1.02 parked, and it is the
//        LAST NONZERO value — sticky across the board's own reset, like the
//        sign-on flag, because at arstate 5 anything run-scoped reads zero and
//        that would hide a mute card rather than show one)
//   [33] bulk err_cnt  [34:35] bulk wr_cnt LE16  [36] uart ferr  [37] boot_done
//   [38:39] window writes of a pitch >= F000, LE16 (v1.02's one-shot-end
//        arm re-keys the slot it just tore down; see the counter below)
// (bytes 33-37 match the sc55 and mt32 frames so the RP2040 decoder shares
// that tail.)
// =============================================================================
`default_nettype none

module rl_top_cm32l #(
    parameter integer TELEM_PERIOD_CLKS = 4_915_200,  // 100 ms @ 49.152
    parameter integer PS_RD_LAT = 3,                  // PSRAM read-capture latency in clk_ps cycles: 3 on the card (STA: the
                                                      // pad round trip lands the nibble 1.5 cycles after its launch edge;
                                                      // pairs with the XDC multicycle), 2 in zero-delay sims
    parameter integer PS_INIT_WAIT = 20000,           // PSRAM tPU in clk_ps cycles (>= 150 us); sims shorten it
    // 0 = production telemetry (fmt 0x34, what the firmware expects);
    // 1 = the performance-profiler layout (fmt 0x36). A build with this set
    // is a MEASUREMENT build and must not be shipped.
    parameter bit     TELEM_INSTR = 1'b0,
    // PSRAM latency study: extra clk_ctrl cycles on every PCM-fetch read (0 = off;
    // `-tclargs instr missdelay=N` into a <persona>-missdelay<N>-run dir, never a release)
    parameter integer MEM_MISS_DELAY = 0,
    parameter integer DAC_MODE = 2,                   // 2 = GEN2 (CM-32L)
    // P8098 on the new board: 88 state times per A/D conversion (AO p.1-36),
    // against the 809X-90's 168.
    parameter integer AD_STATES = 88,
    // The front-panel volume knob's A/D level
    // comes from rl_bulk_rx's register 0xFFFF08 (knob_sys, reset full scale =
    // vol:100). NOTE what this knob means
    // on THIS machine: the control ROM turns it into an amplitude subtraction
    // from the MT-32's table CLAMPED AT 8, and gives the missing 8 units back
    // in the VCA below. Same knob, two halves.
    // ---- the VCA (see the gain stage) ------------------------------------
    //   0 = BYPASS, unity gain.  The POSITIVE CONTROL for the gain stage, not
    //       a shipping mode: `make vcactl` in sim/cm32ltop builds it to prove
    //       the VCA is in the audio path at all.
    //   1 = FITTED (default).  gain = (VCA_D0 - duty)/VCA_D0, saturating --
    //       LINEAR IN THE INVERTED DUTY, derived from the firmware's own
    //       volume sweep and Roland's clamped table.  See the gain stage.
    //   2 = DUTY_DIRECT.  gain = duty/255 — WRONG (it has the SENSE of the
    //       control backwards), kept selectable as the negative control; it
    //       reproduces its own golden (de57e30971428034) bit for bit.
    parameter integer     VCA_MODE  = 1,
    // The fitted law. VCA_D0 is the duty at which the VCA closes; VCA_K is
    // round(65536/VCA_D0) so the multiply is a plain 16x16.  250/262 measured;
    // do not adjust one without the other.
    parameter integer     VCA_D0    = 250,
    parameter integer     VCA_K     = 262,
    // 0 = follow the machine's own PWM duty (the real behaviour: it is a
    // RUNTIME control, and the front-panel knob moves it). Nonzero = force
    // this duty and ignore the pin, to test against a known gain.
    parameter logic [7:0] VCA_FORCE = 8'h00,
    // State times between MIDI start bits. 31250 baud = 10 bit times = 1280
    // state times; 1288 is the fixture floor — mcs96_sfr's byte-level
    // injector holds inj_act for the full 10 bit times and ignores a strobe
    // while it is up, so a back-to-back 1280 stream loses every second byte.
    // 322 us is 0.6% slow, far inside what a MIDI receiver tolerates.
    parameter integer MIDI_GAP_STATES = 1288,
    // Engine ticks between the LCD sign-on and the first MIDI byte leaving the
    // pacing FIFO. See the MIDI ARM below: this is what makes the start of the
    // piece a function of the tick grid instead of a PSRAM read latency.
    // 4 ticks = 125 us, against the ~3 us the replayer needs to fetch its
    // first event; 40x margin, and a constant of the golden.
    parameter integer MIDI_ARM_TICKS = 4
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
    // Control-ROM boot fill (the 0x700000 window; one bulk halfword per PAIR
    // of ROM bytes — see the map in the header). cm32l_gatearray splits the
    // halfword back into rom[2i] / rom[2i+1] of its single flat byte-wide
    // array, so the WIRE FORMAT is identical to mt32's even though the memory
    // organisation underneath is not: one pusher, two personas.
    // =========================================================================
    wire         bl_is_ctl = (bl_hi_addr[23:20] == 4'h7);
    logic        crom_we;
    logic [15:0] crom_addr;
    logic [15:0] crom_data;
    // MT-32 2.0x on the same machine: its control ROM is 128 KiB (the CM-32L's
    // 64), so a ROM pushed past 64 KiB is the MT-32. That one bit is the whole
    // persona: banking of the upper half, the MT-32 reverb tables and the
    // MT-32's 512 KiB PCM (the firmware pushes it in place of the CM-32L's).
    // Held across a CPU reset; a new bitstream load clears it.
    logic        mt32v2 = 1'b0;
    logic        signon_sticky;
    always_ff @(posedge clk_ctrl) begin
        crom_we <= 1'b0;
        if (bl_hi_req && !bl_hi_ack && bl_is_ctl) begin
            crom_we   <= 1'b1;
            crom_addr <= bl_hi_addr[15:0];
            crom_data <= bl_hi_wdata;
            if (bl_hi_addr[19:15] != 5'd0) mt32v2 <= 1'b1;
        end
    end
    // the reverb runs on clk_root: two flops (the bit settles before the
    // CPU leaves reset and never moves after)
    (* ASYNC_REG = "TRUE" *) logic [1:0] mt32v2_root = 2'b00;
    always_ff @(posedge clk_root) mt32v2_root <= {mt32v2_root[0], mt32v2};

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
    // plain clk_ctrl register (cm32l_board takes an async-asserted rst_n).
    logic brd_rst_n;
    always_ff @(posedge clk_ctrl) brd_rst_n <= !ctrl_rst && brd_run;
    wire  brd_rst = ~brd_rst_n;

    // =========================================================================
    // State-time pacer: 49.152 MHz * 125/1536 = 4.000000 M
    // state times/s, exactly — 12.000 MHz / 3, the same Intel timebase on both
    // generations. The P8098's 8-bit bus does NOT change the state-time rate;
    // it charges MORE state times per access (the BUS8 model),
    // which is why v1.02 takes 1405 ms to reach its idle screen where the
    // gen-1 firmware takes 899 — 19.7 % of that is the bus surcharge and the
    // rest is different code.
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
    // The board: mcs96_top #(BUS16=0) + the gen-2 gate array (ONE byte-wide
    // 64 KiB ROM BRAM + ONE 32 KiB SRAM, panel, LCD, MIDI)
    // =========================================================================
    wire        lcd_v, lcd_ctrl;
    wire [7:0]  lcd_byte;
    wire        la32_v, la32_we;
    wire [15:0] la32_addr;
    wire [7:0]  la32_wdata, la32_rdata;
    wire        unm_v, unm_we, unm_size;
    wire [15:0] unm_addr;
    // BYTE wide on this board: cm32l_gatearray decodes and reports PER BUS
    // BEAT, so an undecoded word store is two records carrying one byte each.
    // (mt32_gatearray's is [15:0] because a word really is one cycle there.)
    wire [7:0]  unm_wdata;
    wire        wdir_v;
    wire [15:0] wdir_addr;
    wire        wdir_we;
    wire [5:0]  bank_latch;
    wire [7:0]  so_latch;
    wire        p0_sample_clk, wdt_reset;
    wire        dbg_unimpl, dbg_halt;
    wire        pwm_pin;                 // PWM -> VCA volume CV (gen-2 only)
    wire [7:0]  b_dbg_ccb;
    wire        b_dbg_ccb_v;
    wire        fe_int;
    logic       mi_stb;
    logic [7:0] mi_byte;

    wire [31:0] b_st_cycles;   // charged Intel state times (see the throttle)


    // -------------------------------------------------------------------------
    // STATE-TIME THROTTLE — the other half of the bus_stall handoff
    // -------------------------------------------------------------------------
    // The pacer fixes the PERIPHERALS' timebase. Nothing in it fixes the CPU's:
    // mcs96_core retires at fabric speed, and at 49.152 MHz that is about four
    // times a real CM-32L. The throttle makes the sign-on land at 1405 ms of machine
    // time, against the gen-1 board's 899.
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

    // MT-32 2.0x takes the VOLUME knob only when it MOVES, and only in steps:
    // it boots at vol:0 with the knob read as a baseline and stays silent (VCA
    // shut) until the knob turns. Simulated: 3FF all along -> vol:0; a jump
    // 000 -> 3FF is ignored too; 000 -> 200 -> 3FF gives vol:50, vol:100. So
    // its knob turns up from 0 after the sign-on, over ~200 ms (one A/D step
    // per 9.6 k clocks, the firmware reads every 10 ms), to the real level,
    // and follows it from then on.
    logic [13:0] knob_div = 14'd0;
    logic [9:0]  knob_ramp = 10'd0;
    always_ff @(posedge clk_ctrl)
        if (signon_sticky && knob_ramp != 10'h3FF) begin
            knob_div <= (knob_div == 14'd9599) ? 14'd0 : knob_div + 14'd1;
            if (knob_div == 14'd9599) knob_ramp <= knob_ramp + 10'd1;
        end
    wire [9:0] knob_eff = (mt32v2 && knob_ramp < knob_sys) ? knob_ramp : knob_sys;

    cm32l_board #(
        .ROM_HEX    (""),          // NO Roland data in the bitstream: the ROM
                                   // arrives over the bulk link (crom_* below)
        .SRAM_FILL  (8'h00),
        .AD_STATES  (AD_STATES),
        .HAS_LA32   (1'b1)
    ) u_board (
        .clk           (clk_ctrl),
        .ach7_level    (knob_eff),     // the VOLUME knob (rl_bulk_rx register 0xFFFF08)
        .rst_n         (brd_rst_n),
        .st_tick       (st_tick),
        .bus_stall     (bus_stall), // the state-time throttle, above
        .crom_we       (crom_we),
        .crom_addr     (crom_addr),
        .crom_data     (crom_data),
        .rom128        (mt32v2),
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
        .pwm_out       (pwm_pin),   // the VCA control pin; measured below
        .dbg_unimpl    (dbg_unimpl),
        .dbg_halt      (dbg_halt),
        .st_cycles     (b_st_cycles),
        // The BH-generation reset sequence reads the Chip Configuration Byte
        // from 2018H before the first instruction. It is the
        // earliest thing this machine does that the gen-1 board does not, so
        // it is the earliest evidence that the pushed ROM is really there and
        // really is a gen-2 image: v1.02's CCB is BD.
        .dbg_ccb       (b_dbg_ccb),
        .dbg_ccb_v     (b_dbg_ccb_v)
    );

    // =========================================================================
    // CCB WITNESS — the earliest gen-2-only evidence there is
    // =========================================================================
    // The BH-generation reset sequence fetches the Chip
    // Configuration Byte from 2018H and charges 10 state times before the
    // first instruction. v1.02's CCB is BD. Latched sticky (the board goes
    // back into reset at arstate 5, and anything run-scoped reads zero there)
    // so the acceptance tb can assert that the machine really executed the
    // gen-2 reset sequence out of the ROM that was actually pushed.
    logic [7:0] ccb_byte;
    logic       ccb_seen;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin ccb_byte <= 8'h00; ccb_seen <= 1'b0; end
        else if (b_dbg_ccb_v) begin ccb_byte <= b_dbg_ccb; ccb_seen <= 1'b1; end
    end

    // =========================================================================
    // LCD SIGN-ON DETECTOR
    // =========================================================================
    // The replayer's anchor is the firmware's own statement that it has
    // finished booting: the sign-on it draws on the panel, which the
    // CM-32L and the LAPC-I do not have. They draw it anyway (the control
    // ROM supports an LCD and front panel for the service-centre test mode),
    // so the byte stream is a complete display program that
    // no shipped unit consumes, and it is the cleanest boot signal available.
    //
    // THE RULE, and the CM-32L's own numbers. The gate array's LCD port is a
    // 20-byte FIFO at 0300 flushed by a control write at 0380. v1.02's boot
    // draws 48 control frames, from a trace of the real machine's boot:
    //
    //   frame 41  80   " ****  Rol"   ┐ the banner, at 45.7 / 45.9 ms
    //   frame 42  C0   "and  **** "   ┘ — NOT the MT-32's " ** Roland MT-32 ** "
    //   frame 43  0E   ""             ┐
    //   frame 44  C7   " 50"          │ the idle screen, at 1404.5-1405.6 ms
    //   frame 45  80   "1 2 3 4 5 "   │ — the gen-1 board reaches it at 899.1
    //   frame 46  C0   "R .vol:"      │
    //   frame 47  C7   " 50"          ┘
    //
    // The detector watches the DATA byte stream for the ASCII sequence
    // 'v','o','l',':' (76 6F 6C 3A) and latches on the next CONTROL write —
    // frame 47's C7 at 1405.575 ms. The matcher resets at every control write,
    // so it cannot span frames; the banner's "Roland" contains 'o','l' but
    // never 'v','o','l', and no earlier frame carries "vol:" at all. (v1.02
    // reads 0380 as well as writing it — the LCD busy poll at 1BE8 — but
    // cm32l_gatearray raises lcd_v on WRITES only, so
    // the poll cannot disturb the matcher.)
    //
    // The MECHANISM is shared with mt32 and the tail of the screen happens to
    // be the same, but the STAMP is this machine's: 48 control frames, the
    // banner at 45.9 ms, the idle screen at 1405 ms. sim/cm32ltop asserts the
    // sign-on time against that number, so a boot that lands somewhere else is
    // a failure with a diagnosis rather than a different hash.
    //
    // This is a claim about ONE control ROM. A different ROM version draws a
    // different sign-on and needs its own rule, which is why the LCD stream
    // is summarised in dbg_boot (last byte + flush count, read by the tb): a machine that
    // boots to a different screen shows a plausible count and a plausible last
    // byte with signon low, and that is enough to write the new rule from a
    // telemetry capture alone.
    logic [2:0] sg;
    logic [6:0] lcd_cnt;
    logic [7:0] lcd_last;
    // signon_sticky: declared with mt32v2 (the knob delay uses it first)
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
    // LA32 front end (clk_ctrl) — the CPU's 0C00-0DFF window into engine
    // parameter writes: 512 CONSECUTIVE bytes on this board, because the CPU's
    // A0 is a real address line here. Held off by pw_hold when the crossing
    // FIFO is full. pw_hold_cnt below is the instrument that says whether
    // it ever had to fire.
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

    // LA32-wrapper telemetry counters (see rl_top_mt32.sv)
    wire [15:0] la32d_wfifo_ovf, la32d_st_dry;
    /* verilator lint_off UNUSEDSIGNAL */
    wire [15:0] la32d_tick_drop, la32d_race_retry, la32d_ev_cancel16;
    /* verilator lint_on UNUSEDSIGNAL */
    wire [7:0]  la32d_live;
    wire [31:0] la32d_st_reads;
    wire [15:0] la32d_frame_rep;
    wire [7:0]  la32d_rep_max, la32d_tick_defer;
    wire [7:0]  la32d_stuck_dur, la32d_stuck_pith, la32d_stuck_ep;
    wire [4:0]  la32d_stuck_slot;
    wire        la32d_busy;               // instrumented-build taps (pruned
    wire        br_refresh_mode;          // when TELEM_INSTR=0)
    wire [7:0]  wvb_wdog_cnt;
    logic [7:0] pw_hold_cnt;

    // The LA32 wrapper owns the window (instantiated in the engine section
    // below); xing's pw lane idles and the frontend-shaped telemetry maps to
    // the wrapper's counters (see rl_top_mt32.sv).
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

    // -------------------------------------------------------------------------
    // THE >= F000 PITCH-WRITE COUNTER — the FIRMWARE-side watch.
    // -------------------------------------------------------------------------
    // v1.02's PCM one-shot-end arm tears a slot down and then tries to re-key
    // it: it parks the pitch pair at FFFF, zeroes both ramp ports, and then
    // (PC 32F8) stores FFxx over the same pitch pair. A naive activation
    // rule (any pitch other than FFFF makes the partial sound) reads that as
    // a KEYON, at a pitch past Nyquist.
    //
    // THE RULE IS NARROW: a parked slot given a pitch >= F000 STAYS PARKED.
    // Over a full song a >= F000 re-key is not reliably silent (the
    // firmware's own periodic TVA service hands the re-keyed slot a live
    // amplitude ramp a few hundred microseconds later, an audible 1-2 s
    // buzz), and the gen-1 board writes ZERO such pitches over the same
    // material, so the rule does not change the mt32 golden.
    //
    // This counter watches the WINDOW BUS, not the front end's decision: it
    // counts how often the FIRMWARE writes such a pitch, which is worth
    // seeing on hardware across real pieces. It reads 3 on the piece-4
    // render even though the front end keeps those slots parked.
    //
    // WHAT IS COUNTED. The window write that COMMITS a pitch pair (bank 3,
    // odd/lane-1 register = the high byte; the lane-1 commit rule) with a
    // resulting value >= F000 that is not the FFFF park. On the gen-1 board
    // this is 0; on this one the count is 3 per note.
    wire [8:0]  keyw_reg  = la32_addr[8:0];              // window base is 0C00
    wire        keyw_hit  = la32_v && la32_we &&
                            (keyw_reg[8:6] == 3'd3) &&   // the pitch bank
                            keyw_reg[0] &&               // the committing lane
                            (la32_wdata[7:4] == 4'hF);   // pitch >= F000
    // The low byte was written one beat earlier; FFFF (the park) is excluded
    // by shadowing that beat here rather than by reaching into the decoder.
    // ONE shadow, not 32: on this board a pitch pair is written by a WORD
    // store, so the two beats are adjacent and a shared shadow is exact.
    // Interleaving lane-0 writes to two different partials would fool it —
    // v1.02 does not, and this is a diagnostic counter, not a control path, so
    // the simpler shadow is the right trade. (Cross-check: an independent
    // per-partial trace decode counts 3 per note; the piece-4 card render
    // counts 3.)
    logic [7:0] keyw_lo;
    logic [15:0] keyon_hi_cnt;
    // ctrl_rst, NOT brd_rst: this is a diagnostic that has to be readable at
    // arstate 5, where the board is back in reset (see vca_duty_last). It
    // therefore ACCUMULATES across demo-loop re-runs.
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin keyw_lo <= 8'h00; keyon_hi_cnt <= '0; end
        else begin
            if (la32_v && la32_we && (keyw_reg[8:6] == 3'd3) && !keyw_reg[0])
                keyw_lo <= la32_wdata;
            if (keyw_hit && !((la32_wdata == 8'hFF) && (keyw_lo == 8'hFF))
                && keyon_hi_cnt != 16'hFFFF)
                keyon_hi_cnt <= keyon_hi_cnt + 16'd1;
        end
    end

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

    // -------------------------------------------------------------------------
    // THE MIDI ARM — the last unpinned event in the acceptance path
    // -------------------------------------------------------------------------
    // Without the arm, shifting the boot push by 100 clk24m cycles moves the
    // first MIDI byte by 244 ns (ONE STATE TIME), and that moves one amp-ramp
    // parameter write across an engine-tick boundary, for a second acceptance
    // hash and a gate (c) failure.
    //
    // WHY. midi_replayer prefetches events from PSRAM into a 16-deep FIFO and
    // injects a byte once its step is due, and at the START of a piece the
    // first events are due IMMEDIATELY (piece 4's first SysEx is at step 0),
    // so the first byte leaves the replayer as soon as its four PSRAM reads
    // come back. That latency depends on the state of the memory path, which
    // runs from FABRIC reset, not from the CPU release. A few cycles of read
    // latency then quantize to one st_tick at the drain below, the whole
    // piece shifts by a state time, and a note-on burst's last write lands in
    // a different tick. On hardware the RP2040's push timing drives it.
    //
    // THE FIX. Hold the DRAIN off for MIDI_ARM_TICKS engine ticks after the
    // sign-on, then start it. By then the replayer has long since fetched and
    // pushed its first bytes (microseconds against 31.25 us per tick), so the
    // first drain happens at the first st_tick after a TICK-LOCKED edge and no
    // PSRAM timing can reach it. Every later byte is already immune: the
    // replayer holds a fetched event until `head_step <= retires`, and
    // `retires` counts engine ticks.
    //
    // NOTE FOR mt32: rl_top_mt32 has no arm and therefore the same latent
    // race. Its 5-point sweep collapses, so the race does not fire on its
    // piece and ROM, but nothing prevents it. Adding the arm there would move
    // its golden c4d1c2e95825a4b0.
    logic [3:0] mi_arm_cnt;
    logic       mi_armed;
    always_ff @(posedge clk_ctrl) begin
        if (brd_rst || !signon) begin
            mi_arm_cnt <= '0; mi_armed <= 1'b0;
        end else if (soc_tick) begin
            if (mi_arm_cnt == 4'(MIDI_ARM_TICKS)) mi_armed <= 1'b1;
            else                                  mi_arm_cnt <= mi_arm_cnt + 4'd1;
        end
    end

    logic [11:0] mi_gap;
    always_ff @(posedge clk_ctrl) begin
        mi_stb <= 1'b0;
        if (brd_rst) begin
            mq_rp <= '0; mi_gap <= '0; mi_byte <= '0;
        end else if (st_tick && mi_armed) begin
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
    // Load + stuck instruments — [26]=stuck duration (1/8 s, session max),
    // [25]=its slot, [24:23]=frame repeats LE16.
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
        .GEN2     (1'b1),
        .CM32L    (1'b1),
        .PCM_BASE (PCM_BASE)
    ) u_la32 (
        .clk_ctrl (clk_ctrl), .ctrl_rst (ctrl_rst),
        .cw_v     (la32_v),  .cw_we (la32_we),
        .cw_addr  (la32_addr), .cw_wdata (la32_wdata),
        .cw_rdata (la32_rdata),
        .aux_v    (unm_v), .aux_we (unm_we),
        .aux_addr (unm_addr), .aux_wdata (unm_wdata[7:0]),
        .so_rev_bank (so_latch[2:1]),
        .rev_mt32    (mt32v2_root[1]),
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
        .dbg_ev_cancel ({la32d_ev_cancel16}),
        .dbg_live      (la32d_live),
        .dbg_frame_rep (la32d_frame_rep),
        .dbg_rep_max   (la32d_rep_max),
        .dbg_tick_defer(la32d_tick_defer),
        .dbg_stuck_dur (la32d_stuck_dur),
        .dbg_stuck_slot(la32d_stuck_slot),
        .dbg_stuck_pith(la32d_stuck_pith),
        .dbg_stuck_ep  (la32d_stuck_ep),
        .dbg_busy      (la32d_busy)
    );

    // =========================================================================
    // THE VCA — PWM duty as a digital gain on the dacmix output
    // =========================================================================
    // WHY THERE IS ONE. On the gen-1 machine the master volume is entirely
    // digital: the control ROM subtracts amplitude units from a table. On
    // THIS machine the same table is CLAMPED AT 8 (it lives in the LAPC-I
    // control ROM), and the missing attenuation is made up in the analogue
    // VCA. The capture confirms the clamp: for the same timbre and the
    // same knob, v1.02 writes amp targets FFD3 FFA9 FFCA where the gen-1
    // firmware writes FFCB FFA1 FFC2 — +8 on every one, i.e. 3.01 dB more
    // digital headroom, which the real machine gives back in an analogue VCA.
    // The service notes name that VCA's control: "PWM -> VCA volume CV, new board
    // only". v1.02 drives PWM_CONTROL 42,987 times over a 12 M-instruction
    // boot (the MT-32 firmware writes its unconnected PWM exactly once),
    // settling at
    // 45H = 69 = 27.1 % duty and holding it.
    // (MEASURED HERE, off the pin, independently: 69. The
    // harness counted the register writes; this counts high state times on the
    // output. Two methods, two implementations, the same number.)
    //
    // HOW THE DUTY IS RECOVERED, and why not by reading the register. The
    // physical path is a pin, an RC filter and a control voltage; there is no
    // register on the far side of it. So this reads the PIN. mcs96_sfr's PWM
    // counter advances one per STATE TIME and the output is high from count 0
    // to the compare value, so the number of high state times in ANY 256
    // consecutive state times is exactly the programmed value, whatever the
    // phase — an integer, exact, with no filter constant to choose. The
    // measurement is therefore locked to the state-time grid, and that grid
    // starts at the release edge (see DETERMINISM in the header), so the gain
    // is a function of the release and not of fabric phase.
    //
    // THE LAW, AND WHERE IT COMES FROM. `gain = duty/255` (VCA_MODE 2) HAS
    // THE SENSE OF THE CONTROL BACKWARDS — the firmware's own volume sweep
    // says so: 12 settings of MASTER VOLUME over SysEx,
    // duty recovered from the pin:
    //
    //     vol    0   10   20   30   40   50   60   70   80  ...  100
    //     duty 255  215  179  142  106   69   33    0    0  ...    0
    //
    // Duty 255 is SILENCE and duty 0 is WIDE OPEN. The PWM drives an
    // attenuation, not a gain, and it is a straight line in the volume
    // setting. (It also parks at 69 = 45H at the card's knob-50 -- the number
    // the register-write capture records independently.)
    //
    // WHAT THE VCA MUST DO is not a guess either, and this is the part worth
    // reading. Roland did not design a new volume curve for the gen-2 machine:
    // they took the MT-32's amplitude-subtraction table and CLAMPED IT AT 8
    // (the clamped table lives in the LAPC-I control ROM; the values match
    // the MT-32 table with a maximum of 8). If the same setting is meant to
    // be the same loudness on
    // both machines, then THE ATTENUATION THE CLAMP REMOVED IS EXACTLY WHAT
    // THE VCA HAS TO PUT BACK:
    //
    //     required_dB(V) = 0.376286 * (clamped[V] - unclamped[V])
    //                                        (16 amplitude units = 6.0206 dB)
    //
    // and above V = 70 the clamp never fires, the two tables are identical,
    // and the requirement is 0 dB -- which is exactly where the firmware
    // programs duty 0. The measurement and the inference meet at the endpoint
    // without being fitted to each other.
    //
    // THE SAME FIRMWARE CONFIRMS THE CLAMP END TO END. Across the sweep its
    // amp-ramp targets hold at FFD3/FFA9/FFCA for every V <= 70 (the clamped
    // table is a constant 8 there) and then rise by exactly 3, 5, 6 and 8
    // units at V = 80, 85, 90 and 100 -- the clamped table's own steps,
    // 12 points, no misses. So the digital half is measured, not assumed, and
    // only the analogue half is inferred.
    //
    // THE FIT (11 points, V=0 excluded as the mute case):
    //
    //     linear    gain = 0.99937 - 0.003995*duty   rms 0.093 dB  max 0.202
    //     dB-linear dB   = 0.5571  - 0.067412*duty   rms 1.304 dB  max 2.997
    //     power     gain = ((250.2-duty)/250.2)^0.994 rms 0.087 dB max 0.204
    //
    // The textbook exponential-CV VCA is REJECTED by more than an order of
    // magnitude, the power law's exponent comes out 0.994 -- i.e. it IS the
    // linear law -- and the linear residual sits at 0.2 dB, which is the
    // quantisation floor of the tables themselves (`Bit8u(106.31 - 16*log2 V)`
    // truncates, so the requirement only exists in 0.376 dB steps). There is
    // no room under that for a better curve.
    //
    // SHIPPED: gain = (VCA_D0 - duty)/VCA_D0 saturating, D0 = 250, as
    // (sample * (D0-duty) * K) >> 16 with K = round(65536/250) = 262.
    // rms 0.098 dB, max 0.200 dB, and 250*262 = 65500 so the multiply cannot
    // overflow. At the parked duty 69 the gain is 0.7241 = -2.80 dB against
    // the -3.01 dB the tables ask for.
    //
    // THE ASSUMPTION, CARRIED PROMINENTLY BECAUSE IT IS AN INFERENCE AND NOT A
    // MEASUREMENT: that Roland's reuse of the table means the two generations
    // are meant to be equally loud at the same volume setting. Everything
    // above follows from it; nothing above measures a real VCA, because there
    // is no VCA in this machine to measure. It is silicon-falsifiable -- a
    // real CM-32L and this card on one bench at one setting settles it -- and
    // until someone does that, the card is loud in the way the control ROM's
    // own arithmetic says it should be. VCA_MODE / VCA_D0 / VCA_K / VCA_FORCE
    // are the levers if the bench disagrees.
    //   VCA_MODE  = 0        bypass, unity gain (the positive control)
    //   VCA_FORCE = nonzero  ignore the pin and use this duty
    // =========================================================================
    localparam int VCA_WIN = 256;          // one PWM period, in state times

    logic [8:0] pwm_acc;                   // high state times in this window
    logic [7:0] pwm_ix;
    logic [7:0] vca_duty;                  // last completed window's count
    always_ff @(posedge clk_ctrl) begin
        if (brd_rst) begin
            // Power-up: the pin is low, so the first completed window reads
            // duty 0. In the fitted law that is gain 1.0 (wide open), not
            // mute — mute is duty 255. Firmware programs the pin ~44 ms
            // into the boot. A machine that never programmed it would sit
            // wide open, which is why the duty is in the telemetry frame
            // (byte [32]).
            pwm_acc <= '0; pwm_ix <= '0; vca_duty <= 8'h00;
        end else if (st_tick) begin
            if (pwm_ix == 8'(VCA_WIN - 1)) begin
                vca_duty <= (pwm_acc + {8'd0, pwm_pin}) > 9'd255
                          ? 8'hFF : 8'((pwm_acc + {8'd0, pwm_pin}));
                pwm_acc  <= '0;
                pwm_ix   <= '0;
            end else begin
                pwm_acc <= pwm_acc + {8'd0, pwm_pin};
                pwm_ix  <= pwm_ix + 8'd1;
            end
        end
    end
    wire [7:0] vca_sel = (VCA_FORCE != 8'h00) ? VCA_FORCE : vca_duty;

    // The telemetry copy. `vca_duty` above is RUN-SCOPED, and it has to be:
    // the pin is low while the CPU is held in reset, so the CV really does
    // fall away between runs. But at arstate 5 the board IS in reset, and a
    // frame read there would report duty 0 (gain 1.0, wide open) for a
    // machine that spent the whole render at 27 %. Same trap as the sign-on flag's,
    // same fix: keep the last
    // NONZERO value and reset it only with the fabric.
    logic [7:0] vca_duty_last;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst)              vca_duty_last <= 8'h00;
        else if (vca_sel != 8'h00) vca_duty_last <= vca_sel;
    end

    // ctrl -> root handoff. A plain 2FF vector sync would let the eight bits
    // land on different clk_root edges the one time the value changes, which
    // is a hash that depends on bit skew. Toggle handshake instead: the data
    // register is updated only when the toggle flips, and it is then stable
    // for at least one whole PWM period (256 state times = 64 us, ~1570
    // clk_root cycles) before it can change again.
    logic [7:0] vca_hold;
    logic       vca_tog;
    always_ff @(posedge clk_ctrl) begin
        if (ctrl_rst) begin vca_hold <= 8'h00; vca_tog <= 1'b0; end
        else if (soc_tick && (vca_sel != vca_hold)) begin
            vca_hold <= vca_sel;
            vca_tog  <= ~vca_tog;
        end
    end
    (* ASYNC_REG = "TRUE" *) logic vca_tog_m, vca_tog_s;
    logic vca_tog_q;
    logic [7:0] vca_gain;
    always_ff @(posedge clk_root) begin
        if (root_rst) begin
            vca_tog_m <= 1'b0; vca_tog_s <= 1'b0; vca_tog_q <= 1'b0;
            vca_gain  <= 8'h00;
        end else begin
            vca_tog_m <= vca_tog;  vca_tog_s <= vca_tog_m;
            vca_tog_q <= vca_tog_s;
            if (vca_tog_s != vca_tog_q) vca_gain <= vca_hold;
        end
    end

    // The multiplier, in 1/65536ths.
    //   FITTED      : (D0 - duty) * K, saturating to 0 at and above D0
    //   DUTY_DIRECT : duty * 257  (255*257 = 65535 exactly) -- the superseded
    //                 model, kept so its number can still be reproduced
    wire [8:0]  vca_inv = (vca_gain >= 8'(VCA_D0)) ? 9'd0
                                                   : 9'(8'(VCA_D0) - vca_gain);
    wire [17:0] vca_fit18 = 18'(vca_inv) * 18'(VCA_K);
    wire [15:0] vca_mul = (VCA_MODE == 2) ? (16'(vca_gain) * 16'd257)
                        : (vca_fit18 > 18'd65535) ? 16'hFFFF
                                                  : vca_fit18[15:0];
    wire signed [32:0] vca_pl = $signed({1'b0, vca_mul}) * mix_l;
    wire signed [32:0] vca_pr = $signed({1'b0, vca_mul}) * mix_r;
    wire signed [15:0] vca_l  = (VCA_MODE != 0) ? vca_pl[31:16] : mix_l;
    wire signed [15:0] vca_r  = (VCA_MODE != 0) ? vca_pr[31:16] : mix_r;

    wire        aud_tick = out_valid;
    wire signed [15:0] aud_l = vca_l;
    wire signed [15:0] aud_r = vca_r;

    // =========================================================================
    // Acceptance hash (clk_root) + the ctrl-domain latch
    // =========================================================================
    wire [63:0] hash;
    wire [31:0] frames;

    // Anchored at the first nonzero sample: the silent boot prefix's length
    // (here ~899 ms of firmware boot, and it can shift by a tick between sim
    // and hardware at the CDC) never enters the fold, so tb hashes are valid
    // hardware references.
    // Post-VCA, deliberately: the hash folds what leaves the card, so the
    // anchor has to be the same signal. (With the VCA bypassed it is the same
    // sample stream as mt32's, which is what makes `make vcactl` a clean A/B.)
    logic heard;
    always_ff @(posedge clk_root) begin
        if (root_rst) heard <= 1'b0;
        else if (out_valid && ((aud_l | aud_r) != 16'd0)) heard <= 1'b1;
    end
    wire hash_clear = !heard && !(out_valid && ((aud_l | aud_r) != 16'd0));

    audio_hash u_hash (
        .clk(clk_root), .rst_n(~root_rst), .clear(hash_clear),
        .samp_tick(out_valid), .samp_n(2'd1),
        .samp_l0({{16{aud_l[15]}}, aud_l}), .samp_r0({{16{aud_r[15]}}, aud_r}),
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
        .atick(st_tap ? st_valid : out_valid), .al(st_tap ? st_l : aud_l), .ar(st_tap ? st_r : aud_r),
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
    rl_analog_stage #(.PERSONA("cm32l")) u_stage (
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
    // Verbatim rl_top_mt32's block: CPU headroom = bus_stall integrated,
    // engine headroom = LA32 busy level integrated, both in clk_ctrl; tick
    // crosses from clk_root as a toggle; the refresh-gap slot reads 0 (PSRAM).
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

    // fmt 0x36 = the INSTRUMENTED performance layout: byte-for-byte mt32's
    // 0x35 (see rl_top_mt32.sv), so cm32l gets tick_drop reported too.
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
        8'h36                                  // [0] fmt id
    };

    wire [8*40-1:0] telem_prod = {
        keyon_hi_cnt[15:8], keyon_hi_cnt[7:0], // [39:38] LE16 (>= F000 keyons)
        {7'b0, boot_done},                     // [37]
        rx_ferr_cnt,                           // [36]
        blk_wr_cnt[15:8], blk_wr_cnt[7:0],     // [35:34] LE16
        blk_err_cnt,                           // [33]
        vca_duty_last,                         // [32] VCA duty (0 = mute card)
        {5'b0, sticky_halt, sticky_unimpl, sticky_wdt},  // [31]
        fe_job_ovf[15:8], fe_job_ovf[7:0],     // [30:29] LE16
        mq_drop,                               // [28]
        la32d_live,                               // [27] live wedge probe
        dbg_ar[31:24], dbg_ar[23:16],
        dbg_ar[15:8],  dbg_ar[7:0],            // [26:23] LE32
        // [22]=stuck pitch-high, [21]=stuck episodes
        la32d_stuck_pith,
        la32d_stuck_ep,                           // [22:21]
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
        8'h34                                  // [0] fmt id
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
                 & ccb_seen & (|ccb_byte)
                 & la32d_busy & (|la32d_tick_defer)
                 & br_refresh_mode & (|wvb_wdog_cnt);
    /* verilator lint_on UNUSEDSIGNAL */

endmodule

`default_nettype wire
