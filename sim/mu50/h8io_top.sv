// h8io_top.sv (sim): h8h_core + h83003_io, the external bus out (ROM, RAM,
// and the I/O h83003_io does not model yet), every access followed by the
// event sync, as MAME does
`default_nettype none
module h8io_top (
    input  wire clk, rst,
    output reg  x_req, output reg [1:0] x_kind, output reg [23:0] x_addr, output reg [15:0] x_wdata,
    input  wire x_ack, input wire [15:0] x_rdata,
    output wire [63:0] vcyc,
    output wire syncing,
    input  wire inj_v, input wire [7:0] inj_vec, input wire inj_set,
    output wire illegal, output wire tr_v, output wire [23:0] tr_pc, output wire [63:0] tr_cyc, output wire [255:0] tr_regs,
    output wire io_rd_v, output wire [7:0] io_rd_addr, output wire [15:0] io_rd_data,
    output wire [7:0] irq_vector, output wire irq_ack,
    input  wire [7:0] disp_addr, output wire [7:0] disp_q,
    // time-slice boundaries (rx line writes) from the bench, taken before the first access after bnd_t
    input  wire bnd_v, input wire [63:0] bnd_t, input wire bnd_rx, input wire bnd_u, input wire bnd_s, output reg bnd_take,
    output wire [1:0] sci_tx
);
    wire b_req, b_ack_c; wire [1:0] b_kind; wire [23:0] b_addr; wire [15:0] b_wdata; reg [15:0] b_rdata; reg b_ack;
    wire [7:0] irq_vec, ack_vec, ccr, syscr; wire filt_upd;
    assign irq_vector = irq_vec;
    h8h_core u_cpu (.clk, .rst, .b_req, .b_kind, .b_addr_o(b_addr), .b_wdata_o(b_wdata), .b_ack, .b_rdata, .vcyc,
        .irq_vector(irq_vec), .irq_ack, .irq_ack_vec(ack_vec), .filt_upd, .ccr, .syscr, .illegal, .tr_v, .tr_pc, .tr_cyc, .tr_regs);
    wire ev_due;
    reg io_req, sync_req; wire io_ack, io_mine, sync_ack; wire [15:0] io_rdata;
    h83003_io u_io (.clk, .rst, .io_req, .io_we(b_kind[1]), .io_sz16(!b_kind[0]), .io_addr(b_addr[7:0]), .io_wdata(b_wdata),
        .io_ack, .io_rdata, .io_mine, .now(vcyc), .sync_req, .sync_ack, .irq_vector(irq_vec), .cpu_irq_ack(irq_ack), .cpu_irq_vec(ack_vec),
        .cpu_filt_upd(filt_upd), .cpu_ccr(ccr), .syscr, .inj_v, .inj_vec, .inj_set,
        .pw_v, .pw_port, .pw_data, .pr_v, .pr_port, .pr_data, .adc_in,
        .bnd_req, .bnd_ack, .bnd_t, .bnd_rx, .bnd_u, .bnd_s, .sci_tx, .sci_re(), .ev_due);
    reg bnd_req; wire bnd_ack;
    wire pw_v, pr_v; wire [3:0] pw_port, pr_port; wire [7:0] pw_data, pr_data; wire [79:0] adc_in;
    wire [7:0] disp_data; wire [6:0] disp_shift; wire disp_on; wire [4:0] leds; wire [2:0] contrast;
    mu50_board u_board (.clk, .rst, .now(vcyc), .pw_v, .pw_port, .pw_data, .pr_v, .pr_port, .pr_data, .adc_in,
        .key_o0(8'hff), .key_o1(8'hff), .key_o2(8'hff), .disp_addr(disp_addr), .disp_data, .disp_shift, .disp_on, .leds, .contrast);
    assign disp_q = disp_data;
    wire is_io = b_addr >= 24'hffff1c;
    localparam [2:0] G_IDLE = 0, G_IO = 1, G_X = 2, G_SYNC = 3, G_ACK = 4, G_BND = 5, G_BCHK = 6;
    reg [2:0] g;
    assign syncing = (g == G_SYNC);
    reg rd_v; reg [7:0] rd_a; reg [15:0] rd_d;
    assign io_rd_v = rd_v; assign io_rd_addr = rd_a; assign io_rd_data = rd_d;
    always @(posedge clk) begin
        b_ack <= 1'b0; rd_v <= 1'b0; bnd_take <= 1'b0;
        if (rst) begin g <= G_IDLE; io_req <= 0; sync_req <= 0; x_req <= 0; bnd_req <= 0; end
        else case (g)
        G_IDLE: if (b_req && !b_ack && !bnd_take) begin
            if (is_io) begin io_req <= 1'b1; g <= G_IO; end
            else begin x_req <= 1'b1; x_kind <= b_kind; x_addr <= b_addr; x_wdata <= b_wdata; g <= G_X; end
        end
        G_IO: if (io_ack) begin
            io_req <= 1'b0;
            if (io_mine) begin b_rdata <= io_rdata; rd_v <= !b_kind[1]; rd_a <= b_addr[7:0]; rd_d <= io_rdata; g <= G_BCHK; end
            else begin x_req <= 1'b1; x_kind <= b_kind; x_addr <= b_addr; x_wdata <= b_wdata; g <= G_X; end
        end
        G_X: if (x_ack) begin x_req <= 1'b0; b_rdata <= x_rdata; g <= G_BCHK; end
        G_BCHK: if (bnd_v && bnd_t <= vcyc && !bnd_take) begin bnd_req <= 1'b1; g <= G_BND; end
                else if (!bnd_take && ev_due) begin sync_req <= 1'b1; g <= G_SYNC; end
                else if (!bnd_take) begin b_ack <= 1'b1; g <= G_IDLE; end   // nothing due: no sync
        G_SYNC: if (sync_ack) begin sync_req <= 1'b0; b_ack <= 1'b1; g <= G_IDLE; end
        G_ACK: g <= G_IDLE;
        G_BND: if (bnd_ack) begin bnd_req <= 1'b0; bnd_take <= 1'b1; g <= G_BCHK; end
        default: g <= G_IDLE;
        endcase
    end
endmodule
`default_nettype wire
