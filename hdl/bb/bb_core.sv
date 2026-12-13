// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// bb_core.sv: the BeepBlaster 2.0 (github.com/Ulfenknulfen/Beepblaster-1.0-2.0)
// inside the card: its two ATmega328P (bb_mcu) running the BeepBlaster
// firmware from one shared ROM, the board's straps, its MIDI input, and its
// pin-to-line-out network as a 48 kHz stereo stream.
//
// The board (from its Gerber netlist): U1 and U2 share the 16 MHz crystal,
// reset and the MIDI line (WB pin 4 -> 100 Ohm -> PD0 of both). PD1 sits at
// +5 V on both, PD2 at GND on U1 and +5 V on U2, PD4 on the mode jumper JP1
// (1-2 = +5 V = BeepBlaster mode, 2-3 = GND = Beeptable mode). Each MCU's four
// PWM pins sum into one channel: high bytes PD6 (OC0A) and PB2 (OC1B) through
// 2.2 kOhm, low bytes PD5 (OC0B) and PB1 (OC1A) through 1 MOhm, into 3.3 nF
// and a 10 uF coupling capacitor; U1 drives WB pin 24 (left), U2 pin 20
// (right). The firmware never reads PD2, so the two MCUs run the same program
// on the same input; what makes them differ is that they start at different
// moments (each one's start-up delay and bootloader timeout run off its own
// RC oscillator). Here U2 starts OFFSET cycles after U1.
//
// Time. A frontier T (16 MHz cycles since U1's release) bounds both MCUs: U1
// may run while its cyc < T, U2 while its cyc < T - OFFSET. T moves one cycle
// per clk while the output FIFO wants frames and neither MCU lags it by more
// than LEAD, so the whole board runs in its own time, ahead of real time by
// the output FIFO's fill. Real time comes back in as play_tick, one pulse per
// frame the DAC side pops: play_t, the board time of the frame now playing,
// advances 1000/3 cycles per pulse. A MIDI byte from the card is given the
// cycle its stop bit completes as play_t + LATENCY, at least 5120 cycles
// (320 us, a byte at 31250 baud) after the previous byte, so the MCUs see a
// real DIN stream and every byte sounds a fixed LATENCY after it arrived,
// however full the FIFOs are. LATENCY must exceed the board's lead over real
// time (the output FIFO's high-water mark plus this core's small FIFOs).
//
// Audio, per MCU. u = 5000 * (H0 + H1) + 11 * (L0 + L1) is the summing node's
// voltage in units of 5 V / (2 * 5011 * 256), H and L the high- and low-byte
// pins' duty in 256ths (OCR + 1). It is integrated over each 1/192000 s
// interval (83 1/3 cycles: 250 thirds of a cycle), exactly, step by step.
// The two 192 kHz streams go through a 105-tap FIR (the board's 43.9 kHz RC
// built into its passband, stop band from 28 kHz) and down to 48 kHz, then a
// DC blocker (the coupling capacitor) and the scale: +-2.5 V at the node =
// s16 full scale. tools/bb_mkfir.py holds the same arithmetic as a model.
// =============================================================================
`default_nettype none

module bb_core #(
    parameter        FW_MEM    = "bb_fw.mem",     // the firmware, 16384 words
    parameter        FIR_MEM   = "bb_fir.mem",    // 105 coefficients (tools/bb_mkfir.py)
    parameter integer OFFSET   = 116750,          // U2 starts 7.297 ms after U1 (a multiple of 250)
    parameter integer READY_CYC = 1600000,        // ready 100 ms of board time after U2 starts
    parameter integer LEAD     = 512,
    parameter integer LATENCY  = 320000          // 20 ms, MIDI byte in to its effect at the DAC
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        run,              // release U1 (boot_done)
    input  wire        mode,             // PD4: 1 = BeepBlaster mode (JP1 1-2), 0 = Beeptable (2-3)

    input  wire        midi_valid,
    input  wire [7:0]  midi_byte,

    input  wire        fifo_room,        // the 48 kHz output FIFO takes more frames
    input  wire        play_tick,        // the DAC side popped a frame (real time)
    output reg         aud_tick,
    output reg  signed [15:0] aud_l,
    output reg  signed [15:0] aud_r,

    output reg         fw_ready,         // both MCUs up and settled
    output reg  [31:0] frames,           // 48 kHz frames produced
    output reg  [63:0] hash,             // running hash of them (tests)
    output reg  [15:0] midi_cnt,         // MIDI bytes taken
    output reg  [7:0]  midi_drop,        // MIDI bytes dropped (an MCU's queue was full; sat)
    output wire [31:0] t_now             // the frontier
);

    // =========================================================================
    // Program ROM, one port per MCU
    // =========================================================================
    (* rom_style = "block" *) reg [15:0] rom [0:16383];
    initial $readmemh(FW_MEM, rom);
    wire [13:0] pa1, pa2;
    reg  [15:0] pd1, pd2;
    always @(posedge clk) pd1 <= rom[pa1];
    always @(posedge clk) pd2 <= rom[pa2];

    // =========================================================================
    // Frontier and the two MCUs
    // =========================================================================
    localparam [31:0] OFS = OFFSET;
    reg  [31:0] T;
    reg         run_r, rel2;
    wire [31:0] cyc1, cyc2;
    assign t_now = T;

    wire        rx_full1, rx_full2;
    reg         rx_wr;
    reg  [7:0]  rx_b;
    reg  [31:0] rx_due, last_due;

    wire        sv1, sv2;
    wire [2:0]  sn1, sn2;
    wire [7:0]  o0a1, o0b1, o1a1, o1b1, o0a2, o0b2, o1a2, o1b2;

    bb_mcu u1 (
        .clk(clk), .rst(rst || !run_r), .allow(T), .cyc(cyc1),
        .pm_addr(pa1), .pm_rdata(pd1),
        .pind_in({3'b000, mode, 4'b0011}),                 // PD0 idle high, PD1 +5 V, PD2 GND
        .rx_wr(rx_wr), .rx_byte(rx_b), .rx_due(rx_due), .rx_full(rx_full1),
        .ocr0a(o0a1), .ocr0b(o0b1), .ocr1a(o1a1), .ocr1b(o1b1),
        .step_v(sv1), .step_n(sn1), .step_irq(), .step_pc()
    );
    bb_mcu u2 (
        .clk(clk), .rst(rst || !rel2), .allow(T - OFS), .cyc(cyc2),
        .pm_addr(pa2), .pm_rdata(pd2),
        .pind_in({3'b000, mode, 4'b0111}),                 // PD2 +5 V
        .rx_wr(rx_wr && rel2), .rx_byte(rx_b), .rx_due(rx_due - OFS), .rx_full(rx_full2),
        .ocr0a(o0a2), .ocr0b(o0b2), .ocr1a(o1a2), .ocr1b(o1b2),
        .step_v(sv2), .step_n(sn2), .step_irq(), .step_pc()
    );

    // =========================================================================
    // Per-MCU 192 kHz box integrator -> small FIFO
    // =========================================================================
    localparam [21:0] U_RST  = 22'd10022;                  // OCRs at 0: duty 1/256 everywhere
    localparam [23:0] S_IDLE = 24'((64'd1290022 * 250) >> 6);   // the synth at rest (OCRxA 0x80, OCRxB 0)

    function automatic [21:0] u_of(input [7:0] h0, input [7:0] h1, input [7:0] l0, input [7:0] l1);
        u_of = 22'd5000 * ({14'd0, h0} + 22'd1 + {14'd0, h1} + 22'd1) + 22'd11 * ({14'd0, l0} + 22'd1 + {14'd0, l1} + 22'd1);
    endfunction

    reg  [21:0] up1, up2;                // u during the step just reported
    reg  [7:0]  pos1, pos2;              // thirds into the current 1/192000 s
    reg  [29:0] acc1, acc2;
    reg  [23:0] fa [0:63], fb [0:63];    // per-MCU sample FIFOs
    reg  [6:0]  fa_w, fa_r, fb_w, fb_r;
    wire [6:0]  fa_n = fa_w - fa_r, fb_n = fb_w - fb_r;
    wire        ab_room = fa_n < 7'd48 && fb_n < 7'd48;

    wire [4:0]  dt1 = 5'd3 * {2'b00, sn1}, dt2 = 5'd3 * {2'b00, sn2};
    wire [8:0]  p1n = {1'b0, pos1} + {4'd0, dt1}, p2n = {1'b0, pos2} + {4'd0, dt2};
    wire [7:0]  a1  = 8'd250 - pos1,   a2  = 8'd250 - pos2;
    wire [29:0] s1  = acc1 + 30'(up1 * a1);
    wire [29:0] s2  = acc2 + 30'(up2 * a2);

    always @(posedge clk) begin
        if (rst || !run_r) begin
            up1 <= U_RST; pos1 <= 8'd0; acc1 <= 30'd0;
            fa_w <= 7'd0;
        end else if (sv1) begin
            if (p1n >= 9'd250) begin
                fa[fa_w[5:0]] <= s1[29:6]; fa_w <= fa_w + 7'd1;
                acc1 <= 30'(up1 * (dt1 - a1[4:0])); pos1 <= 8'(p1n - 9'd250);
            end else begin
                acc1 <= acc1 + 30'(up1 * dt1); pos1 <= p1n[7:0];
            end
            up1 <= u_of(o0a1, o1b1, o0b1, o1a1);
        end
        if (rst || !rel2) begin
            up2 <= U_RST; pos2 <= 8'd0; acc2 <= 30'd0;
            fb_w <= 7'd0;
        end else if (sv2) begin
            if (p2n >= 9'd250) begin
                fb[fb_w[5:0]] <= s2[29:6]; fb_w <= fb_w + 7'd1;
                acc2 <= 30'(up2 * (dt2 - a2[4:0])); pos2 <= 8'(p2n - 9'd250);
            end else begin
                acc2 <= acc2 + 30'(up2 * dt2); pos2 <= p2n[7:0];
            end
            up2 <= u_of(o0a2, o1b2, o0b2, o1a2);
        end
    end

    // =========================================================================
    // Frontier pacing, release of U2, readiness, MIDI timestamps
    // =========================================================================
    wire [31:0] lag1 = T - cyc1;
    wire [31:0] lag2 = (T - OFS) - cyc2;
    // an MCU may overshoot T by up to 3 cycles (its last step): a negative lag counts as none
    wire        go = run_r && fifo_room && ab_room && $signed(lag1) < LEAD && (!rel2 || $signed(lag2) < LEAD);
    reg  [31:0] play_t;
    reg  [1:0]  p3;
    wire [31:0] due_now = play_t + LATENCY, due_next = last_due + 32'd5120;
    wire [31:0] due_d   = due_now - due_next;

    always @(posedge clk) begin
        rx_wr <= 1'b0;
        if (rst) begin
            run_r <= 1'b0; rel2 <= 1'b0; fw_ready <= 1'b0; T <= 32'd0;
            last_due <= 32'd0; midi_cnt <= 16'd0; midi_drop <= 8'd0;
            play_t <= 32'd0; p3 <= 2'd0;
        end else begin
            if (run) run_r <= 1'b1;
            if (run_r && play_tick) begin                       // 333, 333, 334: 1000 cycles per 3 frames
                play_t <= play_t + ((p3 == 2'd2) ? 32'd334 : 32'd333);
                p3 <= (p3 == 2'd2) ? 2'd0 : p3 + 2'd1;
            end
            if (go) T <= T + 32'd1;
            if (run_r && T == OFS) rel2 <= 1'b1;
            if (rel2 && (T - OFS) == READY_CYC) fw_ready <= 1'b1;
            if (midi_valid && run_r) begin
                if (rx_full1 || (rel2 && rx_full2)) begin
                    if (midi_drop != 8'hFF) midi_drop <= midi_drop + 8'd1;
                end else begin
                    rx_wr <= 1'b1; rx_b <= midi_byte;
                    rx_due <= due_d[31] ? due_next : due_now;
                    last_due <= due_d[31] ? due_next : due_now;
                    midi_cnt <= midi_cnt + 16'd1;
                end
            end
        end
    end

    // =========================================================================
    // Pair the streams (U2's first D samples are the idle level), FIR, decimate
    // =========================================================================
    localparam integer TAPS = 105;
    localparam [10:0] D_IDLE = 11'(OFFSET * 3 / 250);       // U2's samples start this many later
    (* rom_style = "distributed" *) reg [17:0] coef [0:TAPS-1];
    initial $readmemh(FIR_MEM, coef);
    (* ram_style = "distributed" *) reg [23:0] hl [0:127];
    (* ram_style = "distributed" *) reg [23:0] hr [0:127];
    integer ii;
    initial for (ii = 0; ii < 128; ii = ii + 1) begin hl[ii] = 24'd0; hr[ii] = 24'd0; end

    reg  [10:0] idle_left;
    reg  [6:0]  hw;                      // next history write index
    reg  [1:0]  ph;
    reg         fir_busy;
    reg  [6:0]  k, newest;
    reg         mac_v, mac_last;
    reg  signed [17:0] c_r;
    reg  [23:0] xl_r, xr_r;
    reg  signed [48:0] accl, accr;
    reg         fin;

    wire        have_b = idle_left != 11'd0 || fb_n != 7'd0;
    wire        pop    = run_r && fa_n != 7'd0 && have_b && !fir_busy;

    localparam signed [37:0] D_INIT = 38'(S_IDLE) <<< 12;
    reg  signed [37:0] dcl, dcr;

    function automatic signed [15:0] sat16(input signed [47:0] v);
        sat16 = (v > 48'sd32767) ? 16'sh7FFF : (v < -48'sd32768) ? 16'sh8000 : v[15:0];
    endfunction

    reg signed [25:0] yl, yr, el, er;
    always @(posedge clk) begin
        aud_tick <= 1'b0; fin <= 1'b0;
        if (rst || !run_r) begin
            fa_r <= 7'd0; fb_r <= 7'd0; idle_left <= D_IDLE; hw <= 7'd0; ph <= 2'd0;
            fir_busy <= 1'b0; mac_v <= 1'b0; mac_last <= 1'b0;
            dcl <= D_INIT; dcr <= D_INIT; frames <= 32'd0; hash <= 64'd0;
        end else begin
            if (pop) begin
                hl[hw] <= fa[fa_r[5:0]]; fa_r <= fa_r + 7'd1;
                if (idle_left != 11'd0) begin hr[hw] <= S_IDLE; idle_left <= idle_left - 11'd1; end
                else begin hr[hw] <= fb[fb_r[5:0]]; fb_r <= fb_r + 7'd1; end
                hw <= hw + 7'd1; ph <= ph + 2'd1;
                if (ph == 2'd3) begin fir_busy <= 1'b1; k <= 7'd0; newest <= hw; accl <= '0; accr <= '0; end
            end
            // MAC: stage 1 reads coefficient and history, stage 2 multiplies and accumulates
            mac_v <= 1'b0; mac_last <= 1'b0;
            if (fir_busy && !fin && !mac_last) begin
                if (k != 7'(TAPS)) begin
                    c_r <= coef[k]; xl_r <= hl[newest - k]; xr_r <= hr[newest - k];
                    mac_v <= 1'b1; mac_last <= k == 7'(TAPS - 1); k <= k + 7'd1;
                end
            end
            if (mac_v) begin
                accl <= accl + 49'(c_r * $signed({1'b0, xl_r}));
                accr <= accr + 49'(c_r * $signed({1'b0, xr_r}));
                if (mac_last) fin <= 1'b1;
            end
            if (fin) begin
                // accl/accr are complete this clk
                yl = 26'(accl >>> 17); yr = 26'(accr >>> 17);
                el = yl - 26'(dcl >>> 12); er = yr - 26'(dcr >>> 12);
                aud_l <= sat16((48'(el) * 48'sd13713) >>> 21);
                aud_r <= sat16((48'(er) * 48'sd13713) >>> 21);
                dcl <= dcl + (((38'(yl) <<< 12) - dcl) >>> 12);
                dcr <= dcr + (((38'(yr) <<< 12) - dcr) >>> 12);
                aud_tick <= 1'b1; fir_busy <= 1'b0;
            end
            if (aud_tick) begin
                frames <= frames + 32'd1;
                hash <= {hash[62:0], hash[63]} ^ {32'd0, aud_l, aud_r};
            end
        end
    end

endmodule

`default_nettype wire
