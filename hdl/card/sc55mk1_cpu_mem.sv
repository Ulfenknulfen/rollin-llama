// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// sc55mk1_cpu_mem.sv — CPU-side memory for the sc55mk1 card core.
// rom1 (32KB) is BRAM, synthesized EMPTY and filled at boot through the
// rom1_w* port (the core routes bulk-link pushes at the hw 0x700000 window
// here, byte-serial) — no Roland data in the bitstream. SRAM is 32KB of BRAM.
// rom2 (256KB) is NOT resident: it lives in PSRAM at halfword 0x180000,
// right after the waves (sc55mk1_core ROM2_BASE_W) behind a 64KB direct-
// mapped I/D-cache (2048 lines x 32 bytes, 16 RAMB36 data + LUTRAM tags
// — quadrupled from 16KB: the H8 core's thinner cycle
// margin exposed conflict-miss stalls as ~5% pops sags in dense song
// sections; a quarter of rom2 resident collapses them),
// refilled over the r2f_* port by sc55mk1_core's PSRAM wave arbiter. A hit
// keeps the exact 2-cycle ack rhythm of a plain BRAM; a miss just
// withholds ack while the line streams in (~30 clk) — stall-transparent
// to the H8, so bit-exactness is unaffected. This is the A50T/S50 BRAM
// lever: 64 RAMB36 of firmware -> 4.5.
// The page map is the one the reference renders used:
//   page 0 : <0x8000 rom1 | 0x8000-0xDFFF sram | else 0xFF  (writes <0x8000 ignored)
//   page 5 : full sram window (sram index = off[14:0], same as page 0)
//   pages 10-13 : 0xFF ; pages 6,7 : 0x00
//   else  : rom2; the mk1 bit-19 quirk cancels under the 256KB mask -> a[17:0]
//
// BRAM-inference discipline (learned the hard way — the first build dissolved
// rom2 into ~30K LUTs): each array gets ONE unconditional sync-read register
// on its own line and, for sram, ONE conditional write site; the page decode
// runs in parallel as a registered selector, and mem_rdata is a comb mux of
// the q registers. Ack (and data) are valid one cycle after req.
//
// The reset vector is a parameter (= first 4 bytes of rom1) so rom1 needs no
// second read port: sc55mk1_rom1.bin mk1 v1.21 begins 00 00 01 6c.

module sc55mk1_cpu_mem #(
    // First 4 bytes of the (pushed) rom1: a constant of the SHA-verified
    // v1.21 image, kept as a parameter so rom1 needs no second read port.
    parameter logic [31:0] RESET_VECTOR = 32'h0000016c
)(
    input  logic        clk,

    // boot-time rom1 fill (byte-serial, from the bulk-link 0x700000 window)
    input  logic        rom1_we,
    input  logic [14:0] rom1_waddr,
    input  logic [7:0]  rom1_wdata,

    // rom2 cache refill (served by sc55mk1_core over the PSRAM wave port):
    // req holds until done; 16 words of the line arrive as wen pulses.
    output logic        r2f_req,
    output logic [12:0] r2f_line,      // rom2 line index = addr[17:5]
    input  logic        r2f_wen,
    input  logic [15:0] r2f_wdata,
    input  logic        r2f_done,

    // sweep SRAM to 0x00 (power-on equivalent); hold clear until !clear_busy
    input  logic        clear,
    output logic        clear_busy,

    input  logic        mem_req,
    input  logic        mem_we,
    input  logic [23:0] mem_addr,
    input  logic [7:0]  mem_wdata,
    output logic [7:0]  mem_rdata,
    output logic        mem_ack,

    output logic [31:0] reset_vector
);

    (* ram_style = "block" *) logic [7:0] rom1 [0:32767];
    // sram banked 4 x 8KB: a monolithic writable 32K x 8 is "infeasible" for
    // block RAM (Synth 8-6849 — deep-narrow TDP) and silently dissolved into
    // 6,144 LUTs of RAM64M. 8K x 8 is the proven ufifo shape; a registered
    // bank selector muxes the four sync-read q regs (same 1-cycle timing).
    (* ram_style = "block" *) logic [7:0] sram0 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram1 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram2 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram3 [0:8191];
    // rom2 cache: 32K x 16 data (64KB, 16 RAMB36) + 2048 x {valid, tag[1:0]}
    // tags in LUTRAM. Line = 32 bytes = 16 PSRAM halfwords. addr[17:0] splits
    // tag [17:16] / index [15:5] / offset [4:0]. Contents are ROM-constant,
    // so valids are set once per config and never invalidated (they survive
    // piece resets — the backing data can't change).
    (* ram_style = "block" *) logic [15:0] cdata [0:32767];
    logic [2:0] ctag [0:2047];

    initial begin
        for (int i = 0; i < 2048; i++) ctag[i] = 3'h0;
        for (int i = 0; i < 8192; i++) begin
            sram0[i] = 8'h00; sram1[i] = 8'h00;
            sram2[i] = 8'h00; sram3[i] = 8'h00;
        end
    end

    assign reset_vector = RESET_VECTOR;

    wire [3:0]  page4 = mem_addr[19:16];
    wire [15:0] off   = mem_addr[15:0];

    // page decode -> read source (comb, registered alongside the reads)
    typedef enum logic [2:0] { S_ROM1, S_ROM2, S_SRAM, S_FF, S_00 } src_e;
    src_e src_c;
    always_comb begin
        if (page4 == 4'd0) begin
            if (off < 16'h8000)      src_c = S_ROM1;
            else if (off < 16'hE000) src_c = S_SRAM;
            else                     src_c = S_FF;
        end else if (page4 == 4'd5)                    src_c = S_SRAM;
        else if (page4 >= 4'd10 && page4 <= 4'd13)     src_c = S_FF;
        else if (page4 == 4'd6 || page4 == 4'd7)       src_c = S_00;
        else                                           src_c = S_ROM2;
    end

    wire sram_we = mem_req && mem_we &&
                   ((page4 == 4'd0 && off >= 16'h8000 && off < 16'hE000) ||
                    (page4 == 4'd5));

    // one unconditional sync read per array + one conditional write per bank
    logic [7:0] rom1_q;
    logic [7:0] s_q [0:3];
    logic [1:0] sbank_r;
    always_ff @(posedge clk) begin
        rom1_q <= rom1[mem_addr[14:0]];
    end
    // the single conditional write site (boot fill; quiet after DONE)
    always_ff @(posedge clk) begin
        if (rom1_we) rom1[rom1_waddr] <= rom1_wdata;
    end
    wire [7:0] sram_q = s_q[sbank_r];

    // rom2 cache lookup (continuous sync reads, registered compare operands)
    logic [15:0] cdata_q;
    logic [2:0]  ctag_q;
    logic        a0_r;
    logic [1:0]  atag_r;
    logic [12:0] aline_r;
    logic [3:0]  rf_beat;
    always_ff @(posedge clk) begin
        cdata_q <= cdata[mem_addr[15:1]];
        if (r2f_wen) cdata[{r2f_line[10:0], rf_beat}] <= r2f_wdata;
    end
    always_ff @(posedge clk) begin
        ctag_q  <= ctag[mem_addr[15:5]];
        a0_r    <= mem_addr[0];
        atag_r  <= mem_addr[17:16];
        aline_r <= mem_addr[17:5];
        if (r2f_done) ctag[r2f_line[10:0]] <= {1'b1, r2f_line[12:11]};
    end
    wire       r2_hit  = ctag_q[2] && (ctag_q[1:0] == atag_r);
    wire [7:0] rom2_q  = a0_r ? cdata_q[15:8] : cdata_q[7:0];
    // clear sweeps all four banks in parallel (8K cycles)
    logic [12:0] clr_i;
    always_ff @(posedge clk) begin
        if (clear && !clear_busy) begin
            clear_busy <= 1'b1; clr_i <= '0;
        end else if (clear_busy) begin
            clr_i <= clr_i + 13'd1;
            if (clr_i == 13'd8191) clear_busy <= 1'b0;
        end
    end
    wire [12:0] s_waddr = clear_busy ? clr_i : mem_addr[12:0];
    wire [7:0]  s_wdata = clear_busy ? 8'h00 : mem_wdata;
    always_ff @(posedge clk) begin
        if (clear_busy || (sram_we && mem_addr[14:13] == 2'd0)) sram0[s_waddr] <= s_wdata;
        s_q[0] <= sram0[mem_addr[12:0]];
    end
    always_ff @(posedge clk) begin
        if (clear_busy || (sram_we && mem_addr[14:13] == 2'd1)) sram1[s_waddr] <= s_wdata;
        s_q[1] <= sram1[mem_addr[12:0]];
    end
    always_ff @(posedge clk) begin
        if (clear_busy || (sram_we && mem_addr[14:13] == 2'd2)) sram2[s_waddr] <= s_wdata;
        s_q[2] <= sram2[mem_addr[12:0]];
    end
    always_ff @(posedge clk) begin
        if (clear_busy || (sram_we && mem_addr[14:13] == 2'd3)) sram3[s_waddr] <= s_wdata;
        s_q[3] <= sram3[mem_addr[12:0]];
    end
    always_ff @(posedge clk) sbank_r <= mem_addr[14:13];

    // ack pipeline: data (via the q regs) is valid one cycle after req
    // ack pipeline: 2-cycle rhythm (ack, gap) — the 1-cycle variant kept ack
    // high across held requests and broke the core handshake (sim-gated:
    // chord died at frame 1). Revisit only with a req-edge-qualified design.
    logic ack_r = 1'b0;
    src_e src_r;
    logic we_r;
    always_ff @(posedge clk) begin
        ack_r <= mem_req && !ack_r;
        src_r <= src_c;
        we_r  <= mem_we;
    end
    // rom2 reads only ack on a cache hit; the rhythm keeps toggling while the
    // request is held, so the first ack_r-high cycle after the refill commits
    // completes the access. Writes to rom2 pages (never issued by the mk1
    // firmware, but architecturally ignorable) ack unconditionally.
    assign mem_ack = ack_r && (src_r != S_ROM2 || we_r || r2_hit);

    // miss -> refill request (one at a time; the H8 is blocked on ack anyway)
    always_ff @(posedge clk) begin
        if (r2f_req) begin
            if (r2f_wen)  rf_beat <= rf_beat + 4'd1;
            if (r2f_done) r2f_req <= 1'b0;
        end else if (ack_r && src_r == S_ROM2 && !we_r && !r2_hit && mem_req) begin
            r2f_req  <= 1'b1;
            r2f_line <= aline_r;
            rf_beat  <= 4'd0;
        end
    end
    always_comb begin
        unique case (src_r)
            S_ROM1: mem_rdata = rom1_q;
            S_ROM2: mem_rdata = rom2_q;
            S_SRAM: mem_rdata = sram_q;
            S_00:   mem_rdata = 8'h00;
            default: mem_rdata = 8'hFF;
        endcase
    end

endmodule
