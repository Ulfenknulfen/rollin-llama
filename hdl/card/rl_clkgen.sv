// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_clkgen.sv: Rollin' Llama clock + reset root. One MMCM recipe for every
// persona; only the multiplier and dividers differ.
// =============================================================================
// Single-oscillator architecture: everything grows from the 24.576 MHz XO
// (ball D18, SRCC). VCO = 24.576 x VCO_MULT, then (PSRAM card):
//   sc55 / gs2k:       VCO x30 = 737.28, SYS_DIV 18 -> clk_sys 40.96 MHz,
//                      PS_DIV 6  -> clk_ps 122.88 MHz (3 x clk_sys)
//   mt32 / cm32l:      VCO x32 = 786.432, SYS_DIV 16 -> clk_sys 49.152 MHz,
//                      PS_DIV 8  -> clk_ps 98.304 MHz (2 x clk_sys; 3x would
//                      be 147 MHz, over the APS6404L's 144; the LA
//                      personas are not memory-latency bound)
// clk_ps is an exact integer multiple of clk_sys out of the same MMCM, phase
// 0: the rl_psram_ctrl <-> bridge paths are synchronous and STA-timed.
// clk_ps_cap is clk_ps again at PS_CAP_PHASE_DEG: it clocks the PSRAM read-
// capture IOB flops (the chip answers tACLK after the pad clock's falling
// edge plus the board round trip). Phase + rl_psram_ctrl's RD_LAT are the
// read-capture tunables.
// clk_mclk = the XO native 24.576 MHz through its own BUFG. It clocks I2S TX
// and the audio elastic FIFO's pop side (sc55mk1, gs2k) or the LA32 engine
// root (mt32, cm32l); sc55mk2 uses clk_aud. The MMCM CLKIN takes the pin
// route directly (D18 is clock-capable); the BUFG is a separate branch.
//
// Reset: long post-lock stretcher (2^18 clk_sys ~ 6.4/5.3 ms at 40.96/49.152)
// for cold boot: the PSRAM start-up sequence wants a settled clock tree.
// rst_mclk is the same reset synchronized into the mclk domain (4FF).
// =============================================================================
`default_nettype none

module rl_clkgen #(
    parameter real    VCO_MULT            = 30.0,   // 30 = SC-55 personas, 32 = mt32/cm32l
    parameter integer SYS_DIV             = 18,     // 18 -> 40.96 (SC-55), 16 @ x32 -> 49.152 (LA)
    parameter integer PS_DIV              = 6,      // clk_ps: 6 -> 122.88 (3x), 8 @ x32 -> 98.304 (2x)
    parameter real    PS_CAP_PHASE_DEG    = 75.0,   // read-capture clock phase: 75 at 122.88 MHz, 22.5 at 98.304 (STA + sim/psram sweep)
    // Auxiliary audio clock = VCO / AUD_DIV on CLKOUT3. 0 = off (clk_aud
    // aliases clk_mclk). sc55mk2: 87 -> 8.4744828 MHz = 256 x 33,103.448 Hz,
    // -1.56 ppm from the mk2 DAC rate.
    parameter integer AUD_DIV             = 0
) (
    input  wire clk_24576_pin,   // XO input (top-level port, ball D18)

    output wire clk_sys,         // VCO / SYS_DIV, 0 deg
    output wire clk_ps,          // PSRAM interface clock, VCO / PS_DIV, 0 deg
    output wire clk_ps_cap,      // same, at PS_CAP_PHASE_DEG: read-capture flops
    output wire clk_mclk,        // 24.576 native (BUFG)
    output wire clk_aud,         // VCO / AUD_DIV (BUFG), or clk_mclk when off

    output wire pll_locked,
    output wire rst_sys,         // active high, clk_sys domain, post-lock stretched
    output wire rst_mclk,        // rst_sys synchronized into clk_mclk
    output wire rst_aud          // rst_sys synchronized into clk_aud
);

    BUFG b_root (.I(clk_24576_pin), .O(clk_mclk));

    wire pll_fb;
    wire clk_sys_ub, clk_ps_ub, clk_cap_ub;

    wire clk_aud_ub;

    MMCME2_BASE #(
        .BANDWIDTH("OPTIMIZED"), .CLKIN1_PERIOD(40.690), .DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT_F(VCO_MULT), .CLKFBOUT_PHASE(0.000),
        .CLKOUT0_DIVIDE_F(1.0 * SYS_DIV), .CLKOUT0_DUTY_CYCLE(0.500), .CLKOUT0_PHASE(0.000),
        .CLKOUT1_DIVIDE(PS_DIV),          .CLKOUT1_DUTY_CYCLE(0.500), .CLKOUT1_PHASE(0.000),
        .CLKOUT2_DIVIDE(PS_DIV),          .CLKOUT2_DUTY_CYCLE(0.500),
        .CLKOUT2_PHASE(PS_CAP_PHASE_DEG),
        .CLKOUT3_DIVIDE((AUD_DIV != 0) ? AUD_DIV : 100),
        .STARTUP_WAIT("FALSE")
    ) sys_pll (
        .CLKIN1(clk_24576_pin), .CLKFBIN(pll_fb), .CLKFBOUT(pll_fb),
        .CLKOUT0(clk_sys_ub), .CLKOUT1(clk_ps_ub), .CLKOUT2(clk_cap_ub),
        .CLKOUT3(clk_aud_ub), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2B(), .CLKOUT3B(), .CLKFBOUTB(),
        .LOCKED(pll_locked), .PWRDWN(1'b0), .RST(1'b0)
    );
    BUFG b_sys   (.I(clk_sys_ub),   .O(clk_sys));
    BUFG b_ps    (.I(clk_ps_ub),    .O(clk_ps));
    BUFG b_cap   (.I(clk_cap_ub),   .O(clk_ps_cap));
    generate if (AUD_DIV != 0) begin : g_aud
        BUFG b_aud (.I(clk_aud_ub), .O(clk_aud));
    end else begin : g_aud_off
        assign clk_aud = clk_mclk;   // unused CLKOUT3 stays unbuffered
    end endgenerate

    // long post-lock reset (2^18 clk_sys): cold-boot hardening (see header)
    reg [18:0] rst_cnt = '0;
    always @(posedge clk_sys or negedge pll_locked)
        if (!pll_locked)     rst_cnt <= '0;
        else if (!rst_cnt[18]) rst_cnt <= rst_cnt + 19'd1;
    assign rst_sys = ~rst_cnt[18];

    // ASYNC_REG + SHREG_EXTRACT: these are reset SYNCHRONIZERS, not storage.
    // Without SHREG_EXTRACT="no" Vivado packs the chain into an SRL16 — measured
    // report_cdc shows CDC-13 Critical on
    // u_clkgen/mclk_rst_sr_reg[2]_srl3. A shift register living in a LUT has no
    // metastability hardening at all, so the one structure whose whole job is to
    // make reset release safe across clk_sys -> clk_mclk could not do it. That
    // is a prime suspect for mt32/cm32l landing in a different capture class on
    // each boot (14 boots produced 6 distinct acceptance hashes).
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *) reg [3:0] mclk_rst_sr = 4'hF;
    always @(posedge clk_mclk) mclk_rst_sr <= {mclk_rst_sr[2:0], rst_sys};
    assign rst_mclk = mclk_rst_sr[3];

    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "no" *) reg [3:0] aud_rst_sr = 4'hF;
    always @(posedge clk_aud) aud_rst_sr <= {aud_rst_sr[2:0], rst_sys};
    assign rst_aud = aud_rst_sr[3];

endmodule

`default_nettype wire
