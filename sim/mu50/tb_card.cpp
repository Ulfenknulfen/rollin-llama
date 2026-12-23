// tb_card.cpp: hdl/mu50/mu50_card.sv (the module the bitstream uses) against
// a C++ stand-in for the PSRAM bridge (CPU port with the flag protocol, wave
// port, burst port, with latencies like the card's), as the card runs it:
// program ROM and waves preloaded, the battery RAM pushed through its window,
// boot_done, MIDI bytes on the link at their times, a 44.1 kHz DAC draining
// the audio and holding the core (aud_hold), the LCD writes counted, then the
// battery read-out of all four quarters compared with the core's RAM.
//   tb_card <xr174c0.ic7> <waves 4 MB> <nvram> <seconds> <out.s16> [midi.txt]
// midi.txt: lines "ms hex hex ..." (the times from the start of the run)
#include "Vmu50_card.h"
#include "Vmu50_card___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <deque>
#include <string>
static std::vector<uint8_t> slurp(const char *p) { FILE *f = fopen(p, "rb"); if (!f) { perror(p); exit(1); } std::vector<uint8_t> d; uint8_t b[65536]; size_t n; while ((n = fread(b, 1, sizeof b, f)) > 0) d.insert(d.end(), b, b + n); fclose(f); return d; }
static Vmu50_card *dut; static uint64_t cyc;
static std::vector<uint16_t> mem(0x300000, 0);
static const double CLK = 64512000.0;
static int bfsm, blat, fsm, lat, gfsm, glat, gn; static uint32_t baddr, maddr, gaddr;
static std::deque<int32_t> fifo; static long underruns, frames_out; static double dac_next;
static std::vector<uint8_t> pk, dmp(65536); static int pk_ok, pk_bad, dq;
static long disp_writes; static uint8_t lcd[128]; static int lcd_a; static bool lcd_chg;
static Vmu50_card *dut_;
static char lcd_last[128];
static void lcd_print(double t) { char l[128]; int k = 0; for (int i = 0; i < 24; i++) { uint8_t c = dut_->rootp->mu50_card__DOT__u_core__DOT__u_board__DOT__ddram[i]; l[k++] = c >= 32 && c < 127 ? c : '.'; } l[k++] = '|'; for (int i = 0; i < 24; i++) { uint8_t c = dut_->rootp->mu50_card__DOT__u_core__DOT__u_board__DOT__ddram[0x40 + i]; l[k++] = c >= 32 && c < 127 ? c : '.'; } { auto *R = dut_->rootp; uint8_t c = R->mu50_card__DOT__u_core__DOT__u_board__DOT__ddram[0x17];   // the mode arrows: cell 0x17, rows 4/5, bits 2/3
          uint8_t r4 = c < 16 ? R->mu50_card__DOT__u_core__DOT__u_board__DOT__cgram[(c & 7) * 8 + 4] : 0, r5 = c < 16 ? R->mu50_card__DOT__u_core__DOT__u_board__DOT__cgram[(c & 7) * 8 + 5] : 0;
          k += sprintf(l + k, " mode%s%s%s%s", r4 & 4 ? " XG" : "", r5 & 4 ? " TG300B" : "", r4 & 8 ? " C/M" : "", r5 & 8 ? " PERFORM" : ""); }
        l[k] = 0; if (strcmp(l, lcd_last)) { fprintf(stderr, "LCD @%.2f s: |%s|\n", t, l); strcpy(lcd_last, l); } lcd_chg = false; }
// MEMREAL=1: one memory for all three ports, as the card's rl_psram_bridge
// serves them (one op at a time; wave read, then a burst, then the CPU port),
// with the latencies the PSRAM gate measures at the MU50's clocks: a 32-bit
// read 13 clk_sys, a 4-word burst 19 (first word at 13, then one every 2),
// a CPU read 13, a CPU write 16.
static int mreal = -1, mbusy = 0, mkind = 0, mcnt = 0;
static uint64_t mbusy_k[5], mops_k[5], mwait_w;
static uint64_t gprof[16], gwait_swp, ghold, gawm_max, gmeg_max;   // PROF: clocks per bus state of the core, waiting for the SWP to catch up, held (audio FIFO full)   // MEMREAL: busy clocks and ops per kind (1 wave, 2 burst, 3 CPU read, 4 CPU write), wave-port wait
static void service_real() {
    dut->wvb_gnt = 0; dut->wvb_rvalid = 0; dut->gsb_gnt = 0; dut->gsb_rvalid = 0;
    if (dut->br_rflag && !dut->br_rreq) dut->br_rflag = 0;
    if (dut->br_wflag && !dut->br_wreq) dut->br_wflag = 0;
    if (dut->wvb_req && !dut->wvb_gnt) mwait_w++;
    if (mbusy) mbusy_k[mkind]++;
    if (!mbusy) {
        if (dut->wvb_req || dut->gsb_req || (dut->br_rreq && !dut->br_rflag) || (dut->br_wreq && !dut->br_wflag)) mops_k[0]++;
        if (dut->wvb_req) { baddr = dut->wvb_addr & ~1u; dut->wvb_gnt = 1; mkind = 1; mbusy = 13; }
        else if (dut->gsb_req) { gaddr = dut->gsb_addr; dut->gsb_gnt = 1; mkind = 2; mbusy = 19; gn = 0; mcnt = 0; }
        else if (dut->br_rreq && !dut->br_rflag) { maddr = dut->br_addr; mkind = 3; mbusy = 13; }
        else if (dut->br_wreq && !dut->br_wflag) { maddr = dut->br_addr; mkind = 4; mbusy = 16; }
        return;
    }
    mcnt++;
    if (mkind == 2 && mcnt >= 13 && ((mcnt - 13) & 1) == 0 && gn < 4) {
        uint32_t a = gaddr + 2 * gn; dut->gsb_word = (uint32_t)mem[a + 1] << 16 | mem[a]; dut->gsb_rvalid = 1; gn++;
    }
    if (--mbusy) return;
    switch (mkind) {
    case 1: dut->wvb_rword = (uint32_t)mem[baddr + 1] << 16 | mem[baddr]; dut->wvb_rvalid = 1; break;
    case 3: dut->br_rdata = mem[maddr]; dut->br_rflag = 1; break;
    case 4: mem[maddr] = dut->br_wdata; dut->br_wflag = 1; break;
    }
}
static void service() {
    if (mreal < 0) mreal = getenv("MEMREAL") != nullptr;
    if (mreal) { service_real(); goto rest; }
    // wave port: 12 clocks
    switch (bfsm) {
    case 0: dut->wvb_gnt = 0; dut->wvb_rvalid = 0; if (dut->wvb_req) { baddr = dut->wvb_addr & ~1u; dut->wvb_gnt = 1; blat = 12; bfsm = 1; } break;
    case 1: dut->wvb_gnt = 0; if (--blat == 0) { dut->wvb_rword = (uint32_t)mem[baddr + 1] << 16 | mem[baddr]; dut->wvb_rvalid = 1; bfsm = 2; } break;
    case 2: dut->wvb_rvalid = 0; bfsm = 0; break;
    }
    // CPU port: posted writes flag after 3, reads after 12
    switch (fsm) {
    case 0: dut->br_rflag = 0; dut->br_wflag = 0; if (dut->br_rreq) { maddr = dut->br_addr; lat = 12; fsm = 1; } else if (dut->br_wreq) { maddr = dut->br_addr; lat = 3; fsm = 3; } break;
    case 1: if (--lat == 0) { dut->br_rdata = mem[maddr]; dut->br_rflag = 1; fsm = 2; } break;
    case 2: if (!dut->br_rreq) { dut->br_rflag = 0; fsm = 0; } break;
    case 3: if (--lat == 0) { mem[maddr] = dut->br_wdata; dut->br_wflag = 1; fsm = 4; } break;
    case 4: if (!dut->br_wreq) { dut->br_wflag = 0; fsm = 0; } break;
    }
    // burst port: 4 words, first after 16, then every 2
    switch (gfsm) {
    case 0: dut->gsb_gnt = 0; dut->gsb_rvalid = 0; if (dut->gsb_req) { gaddr = dut->gsb_addr; dut->gsb_gnt = 1; glat = 16; gn = 0; gfsm = 1; } break;
    case 1: dut->gsb_gnt = 0; dut->gsb_rvalid = 0; if (--glat == 0) { uint32_t a = gaddr + 2 * gn; dut->gsb_word = (uint32_t)mem[a + 1] << 16 | mem[a]; dut->gsb_rvalid = 1;
            if (++gn == 4) gfsm = 0; else glat = 2; } break;
    }
  rest:
    // the read-out consumer: a byte every 16 clocks
    dut->dmp_ready = 0;
    if (dut->dmp_valid && (cyc % 16) == 0) {
        dut->dmp_ready = 1; pk.push_back(dut->dmp_byte);
        if (pk.size() == 69) {
            uint16_t c = 0xFFFF;
            for (int i = 0; i < 67; i++) { c ^= pk[i] << 8; for (int k = 0; k < 8; k++) c = (c & 0x8000) ? (c << 1) ^ 0x1021 : c << 1; }
            if (pk[0] == 0xAA && c == (pk[67] | pk[68] << 8)) { memcpy(&dmp[dq * 16384 + pk[2] * 64], &pk[3], 64); pk_ok++; } else pk_bad++;
            pk.clear();
        }
    }
}
static void tick() {
    service();
    dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); cyc++;
    if (dut->aud_v) { fifo.push_back(dut->aud_l); fifo.push_back(dut->aud_r); }
    if (dut->disp_v) { disp_writes++; uint8_t d = dut->disp_data;
        if (dut->disp_rs) { lcd[lcd_a & 127] = d; lcd_a = (lcd_a + 1) & 127; lcd_chg = true; }
        else if (d & 0x80) lcd_a = d & 0x7f; else if (d == 1) { memset(lcd, ' ', sizeof lcd); lcd_a = 0; lcd_chg = true; } else if ((d & 0xfe) == 2) lcd_a = 0; }
}
static void push(uint32_t a, uint16_t d) { dut->bl_hi_req = 1; dut->bl_hi_addr = a; dut->bl_hi_wdata = d; do tick(); while (!dut->bl_hi_ack); dut->bl_hi_req = 0; tick(); }
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 6) { fprintf(stderr, "tb_card <xr174c0.ic7> <waves> <nvram> <seconds> <out.s16> [midi.txt]\n"); return 2; }
    auto prog = slurp(argv[1]), wave = slurp(argv[2]), nv = slurp(argv[3]);
    double secs = atof(argv[4]); FILE *out = fopen(argv[5], "wb");
    for (size_t i = 0; i + 1 < wave.size(); i += 2) mem[i / 2] = wave[i] | wave[i + 1] << 8;
    for (size_t i = 0; i + 1 < prog.size(); i += 2) mem[0x200000 + i / 2] = prog[i] | prog[i + 1] << 8;
    for (int i = 0x240000; i < 0x2D0000; i++) mem[i] = 0x5a5a;   // the delay memory must be zeroed by the card
    struct ev { double t; std::vector<uint8_t> b; }; std::vector<ev> evs;
    if (argc > 6) { FILE *f = fopen(argv[6], "r"); char line[4096];
        while (f && fgets(line, sizeof line, f)) { char *p = line; double ms = strtod(p, &p); ev e{ms / 1000.0, {}}; for (;;) { char *q; long v = strtol(p, &q, 16); if (q == p) break; e.b.push_back((uint8_t)v); p = q; } evs.push_back(e); } }
    dut = new Vmu50_card;
    dut_ = dut; dut->rst = 1; dut->boot_done = 0; dut->bl_hi_req = 0; dut->ext_midi_wr = 0; dut->aud_hold = 0;
    for (int i = 0; i < 8; i++) tick();
    dut->rst = 0; for (int i = 0; i < 2000; i++) tick();
    for (int w = 0; w < 0x8000; w++) push(0x710000 + w, nv[2 * w] | nv[2 * w + 1] << 8);
    dut->boot_done = 1;
    uint64_t start = cyc; size_t evi = 0; std::deque<uint8_t> midi; double midi_next = 0; bool started = false; uint64_t run_at = 0;
    dac_next = cyc;
    while ((cyc - start) < secs * CLK) {
        double t = (cyc - start) / CLK;
        while (evi < evs.size() && evs[evi].t <= t) { for (auto b : evs[evi].b) midi.push_back(b); evi++; }
        dut->ext_midi_wr = 0;
        if (!midi.empty() && cyc >= midi_next) { dut->ext_midi_wr = 1; dut->ext_midi_byte = midi.front(); midi.pop_front(); midi_next = cyc + 320 * CLK / 1e6; }
        if (dut->running && !started) { started = true; run_at = cyc; fprintf(stderr, "core running after %.1f ms (delay memory zeroed)\n", (cyc - start) / CLK * 1e3); }
        // the DAC: one frame every 1/44100 s, from the core's start
        if (started && cyc >= dac_next) {
            dac_next += CLK / 44100.0;
            if (fifo.size() >= 2) { int16_t s[2] = { (int16_t)(fifo[0] >> 2), (int16_t)(fifo[1] >> 2) }; fwrite(s, 2, 2, out); fifo.pop_front(); fifo.pop_front(); frames_out++; }
            else if (cyc - run_at > CLK * 0.05) underruns++;
        }
        dut->aud_hold = fifo.size() >= 2 * 1024;
        tick();
        if (lcd_chg && ((cyc - start) % (uint64_t)(CLK / 20)) == 0) lcd_print(t);
        static const char *cg_dump = getenv("CG_DUMP"); static const bool sci_dbg = getenv("SCI_DBG") != nullptr;
        if (cg_dump && ((cyc - start) % (uint64_t)(CLK / 4)) == 0 && t > atof(cg_dump)) {   // the LCD's codes and CG RAM
            auto *R = dut->rootp; fprintf(stderr, "%.2f s DD:", t);
            for (int i = 0; i < 24; i++) fprintf(stderr, " %02x", R->mu50_card__DOT__u_core__DOT__u_board__DOT__ddram[i]); fprintf(stderr, " |");
            for (int i = 0; i < 24; i++) fprintf(stderr, " %02x", R->mu50_card__DOT__u_core__DOT__u_board__DOT__ddram[0x40 + i]); fprintf(stderr, "\n   CG:");
            for (int i = 0; i < 64; i++) fprintf(stderr, "%s%02x", i % 8 ? "" : " ", R->mu50_card__DOT__u_core__DOT__u_board__DOT__cgram[i]); fprintf(stderr, "\n");
        }
        { static const bool prof = getenv("PROF") != nullptr;
          if (prof) { auto *R = dut->rootp; uint8_t gs = R->mu50_card__DOT__u_core__DOT__g; gprof[gs & 15]++;
              if (gs == 0 && R->mu50_card__DOT__u_core__DOT__b_req_c && !R->mu50_card__DOT__u_core__DOT__t_caught) gwait_swp++;
              if (R->mu50_card__DOT__u_core__DOT__hold) ghold++;
              { static uint64_t a0 = 0, m0 = 0; static bool ar = false, mr = false;
                if (R->mu50_card__DOT__u_core__DOT__u_swp__DOT__awm_go) { a0 = cyc; ar = true; }
                if (ar && R->mu50_card__DOT__u_core__DOT__u_swp__DOT__awm_done) { ar = false; if (cyc - a0 > gawm_max) gawm_max = cyc - a0; if (cyc - a0 > 100000) fprintf(stderr, "   long AWM frame: %llu clocks at %.3f s\n", (unsigned long long)(cyc - a0), t); }
                if (R->mu50_card__DOT__u_core__DOT__u_swp__DOT__meg_go) { m0 = cyc; mr = true; }
                if (mr && R->mu50_card__DOT__u_core__DOT__u_swp__DOT__meg_done) { mr = false; if (cyc - m0 > gmeg_max) gmeg_max = cyc - m0; } }
              if (((cyc - start) % (uint64_t)CLK) == 0) {
                  static const char *nm[10] = { "idle", "io", "sync", "ack", "bnd", "rom", "swp", "swp2", "mem", "bchk" };
                  fprintf(stderr, "   core %%:"); for (int i = 0; i < 10; i++) fprintf(stderr, " %s %.1f", nm[i], gprof[i] * 100.0 / CLK);
                  fprintf(stderr, "  (idle waiting for the SWP %.1f, held %.1f) AWM frame max %llu, MEG max %llu\n", gwait_swp * 100.0 / CLK, ghold * 100.0 / CLK, (unsigned long long)gawm_max, (unsigned long long)gmeg_max);
                  memset(gprof, 0, sizeof gprof); gwait_swp = ghold = gawm_max = gmeg_max = 0; } } }
        { static std::vector<std::pair<double,int>> kev; static size_t ki = 0; static bool kinit = false;
          if (!kinit) { kinit = true; if (const char *k = getenv("KEYS")) { const char *p = k; while (*p) { char *e; double tt = strtod(p, &e); int m = strtol(e + 1, &e, 0); kev.push_back({tt, m}); p = *e ? e + 1 : e; } } }
          if (ki < kev.size() && t >= kev[ki].first) { fprintf(stderr, "%.3f s: keys %04x\n", t, kev[ki].second); push(0x719000, (uint16_t)kev[ki].second); ki++; } }
        if (sci_dbg) {   // SCI1 (MIDI): its control and the error flags when they change, the bytes going in
            static uint8_t pscr = 0, pssr = 0;
            uint8_t scr = dut->rootp->mu50_card__DOT__u_core__DOT__u_io__DOT__s_scr[1], ssr = dut->rootp->mu50_card__DOT__u_core__DOT__u_io__DOT__s_ssr[1] & 0x38;
            if (scr != pscr || ssr != pssr) fprintf(stderr, "%.4f s: SCR1 %02x SSR1 errors %02x\n", t, scr, ssr);
            pscr = scr; pssr = ssr;
            if (dut->ext_midi_wr && dut->fw_ready) fprintf(stderr, "%.4f s: in %02x\n", t, dut->ext_midi_byte);
        }
        if (((cyc - start) % (uint64_t)CLK) == 0) { fprintf(stderr, "%.0f s: %ld frames out, %ld underruns, LCD writes %ld, ROM misses %u, MIDI drops %u, fw_ready %d\n", t, frames_out, underruns, disp_writes, dut->rom_miss_ctr, dut->midi_drop_ctr, dut->fw_ready);
            if (mreal > 0) { fprintf(stderr, "   mem busy %%: wave %.1f burst %.1f cpu-rd %.1f cpu-wr %.1f  wave-port wait %.1f\n", mbusy_k[1] * 100.0 / CLK, mbusy_k[2] * 100.0 / CLK, mbusy_k[3] * 100.0 / CLK, mbusy_k[4] * 100.0 / CLK, mwait_w * 100.0 / CLK);
                             memset(mbusy_k, 0, sizeof mbusy_k); mwait_w = 0; } }
    }
    // the battery read-out of all four quarters
    for (int q = 0; q < 4; q++) { dq = q; push(0x718000 + q, 0); for (long i = 0; i < 400000 && pk_ok < 256 * (q + 1); i++) tick(); }
    long nbad = 0; for (int i = 0; i < 65536; i++) { int w = i >> 1; uint8_t hi = dut->rootp->mu50_card__DOT__u_core__DOT__u_ram_h__DOT__mem[w], lo = dut->rootp->mu50_card__DOT__u_core__DOT__u_ram_l__DOT__mem[w]; if (dmp[i] != ((i & 1) ? hi : lo)) nbad++; }
    printf("%ld frames out, %ld underruns, LCD writes %ld, ROM misses %u, wave cache %u/%u; read-out %d packets (%d bad), %ld bytes differ from the RAM\n",
           frames_out, underruns, disp_writes, dut->rom_miss_ctr, dut->wc_hits, dut->wc_misses, pk_ok, pk_bad, nbad);
    fclose(out);
    return underruns || nbad || pk_bad;
}
