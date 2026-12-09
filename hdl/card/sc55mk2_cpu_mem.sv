// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// sc55mk2_cpu_mem.sv — CPU-side memory for the sc55mk2 card core.
// Clone of sc55mk1_cpu_mem with the mk2 memory map (the page map the mk2 reference renders used):
//   page 0     : <0x8000 rom1 | 0x8000-0xDFFF sram | else 0xFF
//                (0xE000-0xEFFF never reaches here — synth_top_mk2 owns the
//                 PCM/SM windows; F000+ reads are firmware-dead, serve 0xFF)
//   pages 10,11: sram window (index off[14:0]); WRITES only via page 10
//   pages 5,12,13 : 0xFF ; pages 6,7 : 0x00
//   else (1-4, 8,9, 14,15) : rom2, folded r2a = {a[19], a[17:0]} — the mk2
//   512KB map: (a & 0x3ffff) | (a & 0x80000 ? 0x40000 : 0)
// rom2 is 512KB in PSRAM behind the same 64KB direct-mapped cache geometry
// as mk1 (2048 lines x 32 bytes, 16 RAMB36 data + LUTRAM tags). The 19-bit
// r2a space keeps a 14-bit refill line (r2f_line = r2a[18:5]); the
// tag/index split of that line is {r2a[18:16], r2a[15:5]}. Data array is block RAM; do not
// drop ram_style or the fill will dissolve into LUTRAM.
// BRAM-inference discipline identical to sc55mk1_cpu_mem (see its header).

module sc55mk2_cpu_mem #(
    // first 4 bytes of the (boot-pushed) mk2 v1.01 rom1
    parameter logic [31:0] RESET_VECTOR = 32'h0000016c
)(
    input  logic        clk,

    // boot-time rom1 fill (byte-serial, from the bulk-link 0x700000 window)
    input  logic        rom1_we,
    input  logic [14:0] rom1_waddr,
    input  logic [7:0]  rom1_wdata,

    // rom2 cache refill (served by sc55mk2_core over the PSRAM burst port)
    output logic        r2f_req,
    output logic [13:0] r2f_line,      // rom2 line index = r2a[18:5]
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
    (* ram_style = "block" *) logic [7:0] sram0 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram1 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram2 [0:8191];
    (* ram_style = "block" *) logic [7:0] sram3 [0:8191];
    // rom2 cache: 32K x 16 data (64KB, 16 RAMB36) + 2048 x {valid, tag[2:0]}
    // tags in LUTRAM. Line = 32 bytes = 16 PSRAM halfwords. r2a[18:0] splits
    // tag [18:16] / index [15:5] / offset [4:0].
    (* ram_style = "block" *) logic [15:0] cdata [0:32767];
    logic [3:0] ctag [0:2047];

    initial begin
        for (int i = 0; i < 2048; i++) ctag[i] = 4'h0;
        for (int i = 0; i < 8192; i++) begin
            sram0[i] = 8'h00; sram1[i] = 8'h00;
            sram2[i] = 8'h00; sram3[i] = 8'h00;
        end
    end

    assign reset_vector = RESET_VECTOR;

    wire [3:0]  page4 = mem_addr[19:16];
    wire [15:0] off   = mem_addr[15:0];
    // mk2 rom2 fold: (a & 0x3ffff) | (a & 0x80000 ? 0x40000 : 0)
    wire [18:0] r2a   = {mem_addr[19], mem_addr[17:0]};

    typedef enum logic [2:0] { S_ROM1, S_ROM2, S_SRAM, S_FF, S_00 } src_e;
    src_e src_c;
    always_comb begin
        if (page4 == 4'd0) begin
            if (off < 16'h8000)      src_c = S_ROM1;
            else if (off < 16'hE000) src_c = S_SRAM;
            else                     src_c = S_FF;
        end else if (page4 == 4'd10 || page4 == 4'd11)              src_c = S_SRAM;
        else if (page4 == 4'd5 || page4 == 4'd12 || page4 == 4'd13) src_c = S_FF;
        else if (page4 == 4'd6 || page4 == 4'd7)                    src_c = S_00;
        else                                                        src_c = S_ROM2;
    end

    wire sram_we = mem_req && mem_we &&
                   ((page4 == 4'd0 && off >= 16'h8000 && off < 16'hE000) ||
                    (page4 == 4'd10));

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
    logic [3:0]  ctag_q;
    logic        a0_r;
    logic [2:0]  atag_r;
    logic [13:0] aline_r;
    logic [3:0]  rf_beat;
    always_ff @(posedge clk) begin
        cdata_q <= cdata[r2a[15:1]];
        if (r2f_wen) cdata[{r2f_line[10:0], rf_beat}] <= r2f_wdata;
    end
    always_ff @(posedge clk) begin
        ctag_q  <= ctag[r2a[15:5]];
        a0_r    <= mem_addr[0];
        atag_r  <= r2a[18:16];
        aline_r <= r2a[18:5];
        if (r2f_done) ctag[r2f_line[10:0]] <= {1'b1, r2f_line[13:11]};
    end
    wire       r2_hit  = ctag_q[3] && (ctag_q[2:0] == atag_r);
    wire [7:0] rom2_q  = a0_r ? cdata_q[15:8] : cdata_q[7:0];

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

    // ack pipeline: 2-cycle rhythm, identical to sc55mk1_cpu_mem
    logic ack_r = 1'b0;
    src_e src_r;
    logic we_r;
    always_ff @(posedge clk) begin
        ack_r <= mem_req && !ack_r;
        src_r <= src_c;
        we_r  <= mem_we;
    end
    assign mem_ack = ack_r && (src_r != S_ROM2 || we_r || r2_hit);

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
