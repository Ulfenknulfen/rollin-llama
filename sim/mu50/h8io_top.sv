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
    output wire [7:0] irq_vector, output wire irq_ack
);
    wire b_req, b_ack_c; wire [1:0] b_kind; wire [23:0] b_addr; wire [15:0] b_wdata; reg [15:0] b_rdata; reg b_ack;
    wire [7:0] irq_vec, ack_vec, ccr, syscr; wire filt_upd;
    assign irq_vector = irq_vec;
    h8h_core u_cpu (.clk, .rst, .b_req, .b_kind, .b_addr_o(b_addr), .b_wdata_o(b_wdata), .b_ack, .b_rdata, .vcyc,
        .irq_vector(irq_vec), .irq_ack, .irq_ack_vec(ack_vec), .filt_upd, .ccr, .syscr, .illegal, .tr_v, .tr_pc, .tr_cyc, .tr_regs);
    reg io_req, sync_req; wire io_ack, io_mine, sync_ack; wire [15:0] io_rdata;
    h83003_io u_io (.clk, .rst, .io_req, .io_we(b_kind[1]), .io_sz16(!b_kind[0]), .io_addr(b_addr[7:0]), .io_wdata(b_wdata),
        .io_ack, .io_rdata, .io_mine, .now(vcyc), .sync_req, .sync_ack, .irq_vector(irq_vec), .cpu_irq_ack(irq_ack), .cpu_irq_vec(ack_vec),
        .cpu_filt_upd(filt_upd), .cpu_ccr(ccr), .syscr, .inj_v, .inj_vec, .inj_set);
    wire is_io = b_addr >= 24'hffff1c;
    localparam [2:0] G_IDLE = 0, G_IO = 1, G_X = 2, G_SYNC = 3, G_ACK = 4;
    reg [2:0] g;
    assign syncing = (g == G_SYNC);
    reg rd_v; reg [7:0] rd_a; reg [15:0] rd_d;
    assign io_rd_v = rd_v; assign io_rd_addr = rd_a; assign io_rd_data = rd_d;
    always @(posedge clk) begin
        b_ack <= 1'b0; rd_v <= 1'b0;
        if (rst) begin g <= G_IDLE; io_req <= 0; sync_req <= 0; x_req <= 0; end
        else case (g)
        G_IDLE: if (b_req && !b_ack) begin
            if (is_io) begin io_req <= 1'b1; g <= G_IO; end
            else begin x_req <= 1'b1; x_kind <= b_kind; x_addr <= b_addr; x_wdata <= b_wdata; g <= G_X; end
        end
        G_IO: if (io_ack) begin
            io_req <= 1'b0;
            if (io_mine) begin b_rdata <= io_rdata; rd_v <= !b_kind[1]; rd_a <= b_addr[7:0]; rd_d <= io_rdata; sync_req <= 1'b1; g <= G_SYNC; end
            else begin x_req <= 1'b1; x_kind <= b_kind; x_addr <= b_addr; x_wdata <= b_wdata; g <= G_X; end
        end
        G_X: if (x_ack) begin x_req <= 1'b0; b_rdata <= x_rdata; sync_req <= 1'b1; g <= G_SYNC; end
        G_SYNC: if (sync_ack) begin sync_req <= 1'b0; b_ack <= 1'b1; g <= G_ACK; end
        G_ACK: g <= G_IDLE;
        default: g <= G_IDLE;
        endcase
    end
endmodule
`default_nettype wire
