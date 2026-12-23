// SPDX-License-Identifier: GPL-2.0-or-later
`timescale 1ns/1ps
`default_nettype none
// =============================================================================
// swp00_awm.sv: the AWM2 half of the Yamaha SWP00 (MU50): 32 channels of
// sample streaming, interpolation, low-pass filter, envelope, LFO and mixing
// into the seven effect buses. Written from MAME's swp00.cpp (Olivier
// Galibert), which sim/mu50/swp00_model.cpp carries standalone; every
// operation, width and truncation follows it so the buses come out
// bit-exact (sim/mu50/tb_awm.cpp).
//
// One frame per `go`: the channels run in order 0..31. Stage A (the FSM
// below) does the LFO step, then for an active channel the wave read, the
// interpolation and position update, the filter and the envelope; it hands
// (sample, envelope, tremolo) to stage B, the mixer, which runs the seven
// level multiplies of the previous channel at one per clock on its own DSP
// chain while A works on the next one. `done` pulses with the seven bus sums.
//
// Register writes and reads (the CPU's) are taken only between frames: the
// caller holds them while busy (MAME applies a write between two samples and
// brings the stream up to date before a read).
//
// The channel state lives in small RAMs (distributed RAM): every array is
// written at one address, `ch` (stage A) or `mwa` (stage B), so everything
// that touches a channel between frames runs as a short sequence with ch set:
// a register write (A_REGW), a key-on byte (A_KEY, one channel a clock) and
// the reset values (A_INIT, after reset). busy covers them.
//
// Wave data comes through a word read port (rd_*: the aligned 32-bit word
// holding a byte address), a cache in front of the PSRAM (swp00_wcache.sv);
// its latency is free.
// =============================================================================
module swp00_awm (
    input  wire        clk, rst,
    // register port, idle only
    input  wire        wr_v,
    input  wire [10:0] wr_addr,
    input  wire [7:0]  wr_data,
    input  wire [10:0] rd_addr,          // read data the next clock (idle only)
    output reg  [7:0]  rd_data,
    // frame
    input  wire        go,
    input  wire [31:0] sample_counter,
    output wire        busy,
    output reg         done,
    output reg signed [31:0] o_dry_l, o_dry_r, o_rev, o_cho_l, o_cho_r, o_var_l, o_var_r,
    // wave words
    output reg         rd_req,
    output reg  [23:0] rd_byte_addr,
    input  wire        rd_ack,
    input  wire [31:0] rd_word
);
    // ---------------------------------------------------------------- helpers
    // interpolation subblock: the step for a 00-7f(+) speed on this sample
    function automatic [4:0] istep(input [8:0] speed, input [31:0] sc);
        reg [3:0] k0; reg [2:0] k1; reg [7:0] mx8; reg [15:0] mx16; reg [4:0] a, b; reg [31:0] msk;
        begin
            k1 = speed[2:0];
            if (speed >= 9'h78) istep = 5'h1f;
            else if (speed >= 9'h58) begin
                k0 = speed[6:3] - 4'd10;                    // 1..4
                a = (5'd2 << k0) - 5'd1; b = (5'd1 << k0) - 5'd1;
                case (k1) 3'd0: mx8 = 8'h00; 3'd1: mx8 = 8'h80; 3'd2: mx8 = 8'h88; 3'd3: mx8 = 8'ha8;
                          3'd4: mx8 = 8'haa; 3'd5: mx8 = 8'hea; 3'd6: mx8 = 8'hee; default: mx8 = 8'hfe; endcase
                istep = mx8[3'd7 - sc[2:0]] ? a : b;
            end else begin
                k0 = 4'd10 - speed[6:3];                    // 0..10
                msk = (32'd1 << k0) - 32'd1;
                case (k1) 3'd0: mx16 = 16'haaaa; 3'd1: mx16 = 16'heaaa; 3'd2: mx16 = 16'heaea; 3'd3: mx16 = 16'heeea;
                          3'd4: mx16 = 16'heeee; 3'd5: mx16 = 16'hfeee; 3'd6: mx16 = 16'hfefe; default: mx16 = 16'hfffe; endcase
                if ((sc & msk) != 0) istep = 5'd0;
                else istep = {4'd0, mx16[4'd15 - 4'((sc >> k0) & 32'hf)]};
            end
        end
    endfunction
    function automatic signed [15:0] dpcm_expand(input [7:0] i);
        reg [1:0] e; reg [15:0] base;
        begin
            e = i[6:5];
            base = ({11'd0, i[4:0]} << e) + (e == 2'd0 ? 16'd0 : e == 2'd1 ? 16'h20 : e == 2'd2 ? 16'h60 : 16'he0);
            if (i == 8'h80) dpcm_expand = 16'sh88;
            else dpcm_expand = i[7] ? -$signed(base) : $signed(base);
        end
    endfunction
    function automatic signed [31:0] max_value(input [2:0] s);
        max_value = 32'sh7fff - ((32'sd1 << s) - 32'sd1);   // 7fff 7ffe 7ffc ... 7f80
    endfunction
    // C's truncating division of the dpcm delta
    function automatic signed [31:0] tdiv8(input signed [31:0] v);
        tdiv8 = (v < 0) ? -((-v) >>> 3) : (v >>> 3);
    endfunction
    function automatic signed [31:0] tdiv4(input signed [31:0] v);
        tdiv4 = (v < 0) ? -((-v) >>> 2) : (v >>> 2);
    endfunction
    function automatic signed [31:0] tdiv2(input signed [31:0] v);
        tdiv2 = (v < 0) ? -((-v) >>> 1) : (v >>> 1);
    endfunction

    // ------------------------------------------------------- channel state
    // streaming
    reg [15:0] s_phase [0:31], s_start [0:31], s_loop [0:31], s_pitch [0:31];
    reg [23:0] s_address [0:31];
    reg [7:0]  s_format [0:31];
    reg signed [31:0] s_pos [0:31], s_pos_dec [0:31], s_dpcm_delta [0:31];
    reg [31:0] s_dpcm_pos [0:31];
    reg signed [15:0] s_dpcm_s0 [0:31], s_dpcm_s1 [0:31], s_last [0:31];
    reg        s_first [0:31], s_done [0:31];
    // envelope
    reg [7:0]  e_aspd [0:31], e_alvl [0:31], e_dspd [0:31], e_dlvl [0:31];
    reg signed [15:0] e_level [0:31];
    reg [1:0]  e_mode [0:31];
    localparam [1:0] ATTACK = 2'd0, DECAY = 2'd2, DECAY_DONE = 2'd3;
    // filter
    reg [15:0] f_q [0:31], f_k [0:31], f_kt [0:31], f_info [0:31];
    reg signed [31:0] f_b [0:31], f_l [0:31];
    reg [7:0]  f_speed [0:31];
    reg [1:0]  f_sweep [0:31];
    localparam [1:0] SWEEP_NONE = 2'd0, SWEEP_UP = 2'd1, SWEEP_DONE = 2'd2;
    // lfo
    reg [21:0] l_counter [0:31];
    reg [7:0]  l_speed [0:31], l_lamod [0:31], l_fmod [0:31];
    // mixer (stage B owns the current values)
    reg [11:0] m_cglo [0:31], m_cpanl [0:31], m_cpanr [0:31], m_tglo [0:31], m_tpanl [0:31], m_tpanr [0:31];
    reg [7:0]  m_glo [0:31], m_pan [0:31], m_dry [0:31], m_rev [0:31], m_cho [0:31], m_var [0:31];
    // writes go through one registered port per array, a clock later (the
    // standard distributed-RAM template); every read of a channel comes at
    // least a clock after its last write
    reg [4:0] wa_a, wa_b;
    reg s_phase_we; reg [15:0] s_phase_wd;
    reg s_start_we; reg [15:0] s_start_wd;
    reg s_loop_we; reg [15:0] s_loop_wd;
    reg s_pitch_we; reg [15:0] s_pitch_wd;
    reg s_address_we; reg [23:0] s_address_wd;
    reg s_format_we; reg [7:0] s_format_wd;
    reg s_pos_we; reg [31:0] s_pos_wd;
    reg s_pos_dec_we; reg [31:0] s_pos_dec_wd;
    reg s_dpcm_delta_we; reg [31:0] s_dpcm_delta_wd;
    reg s_dpcm_pos_we; reg [31:0] s_dpcm_pos_wd;
    reg s_dpcm_s0_we; reg [15:0] s_dpcm_s0_wd;
    reg s_dpcm_s1_we; reg [15:0] s_dpcm_s1_wd;
    reg s_last_we; reg [15:0] s_last_wd;
    reg s_first_we; reg [0:0] s_first_wd;
    reg s_done_we; reg [0:0] s_done_wd;
    reg e_aspd_we; reg [7:0] e_aspd_wd;
    reg e_alvl_we; reg [7:0] e_alvl_wd;
    reg e_dspd_we; reg [7:0] e_dspd_wd;
    reg e_dlvl_we; reg [7:0] e_dlvl_wd;
    reg e_level_we; reg [15:0] e_level_wd;
    reg e_mode_we; reg [1:0] e_mode_wd;
    reg f_q_we; reg [15:0] f_q_wd;
    reg f_k_we; reg [15:0] f_k_wd;
    reg f_kt_we; reg [15:0] f_kt_wd;
    reg f_info_we; reg [15:0] f_info_wd;
    reg f_b_we; reg [31:0] f_b_wd;
    reg f_l_we; reg [31:0] f_l_wd;
    reg f_speed_we; reg [7:0] f_speed_wd;
    reg f_sweep_we; reg [1:0] f_sweep_wd;
    reg l_counter_we; reg [21:0] l_counter_wd;
    reg l_speed_we; reg [7:0] l_speed_wd;
    reg l_lamod_we; reg [7:0] l_lamod_wd;
    reg l_fmod_we; reg [7:0] l_fmod_wd;
    reg m_cglo_we; reg [11:0] m_cglo_wd;
    reg m_cpanl_we; reg [11:0] m_cpanl_wd;
    reg m_cpanr_we; reg [11:0] m_cpanr_wd;
    reg m_tglo_we; reg [11:0] m_tglo_wd;
    reg m_tpanl_we; reg [11:0] m_tpanl_wd;
    reg m_tpanr_we; reg [11:0] m_tpanr_wd;
    reg m_glo_we; reg [7:0] m_glo_wd;
    reg m_pan_we; reg [7:0] m_pan_wd;
    reg m_dry_we; reg [7:0] m_dry_wd;
    reg m_rev_we; reg [7:0] m_rev_wd;
    reg m_cho_we; reg [7:0] m_cho_wd;
    reg m_var_we; reg [7:0] m_var_wd;
    // control
    reg [7:0]  state_adr;

    // ------------------------------------------------------- stage A
    localparam [4:0] A_IDLE = 5'd0, A_LFO = 5'd1, A_RD0 = 5'd2, A_RDW = 5'd3, A_DPCM = 5'd4, A_DPCMW = 5'd5,
                     A_INT = 5'd6, A_POS = 5'd7, A_FLT0 = 5'd8, A_FLT1 = 5'd9, A_FLT2 = 5'd10, A_FLT3 = 5'd11,
                     A_ENV = 5'd12, A_HAND = 5'd13, A_NEXT = 5'd14, A_DRAIN = 5'd15, A_WAIT = 5'd16,
                     A_INIT = 5'd17, A_REGW = 5'd18, A_KEY = 5'd19, A_DPCM2 = 5'd20;
    reg [10:0] ra; reg [7:0] rd;                      // the register write being applied
    reg [7:0]  kmask; reg [2:0] kn;                   // key-on: the byte's channels, one a clock
    // requests to stage B (which owns the mixer RAMs), at channel ch
    reg        mq_init, mq_reg, mq_key; reg [4:0] mq_ch;
    reg [4:0]  a_st;
    reg [4:0]  ch;
    reg [31:0] sc;
    // per-channel working values
    reg signed [31:0] w_amod, w_fmod, w_lmod;
    reg [31:0] win [0:2];                // the words holding this sample's bytes
    reg [1:0]  wi;                       // next word
    reg [21:0] w_last;                   // address of the last word needed
    reg [23:0] rb_base;
    wire [95:0] winb = {win[2], win[1], win[0]};
    wire [7:0] rb [0:7];
    genvar gb;
    generate for (gb = 0; gb < 8; gb = gb + 1) begin : g_rb
        assign rb[gb] = winb[{rb_base[1:0], 3'd0} + gb * 8 +: 8];
    end endgenerate
    reg        lw_v; reg [21:0] lw_a; reg [31:0] lw_d;   // dpcm: the last word read
    reg signed [15:0] v0, v1, w_sample;
    reg        w_trig;
    reg signed [31:0] w_pos, w_pos_dec;
    reg [31:0] w_dpos;
    reg signed [15:0] w_s0, w_s1;
    reg signed [31:0] w_dd;
    reg signed [31:0] w_h, w_b, w_l;
    reg [15:0] w_env;

    // handoff to stage B
    reg        hb_v;                     // one pending entry
    reg [4:0]  hb_ch;
    reg signed [31:0] hb_sample;
    reg [15:0] hb_env;
    reg [15:0] hb_amod;
    wire       b_take, b_flush;
    reg        b_busy;

    assign busy = (a_st != A_IDLE);

    // fixed operands of the current channel (combinational reads of the arrays)
    // the channel's fixed values, read from the RAMs once (in A_LFO / A_FLT3)
    // so the long per-state chains do not start at a RAM read
    reg  [7:0]  fmt;
    reg  [15:0] pitch;
    reg  [23:0] w_addr;
    reg  [7:0]  dbyte;                   // dpcm: the byte of this step
    // dpcm: steps taken this sample. MAME steps every byte up to the stream
    // position, and after a loop wrap from byte 1 again: a voice reprogrammed
    // with a loop far behind its position (Cl45: loop 73 at position 13,000)
    // then decodes ~13,000 bytes every sample for ~190 samples, 150,000 clocks
    // a frame on the card, and the sound stops for a third of a second. From
    // DPCM_MAX steps on the frame goes on with the stream where it got to; the
    // rest follows in the next samples. Only such voices differ from MAME.
    reg  [8:0]  dcnt;
`ifdef RL_DPCM_EXACT
    localparam integer DPCM_MAX = 0;                 // MAME's way, for the bit-exact benches
`else
    localparam integer DPCM_MAX = 256;
`endif
    reg  [24:0] w_k;                     // filter: the coefficient of this sample
    reg  [7:0]  x_aspd, x_alvl, x_dspd, x_dlvl; reg signed [15:0] x_level; reg [1:0] x_mode;
    wire [31:0] istep_attack_n = {27'd0, istep({2'b0, x_aspd[6:0]} + {1'b0, 6'(x_level >>> 7), 2'b00}, sc)};

    // stage A multiplier results (single cycle; the synthesizer maps them to DSPs)
    wire signed [31:0] d_v = {{16{v1[15]}}, v1} - {{16{v0[15]}}, v0};
    wire signed [41:0] p_int = d_v * $signed({1'b0, 9'((w_pos_dec >>> 6) & 32'h1ff)});

    integer i;
    always @(posedge clk) begin
        done <= 1'b0;
        mq_init <= 1'b0; mq_reg <= 1'b0; mq_key <= 1'b0; mq_ch <= ch;
        wa_a <= ch;
        s_phase_we <= 1'b0;
        s_start_we <= 1'b0;
        s_loop_we <= 1'b0;
        s_pitch_we <= 1'b0;
        s_address_we <= 1'b0;
        s_format_we <= 1'b0;
        s_pos_we <= 1'b0;
        s_pos_dec_we <= 1'b0;
        s_dpcm_delta_we <= 1'b0;
        s_dpcm_pos_we <= 1'b0;
        s_dpcm_s0_we <= 1'b0;
        s_dpcm_s1_we <= 1'b0;
        s_last_we <= 1'b0;
        s_first_we <= 1'b0;
        s_done_we <= 1'b0;
        e_aspd_we <= 1'b0;
        e_alvl_we <= 1'b0;
        e_dspd_we <= 1'b0;
        e_dlvl_we <= 1'b0;
        e_level_we <= 1'b0;
        e_mode_we <= 1'b0;
        f_q_we <= 1'b0;
        f_k_we <= 1'b0;
        f_kt_we <= 1'b0;
        f_info_we <= 1'b0;
        f_b_we <= 1'b0;
        f_l_we <= 1'b0;
        f_speed_we <= 1'b0;
        f_sweep_we <= 1'b0;
        l_counter_we <= 1'b0;
        l_speed_we <= 1'b0;
        l_lamod_we <= 1'b0;
        l_fmod_we <= 1'b0;
        if (rst) begin
            a_st <= A_INIT; ch <= 5'd0; hb_v <= 1'b0; rd_req <= 1'b0; state_adr <= 8'd0;
        end else begin
            if (hb_v && b_take) hb_v <= 1'b0;
            case (a_st)
            // ---------------------------------------------------- idle: register port
            A_IDLE: begin
                if (wr_v) begin
                    ra <= wr_addr; rd <= wr_data;
                    if (wr_addr == 11'h001) state_adr <= wr_data;
                    else if (wr_addr >= 11'h008 && wr_addr <= 11'h00b) begin
                        // key-on byte: 0x08 channels 24-31 ... 0x0b channels 0-7
                        kmask <= wr_data; kn <= 3'd0; ch <= {~wr_addr[1:0], 3'd0}; a_st <= A_KEY;
                    end else if (wr_addr >= 11'h40 && !(wr_addr >= 11'h180 && wr_addr <= 11'h37f)) begin
                        ch <= wr_addr[5:1]; a_st <= A_REGW;
                    end
                end else if (go) begin ch <= 5'd0; sc <= sample_counter; a_st <= A_LFO; end
            end
            A_INIT: begin                               // the reset values, channel ch
                begin s_phase_we <= 1'b1; s_phase_wd <= 16'h8000; end begin s_start_we <= 1'b1; s_start_wd <= 0; end begin s_loop_we <= 1'b1; s_loop_wd <= 0; end begin s_address_we <= 1'b1; s_address_wd <= 0; end begin s_pitch_we <= 1'b1; s_pitch_wd <= 0; end begin s_format_we <= 1'b1; s_format_wd <= 0; end
                begin s_pos_we <= 1'b1; s_pos_wd <= 0; end begin s_pos_dec_we <= 1'b1; s_pos_dec_wd <= 0; end begin s_dpcm_s0_we <= 1'b1; s_dpcm_s0_wd <= 0; end begin s_dpcm_s1_we <= 1'b1; s_dpcm_s1_wd <= 0; end begin s_dpcm_pos_we <= 1'b1; s_dpcm_pos_wd <= 0; end begin s_dpcm_delta_we <= 1'b1; s_dpcm_delta_wd <= 0; end
                begin s_first_we <= 1'b1; s_first_wd <= 0; end begin s_done_we <= 1'b1; s_done_wd <= 0; end begin s_last_we <= 1'b1; s_last_wd <= 0; end
                begin e_aspd_we <= 1'b1; e_aspd_wd <= 0; end begin e_alvl_we <= 1'b1; e_alvl_wd <= 0; end begin e_dspd_we <= 1'b1; e_dspd_wd <= 0; end begin e_dlvl_we <= 1'b1; e_dlvl_wd <= 0; end begin e_level_we <= 1'b1; e_level_wd <= 16'sh0fff; end begin e_mode_we <= 1'b1; e_mode_wd <= DECAY_DONE; end
                begin f_info_we <= 1'b1; f_info_wd <= 16'h27ff; end begin f_speed_we <= 1'b1; f_speed_wd <= 0; end begin f_sweep_we <= 1'b1; f_sweep_wd <= SWEEP_NONE; end begin f_kt_we <= 1'b1; f_kt_wd <= 16'h7ff; end begin f_k_we <= 1'b1; f_k_wd <= 16'hfff; end
                begin f_q_we <= 1'b1; f_q_wd <= 16'h80; end begin f_b_we <= 1'b1; f_b_wd <= 0; end begin f_l_we <= 1'b1; f_l_wd <= 0; end
                begin l_counter_we <= 1'b1; l_counter_wd <= 0; end begin l_lamod_we <= 1'b1; l_lamod_wd <= 0; end begin l_fmod_we <= 1'b1; l_fmod_wd <= 0; end begin l_speed_we <= 1'b1; l_speed_wd <= 8'h80; end
                mq_init <= 1'b1;
                if (ch == 5'd31) a_st <= A_IDLE; else ch <= ch + 5'd1;
            end
            A_REGW: begin reg_write(ra, rd); mq_reg <= 1'b1; a_st <= A_IDLE; end
            A_KEY: begin                                // key-on, channel ch if its bit is set
                if (kmask[kn]) begin keyon_ch(); mq_key <= 1'b1; end
                ch <= ch + 5'd1; kn <= kn + 3'd1;
                if (kn == 3'd7) a_st <= A_IDLE;
            end
            // ---------------------------------------------------- LFO, then active?
            A_LFO: begin : lfo
                reg [2:0] e; reg [21:0] step, cnt; reg [21:0] shaped;
                e = l_speed[ch][5:3];
                step = (e < 3'd7) ? (22'(8 | l_speed[ch][2:0]) << e) : (22'(8 + 2 * l_speed[ch][2:0]) << 7);
                cnt = l_counter[ch] + step;
                begin l_counter_we <= 1'b1; l_counter_wd <= cnt; end
                if (!l_speed[ch][7]) begin
                    shaped = l_speed[ch][6] ? (22'(cnt << 1) ^ (cnt[21] ? 22'h3fffff : 22'h0)) : cnt;
                    w_amod <= ($signed({10'd0, shaped}) * $signed({27'd0, l_lamod[ch][4:0]})) >>> 16;
                    w_fmod <= (($signed({10'd0, shaped}) - 32'sh200000) * $signed({24'd0, l_fmod[ch]})) >>> 21;
                    w_lmod <= ($signed({10'd0, shaped}) * $signed({24'd0, l_lamod[ch] & 8'he0})) >>> 20;
                end else begin
                    w_amod <= 0; w_fmod <= 0; w_lmod <= 0;
                end
                fmt <= s_format[ch]; pitch <= s_pitch[ch]; w_addr <= s_address[ch];
                if (e_mode[ch] != DECAY_DONE || e_level[ch] < 16'sh800) begin
                    w_pos <= s_pos[ch]; w_pos_dec <= s_pos_dec[ch]; w_dpos <= s_dpcm_pos[ch];
                    w_s0 <= s_dpcm_s0[ch]; w_s1 <= s_dpcm_s1[ch]; w_dd <= s_dpcm_delta[ch];
                    w_trig <= 1'b0; lw_v <= 1'b0; dcnt <= 9'd0;
                    if (s_done[ch]) begin w_sample <= s_last[ch]; a_st <= A_FLT0; end
                    else a_st <= (s_format[ch][7:6] == 2'd3) ? A_DPCM : A_RD0;
                end else
                    a_st <= A_NEXT;
            end
            // ---------------------------------------------------- uncompressed reads
            A_RD0: begin : rd0
                reg [23:0] adr, last;
                case (fmt[7:6])
                2'd0: begin adr = w_addr + 24'(w_pos << 1); last = adr + 24'd3; end
                2'd1: begin adr = w_addr + 24'((w_pos >>> 2) * 6); last = adr + 24'd7; end
                default: begin adr = w_addr + 24'(w_pos); last = adr + 24'd1; end
                endcase
                rb_base <= adr; w_last <= last[23:2];
                wi <= 2'd0; rd_req <= 1'b1; rd_byte_addr <= {adr[23:2], 2'b00}; a_st <= A_RDW;
            end
            A_RDW: if (rd_ack) begin
                win[wi] <= rd_word;
                if (rd_byte_addr[23:2] == w_last) begin rd_req <= 1'b0; a_st <= A_INT; end
                else begin wi <= wi + 2'd1; rd_byte_addr <= rd_byte_addr + 24'd4; end
            end
            // ---------------------------------------------------- dpcm: step to pos + 2
            // (two clocks a step: the byte, then the decode)
            A_DPCM: begin : dstep
                reg [23:0] ba;
                ba = w_addr + 24'(w_dpos);
                if (w_dpos == 32'(w_pos + 32'sd2) || (DPCM_MAX != 0 && dcnt == 9'(DPCM_MAX))) begin
                    v0 <= w_s0; v1 <= w_s1; a_st <= A_INT;
                end else if (!(lw_v && lw_a == ba[23:2])) begin
                    rd_req <= 1'b1; rd_byte_addr <= {ba[23:2], 2'b00}; a_st <= A_DPCMW;
                end else begin
                    dbyte <= lw_d[{ba[1:0], 3'd0} +: 8]; a_st <= A_DPCM2;
                end
            end
            A_DPCM2: begin : dstep2
                reg [2:0] scale; reg signed [31:0] lim, delta, smp;
                scale = fmt[4:2]; lim = max_value(scale);
                delta = w_dd + 32'(dpcm_expand(dbyte));
                smp = 32'(w_s1) + (delta <<< scale);
                if (smp < -32'sh8000) begin smp = -32'sh8000; delta = 0; end
                else if (smp > lim) begin smp = lim; delta = 0; end
                w_s0 <= w_s1; w_s1 <= smp[15:0];
                case (fmt[1:0]) 2'd0: w_dd <= tdiv8(delta * 7); 2'd1: w_dd <= tdiv4(delta * 3); 2'd2: w_dd <= tdiv2(delta); default: w_dd <= 0; endcase
                w_dpos <= w_dpos + 32'd1; dcnt <= dcnt + 9'd1;
                a_st <= A_DPCM;
            end
            A_DPCMW: if (rd_ack) begin
                rd_req <= 1'b0; lw_v <= 1'b1; lw_a <= rd_byte_addr[23:2]; lw_d <= rd_word; a_st <= A_DPCM;
            end
            // ---------------------------------------------------- unpack, interpolate
            A_INT: begin
                if (fmt[7:6] == 2'd0) begin v0 <= {rb[1], rb[0]}; v1 <= {rb[3], rb[2]}; end
                else if (fmt[7:6] == 2'd2) begin v0 <= {rb[0], 8'd0}; v1 <= {rb[1], 8'd0}; end
                else if (fmt[7:6] == 2'd1) begin : u12
                    reg [15:0] w0, w1, w2, w3;
                    w0 = {rb[1], rb[0]}; w1 = {rb[3], rb[2]}; w2 = {rb[5], rb[4]}; w3 = {rb[7], rb[6]};
                    case (w_pos[1:0])
                    2'd0: begin v0 <= w0 << 4; v1 <= ((w0 >> 8) | (w1 << 8)) & 16'hfff0; end
                    2'd1: begin v0 <= ((w0 >> 8) | (w1 << 8)) & 16'hfff0; v1 <= ((w1 >> 4) & 16'h0ff0) | (w2 << 12); end
                    2'd2: begin v0 <= ((w1 >> 4) & 16'h0ff0) | (w2 << 12); v1 <= w2 & 16'hfff0; end
                    default: begin v0 <= w2 & 16'hfff0; v1 <= w3 << 4; end
                    endcase
                end
                a_st <= A_POS;
            end
            A_POS: begin : pos
                reg signed [31:0] result, pd, p; reg [31:0] step; reg signed [3:0] ex;
                result = 32'(v0) + (($signed(p_int[31:0]) >>> 10) <<< 1);
                ex = $signed(pitch[15:12]);
                step = ({20'd0, pitch[11:0]} << (8 + ex)) >> 4;
                pd = w_pos_dec + $signed(step) + (w_fmod <<< 4);
                p = w_pos;
                w_sample <= result[15:0];
                // dpcm state back (also after the loop wrap's dpcm_pos reset below)
                begin s_dpcm_s0_we <= 1'b1; s_dpcm_s0_wd <= w_s0; end begin s_dpcm_s1_we <= 1'b1; s_dpcm_s1_wd <= w_s1; end begin s_dpcm_delta_we <= 1'b1; s_dpcm_delta_wd <= w_dd; end begin s_dpcm_pos_we <= 1'b1; s_dpcm_pos_wd <= w_dpos; end
                if (pd >= 32'sh8000) begin
                    begin s_first_we <= 1'b1; s_first_wd <= 1'b0; end
                    p = p + (pd >>> 15);
                    pd = pd & 32'sh7fff;
                    if (p >= $signed({16'd0, s_loop[ch]})) begin
                        if (s_loop[ch] != 16'd0) begin
                            p = p - $signed({16'd0, s_loop[ch]});
                            if (fmt[7:6] != 2'd3) begin
                                pd = pd + $signed({16'd0, (16'(fmt) << 9) & 16'h7e00});
                                if (pd >= 32'sh8000) p = p + 1;
                                pd = pd & 32'sh7fff;
                            end
                            begin s_dpcm_pos_we <= 1'b1; s_dpcm_pos_wd <= 32'd1; end
                        end else begin
                            begin s_done_we <= 1'b1; s_done_wd <= 1'b1; end begin s_last_we <= 1'b1; s_last_wd <= result[15:0]; end w_trig <= 1'b1;
                        end
                    end
                end
                begin s_pos_we <= 1'b1; s_pos_wd <= p; end begin s_pos_dec_we <= 1'b1; s_pos_dec_wd <= pd; end
                a_st <= A_FLT0;
            end
            // ---------------------------------------------------- filter
            A_FLT0: begin : f0
                reg signed [63:0] qb; reg signed [31:0] km;
                km = $signed({16'd0, f_k[ch]}) - w_lmod; if (km < 0) km = 0;
                w_k <= 25'({17'h0, 10'h101 + {2'b0, km[7:0]}} << km[11:8]);
                if (w_trig) begin e_mode_we <= 1'b1; e_mode_wd <= DECAY; end      // trigger_release before the envelope
                qb = $signed({48'd0, f_q[ch]}) * f_b[ch];
                w_h <= ($signed({{16{w_sample[15]}}, w_sample}) <<< 6) - f_l[ch] - 32'(qb >>> 7);
                a_st <= A_FLT1;
            end
            A_FLT1: begin : f1
                reg signed [63:0] kh;
                kh = $signed({39'd0, w_k}) * $signed({{32{w_h[31]}}, w_h});
                w_b <= f_b[ch] + 32'(kh >>> 24);
                a_st <= A_FLT2;
            end
            A_FLT2: begin : f2
                reg signed [63:0] kb;
                kb = $signed({39'd0, w_k}) * $signed({{32{w_b[31]}}, w_b});
                w_l <= f_l[ch] + 32'(kb >>> 24);
                a_st <= A_FLT3;
            end
            A_FLT3: begin : f3
                reg [15:0] k; reg [4:0] st;
                begin f_b_we <= 1'b1; f_b_wd <= w_b; end begin f_l_we <= 1'b1; f_l_wd <= w_l; end
                k = f_k[ch]; st = istep({2'b0, f_speed[ch][6:0]}, sc);
                case (f_sweep[ch])
                SWEEP_NONE: if (k < f_kt[ch]) begin k = k + 16'(st); if (k > f_kt[ch]) k = f_kt[ch]; end
                            else if (k > f_kt[ch]) begin k = k - 16'(st); if (k < f_kt[ch]) k = f_kt[ch]; end
                SWEEP_UP: begin k = k + 16'(st); if (k >= 16'hfff) begin k = f_kt[ch]; begin f_sweep_we <= 1'b1; f_sweep_wd <= SWEEP_DONE; end end end
                default: ;
                endcase
                begin f_k_we <= 1'b1; f_k_wd <= k; end
                x_aspd <= e_aspd[ch]; x_alvl <= e_alvl[ch]; x_dspd <= e_dspd[ch]; x_dlvl <= e_dlvl[ch];
                x_level <= e_level[ch]; x_mode <= e_mode[ch];
                a_st <= A_ENV;
            end
            // ---------------------------------------------------- envelope
            A_ENV: begin : env
                reg signed [31:0] level, limit; reg [1:0] mode; reg [15:0] result; reg [8:0] key;
                level = 32'(x_level); mode = w_trig ? DECAY : x_mode; result = x_level;
                case (mode)
                ATTACK: begin
                    if (x_aspd[7]) begin
                        level = level - $signed(istep_attack_n);
                        if (level <= 0) begin level = 0; mode = DECAY; end
                    end else begin
                        level = level + $signed({27'd0, istep({1'b0, x_aspd}, sc)});
                        if (x_alvl != 8'd0) begin
                            limit = $signed({20'd0, x_alvl, 4'd0});
                            if (level >= limit) begin mode = DECAY; if (level >= 32'sh0fff) level = 32'sh0fff; end
                        end else begin
                            if (level >= 32'sh800) begin level = 0; mode = DECAY; end
                            result = 16'd0;
                        end
                    end
                end
                DECAY: begin
                    key = (x_dspd >= 8'he0) ? (9'(x_dspd) - 9'h90 + {1'b0, 6'(x_level >>> 7), 2'b00}) : {2'b0, x_dspd[6:0]};
                    limit = $signed({20'd0, x_dlvl, 4'd0});
                    if (level < limit) begin
                        level = level + $signed({27'd0, istep(key, sc)});
                        if (level > limit) begin mode = DECAY_DONE; if (level > 32'sh0fff) level = 32'sh0fff; end
                    end else if (level > limit) begin
                        level = level - $signed({27'd0, istep(key, sc)});
                        if (level < limit) begin mode = DECAY_DONE; if (level < 0) level = 0; end
                    end else mode = DECAY_DONE;
                end
                default: ;
                endcase
                begin e_level_we <= 1'b1; e_level_wd <= level[15:0]; end begin e_mode_we <= 1'b1; e_mode_wd <= mode; end
                w_env <= result;
                a_st <= A_HAND;
            end
            A_HAND: if (!hb_v || b_take) begin
                hb_v <= 1'b1; hb_ch <= ch; hb_sample <= w_l; hb_env <= w_env; hb_amod <= w_amod[15:0];
                a_st <= A_NEXT;
            end
            A_NEXT: begin
                if (ch == 5'd31) a_st <= A_DRAIN;
                else begin ch <= ch + 5'd1; a_st <= A_LFO; end
            end
            A_DRAIN: if (!hb_v && !b_busy && !b_flush) begin done <= 1'b1; a_st <= A_IDLE; end
            default: a_st <= A_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------- stage B: mixer
    // seven attenuated copies of the sample, one multiply per clock; it also
    // owns the mixer registers (their CPU writes and key-on happen here)
    reg [2:0]  b_k;
    reg [4:0]  b_ch;
    reg signed [31:0] b_sample;
    reg [15:0] b_base;
    reg signed [31:0] acc [0:6];
    reg        bp_v; reg [2:0] bp_k; reg signed [31:0] bp_s; reg [24:0] bp_mul;   // multiply operands
    reg        bq_v; reg [2:0] bq_k; reg signed [56:0] bq_p;                       // product
    assign b_take = hb_v && !b_busy;
    assign b_flush = bp_v || bq_v;

    integer j;
    wire [4:0] mwa = b_busy ? b_ch : mq_ch;             // the mixer RAMs' one write address
    always @(posedge clk) begin
        wa_b <= mwa;
        m_cglo_we <= 1'b0;
        m_cpanl_we <= 1'b0;
        m_cpanr_we <= 1'b0;
        m_tglo_we <= 1'b0;
        m_tpanl_we <= 1'b0;
        m_tpanr_we <= 1'b0;
        m_glo_we <= 1'b0;
        m_pan_we <= 1'b0;
        m_dry_we <= 1'b0;
        m_rev_we <= 1'b0;
        m_cho_we <= 1'b0;
        m_var_we <= 1'b0;
        if (rst) begin
            b_busy <= 1'b0; bp_v <= 1'b0; bq_v <= 1'b0;
            for (j = 0; j < 7; j = j + 1) acc[j] <= 0;
        end else begin
            bp_v <= 1'b0;
            if (a_st == A_IDLE && go && !wr_v) for (j = 0; j < 7; j = j + 1) acc[j] <= 0;
            // stage A's requests (between frames: mwa = mq_ch, the ch of the clock before)
            if (mq_init) begin
                begin m_cglo_we <= 1'b1; m_cglo_wd <= 12'hfff; end begin m_cpanl_we <= 1'b1; m_cpanl_wd <= 12'hfff; end begin m_cpanr_we <= 1'b1; m_cpanr_wd <= 12'hfff; end
                begin m_tglo_we <= 1'b1; m_tglo_wd <= 12'hfff; end begin m_tpanl_we <= 1'b1; m_tpanl_wd <= 12'hfff; end begin m_tpanr_we <= 1'b1; m_tpanr_wd <= 12'hfff; end
                begin m_glo_we <= 1'b1; m_glo_wd <= 8'hff; end begin m_pan_we <= 1'b1; m_pan_wd <= 8'hff; end begin m_dry_we <= 1'b1; m_dry_wd <= 8'hff; end begin m_rev_we <= 1'b1; m_rev_wd <= 8'hff; end begin m_cho_we <= 1'b1; m_cho_wd <= 8'hff; end begin m_var_we <= 1'b1; m_var_wd <= 8'hff; end
            end
            if (mq_key) begin begin m_cglo_we <= 1'b1; m_cglo_wd <= m_tglo[mwa]; end begin m_cpanl_we <= 1'b1; m_cpanl_wd <= m_tpanl[mwa]; end begin m_cpanr_we <= 1'b1; m_cpanr_wd <= m_tpanr[mwa]; end end
            if (mq_reg) mix_write(ra, rd);
            if (b_take) begin
                b_busy <= 1'b1; b_k <= 3'd0; b_ch <= hb_ch; b_sample <= hb_sample;
                b_base <= hb_env + hb_amod + {4'd0, m_cglo[hb_ch]};
            end else if (b_busy) begin : issue
                reg [31:0] lvl;
                case (b_k)
                3'd0: lvl = 32'(b_base) + {m_dry[b_ch], 4'd0} + m_cpanl[b_ch];
                3'd1: lvl = 32'(b_base) + {m_dry[b_ch], 4'd0} + m_cpanr[b_ch];
                3'd2: lvl = 32'(b_base) + {m_rev[b_ch], 4'd0};
                3'd3: lvl = 32'(b_base) + {m_cho[b_ch], 4'd0} + m_cpanl[b_ch];
                3'd4: lvl = 32'(b_base) + {m_cho[b_ch], 4'd0} + m_cpanr[b_ch];
                3'd5: lvl = 32'(b_base) + {m_var[b_ch], 4'd0} + m_cpanl[b_ch];
                default: lvl = 32'(b_base) + {m_var[b_ch], 4'd0} + m_cpanr[b_ch];
                endcase
                bp_v <= (lvl < 32'h0fff); bp_k <= b_k; bp_s <= b_sample;
                bp_mul <= 25'((25'h1000000 - {2'b0, lvl[7:0], 15'd0}) >> lvl[11:8]);
                if (b_k == 3'd6) begin
                    b_busy <= 1'b0;
                    if (m_cglo[b_ch] < m_tglo[b_ch]) begin m_cglo_we <= 1'b1; m_cglo_wd <= m_cglo[b_ch] + 12'd1; end else if (m_cglo[b_ch] > m_tglo[b_ch]) begin m_cglo_we <= 1'b1; m_cglo_wd <= m_cglo[b_ch] - 12'd1; end
                    if (m_cpanl[b_ch] < m_tpanl[b_ch]) begin m_cpanl_we <= 1'b1; m_cpanl_wd <= m_cpanl[b_ch] + 12'd1; end else if (m_cpanl[b_ch] > m_tpanl[b_ch]) begin m_cpanl_we <= 1'b1; m_cpanl_wd <= m_cpanl[b_ch] - 12'd1; end
                    if (m_cpanr[b_ch] < m_tpanr[b_ch]) begin m_cpanr_we <= 1'b1; m_cpanr_wd <= m_cpanr[b_ch] + 12'd1; end else if (m_cpanr[b_ch] > m_tpanr[b_ch]) begin m_cpanr_we <= 1'b1; m_cpanr_wd <= m_cpanr[b_ch] - 12'd1; end
                end else b_k <= b_k + 3'd1;
            end
            bq_v <= bp_v; bq_k <= bp_k;
            bq_p <= $signed({{25{bp_s[31]}}, bp_s}) * $signed({32'd0, bp_mul});
            if (bq_v) acc[bq_k] <= acc[bq_k] + 32'(bq_p >>> 24);
        end
    end

    always @(*) begin
        o_dry_l = acc[0]; o_dry_r = acc[1]; o_rev = acc[2]; o_cho_l = acc[3]; o_cho_r = acc[4]; o_var_l = acc[5]; o_var_r = acc[6];
    end

    task automatic mix_write(input [10:0] a, input [7:0] d);
        reg [5:0] idx;
        begin
            idx = {a[10:6], a[0]};
            case (idx)
            6'h2a: begin m_rev_we <= 1'b1; m_rev_wd <= d; end
            6'h2b: begin m_dry_we <= 1'b1; m_dry_wd <= d; end
            6'h2c: begin m_cho_we <= 1'b1; m_cho_wd <= d; end
            6'h2d: begin m_var_we <= 1'b1; m_var_wd <= d; end
            6'h2e: begin begin m_glo_we <= 1'b1; m_glo_wd <= d; end begin m_tglo_we <= 1'b1; m_tglo_wd <= {d, 4'd0}; end end
            6'h2f: begin
                begin m_pan_we <= 1'b1; m_pan_wd <= d; end
                begin m_tpanl_we <= 1'b1; m_tpanl_wd <= (d[7:4] == 4'hf) ? 12'hfff : {2'b0, d[7:4], 6'd0}; end
                begin m_tpanr_we <= 1'b1; m_tpanr_wd <= (d[3:0] == 4'hf) ? 12'hfff : {2'b0, d[3:0], 6'd0}; end
            end
            default: ;
            endcase
        end
    endtask

    // ------------------------------------------------------- register reads
    always @(posedge clk) begin : rdp
        reg [5:0] idx; reg [4:0] c, sc5;
        idx = {rd_addr[10:6], rd_addr[0]}; c = rd_addr[5:1]; sc5 = state_adr[4:0];
        rd_data <= 8'h00;
        if (rd_addr == 11'h001) begin
            case (state_adr[7:5])
            3'd0: rd_data <= ((f_sweep[sc5] == SWEEP_DONE || (f_sweep[sc5] == SWEEP_NONE && f_k[sc5] == f_kt[sc5])) ? 8'hc0 : 8'h00) | (8'(f_k[sc5] >> 6) ^ 8'h3f);
            3'd1: rd_data <= 8'hc0 | 8'(sample_counter >> 13);
            3'd2: rd_data <= {e_mode[sc5], 6'd0} | 8'(e_level[sc5] >>> 6);
            3'd3: rd_data <= (m_cglo[sc5] == m_tglo[sc5] ? 8'hc0 : 8'h00) | 8'(m_cglo[sc5] >> 6);
            3'd4: rd_data <= (m_cpanl[sc5] == m_tpanl[sc5] ? 8'hc0 : 8'h00) | 8'(m_cpanl[sc5] >> 6);
            3'd5: rd_data <= (m_cpanr[sc5] == m_tpanr[sc5] ? 8'hc0 : 8'h00) | 8'(m_cpanr[sc5] >> 6);
            default: rd_data <= 8'h00;
            endcase
        end else if (rd_addr >= 11'h40 && !(rd_addr >= 11'h180 && rd_addr <= 11'h37f)) begin
            case (idx)
            6'h08: rd_data <= s_phase[c][15:8];   6'h09: rd_data <= s_phase[c][7:0];
            6'h0a: rd_data <= s_start[c][15:8];   6'h0b: rd_data <= s_start[c][7:0];
            6'h20: rd_data <= f_info[c][15:8];    6'h21: rd_data <= f_info[c][7:0];
            6'h22: rd_data <= f_speed[c];         6'h23: rd_data <= l_lamod[c];
            6'h24: rd_data <= l_speed[c];         6'h25: rd_data <= l_fmod[c];
            6'h26: rd_data <= e_aspd[c];          6'h27: rd_data <= e_alvl[c];
            6'h28: rd_data <= e_dspd[c];          6'h29: rd_data <= e_dlvl[c];
            6'h2a: rd_data <= m_rev[c];           6'h2b: rd_data <= m_dry[c];
            6'h2c: rd_data <= m_cho[c];           6'h2d: rd_data <= m_var[c];
            6'h2e: rd_data <= m_glo[c];           6'h2f: rd_data <= m_pan[c];
            6'h30: rd_data <= s_format[c];
            6'h31: rd_data <= s_address[c][23:16]; 6'h32: rd_data <= s_address[c][15:8]; 6'h33: rd_data <= s_address[c][7:0];
            6'h34: rd_data <= s_pitch[c][15:8];   6'h35: rd_data <= s_pitch[c][7:0];
            6'h36: rd_data <= s_loop[c][15:8];    6'h37: rd_data <= s_loop[c][7:0];
            default: rd_data <= 8'h00;
            endcase
        end
    end

    // ------------------------------------------------------- register writes
    task automatic reg_write(input [10:0] a, input [7:0] d);
        reg [5:0] idx; reg [15:0] info; reg signed [31:0] q;
        begin
            idx = {a[10:6], a[0]};
            case (idx)
            6'h08: begin s_phase_we <= 1'b1; s_phase_wd <= {d, s_phase[ch][7:0]}; end
            6'h09: begin s_phase_we <= 1'b1; s_phase_wd <= {s_phase[ch][15:8], d}; end
            6'h0a: begin s_start_we <= 1'b1; s_start_wd <= {d, s_start[ch][7:0]}; end
            6'h0b: begin s_start_we <= 1'b1; s_start_wd <= {s_start[ch][15:8], d}; end
            6'h20, 6'h21: begin
                info = (idx == 6'h20) ? {d, f_info[ch][7:0]} : {f_info[ch][15:8], d};
                begin f_info_we <= 1'b1; f_info_wd <= info; end
                if (idx == 6'h20) begin
                    q = 32'(info[15:11]) + 4;
                    begin f_q_we <= 1'b1; f_q_wd <= 16'((32'sh10 - (q & 7)) <<< (4 - (q >>> 3))); end
                end
                begin f_kt_we <= 1'b1; f_kt_wd <= (info[10:0] != 0) ? {4'd0, 1'b1, info[10:0]} : 16'd0; end
            end
            6'h22: begin f_speed_we <= 1'b1; f_speed_wd <= d; end
            6'h23: begin l_lamod_we <= 1'b1; l_lamod_wd <= d; end
            6'h24: begin l_speed_we <= 1'b1; l_speed_wd <= d; end
            6'h25: begin l_fmod_we <= 1'b1; l_fmod_wd <= d; end
            6'h26: begin e_aspd_we <= 1'b1; e_aspd_wd <= d; end
            6'h27: begin e_alvl_we <= 1'b1; e_alvl_wd <= d; end
            6'h28: begin begin e_dspd_we <= 1'b1; e_dspd_wd <= d; end if (d[7]) begin e_mode_we <= 1'b1; e_mode_wd <= DECAY; end end
            6'h29: begin
                e_dlvl_we <= 1'b1; e_dlvl_wd <= d;
`ifndef RL_ENV_MAME
                // the target is live: a voice that stopped at its old target
                // moves on to a higher attenuation. A release comes as speed
                // (bit 7) then target ff; with a sample between the two, MAME
                // stops the voice at the old target, full volume, for good:
                // the hanging notes (random, as it hangs on the sample phase)
                if (e_mode[ch] == DECAY_DONE && $signed({20'd0, d, 4'd0}) > 32'(e_level[ch])) begin
                    e_mode_we <= 1'b1; e_mode_wd <= DECAY;
                end
`endif
            end
            6'h30: begin s_format_we <= 1'b1; s_format_wd <= d; end
            6'h31: begin s_address_we <= 1'b1; s_address_wd <= {d, s_address[ch][15:0]}; end
            6'h32: begin s_address_we <= 1'b1; s_address_wd <= {s_address[ch][23:16], d, s_address[ch][7:0]}; end
            6'h33: begin s_address_we <= 1'b1; s_address_wd <= {s_address[ch][23:8], d}; end
            6'h34: begin s_pitch_we <= 1'b1; s_pitch_wd <= {d, s_pitch[ch][7:0]}; end
            6'h35: begin s_pitch_we <= 1'b1; s_pitch_wd <= {s_pitch[ch][15:8], d}; end
            6'h36: begin s_loop_we <= 1'b1; s_loop_wd <= {d, s_loop[ch][7:0]}; end
            6'h37: begin s_loop_we <= 1'b1; s_loop_wd <= {s_loop[ch][15:8], d}; end
            default: ;
            endcase
        end
    endtask

    // key-on of channel ch
    task automatic keyon_ch;
        begin
            // streaming
            begin s_pos_we <= 1'b1; s_pos_wd <= -$signed({16'd0, s_start[ch]}); end
            begin s_pos_dec_we <= 1'b1; s_pos_dec_wd <= $signed({16'd0, (s_phase[ch] << 1) & 16'h7ffe}); end
            begin s_dpcm_s0_we <= 1'b1; s_dpcm_s0_wd <= 0; end begin s_dpcm_s1_we <= 1'b1; s_dpcm_s1_wd <= 0; end
            begin s_dpcm_pos_we <= 1'b1; s_dpcm_pos_wd <= 32'(-$signed({16'd0, s_start[ch]}) + 1); end
            begin s_dpcm_delta_we <= 1'b1; s_dpcm_delta_wd <= 0; end begin s_first_we <= 1'b1; s_first_wd <= 1'b1; end begin s_done_we <= 1'b1; s_done_wd <= 1'b0; end
            // envelope
            if (e_dspd[ch][7]) begin begin e_level_we <= 1'b1; e_level_wd <= 0; end begin e_mode_we <= 1'b1; e_mode_wd <= DECAY; end end
            else begin begin e_level_we <= 1'b1; e_level_wd <= e_aspd[ch][7] ? {4'd0, e_alvl[ch], 4'd0} : 16'd0; end begin e_mode_we <= 1'b1; e_mode_wd <= ATTACK; end end
            // filter
            begin f_b_we <= 1'b1; f_b_wd <= 0; end begin f_l_we <= 1'b1; f_l_wd <= 0; end
            if (f_speed[ch][7]) begin begin f_sweep_we <= 1'b1; f_sweep_wd <= SWEEP_UP; end begin f_k_we <= 1'b1; f_k_wd <= 16'h800; end end else begin f_k_we <= 1'b1; f_k_wd <= f_kt[ch]; end
        end
    endtask

    // ------------------------------------------------------- the RAM write ports
    always @(posedge clk) begin
        if (s_phase_we) s_phase[wa_a] <= s_phase_wd;
        if (s_start_we) s_start[wa_a] <= s_start_wd;
        if (s_loop_we) s_loop[wa_a] <= s_loop_wd;
        if (s_pitch_we) s_pitch[wa_a] <= s_pitch_wd;
        if (s_address_we) s_address[wa_a] <= s_address_wd;
        if (s_format_we) s_format[wa_a] <= s_format_wd;
        if (s_pos_we) s_pos[wa_a] <= s_pos_wd;
        if (s_pos_dec_we) s_pos_dec[wa_a] <= s_pos_dec_wd;
        if (s_dpcm_delta_we) s_dpcm_delta[wa_a] <= s_dpcm_delta_wd;
        if (s_dpcm_pos_we) s_dpcm_pos[wa_a] <= s_dpcm_pos_wd;
        if (s_dpcm_s0_we) s_dpcm_s0[wa_a] <= s_dpcm_s0_wd;
        if (s_dpcm_s1_we) s_dpcm_s1[wa_a] <= s_dpcm_s1_wd;
        if (s_last_we) s_last[wa_a] <= s_last_wd;
        if (s_first_we) s_first[wa_a] <= s_first_wd;
        if (s_done_we) s_done[wa_a] <= s_done_wd;
        if (e_aspd_we) e_aspd[wa_a] <= e_aspd_wd;
        if (e_alvl_we) e_alvl[wa_a] <= e_alvl_wd;
        if (e_dspd_we) e_dspd[wa_a] <= e_dspd_wd;
        if (e_dlvl_we) e_dlvl[wa_a] <= e_dlvl_wd;
        if (e_level_we) e_level[wa_a] <= e_level_wd;
        if (e_mode_we) e_mode[wa_a] <= e_mode_wd;
        if (f_q_we) f_q[wa_a] <= f_q_wd;
        if (f_k_we) f_k[wa_a] <= f_k_wd;
        if (f_kt_we) f_kt[wa_a] <= f_kt_wd;
        if (f_info_we) f_info[wa_a] <= f_info_wd;
        if (f_b_we) f_b[wa_a] <= f_b_wd;
        if (f_l_we) f_l[wa_a] <= f_l_wd;
        if (f_speed_we) f_speed[wa_a] <= f_speed_wd;
        if (f_sweep_we) f_sweep[wa_a] <= f_sweep_wd;
        if (l_counter_we) l_counter[wa_a] <= l_counter_wd;
        if (l_speed_we) l_speed[wa_a] <= l_speed_wd;
        if (l_lamod_we) l_lamod[wa_a] <= l_lamod_wd;
        if (l_fmod_we) l_fmod[wa_a] <= l_fmod_wd;
        if (m_cglo_we) m_cglo[wa_b] <= m_cglo_wd;
        if (m_cpanl_we) m_cpanl[wa_b] <= m_cpanl_wd;
        if (m_cpanr_we) m_cpanr[wa_b] <= m_cpanr_wd;
        if (m_tglo_we) m_tglo[wa_b] <= m_tglo_wd;
        if (m_tpanl_we) m_tpanl[wa_b] <= m_tpanl_wd;
        if (m_tpanr_we) m_tpanr[wa_b] <= m_tpanr_wd;
        if (m_glo_we) m_glo[wa_b] <= m_glo_wd;
        if (m_pan_we) m_pan[wa_b] <= m_pan_wd;
        if (m_dry_we) m_dry[wa_b] <= m_dry_wd;
        if (m_rev_we) m_rev[wa_b] <= m_rev_wd;
        if (m_cho_we) m_cho[wa_b] <= m_cho_wd;
        if (m_var_we) m_var[wa_b] <= m_var_wd;
    end
endmodule
`default_nettype wire
