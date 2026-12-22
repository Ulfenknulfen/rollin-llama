// GENERATED once from MAME h8.cpp patterns (mkh8.py companion); flags as MAME sets them
    task automatic do_add8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2; reg [8:0] r; reg [4:0] h;
        begin v1 = a1[7:0]; v2 = a2[7:0]; r = {1'b0, v1} + {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[3:0]} + {1'b0, v2[3:0]}; if (h[4]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[7:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[7:0][7]) t_CCR = t_CCR | 8'h08;
            if (~(v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            if (r[8]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[7:0]); end
    endtask
    task automatic do_sub8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2; reg [8:0] r; reg [4:0] h;
        begin v1 = a1[7:0]; v2 = a2[7:0]; r = {1'b0, v1} - {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[3:0]} - {1'b0, v2[3:0]}; if (h[4]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[7:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[7:0][7]) t_CCR = t_CCR | 8'h08;
            if ((v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            if (r[8]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[7:0]); end
    endtask
    task automatic do_inc8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2, r;
        begin v1 = a1[7:0]; v2 = a2[7:0]; r = v1 + v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[7]) t_CCR = t_CCR | 8'h08;
            if (~(v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_dec8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2, r;
        begin v1 = a1[7:0]; v2 = a2[7:0]; r = v1 - v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[7]) t_CCR = t_CCR | 8'h08;
            if ((v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_shal8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[7]) t_CCR = t_CCR | 8'h01;
            if ((v[7] != v[6])) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shll8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[7]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shlr8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04;
            res = 32'(n); end
    endtask
    task automatic do_shar8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[6]) begin n[7] = 1'b1; t_CCR = t_CCR | 8'h08; end
            res = 32'(n); end
    endtask
    task automatic do_rotl8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[7]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[6:0], v[7]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotr8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[0], v[7:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxl8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[7]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[6:0], c};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxr8(input [31:0] a, output [31:0] res);
        reg [7:0] v, n; reg c;
        begin v = a[7:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {c, v[7:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[7]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic set_nzv8(input [31:0] a); reg [7:0] v; begin v = a[7:0]; t_CCR = t_CCR & ~8'h0e; if (v == 0) t_CCR = t_CCR | 8'h04; else if (v[7]) t_CCR = t_CCR | 8'h08; end endtask
    task automatic do_add16(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [15:0] v1, v2; reg [16:0] r; reg [12:0] h;
        begin v1 = a1[15:0]; v2 = a2[15:0]; r = {1'b0, v1} + {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[11:0]} + {1'b0, v2[11:0]}; if (h[12]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[15:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[15:0][15]) t_CCR = t_CCR | 8'h08;
            if (~(v1[15] ^ v2[15]) & (v1[15] ^ r[15])) t_CCR = t_CCR | 8'h02;
            if (r[16]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[15:0]); end
    endtask
    task automatic do_sub16(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [15:0] v1, v2; reg [16:0] r; reg [12:0] h;
        begin v1 = a1[15:0]; v2 = a2[15:0]; r = {1'b0, v1} - {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[11:0]} - {1'b0, v2[11:0]}; if (h[12]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[15:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[15:0][15]) t_CCR = t_CCR | 8'h08;
            if ((v1[15] ^ v2[15]) & (v1[15] ^ r[15])) t_CCR = t_CCR | 8'h02;
            if (r[16]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[15:0]); end
    endtask
    task automatic do_inc16(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [15:0] v1, v2, r;
        begin v1 = a1[15:0]; v2 = a2[15:0]; r = v1 + v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[15]) t_CCR = t_CCR | 8'h08;
            if (~(v1[15] ^ v2[15]) & (v1[15] ^ r[15])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_dec16(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [15:0] v1, v2, r;
        begin v1 = a1[15:0]; v2 = a2[15:0]; r = v1 - v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[15]) t_CCR = t_CCR | 8'h08;
            if ((v1[15] ^ v2[15]) & (v1[15] ^ r[15])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_shal16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[15]) t_CCR = t_CCR | 8'h01;
            if ((v[15] != v[14])) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shll16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[15]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shlr16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04;
            res = 32'(n); end
    endtask
    task automatic do_shar16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[14]) begin n[15] = 1'b1; t_CCR = t_CCR | 8'h08; end
            res = 32'(n); end
    endtask
    task automatic do_rotl16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[15]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[14:0], v[15]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotr16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[0], v[15:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxl16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[15]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[14:0], c};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxr16(input [31:0] a, output [31:0] res);
        reg [15:0] v, n; reg c;
        begin v = a[15:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {c, v[15:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[15]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic set_nzv16(input [31:0] a); reg [15:0] v; begin v = a[15:0]; t_CCR = t_CCR & ~8'h0e; if (v == 0) t_CCR = t_CCR | 8'h04; else if (v[15]) t_CCR = t_CCR | 8'h08; end endtask
    task automatic set_nz16(input [31:0] a); reg [15:0] v; begin v = a[15:0]; t_CCR = t_CCR & ~8'h0c; if (v == 0) t_CCR = t_CCR | 8'h04; else if (v[15]) t_CCR = t_CCR | 8'h08; end endtask
    task automatic do_add32(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [31:0] v1, v2; reg [32:0] r; reg [28:0] h;
        begin v1 = a1[31:0]; v2 = a2[31:0]; r = {1'b0, v1} + {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[27:0]} + {1'b0, v2[27:0]}; if (h[28]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[31:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[31:0][31]) t_CCR = t_CCR | 8'h08;
            if (~(v1[31] ^ v2[31]) & (v1[31] ^ r[31])) t_CCR = t_CCR | 8'h02;
            if (r[32]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[31:0]); end
    endtask
    task automatic do_sub32(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [31:0] v1, v2; reg [32:0] r; reg [28:0] h;
        begin v1 = a1[31:0]; v2 = a2[31:0]; r = {1'b0, v1} - {1'b0, v2};
            t_CCR = t_CCR & ~8'h0f;
            h = {1'b0, v1[27:0]} - {1'b0, v2[27:0]}; if (h[28]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[31:0] == 0) t_CCR = t_CCR | 8'h04; else if (r[31:0][31]) t_CCR = t_CCR | 8'h08;
            if ((v1[31] ^ v2[31]) & (v1[31] ^ r[31])) t_CCR = t_CCR | 8'h02;
            if (r[32]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[31:0]); end
    endtask
    task automatic do_inc32(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [31:0] v1, v2, r;
        begin v1 = a1[31:0]; v2 = a2[31:0]; r = v1 + v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[31]) t_CCR = t_CCR | 8'h08;
            if (~(v1[31] ^ v2[31]) & (v1[31] ^ r[31])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_dec32(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [31:0] v1, v2, r;
        begin v1 = a1[31:0]; v2 = a2[31:0]; r = v1 - v2;
            t_CCR = t_CCR & ~8'h0e;
            if (r == 0) t_CCR = t_CCR | 8'h04; else if (r[31]) t_CCR = t_CCR | 8'h08;
            if ((v1[31] ^ v2[31]) & (v1[31] ^ r[31])) t_CCR = t_CCR | 8'h02;
            res = 32'(r); end
    endtask
    task automatic do_shal32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[31]) t_CCR = t_CCR | 8'h01;
            if ((v[31] != v[30])) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shll32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[31]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v << 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_shlr32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04;
            res = 32'(n); end
    endtask
    task automatic do_shar32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = v >> 1;
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[30]) begin n[31] = 1'b1; t_CCR = t_CCR | 8'h08; end
            res = 32'(n); end
    endtask
    task automatic do_rotl32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[31]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[30:0], v[31]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotr32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[0], v[31:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxl32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[31]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {v[30:0], c};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic do_rotxr32(input [31:0] a, output [31:0] res);
        reg [31:0] v, n; reg c;
        begin v = a[31:0]; c = t_CCR[0]; t_CCR = t_CCR & ~8'h0f;
            if (v[0]) t_CCR = t_CCR | 8'h01;
            if (1'b0) t_CCR = t_CCR | 8'h02;
            n = {c, v[31:1]};
            if (n == 0) t_CCR = t_CCR | 8'h04; else if (n[31]) t_CCR = t_CCR | 8'h08;
            res = 32'(n); end
    endtask
    task automatic set_nzv32(input [31:0] a); reg [31:0] v; begin v = a[31:0]; t_CCR = t_CCR & ~8'h0e; if (v == 0) t_CCR = t_CCR | 8'h04; else if (v[31]) t_CCR = t_CCR | 8'h08; end endtask
    task automatic set_nz32(input [31:0] a); reg [31:0] v; begin v = a[31:0]; t_CCR = t_CCR & ~8'h0c; if (v == 0) t_CCR = t_CCR | 8'h04; else if (v[31]) t_CCR = t_CCR | 8'h08; end endtask
    task automatic do_addx8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2; reg [8:0] r; reg [4:0] h; reg c;
        begin v1 = a1[7:0]; v2 = a2[7:0]; c = t_CCR[0]; r = {1'b0, v1} + {1'b0, v2} + {8'd0, c};
            t_CCR = t_CCR & ~8'h0b;
            h = {1'b0, v1[3:0]} + {1'b0, v2[3:0]} + {4'd0, c}; if (h[4]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[7:0] != 0) t_CCR = t_CCR & ~8'h04;
            if (r[7]) t_CCR = t_CCR | 8'h08;
            if (~(v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            if (r[8]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[7:0]); end
    endtask
    task automatic do_subx8(input [31:0] a1, input [31:0] a2, output [31:0] res);
        reg [7:0] v1, v2; reg [8:0] r; reg [4:0] h; reg c;
        begin v1 = a1[7:0]; v2 = a2[7:0]; c = t_CCR[0]; r = {1'b0, v1} - {1'b0, v2} - {8'd0, c};
            t_CCR = t_CCR & ~8'h0b;
            h = {1'b0, v1[3:0]} - {1'b0, v2[3:0]} - {4'd0, c}; if (h[4]) t_CCR = t_CCR | 8'h20; else t_CCR = t_CCR & ~8'h20;
            if (r[7:0] != 0) t_CCR = t_CCR & ~8'h04;
            if (r[7]) t_CCR = t_CCR | 8'h08;
            if ((v1[7] ^ v2[7]) & (v1[7] ^ r[7])) t_CCR = t_CCR | 8'h02;
            if (r[8]) t_CCR = t_CCR | 8'h01;
            res = 32'(r[7:0]); end
    endtask
