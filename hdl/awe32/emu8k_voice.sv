// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// tables: Vivado reads $readmemh files from its run directory (the build script stages them there)
`ifndef AWE_TAB
`ifdef SYNTHESIS
`define AWE_TAB(f) f
`else
`define AWE_TAB(f) {TDIR, f}
`endif
`endif
// =============================================================================
// emu8k_voice.sv: the EMU8000's 32 voices, bit-exact against
// sim/awe32/emu8k_fx.c (emufx_write and the voice loop of emufx_frame).
//
// One frame (a 44.1 kHz sample) on `go`: the register writes queued since the
// last frame are applied first (wr_*, one every few clocks), then the voices
// run one after another: 4-point B-spline from the sample memory (through
// rd_*, a 32-bit word port with the cache behind it), the Chamberlin filter,
// volume, overshoot, pan and the effect sends, the ISA volume envelope slot,
// both envelopes, both LFOs, the pitch, volume and filter targets, the
// oscillator step and loop. `done` pulses with the frame's sums: mix_l,
// mix_r, rev, cho (to emu8k_fxu).
//
// Register writes: port 0..3 = DATA0, DATA1, DATA2, DATA3, cmd = register << 5
// | channel, hi = the upper word of a doubleword (DATA0's 0x622, CCCA's 0xA22,
// the HWCF words' 0xA22). The INIT words and HWCF4/5 (effect set-up) are not
// taken here: the firmware sends the decoded effect set-up to emu8k_fxu.
//
// Sample memory: EMU8000 word address a -> PSRAM byte address: the ROM
// (0x000000-0x07FFFF) at 0, the RAM (0x200000-0x23FFFF) at 0x100000; every
// other address reads 0.
// =============================================================================
module emu8k_voice #(parameter string TDIR = "") (
    input  wire        clk, rst,
    // register writes (taken while idle, i.e. between frames)
    input  wire        wr_v,
    input  wire [1:0]  wr_port,
    input  wire        wr_hi,
    input  wire [7:0]  wr_cmd,
    input  wire [15:0] wr_data,
    output wire        wr_rdy,
    // one frame
    input  wire        go,
    output reg         busy,
    output reg         done,
    output reg signed [31:0] mix_l, mix_r, rev, cho,
    output reg  [15:0] frames,
    // sample memory (32-bit words, byte address)
    output reg         rd_req,
    output reg  [23:0] rd_addr,
    input  wire        rd_ack,
    input  wire [31:0] rd_word
);
    // ------------------------------------------------------------ tables
    // the big ones in block RAM, read registered: the address comes from
    // registered state, the value one clock later
    (* rom_style = "block" *) reg [59:0] T_W     [0:1023];
    (* rom_style = "block" *) reg [31:0] T_PITCH [0:4095];
    (* rom_style = "block" *) reg [16:0] T_VOL   [0:4095];
    (* rom_style = "block" *) reg [21:0] T_SHAPE [0:2048];
    (* rom_style = "block" *) reg [16:0] T_CF    [0:3199];
    (* rom_style = "block" *) reg [14:0] T_QD    [0:1023];
    // the small ones in LUTs
    (* rom_style = "distributed" *) reg [27:0] T_DECAY [0:127];
    (* rom_style = "distributed" *) reg [21:0] T_MATK  [0:127];
    (* rom_style = "distributed" *) reg [47:0] T_LFOS  [0:255];
    (* rom_style = "distributed" *) reg [15:0] T_H     [0:255];
    initial begin
        $readmemh(`AWE_TAB("awe_w.hex"), T_W);
        $readmemh(`AWE_TAB("awe_pitch_m.hex"), T_PITCH);
        $readmemh(`AWE_TAB("awe_vol_m.hex"), T_VOL);
        $readmemh(`AWE_TAB("awe_mod_shape.hex"), T_SHAPE);
        $readmemh(`AWE_TAB("awe_cham_f.hex"), T_CF);
        $readmemh(`AWE_TAB("awe_cham_qd.hex"), T_QD);
        $readmemh(`AWE_TAB("awe_decay.hex"), T_DECAY);
        $readmemh(`AWE_TAB("awe_mod_atk.hex"), T_MATK);
        $readmemh(`AWE_TAB("awe_lfo_speed.hex"), T_LFOS);
        $readmemh(`AWE_TAB("awe_height.hex"), T_H);
    end

    function automatic [16:0] fatt(input [3:0] q);
        case (q)
        0: fatt = 65536; 1: fatt = 61869; 2: fatt = 57079; 3: fatt = 53269; 4: fatt = 49145; 5: fatt = 44820;
        6: fatt = 40877; 7: fatt = 37690; 8: fatt = 32845; 9: fatt = 30653; 10: fatt = 28607; 11: fatt = 26392;
        12: fatt = 24630; 13: fatt = 22463; 14: fatt = 20487; default: fatt = 18470;
        endcase
    endfunction
    function automatic [16:0] ovs_t(input [3:0] i);   // overshoot excess, Q16
        case (i)
        0: ovs_t = 4915; 1: ovs_t = 5308; 2: ovs_t = 4391; 3: ovs_t = 3473; 4: ovs_t = 2621; 5: ovs_t = 1901;
        6: ovs_t = 1180; 7: ovs_t = 459; default: ovs_t = 0;
        endcase
    endfunction
    localparam signed [31:0] KF = 32'sd396312, KL = 32'sd12681990;
    localparam integer FIDX_MAX = 25287;
    localparam [2:0] ENV_STOPPED = 0, ENV_DELAY = 1, ENV_ATTACK = 2, ENV_HOLD = 3, ENV_RAMP_DOWN = 4, ENV_RAMP_UP = 5, ENV_SUSTAIN = 6;
    localparam [1:0] PEND_NONE = 0, PEND_ATTACK = 1, PEND_RELEASE = 2;

    function automatic [31:0] rate_div(input [7:0] rate);
        reg [7:0] code;
        begin
            if (rate <= 16) rate_div = {24'd0, rate};
            else begin code = rate - 8'd1; rate_div = (32'(code[3:0]) + 32'd17) << (code[7:4] - 4'd1); end
        end
    endfunction
    function automatic signed [31:0] isa_att(input signed [31:0] ph);
        if (ph >= 8192) isa_att = (32'sd16384 - ph) >>> 1;
        else if (ph >= 4096) isa_att = 32'sd12288 - ph;
        else if (ph >= 2048) isa_att = 32'sd24576 - 4 * ph;
        else if (ph >= 1024) isa_att = 32'sd49152 - 16 * ph;
        else if (ph >= 512) isa_att = 32'sd65536 - 32 * ph;
        else isa_att = 32'sd81920 - 64 * ph;
    endfunction
    function automatic signed [31:0] lfo_tri(input [15:0] c);
        reg [15:0] d;
        begin
            d = c + 16'd16384;
            lfo_tri = d[15] ? 32'sd32768 + ((32'sd32768 - $signed({16'd0, d})) * 2) : ($signed({16'd0, d}) * 2) - 32'sd32768;
        end
    endfunction
    function automatic [20:0] samples_of(input [15:0] v);
        samples_of = v[15] ? 21'd0 : ({6'd0, 15'h7FFF - v[14:0]} + 21'd1) << 5;   // (0x8000 - (v & 0x7FFF)) << 5
    endfunction

    // the overshoot step (o1 - o0) * 30441 for each index: one multiply less at run time
    function automatic signed [31:0] ovs_k(input [3:0] i);
        ovs_k = ($signed({15'd0, ovs_t(i + 4'd1)}) - $signed({15'd0, ovs_t(i)})) * 32'sd30441;
    endfunction

    // ----------------------------------------------------------- voice state
    // one record a voice in distributed RAM: loaded into v, worked on, written back
    typedef struct packed {
        logic [15:0] pitch, pitt, vol, volt;
        logic [7:0]  rev;
        logic [31:0] psst, csl, ccca, aint, afrac;
        logic [15:0] envvol, dcysusv, atkhldv, atkhld;
        logic [15:0] ip, ifatn, pefe, fmmod;
        logic [15:0] hmp, hlv, hlt, h2v;
        logic [47:0] l1s, l2s, l1, l2;
        logic [20:0] l1d, l2d;
        logic        on;
        logic [1:0]  pend;
        logic [15:0] tclk;
        logic [2:0]  ve_st, me_st;
        logic signed [22:0] ve_dly, me_dly, ve_hld, me_hld;
        logic signed [23:0] ve_amp, me_amp, ve_db, me_db, ve_sus, me_sus;
        logic [27:0] ve_rmp, me_rmp;
        logic [15:0] ve_frc, me_frc;
        logic signed [17:0] octt, octc;
        logic signed [31:0] lp, bp;
        logic signed [15:0] ovs;
        logic [3:0]  ovi;
        logic [11:0] ovr;
    } vrec_t;
    localparam int VW = $bits(vrec_t);
    (* ram_style = "distributed" *) reg [VW-1:0] VS [0:31];   // a plain vector array: Vivado maps it to LUT RAM
    initial for (int n = 0; n < 32; n++) VS[n] = '0;
    vrec_t v;                                       // the voice being worked on
    reg [15:0] hwcf3;

    // the shape of the modulation attack, from v.me_amp: two reads of T_SHAPE
    reg  [21:0] shq0, shq1;
    wire [11:0] sha0 = (v.me_amp >= 24'sd2097152) ? 12'd2048 : {1'b0, v.me_amp[20:10]};
    wire [11:0] sha1 = {1'b0, v.me_amp[20:10]} + 12'd1;
    always @(posedge clk) begin shq0 <= T_SHAPE[sha0]; shq1 <= T_SHAPE[sha1]; end
    function automatic signed [23:0] mav(input signed [23:0] ph, input [21:0] q0, input [21:0] q1);
        reg signed [31:0] a, b;
        begin
            a = $signed({10'd0, q0}); b = $signed({10'd0, q1});
            if (ph <= 0) mav = 0;
            else if (ph >= 24'sd2097152) mav = 24'(a);
            else mav = 24'(a + (((b - a) * $signed({22'd0, ph[9:0]})) >>> 10));
        end
    endfunction

    localparam [4:0] S_IDLE = 0, S_W1 = 1, S_W2 = 2, S_LOAD = 3, S_CHK = 4, S_FETCH = 5, S_FWAIT = 6, S_INTERP = 7,
                     S_F1 = 8, S_F1W = 9, S_F2 = 10, S_F2B = 11, S_F2C = 12, S_F3 = 13,
                     S_MIX1 = 14, S_MIX2 = 15, S_MIX2B = 16, S_MIX2C = 17, S_MIX3 = 18,
                     S_ENV = 19, S_ENV2 = 20, S_ENV3 = 21, S_ENV4 = 22, S_MOD = 23, S_MOD2 = 24,
                     S_TGT0 = 25, S_TGT = 26, S_ADV = 27, S_W1B = 28;
    reg [4:0] st;
    reg       gop;                                  // a frame asked for while a write was being applied
    reg signed [23:0] mavq;                         // the modulation level for a DCYSUS write
    assign wr_rdy = (st == S_IDLE) && !go && !gop;

    // ------------------------------------------------------- register writes
    reg [1:0]  w_port; reg w_hi; reg [7:0] w_cmd; reg [15:0] w_data;

    function automatic vrec_t apply_write(input vrec_t o, input [1:0] wport, input whi, input [2:0] r, input [15:0] d,
                                          input [15:0] fr, input signed [23:0] mq);
        vrec_t n; reg [1:0] port; reg [31:0] t;
        reg signed [23:0] db, sus, amp; reg [2:0] es;
        begin
        n = o;
        port = (wport == 2'd1 && whi) ? 2'd2 : wport;
        case (port)
        2'd0: case (r)
            3'd0: if (whi) n.pitch = d;
            3'd1: if (whi) n.pitt = d; else n.rev = d[15:8];
            3'd2: if (whi) n.vol = d;
            3'd3: if (whi) n.volt = d;
            3'd6: n.psst = whi ? {d, o.psst[15:0]} : {o.psst[31:16], d};
            3'd7: n.csl = whi ? {d, o.csl[15:0]} : {o.csl[31:16], d};
            default: ;
            endcase
        2'd1, 2'd2: case (r)
            3'd0: begin
                t = (port == 2'd2) ? {d, o.ccca[15:0]} : {o.ccca[31:16], d};
                n.ccca = t; n.aint = {8'd0, t[23:0]};
            end
            3'd4: if (port == 2'd1) begin n.envvol = d; n.ve_dly = 23'(samples_of(d)); end
                  else begin
                      n.atkhldv = d; n.ve_hld = 23'(23'd4096 * (23'd127 - {16'd0, d[14:8]}));
                      if (!d[15] && o.on) begin               // trigger_vol
                          n.l1 = 0; n.l2 = 0;
                          n.tclk = fr; n.pend = PEND_ATTACK; n.ovs = -16'sd1;
                          n.ve_amp = o.envvol[15] ? $signed({3'd0, o.envvol[13:0], 7'd0}) : 24'sd0;
                          n.ve_st = (o.ve_dly != 0) ? ENV_DELAY : (d[6:0] == 0) ? ENV_STOPPED : ENV_ATTACK;
                      end
                  end
            3'd5: if (port == 2'd1) begin : dsv
                    reg on; reg [1:0] pd; reg trig;
                    on = !d[7];
                    n.dcysusv = d; n.on = on;
                    pd = o.pend;
                    if (!on || pd == PEND_RELEASE) pd = PEND_NONE;
                    es = o.ve_st; db = o.ve_db; amp = o.ve_amp;
                    trig = on && !o.on && !o.atkhldv[15];
                    if (on && !o.on) begin
                        n.lp = 0; n.bp = 0; n.l1 = 0; n.l2 = 0;
                        if (!o.atkhld[15]) begin                // trigger_mod
                            n.me_amp = 0; n.me_db = 0;
                            n.me_st = (o.me_dly != 0) ? ENV_DELAY : (T_MATK[o.atkhld[6:0]] == 0) ? ENV_STOPPED : ENV_ATTACK;
                        end
                    end
                    if (trig) begin
                        n.tclk = fr; pd = PEND_ATTACK; n.ovs = -16'sd1;
                        amp = o.envvol[15] ? $signed({3'd0, o.envvol[13:0], 7'd0}) : 24'sd0;
                        es = (o.ve_dly != 0) ? ENV_DELAY : (o.atkhldv[6:0] == 0) ? ENV_STOPPED : ENV_ATTACK;
                    end
                    sus = (d[14:8] == 0) ? 24'sd2097152 : $signed({3'd0, 7'h7F - d[14:8], 14'd0});
                    n.ve_sus = sus; n.ve_rmp = T_DECAY[d[6:0]];
                    if (d[15]) begin
                        if (on) begin n.tclk = fr; pd = PEND_RELEASE; end
                        if (es == ENV_DELAY || es == ENV_ATTACK || es == ENV_HOLD) begin
                            if (es == ENV_HOLD) db = 0;
                            else db = 24'(isa_att(32'(amp) >>> 7) <<< 5);
                            if (db > 24'sd2097152) db = 24'sd2097152;
                        end
                        es = (db >= sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
                    end
                    n.pend = pd; n.ve_st = es; n.ve_db = db; n.ve_amp = amp;
                  end else n.l1d = samples_of(d);
            3'd6: if (port == 2'd1) n.me_dly = 23'(samples_of(d));
                  else begin
                      n.atkhld = d; n.me_hld = 23'(23'd4096 * (23'd127 - {16'd0, d[14:8]}));
                      if (!d[15] && o.on) begin                   // trigger_mod
                          n.me_amp = 0; n.me_db = 0;
                          n.me_st = (o.me_dly != 0) ? ENV_DELAY : (T_MATK[d[6:0]] == 0) ? ENV_STOPPED : ENV_ATTACK;
                      end
                  end
            3'd7: if (port == 2'd1) begin
                    sus = (d[14:8] == 0) ? 24'sd0 : 24'sd2097152 - $signed({3'd0, 7'h7F - d[14:8], 14'd0});
                    n.me_sus = sus; n.me_rmp = T_DECAY[d[6:0]];
                    if (d[15]) begin
                        es = o.me_st; db = o.me_db;
                        if (es == ENV_DELAY || es == ENV_ATTACK || es == ENV_HOLD) begin
                            db = mq;
                            if (db >= 24'sd2097152) db = 24'sd2097151;
                            n.me_db = db;
                        end
                        n.me_st = (db >= sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
                    end
                  end else n.l2d = samples_of(d);
            default: ;
            endcase
        2'd3: case (r)
            3'd0: n.ip = d;
            3'd1: n.ifatn = d;
            3'd2: begin n.pefe = d; n.hmp = T_H[d[15:8]]; end
            3'd3: begin n.fmmod = d; n.hlv = T_H[d[15:8]]; end
            3'd4: begin n.l1s = T_LFOS[d[7:0]]; n.hlt = T_H[d[15:8]]; end
            3'd5: begin n.l2s = T_LFOS[d[7:0]]; n.h2v = T_H[d[15:8]]; end
            default: ;
            endcase
        endcase
        apply_write = n;
        end
    endfunction

    // ------------------------------------------------------------ the frame
    reg [4:0]  c;                                   // the voice
    reg [1:0]  k;                                   // sample tap
    reg signed [15:0] tap [0:3];
    reg [21:0] lw_a; reg [31:0] lw_d; reg lw_v;      // the last word read: taps that share it take it again
    reg signed [31:0] dat, acc_l, acc_r, acc_rv, acc_ch, fin;
    reg signed [31:0] att, pitch;
    reg        latch, adv, mpend;
    reg [1:0]  esel;                                // the volume envelope's term: 0 none, 1 0x1FFFFF, 2 attack curve, 3 level
    reg signed [31:0] lp, bp, lpn, qb, hp;
    reg [14:0] fidx;
    reg signed [31:0] ex, pm1, pm2, pm3, tr, t1a, t2a;
    reg [59:0] wq; reg [16:0] cfq, volq; reg [14:0] qdq; reg [31:0] pq;
    // table reads, all from registered state
    always @(posedge clk) begin
        wq   <= T_W[v.afrac[31:22]];
        cfq  <= T_CF[fidx[14:3]];
        qdq  <= T_QD[{v.ccca[31:28], fidx[14:9]}];
        volq <= T_VOL[att[16:5]];
        pq   <= T_PITCH[pitch[11:0]];
    end

    // the record written back: the applied register write, or the voice after its frame
    vrec_t adv_rec;
    always @* begin : advc
        reg [63:0] a; reg [31:0] ai; reg signed [31:0] d, sl;
        adv_rec = v; ai = 0;
        a = {v.aint, v.afrac} + ({48'd0, v.pitch} << 18);
        if (a >= {8'd0, v.csl[23:0], 32'd0}) begin
            ai = a[63:32] - ({8'd0, v.csl[23:0]} - {8'd0, v.psst[23:0]});
            a = {8'd0, ai[23:0], a[31:0]};
        end
        adv_rec.aint = a[63:32]; adv_rec.afrac = a[31:0];
        adv_rec.pitch = v.pitt;
        d = $signed({16'd0, v.volt}) - $signed({16'd0, v.vol});
        sl = $signed({16'd0, v.vol});
        if (d > 0) sl = sl + ((d + 63) >>> 6); else if (d < 0) sl = sl + (d >>> 6);
        adv_rec.vol = sl[15:0];
        adv_rec.octc = v.octt;
        adv_rec.ccca = {v.ccca[31:24], a[55:32]};
    end
    // one read port: the written voice while idle, else the frame's voice
    wire [4:0] vs_ra = (st == S_IDLE) ? wr_cmd[4:0] : c;
    vrec_t vs_q;
    always @* vs_q = vrec_t'(VS[vs_ra]);
    // one write port: the applied register write, or the voice after its frame
    vrec_t wr_rec;
    always @* wr_rec = apply_write(v, w_port, w_hi, w_cmd[7:5], w_data, frames, mavq);
    wire          vs_we = (st == S_W2) || (st == S_ADV);
    wire [4:0]    vs_wa = (st == S_W2) ? w_cmd[4:0] : c;
    wire [VW-1:0] vs_wd = (st == S_W2) ? VW'(wr_rec) : VW'(adv_rec);
    always @(posedge clk) if (vs_we) VS[vs_wa] <= vs_wd;

    function automatic [23:0] memaddr(input [31:0] a);   // byte address of word a, or all ones = reads 0
        if (a[23:0] < 24'h080000) memaddr = {a[22:0], 1'b0};
        else if (a[23:0] >= 24'h200000 && a[23:0] < 24'h240000) memaddr = 24'h100000 + {a[17:0], 1'b0};
        else memaddr = 24'hFFFFFF;
    endfunction
    wire [23:0] fba = memaddr(v.aint + 32'(k));

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            st <= S_IDLE; busy <= 1'b0; rd_req <= 1'b0; frames <= 0; gop <= 1'b0; hwcf3 <= 0;
        end else begin
        if (go && st != S_IDLE) gop <= 1'b1;
        case (st)
        // ---- register writes: read the record, the shape table, apply, write back
        S_IDLE: if (go || gop) begin
            gop <= 1'b0; busy <= 1'b1; c <= 0; acc_l <= 0; acc_r <= 0; acc_rv <= 0; acc_ch <= 0;
            st <= S_LOAD;
        end else if (wr_v) begin
            w_port <= wr_port; w_hi <= wr_hi; w_cmd <= wr_cmd; w_data <= wr_data;
            v <= vs_q;
            st <= (wr_port == 2'd1 && !wr_hi && wr_cmd[7:5] == 3'd7) ? S_W1 : S_W2;   // only DCYSUS needs the shape table
        end
        S_W1: st <= S_W1B;                         // the shape table reads v.me_amp
        S_W1B: begin mavq <= mav(v.me_amp, shq0, shq1); st <= S_W2; end
        S_W2: begin
            if (w_port == 2'd1 && !w_hi && w_cmd[7:5] == 3'd1 && w_cmd[4:0] == 5'd31) hwcf3 <= w_data;
            st <= S_IDLE;
        end
        // ---- one voice
        S_LOAD: begin v <= vs_q; k <= 0; lw_v <= 1'b0; st <= S_CHK; end
        S_CHK: st <= (v.vol != 0) ? S_FETCH : S_MIX3;
        S_FETCH: begin
            if (fba == 24'hFFFFFF) begin tap[k] <= 0; if (k == 3) st <= S_INTERP; k <= k + 1; end
            else if (lw_v && fba[23:2] == lw_a) begin
                tap[k] <= fba[1] ? lw_d[31:16] : lw_d[15:0]; if (k == 3) st <= S_INTERP; k <= k + 1;
            end else begin rd_req <= 1'b1; rd_addr <= fba; st <= S_FWAIT; end
        end
        S_FWAIT: if (rd_ack) begin
            rd_req <= 1'b0;
            tap[k] <= rd_addr[1] ? rd_word[31:16] : rd_word[15:0];
            lw_a <= rd_addr[23:2]; lw_d <= rd_word; lw_v <= 1'b1;
            k <= k + 1;
            st <= (k == 3) ? S_INTERP : S_FETCH;
        end
        S_INTERP: begin : ip
            reg signed [31:0] s;
            s = tap[0] * $signed({1'b0, wq[14:0]}) + tap[1] * $signed({1'b0, wq[29:15]})
              + tap[2] * $signed({1'b0, wq[44:30]}) + tap[3] * $signed({1'b0, wq[59:45]});
            dat <= s >>> 14;
            st <= S_F1;
        end
        // ---- the Chamberlin filter
        S_F1: begin : f1
            reg [7:0] cut; reg signed [31:0] fx;
            cut = v.ifatn[15:8];
            fx = ((32'(cut) * 32'sd1605) >>> 4) + 32'(v.octc);
            if (fx < 0) fx = 0;
            if (fx > FIDX_MAX) fx = FIDX_MAX;
            fidx <= fx[14:0];
            lp <= v.lp; bp <= v.bp;
            st <= (v.ccca[31:28] != 0 || cut != 8'hFF || v.octc < 0) ? S_F1W : S_MIX1;
        end
        S_F1W: begin                                // the coefficient tables read fidx
            begin : fm reg signed [41:0] pr; pr = $signed(dat[23:0]) * $signed({1'b0, fatt(v.ccca[31:28])}); fin <= 32'(pr >>> 16); end
            st <= S_F2;
        end
        S_F2: begin
            begin : f2m reg signed [49:0] p1; reg signed [47:0] p2;
                p1 = $signed({1'b0, cfq}) * bp; p2 = $signed({1'b0, qdq}) * bp;
                lpn <= lp + 32'(p1 >>> 16); qb <= 32'(p2 >>> 14);
            end
            st <= S_F2B;
        end
        S_F2B: begin hp <= (fin <<< 8) - lpn - qb; lp <= lpn; st <= S_F2C; end
        S_F2C: begin : f2c reg signed [49:0] p1; p1 = $signed({1'b0, cfq}) * hp; bp <= bp + 32'(p1 >>> 16); st <= S_F3; end
        S_F3: begin : f3
            reg signed [31:0] o;
            v.lp <= lp; v.bp <= bp;
            o = lp >>> 8;
            dat <= (o > 32767) ? 32767 : (o < -32768) ? -32768 : o;
            st <= S_MIX1;
        end
        // ---- volume, overshoot, pan, sends
        S_MIX1: begin
            begin : m1 reg signed [40:0] p1; reg signed [42:0] p2; reg signed [31:0] k;
                p1 = $signed(dat[23:0]) * $signed({1'b0, v.vol}); k = ovs_k(v.ovi); p2 = $signed(k[29:0]) * $signed({1'b0, v.ovr});
                if (hwcf3[2]) dat <= 32'(p1 >>> 16);
                ex <= $signed({15'd0, ovs_t(v.ovi)}) + 32'(p2 >>> 26);
            end
            st <= hwcf3[2] ? S_MIX2 : S_MIX3;
        end
        S_MIX2: begin
            if (v.ovs >= 0) begin : ov
                reg signed [15:0] ovs; reg [3:0] ovi; reg [11:0] ovr;
                begin : m2 reg signed [24:0] g; reg signed [48:0] p1; g = 25'(32'sd4096 + (ex >>> 4)); p1 = $signed(dat[23:0]) * g; dat <= 32'(p1 >>> 12); end
                ovs = v.ovs + 1; ovi = v.ovi; ovr = v.ovr + 1; if (ovr == 2205) begin ovr = 0; ovi = ovi + 1; end
                if (ovs >= 17640) ovs = -1;
                v.ovs <= ovs; v.ovi <= ovi; v.ovr <= ovr;
            end
            st <= S_MIX2C;
        end
        S_MIX2C: begin
            acc_l <= acc_l + ((dat * $signed({24'd0, v.psst[31:24]})) >>> 8);
            acc_r <= acc_r + ((dat * $signed({24'd0, 8'd255 - v.psst[31:24]})) >>> 8);
            acc_rv <= acc_rv + ((dat * $signed({24'd0, v.rev})) >>> 8);
            acc_ch <= acc_ch + ((dat * $signed({24'd0, v.csl[31:24]})) >>> 8);
            st <= S_MIX3;
        end
        // ---- the ISA volume slot, then the envelopes
        S_MIX3: begin : lc
            reg [15:0] clock; reg l; reg [1:0] pend;
            clock = frames + 16'd1;
            l = (clock[4:0] == (c + 5'd1));
            pend = v.pend;
            if (pend != PEND_NONE && l && (clock - v.tclk) >= 16'd2) begin
                l = (pend != PEND_RELEASE);
                pend = PEND_NONE;
            end
            latch <= l && (pend == PEND_NONE);
            adv <= (pend == PEND_NONE) && (l || !v.dcysusv[15]);
            v.pend <= pend;
            st <= v.on ? S_ENV : S_ADV;
        end
        S_ENV: begin : env                          // the volume envelope's state
            reg [2:0] vst; reg signed [23:0] vamp, vdb; reg [15:0] vfrc; reg signed [22:0] vdly, vhld; reg signed [31:0] step;
            vst = v.ve_st; vamp = v.ve_amp; vdb = v.ve_db; vfrc = v.ve_frc; vdly = v.ve_dly; vhld = v.ve_hld;
            esel <= 2'd0;
            if (adv) case (vst)
                ENV_DELAY: begin vdly = vdly - 1; if (vdly <= 0) begin vst = ENV_ATTACK; vdly = 0; end esel <= 2'd1; end
                ENV_ATTACK: if (latch) begin
                        vamp = vamp + 24'(rate_div({1'b0, v.atkhldv[6:0]}) << 7);
                        if (vamp >= 24'sd2097152) begin
                            vamp = 24'sd2097152; v.ovs <= 0; v.ovi <= 0; v.ovr <= 0; vdb = 0;
                            vst = (vhld != 0) ? ENV_HOLD : ENV_RAMP_UP;
                        end
                        esel <= 2'd2;
                    end
                ENV_HOLD: begin vhld = vhld - 1; if (vhld <= 0) vst = ENV_RAMP_UP; esel <= 2'd3; end
                ENV_RAMP_DOWN, ENV_RAMP_UP: begin
                        if (v.dcysusv[15]) step = rate_div({1'b0, v.dcysusv[6:0]} + 8'd1) << 5;
                        else begin : rs
                            reg [43:0] sm; sm = {16'd0, v.ve_rmp} + {28'd0, vfrc}; vfrc = sm[15:0]; step = 32'(sm[43:16]);
                        end
                        if (vst == ENV_RAMP_DOWN) begin vdb = vdb - 24'(step); if (vdb <= v.ve_sus) begin vdb = v.ve_sus; vst = ENV_SUSTAIN; end end
                        else begin vdb = vdb + 24'(step); if (vdb >= v.ve_sus) begin vdb = v.ve_sus; vst = ENV_SUSTAIN; end end
                        esel <= 2'd3;
                    end
                ENV_SUSTAIN: esel <= 2'd3;
                ENV_STOPPED: esel <= 2'd1;
                default: ;
            endcase
            v.ve_st <= vst; v.ve_amp <= vamp; v.ve_db <= vdb; v.ve_frc <= vfrc; v.ve_dly <= vdly; v.ve_hld <= vhld;
            st <= S_ENV2;
        end
        S_ENV2: begin : env2                        // the attenuation; the modulation envelope; the LFOs
            reg signed [31:0] a, e; reg [2:0] mst; reg signed [23:0] mamp, mdb; reg [15:0] mfrc; reg signed [22:0] mdly, mhld;
            reg [20:0] l1d, l2d; reg [47:0] l1, l2;
            a = $signed({11'd0, v.ifatn[7:0], 13'd0});
            case (esel)
            2'd1: e = 32'h1FFFFF;
            2'd2: e = isa_att(32'(v.ve_amp) >>> 7) <<< 5;
            2'd3: e = 32'(v.ve_db);
            default: e = 0;
            endcase
            att <= (adv ? a + e : a);
            mst = v.me_st; mamp = v.me_amp; mdb = v.me_db; mfrc = v.me_frc; mdly = v.me_dly; mhld = v.me_hld;
            mpend <= 1'b0;
            case (mst)
            ENV_DELAY: begin mdly = mdly - 1; if (mdly <= 0) begin mst = ENV_ATTACK; mdly = 0; end end
            ENV_ATTACK: begin
                mamp = mamp + $signed({2'd0, T_MATK[v.atkhld[6:0]]});
                if (mamp >= 24'sd2097152) begin mamp = 24'sd2097152; mdb = 24'sd2097152; mst = (mhld != 0) ? ENV_HOLD : ENV_RAMP_DOWN; end
                else mpend <= 1'b1;                  // the level from the shape table, two clocks on
            end
            ENV_HOLD: begin mhld = mhld - 1; if (mhld <= 0) mst = ENV_RAMP_DOWN; end
            ENV_RAMP_DOWN, ENV_RAMP_UP: begin : mr
                reg [43:0] sm; sm = {16'd0, v.me_rmp} + {28'd0, mfrc}; mfrc = sm[15:0];
                if (mst == ENV_RAMP_DOWN) begin mdb = mdb - 24'(sm[43:16]); if (mdb <= v.me_sus) begin mdb = v.me_sus; mst = ENV_SUSTAIN; end end
                else begin mdb = mdb + 24'(sm[43:16]); if (mdb >= v.me_sus) begin mdb = v.me_sus; mst = ENV_SUSTAIN; end end
            end
            default: ;
            endcase
            v.me_st <= mst; v.me_amp <= mamp; v.me_db <= mdb; v.me_frc <= mfrc; v.me_dly <= mdly; v.me_hld <= mhld;
            l1d = v.l1d; l2d = v.l2d; l1 = v.l1; l2 = v.l2;
            if (l1d != 0) l1d = l1d - 1; else l1 = l1 + v.l1s;
            if (l2d != 0) l2d = l2d - 1; else l2 = l2 + v.l2s;
            v.l1d <= l1d; v.l2d <= l2d; v.l1 <= l1; v.l2 <= l2;
            st <= S_ENV3;
        end
        S_ENV3: st <= S_ENV4;                      // the shape table reads v.me_amp
        S_ENV4: begin
            if (mpend) v.me_db <= mav(v.me_amp, shq0, shq1);
            st <= S_MOD;
        end
        // ---- modulation: pitch, attenuation, filter
        S_MOD: begin : md
            reg signed [31:0] w1, w2;
            w1 = lfo_tri(v.l1[47:32]); w2 = lfo_tri(v.l2[47:32]);
            pm1 <= ((32'(v.me_db) >>> 9) * $signed(v.hmp)) >>> 14;
            pm2 <= (w1 * $signed(v.hlv)) >>> 17;
            pm3 <= (w2 * $signed(v.h2v)) >>> 17;
            tr  <= (w1 * $signed(v.hlt)) >>> 11;
            t1a <= 32'(v.me_db) * 32'($signed(v.pefe[7:0]));
            t2a <= w1 * 32'($signed(v.fmmod[7:0]));
            st <= S_MOD2;
        end
        S_MOD2: begin : md2
            reg signed [31:0] p, a, t1, t2;
            p = $signed({16'd0, v.ip}) + pm1 + pm2 + pm3;
            a = att; if (tr < 0) a = a - tr;
            begin : km reg signed [50:0] p1; reg signed [51:0] p2;
                p1 = $signed(t1a[30:0]) * $signed(20'(KF)); p2 = $signed(t2a[26:0]) * $signed(25'(KL));
                t1 = 32'(p1 >>> 32); t2 = 32'(p2 >>> 32);
            end
            v.octt <= 18'(t1 + t2);
            if (p > 32'hFFFF) p = 32'hFFFF;
            if (p < 0) p = 0;
            if (a > 32'h1FFFFF) a = 32'h1FFFFF;
            if (a < 0) a = 0;
            pitch <= p; att <= a;
            st <= S_TGT0;
        end
        S_TGT0: st <= S_TGT;                       // the volume and pitch tables read att, pitch
        S_TGT: begin : tg
            reg [15:0] av, vtarget, ptarget; reg [63:0] f;
            av = att[20:5];
            if (av >= 16'hF800) vtarget = 0;
            else if (av == 0) vtarget = 16'hFFFF;
            else vtarget = 16'(volq >> av[15:12]);
            f = {32'd0, pq} << pitch[15:12];
            ptarget = (pitch == 0) ? 16'd0 : f[46:31];
            if (latch) v.volt <= vtarget;
            v.pitt <= ptarget;
            st <= S_ADV;
        end
        // ---- the oscillator, the volume slide; write the voice back
        S_ADV: begin
            if (c == 5'd31) begin st <= S_IDLE; busy <= 1'b0; done <= 1'b1; frames <= frames + 16'd1;
                mix_l <= acc_l; mix_r <= acc_r; rev <= acc_rv; cho <= acc_ch; end
            else begin c <= c + 5'd1; st <= S_LOAD; end
        end
        default: st <= S_IDLE;
        endcase
        end
    end
endmodule
