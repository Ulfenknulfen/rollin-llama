// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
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
    (* rom_style = "block" *) reg [59:0] T_W     [0:1023];
    (* rom_style = "block" *) reg [31:0] T_PITCH [0:4095];
    (* rom_style = "block" *) reg [16:0] T_VOL   [0:4095];
    (* rom_style = "block" *) reg [21:0] T_SHAPE [0:2048];
    (* rom_style = "block" *) reg [16:0] T_CF    [0:3199];
    (* rom_style = "block" *) reg [14:0] T_QD    [0:1023];
    reg [27:0] T_DECAY [0:127];
    reg [21:0] T_MATK  [0:127];
    reg [47:0] T_LFOS  [0:255];
    reg [15:0] T_H     [0:255];
    initial begin
        $readmemh({TDIR, "awe_w.hex"}, T_W);
        $readmemh({TDIR, "awe_pitch_m.hex"}, T_PITCH);
        $readmemh({TDIR, "awe_vol_m.hex"}, T_VOL);
        $readmemh({TDIR, "awe_mod_shape.hex"}, T_SHAPE);
        $readmemh({TDIR, "awe_cham_f.hex"}, T_CF);
        $readmemh({TDIR, "awe_cham_qd.hex"}, T_QD);
        $readmemh({TDIR, "awe_decay.hex"}, T_DECAY);
        $readmemh({TDIR, "awe_mod_atk.hex"}, T_MATK);
        $readmemh({TDIR, "awe_lfo_speed.hex"}, T_LFOS);
        $readmemh({TDIR, "awe_height.hex"}, T_H);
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

    // ----------------------------------------------------------- voice state
    reg [15:0] s_pitch [0:31], s_pitt [0:31], s_vol [0:31], s_volt [0:31];
    reg [7:0]  s_rev [0:31];
    reg [31:0] s_psst [0:31], s_csl [0:31], s_ccca [0:31];
    reg [31:0] s_aint [0:31], s_afrac [0:31];
    reg [15:0] s_envvol [0:31], s_dcysusv [0:31], s_dcysus [0:31], s_atkhldv [0:31], s_atkhld [0:31];
    reg [15:0] s_ip [0:31], s_ifatn [0:31], s_pefe [0:31], s_fmmod [0:31];
    reg [15:0] s_hmf [0:31], s_hmp [0:31], s_hlf [0:31], s_hlv [0:31], s_hlt [0:31], s_h2v [0:31];
    reg [47:0] s_l1s [0:31], s_l2s [0:31], s_l1 [0:31], s_l2 [0:31];
    reg [20:0] s_l1d [0:31], s_l2d [0:31];
    reg        s_on [0:31];
    reg [1:0]  s_pend [0:31];
    reg [15:0] s_tclk [0:31];
    reg [2:0]  ve_st [0:31], me_st [0:31];
    reg signed [22:0] ve_dly [0:31], me_dly [0:31], ve_hld [0:31], me_hld [0:31];
    reg signed [23:0] ve_amp [0:31], me_amp [0:31], ve_db [0:31], me_db [0:31], ve_sus [0:31], me_sus [0:31];
    reg [27:0] ve_rmp [0:31], me_rmp [0:31];
    reg [15:0] ve_frc [0:31], me_frc [0:31];
    reg signed [17:0] s_octt [0:31], s_octc [0:31];
    reg signed [31:0] s_lp [0:31], s_bp [0:31];
    reg signed [15:0] s_ovs [0:31];
    reg [3:0]  s_ovi [0:31];
    reg [11:0] s_ovr [0:31];
    reg [15:0] hwcf3;

    // ------------------------------------------------------- register writes
    localparam [4:0] S_IDLE = 0, S_LOAD = 1, S_FETCH = 2, S_FWAIT = 3, S_INTERP = 4, S_F1 = 5, S_F2 = 6, S_F3 = 7, S_F4 = 8,
                     S_MIX1 = 9, S_MIX2 = 10, S_MIX3 = 11, S_ENV = 12, S_MOD = 13, S_TGT = 14, S_TGT2 = 15, S_ADV = 16, S_FX = 17;
    reg [4:0] st;
    assign wr_rdy = (st == S_IDLE) && !go;   // a write is taken the clock it is offered

    task automatic do_write;
        reg [2:0] r; reg [4:0] c; reg [1:0] port; reg [15:0] d; reg [31:0] t;
        reg signed [23:0] db, sus, amp; reg [2:0] es;
        begin
        r = wr_cmd[7:5]; c = wr_cmd[4:0]; d = wr_data;
        port = (wr_port == 2'd1 && wr_hi) ? 2'd2 : wr_port;
        case (port)
        2'd0: case (r)
            3'd0: if (wr_hi) s_pitch[c] <= d;
            3'd1: if (wr_hi) s_pitt[c] <= d; else s_rev[c] <= d[15:8];
            3'd2: if (wr_hi) s_vol[c] <= d;
            3'd3: if (wr_hi) s_volt[c] <= d;
            3'd6: s_psst[c] <= wr_hi ? {d, s_psst[c][15:0]} : {s_psst[c][31:16], d};
            3'd7: s_csl[c] <= wr_hi ? {d, s_csl[c][15:0]} : {s_csl[c][31:16], d};
            default: ;
            endcase
        2'd1, 2'd2: case (r)
            3'd0: begin
                t = (port == 2'd2) ? {d, s_ccca[c][15:0]} : {s_ccca[c][31:16], d};
                s_ccca[c] <= t; s_aint[c] <= {8'd0, t[23:0]};
            end
            3'd1: if (c == 5'd31 && port == 2'd1) hwcf3 <= d;
            3'd4: if (port == 2'd1) begin s_envvol[c] <= d; ve_dly[c] <= 23'(samples_of(d)); end
                  else begin s_atkhldv[c] <= d; ve_hld[c] <= 23'(23'd4096 * (23'd127 - {16'd0, d[14:8]}));
                       if (!d[15] && s_on[c]) begin s_l1[c] <= 0; s_l2[c] <= 0; trig_vol(c, d[6:0]); end end
            3'd5: if (port == 2'd1) begin : dsv
                    reg on; reg [1:0] pd; reg trig;
                    on = !d[7];
                    s_dcysusv[c] <= d; s_on[c] <= on;
                    pd = s_pend[c];
                    if (!on || pd == PEND_RELEASE) pd = PEND_NONE;
                    es = ve_st[c]; db = ve_db[c]; amp = ve_amp[c];
                    trig = on && !s_on[c] && !s_atkhldv[c][15];
                    if (on && !s_on[c]) begin
                        s_lp[c] <= 0; s_bp[c] <= 0; s_l1[c] <= 0; s_l2[c] <= 0;
                        if (!s_atkhld[c][15]) trig_mod(c, s_atkhld[c][6:0]);
                    end
                    if (trig) begin           // trigger_vol, kept in the locals: one write each at the end
                        s_tclk[c] <= frames; pd = PEND_ATTACK; s_ovs[c] <= -16'sd1;
                        amp = s_envvol[c][15] ? $signed({3'd0, s_envvol[c][13:0], 7'd0}) : 24'sd0;
                        es = (ve_dly[c] != 0) ? ENV_DELAY : (s_atkhldv[c][6:0] == 0) ? ENV_STOPPED : ENV_ATTACK;
                    end
                    sus = (d[14:8] == 0) ? 24'sd2097152 : $signed({3'd0, 7'h7F - d[14:8], 14'd0});
                    ve_sus[c] <= sus; ve_rmp[c] <= T_DECAY[d[6:0]];
                    if (d[15]) begin
                        if (on) begin s_tclk[c] <= frames; pd = PEND_RELEASE; end
                        if (es == ENV_DELAY || es == ENV_ATTACK || es == ENV_HOLD) begin
                            if (es == ENV_HOLD) db = 0;
                            else db = 24'(isa_att(32'(amp) >>> 7) <<< 5);
                            if (db > 24'sd2097152) db = 24'sd2097152;
                        end
                        es = (db >= sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
                    end
                    s_pend[c] <= pd; ve_st[c] <= es; ve_db[c] <= db; ve_amp[c] <= amp;
                  end else s_l1d[c] <= samples_of(d);
            3'd6: if (port == 2'd1) me_dly[c] <= 23'(samples_of(d));
                  else begin s_atkhld[c] <= d; me_hld[c] <= 23'(23'd4096 * (23'd127 - {16'd0, d[14:8]}));
                       if (!d[15] && s_on[c]) trig_mod(c, d[6:0]); end
            3'd7: if (port == 2'd1) begin : ds
                    s_dcysus[c] <= d;
                    sus = (d[14:8] == 0) ? 24'sd0 : 24'sd2097152 - $signed({3'd0, 7'h7F - d[14:8], 14'd0});
                    me_sus[c] <= sus; me_rmp[c] <= T_DECAY[d[6:0]];
                    if (d[15]) begin
                        es = me_st[c]; db = me_db[c];
                        if (es == ENV_DELAY || es == ENV_ATTACK || es == ENV_HOLD) begin
                            db = 24'(mod_attack_value(32'(me_amp[c])));
                            if (db >= 24'sd2097152) db = 24'sd2097151;
                            me_db[c] <= db;
                        end
                        me_st[c] <= (db >= sus) ? ENV_RAMP_DOWN : ENV_RAMP_UP;
                    end
                  end else s_l2d[c] <= samples_of(d);
            default: ;
            endcase
        2'd3: case (r)
            3'd0: s_ip[c] <= d;
            3'd1: s_ifatn[c] <= d;
            3'd2: begin s_pefe[c] <= d; s_hmf[c] <= T_H[d[7:0]]; s_hmp[c] <= T_H[d[15:8]]; end
            3'd3: begin s_fmmod[c] <= d; s_hlf[c] <= T_H[d[7:0]]; s_hlv[c] <= T_H[d[15:8]]; end
            3'd4: begin s_l1s[c] <= T_LFOS[d[7:0]]; s_hlt[c] <= T_H[d[15:8]]; end
            3'd5: begin s_l2s[c] <= T_LFOS[d[7:0]]; s_h2v[c] <= T_H[d[15:8]]; end
            default: ;
            endcase
        endcase
    end
    endtask


    task automatic trig_vol(input [4:0] c, input [6:0] atk);
        s_tclk[c] <= frames;
        s_pend[c] <= PEND_ATTACK;
        ve_amp[c] <= s_envvol[c][15] ? $signed({3'd0, s_envvol[c][13:0], 7'd0}) : 24'sd0;
        s_ovs[c] <= -16'sd1;
        ve_st[c] <= (ve_dly[c] != 0) ? ENV_DELAY : (atk == 0) ? ENV_STOPPED : ENV_ATTACK;
    endtask
    task automatic trig_mod(input [4:0] c, input [6:0] atk);
        me_amp[c] <= 0; me_db[c] <= 0;
        me_st[c] <= (me_dly[c] != 0) ? ENV_DELAY : (T_MATK[atk] == 0) ? ENV_STOPPED : ENV_ATTACK;
    endtask
    function automatic signed [31:0] mod_attack_value(input signed [31:0] ph);
        reg [10:0] i; reg [9:0] r; reg signed [31:0] a, b;
        begin
            if (ph <= 0) mod_attack_value = 0;
            else if (ph >= 32'sd2097152) mod_attack_value = $signed({10'd0, T_SHAPE[2048]});
            else begin
                i = ph[20:10]; r = ph[9:0];
                a = $signed({10'd0, T_SHAPE[i]}); b = $signed({10'd0, T_SHAPE[12'(i) + 12'd1]});
                mod_attack_value = a + (((b - a) * $signed({22'd0, r})) >>> 10);
            end
        end
    endfunction

    // ------------------------------------------------------------ the frame
    reg [4:0]  c;                               // the voice
    reg [1:0]  k;                               // sample tap
    reg signed [15:0] tap [0:3];
    reg signed [31:0] dat, acc_l, acc_r, acc_rv, acc_ch;
    reg signed [31:0] att;
    reg signed [31:0] pitch;
    reg        latch, adv, lt;
    reg [2:0]  vst, mst;
    reg signed [23:0] vamp, vdb, mamp, mdb;
    reg [15:0] vfrc, mfrc;
    reg signed [22:0] vdly, mdly, vhld, mhld;
    reg [20:0] l1d, l2d;
    reg [1:0]  pend;
    reg [47:0] l1, l2;
    reg signed [31:0] lp, bp, F, QD;
    reg signed [17:0] octt;
    reg signed [15:0] ovs; reg [3:0] ovi; reg [11:0] ovr;
    reg [15:0] vtarget, ptarget;

    function automatic [23:0] memaddr(input [31:0] a);   // byte address of word a, or all ones = reads 0
        if (a[23:0] < 24'h080000) memaddr = {a[22:0], 1'b0};
        else if (a[23:0] >= 24'h200000 && a[23:0] < 24'h240000) memaddr = 24'h100000 + {a[17:0], 1'b0};
        else memaddr = 24'hFFFFFF;
    endfunction

    wire [31:0] cur_aint = s_aint[c];
    reg  [31:0] fa;                              // the tap's word address
    always @* fa = cur_aint + 32'(k);

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            st <= S_IDLE; busy <= 1'b0; rd_req <= 1'b0; frames <= 0;
        end else case (st)
        S_IDLE: if (wr_v && !go) do_write; else if (go) begin
            busy <= 1'b1; c <= 0; acc_l <= 0; acc_r <= 0; acc_rv <= 0; acc_ch <= 0; st <= S_LOAD;
        end
        S_LOAD: begin
            k <= 0;
            st <= (s_vol[c] != 0) ? S_FETCH : S_MIX3;
        end
        S_FETCH: begin : fe
            reg [23:0] ba;
            ba = memaddr(fa);
            if (ba == 24'hFFFFFF) begin tap[k] <= 0; if (k == 3) st <= S_INTERP; k <= k + 1; end
            else begin rd_req <= 1'b1; rd_addr <= ba; st <= S_FWAIT; end
        end
        S_FWAIT: if (rd_ack) begin
            rd_req <= 1'b0;
            tap[k] <= rd_addr[1] ? rd_word[31:16] : rd_word[15:0];
            k <= k + 1;
            st <= (k == 3) ? S_INTERP : S_FETCH;
        end
        S_INTERP: begin : ip
            reg [59:0] w; reg signed [31:0] s;
            w = T_W[s_afrac[c][31:22]];
            s = tap[0] * $signed({1'b0, w[14:0]}) + tap[1] * $signed({1'b0, w[29:15]})
              + tap[2] * $signed({1'b0, w[44:30]}) + tap[3] * $signed({1'b0, w[59:45]});
            dat <= s >>> 14;
            st <= S_F1;
        end
        S_F1: begin : f1
            reg [7:0] cut; reg signed [31:0] fidx;
            cut = s_ifatn[c][15:8];
            if (s_ccca[c][31:28] != 0 || cut != 8'hFF || s_octc[c] < 0) begin
                fidx = ((32'(cut) * 32'sd1605) >>> 4) + 32'(s_octc[c]);
                if (fidx < 0) fidx = 0;
                if (fidx > FIDX_MAX) fidx = FIDX_MAX;
                F <= $signed({15'd0, T_CF[fidx[14:3]]});
                QD <= $signed({17'd0, T_QD[{s_ccca[c][31:28], fidx[14:9]}]});
                lp <= s_lp[c]; bp <= s_bp[c];
                st <= S_F2;
            end else st <= S_MIX1;
        end
        S_F2: begin : f2
            reg signed [31:0] in, lpn, hp;
            in = 32'((64'(dat) * 64'(fatt(s_ccca[c][31:28]))) >>> 16);
            lpn = lp + 32'((64'(F) * 64'(bp)) >>> 16);
            hp = (in <<< 8) - lpn - 32'((64'(QD) * 64'(bp)) >>> 14);
            lp <= lpn;
            bp <= bp + 32'((64'(F) * 64'(hp)) >>> 16);
            st <= S_F3;
        end
        S_F3: begin : f3
            reg signed [31:0] o;
            s_lp[c] <= lp; s_bp[c] <= bp;
            o = lp >>> 8;
            dat <= (o > 32767) ? 32767 : (o < -32768) ? -32768 : o;
            st <= S_MIX1;
        end
        S_MIX1: begin
            if (hwcf3[2]) dat <= 32'((64'(dat) * 64'({16'd0, s_vol[c]})) >>> 16);
            st <= S_MIX2;
        end
        S_MIX2: begin : mx
            reg signed [31:0] d, ex; reg [16:0] o0, o1;
            d = dat;
            ovs = s_ovs[c]; ovi = s_ovi[c]; ovr = s_ovr[c];
            if (hwcf3[2]) begin
                if (ovs >= 0) begin
                    o0 = ovs_t(ovi); o1 = ovs_t(ovi + 4'd1);
                    ex = $signed({15'd0, o0}) + 32'((64'($signed({15'd0, o1}) - $signed({15'd0, o0})) * 64'(ovr) * 64'sd30441) >>> 26);
                    d = 32'((64'(d) * 64'(32'sd4096 + (ex >>> 4))) >>> 12);
                    ovs = ovs + 1; ovr = ovr + 1; if (ovr == 2205) begin ovr = 0; ovi = ovi + 1; end
                    if (ovs >= 17640) ovs = -1;
                    s_ovs[c] <= ovs; s_ovi[c] <= ovi; s_ovr[c] <= ovr;
                end
                acc_l <= acc_l + ((d * $signed({24'd0, s_psst[c][31:24]})) >>> 8);
                acc_r <= acc_r + ((d * $signed({24'd0, 8'd255 - s_psst[c][31:24]})) >>> 8);
                acc_rv <= acc_rv + ((d * $signed({24'd0, s_rev[c]})) >>> 8);
                acc_ch <= acc_ch + ((d * $signed({24'd0, s_csl[c][31:24]})) >>> 8);
            end
            st <= S_MIX3;
        end
        S_MIX3: begin : lc
            reg [15:0] clock; reg l;
            clock = frames + 16'd1;
            l = (clock[4:0] == (c + 5'd1));
            pend = s_pend[c];
            if (pend != PEND_NONE && l && (clock - s_tclk[c]) >= 16'd2) begin
                l = (pend != PEND_RELEASE);
                pend = PEND_NONE;
            end
            latch <= l && (pend == PEND_NONE);
            adv <= (pend == PEND_NONE) && (l || !s_dcysusv[c][15]);
            s_pend[c] <= pend;
            st <= s_on[c] ? S_ENV : S_ADV;
        end
        S_ENV: begin : env
            reg signed [31:0] a, step;
            a = $signed({11'd0, s_ifatn[c][7:0], 13'd0});
            vst = ve_st[c]; vamp = ve_amp[c]; vdb = ve_db[c]; vfrc = ve_frc[c]; vdly = ve_dly[c]; vhld = ve_hld[c];
            if (adv) begin : vt
                reg signed [31:0] e; e = 0;
                case (vst)
                ENV_DELAY: begin vdly = vdly - 1; if (vdly <= 0) begin vst = ENV_ATTACK; vdly = 0; end e = 32'h1FFFFF; end
                ENV_ATTACK: if (latch) begin
                        vamp = vamp + 24'(rate_div({1'b0, s_atkhldv[c][6:0]}) << 7);
                        if (vamp >= 24'sd2097152) begin
                            vamp = 24'sd2097152; s_ovs[c] <= 0; s_ovi[c] <= 0; s_ovr[c] <= 0; vdb = 0;
                            vst = (vhld != 0) ? ENV_HOLD : ENV_RAMP_UP;
                        end
                        e = isa_att(32'(vamp) >>> 7) <<< 5;
                    end
                ENV_HOLD: begin vhld = vhld - 1; if (vhld <= 0) vst = ENV_RAMP_UP; e = 32'(vdb); end
                ENV_RAMP_DOWN, ENV_RAMP_UP: begin
                        if (s_dcysusv[c][15]) step = rate_div({1'b0, s_dcysusv[c][6:0]} + 8'd1) << 5;
                        else begin : rs
                            reg [43:0] sm; sm = {16'd0, ve_rmp[c]} + {28'd0, vfrc}; vfrc = sm[15:0]; step = 32'(sm[43:16]);
                        end
                        if (vst == ENV_RAMP_DOWN) begin vdb = vdb - 24'(step); if (vdb <= ve_sus[c]) begin vdb = ve_sus[c]; vst = ENV_SUSTAIN; end end
                        else begin vdb = vdb + 24'(step); if (vdb >= ve_sus[c]) begin vdb = ve_sus[c]; vst = ENV_SUSTAIN; end end
                        e = 32'(vdb);
                    end
                ENV_SUSTAIN: e = 32'(vdb);
                ENV_STOPPED: e = 32'h1FFFFF;
                default: e = 0;
                endcase
                a = a + e;
            end
            att <= a;
            ve_st[c] <= vst; ve_amp[c] <= vamp; ve_db[c] <= vdb; ve_frc[c] <= vfrc; ve_dly[c] <= vdly; ve_hld[c] <= vhld;
            // the modulation envelope
            mst = me_st[c]; mamp = me_amp[c]; mdb = me_db[c]; mfrc = me_frc[c]; mdly = me_dly[c]; mhld = me_hld[c];
            case (mst)
            ENV_DELAY: begin mdly = mdly - 1; if (mdly <= 0) begin mst = ENV_ATTACK; mdly = 0; end end
            ENV_ATTACK: begin
                mamp = mamp + $signed({2'd0, T_MATK[s_atkhld[c][6:0]]});
                mdb = 24'(mod_attack_value(32'(mamp)));
                if (mamp >= 24'sd2097152) begin mamp = 24'sd2097152; mdb = 24'sd2097152; mst = (mhld != 0) ? ENV_HOLD : ENV_RAMP_DOWN; end
            end
            ENV_HOLD: begin mhld = mhld - 1; if (mhld <= 0) mst = ENV_RAMP_DOWN; end
            ENV_RAMP_DOWN, ENV_RAMP_UP: begin : mr
                reg [43:0] sm; sm = {16'd0, me_rmp[c]} + {28'd0, mfrc}; mfrc = sm[15:0];
                if (mst == ENV_RAMP_DOWN) begin mdb = mdb - 24'(sm[43:16]); if (mdb <= me_sus[c]) begin mdb = me_sus[c]; mst = ENV_SUSTAIN; end end
                else begin mdb = mdb + 24'(sm[43:16]); if (mdb >= me_sus[c]) begin mdb = me_sus[c]; mst = ENV_SUSTAIN; end end
            end
            default: ;
            endcase
            me_st[c] <= mst; me_amp[c] <= mamp; me_db[c] <= mdb; me_frc[c] <= mfrc; me_dly[c] <= mdly; me_hld[c] <= mhld;
            // the LFOs
            l1d = s_l1d[c]; l2d = s_l2d[c]; l1 = s_l1[c]; l2 = s_l2[c];
            if (l1d != 0) l1d = l1d - 1; else l1 = l1 + s_l1s[c];
            if (l2d != 0) l2d = l2d - 1; else l2 = l2 + s_l2s[c];
            s_l1d[c] <= l1d; s_l2d[c] <= l2d; s_l1[c] <= l1; s_l2[c] <= l2;
            st <= S_MOD;
        end
        S_MOD: begin : md
            reg signed [31:0] p, a, t1, t2, w1, w2, tr;
            w1 = lfo_tri(l1[47:32]); w2 = lfo_tri(l2[47:32]);
            p = $signed({16'd0, s_ip[c]}); a = att;
            p = p + (((32'(mdb) >>> 9) * $signed(s_hmp[c])) >>> 14);
            p = p + ((w1 * $signed(s_hlv[c])) >>> 17);
            p = p + ((w2 * $signed(s_h2v[c])) >>> 17);
            tr = (w1 * $signed(s_hlt[c])) >>> 11;
            if (tr < 0) a = a - tr;
            t1 = 32'((64'(mdb) * 64'($signed(s_pefe[c][7:0])) * 64'(KF)) >>> 32);
            t2 = 32'((64'(w1) * 64'($signed(s_fmmod[c][7:0])) * 64'(KL)) >>> 32);
            octt <= 18'(t1 + t2);
            if (p > 32'hFFFF) p = 32'hFFFF;
            if (p < 0) p = 0;
            if (a > 32'h1FFFFF) a = 32'h1FFFFF;
            if (a < 0) a = 0;
            pitch <= p; att <= a;
            st <= S_TGT;
        end
        S_TGT: begin : tg
            reg [15:0] av; reg [31:0] m; reg [63:0] f;
            av = att[20:5];
            if (av >= 16'hF800) vtarget <= 0;
            else if (av == 0) vtarget <= 16'hFFFF;
            else vtarget <= 16'(T_VOL[av[11:0]] >> av[15:12]);
            m = T_PITCH[pitch[11:0]];
            f = {32'd0, m} << pitch[15:12];
            ptarget <= (pitch == 0) ? 16'd0 : f[46:31];
            s_octt[c] <= octt;
            st <= S_TGT2;
        end
        S_TGT2: begin
            if (latch) s_volt[c] <= vtarget;
            s_pitt[c] <= ptarget;
            st <= S_ADV;
        end
        S_ADV: begin : ad
            reg [63:0] a; reg [31:0] ai; reg signed [31:0] d, sl;
            a = {s_aint[c], s_afrac[c]} + ({48'd0, s_pitch[c]} << 18);
            if (a >= {8'd0, s_csl[c][23:0], 32'd0}) begin
                ai = a[63:32] - ({8'd0, s_csl[c][23:0]} - {8'd0, s_psst[c][23:0]});
                a = {8'd0, ai[23:0], a[31:0]};
            end
            s_aint[c] <= a[63:32]; s_afrac[c] <= a[31:0];
            s_pitch[c] <= s_pitt[c];
            d = $signed({16'd0, s_volt[c]}) - $signed({16'd0, s_vol[c]});
            sl = $signed({16'd0, s_vol[c]});
            if (d > 0) sl = sl + ((d + 63) >>> 6); else if (d < 0) sl = sl + (d >>> 6);
            s_vol[c] <= sl[15:0];
            s_octc[c] <= s_octt[c];
            s_ccca[c] <= {s_ccca[c][31:24], a[55:32]};
            if (c == 5'd31) begin st <= S_IDLE; busy <= 1'b0; done <= 1'b1; frames <= frames + 16'd1;
                mix_l <= acc_l; mix_r <= acc_r; rev <= acc_rv; cho <= acc_ch; end
            else begin c <= c + 5'd1; st <= S_LOAD; end
        end
        default: st <= S_IDLE;
        endcase
    end
endmodule
