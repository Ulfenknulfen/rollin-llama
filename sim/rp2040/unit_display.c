// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// unit_display.c: host unit test for core/display.c, the panel copy: both
// controllers, what goes to the host and when. With an argument it also
// writes the SysEx it produced to that file, for display_js_test.mjs.
// =============================================================================
#include <stdio.h>
#include <string.h>
#include "../../fw/rp2040/core/display.h"
#include "../../fw/rp2040/core/persona_select.h"

static int failures, room = 1000, sent;
static FILE *out;
static uint8_t host[DISPLAY_BYTES];      // what a host has put together
static int host_kind = -1;
static int voices_there;                 // the GS2K's ROM data: program 4 has a variation 8, the others only capitals
int synth_ctl_voice(int msb, int prog, char name[10])
{
    if (!voices_there) return -1;
    int b = msb == 8 && prog == 4 ? 8 : 0;
    char s[16]; snprintf(s, sizeof s, "%c%03d      ", b ? 'V' : 'C', prog); memcpy(name, s, 10);
    return b;
}
static uint8_t parts[DISPLAY_PARTS];     // SysEx 0F
static void ck(int ok, const char *n) { if (!ok) { printf("FAIL %s\n", n); failures++; } }

int hal_midi_reply_try(const uint8_t *m, unsigned n)
{
    if (room <= 0) return 0;
    room--; sent++;
    ck(n <= 48 && m[0] == 0xF0 && m[1] == 0x7D && m[2] == 'R' && m[3] == 'L' && (m[4] == 0x0D || m[4] == 0x0F) && m[n - 1] == 0xF7 && (n - 8) % 8 == 0, "frame");
    for (unsigned i = 1; i < n - 1; i++) ck(m[i] < 0x80, "7-bit");
    host_kind = m[5];
    for (unsigned i = 7, b = m[6]; i < n - 1; i += 8, b++)
        for (int j = 0; j < 7; j++) (m[4] == 0x0F ? parts : host)[b * 7 + j] = (uint8_t)(m[i + 1 + j] | ((m[i] >> j & 1) << 7));
    if (out) { for (unsigned i = 0; i < n; i++) fprintf(out, "%02x", m[i]); fprintf(out, "\n"); }
    return 1;
}

static uint8_t pk[72]; static int pn;
static void flush(void) { if (pn) { pk[0] = 0xA9; pk[3] = (uint8_t)pn; display_packet(pk); memset(pk, 0, sizeof pk); pn = 0; } }
static void w(int rs, int d) { pk[6 + 2 * pn] = (uint8_t)(5 << 1 | rs); pk[7 + 2 * pn] = (uint8_t)d; if (++pn == 32) flush(); }
static void text(const char *s) { while (*s) w(1, (uint8_t)*s++); }
static int same(void) { return memcmp(host, display_state(), DISPLAY_BYTES) == 0; }
static int is(int at, const char *s) { return memcmp(display_state() + at, s, strlen(s)) == 0; }
// the gate array: data first, the command sends it
static void sed(const char *s, int cmd) { text(s); w(0, cmd); }

int main(int argc, char **argv)
{
    if (argc > 1) out = fopen(argv[1], "w");
    uint32_t t = 100000;

    // ---- MT-32: the boot as the card top's comments list it
    display_reset(PSEL_KIND_MT32);
    w(0, 0x10); w(0, 0x13);                                    // reset, two lines of 10
    w(0, 0x21); for (int i = 0; i < 7; i++) w(0, 0x40 | 0x1F); // user character 1: a block
    w(0, 0x40); w(0, 0x22); for (int i = 0; i < 8; i++) w(0, 0x40 | 0x04);   // 2: a bar
    w(0, 0x0D);
    sed("** Roland ", 0x80); sed("MT-32 ** ", 0xC0); flush();
    ck(is(0, "** Roland MT-32 ** "), "mt32 banner");
    ck(display_state()[DISPLAY_ON] == 1, "mt32 on");
    sed("1 2 3 4 5 ", 0x80); sed("R \x02vol:", 0xC0); sed(" 50", 0xC7); flush();
    ck(is(0, "1 2 3 4 5 R \x02vol: 50"), "mt32 idle screen");
    ck(display_state()[DISPLAY_CG + 8] == 0x1F && display_state()[DISPLAY_CG + 15] == 0 && display_state()[DISPLAY_CG + 16] == 4, "mt32 user characters");
    display_tick(t); ck(sent == 0, "silent until asked");
    display_cmd(2, t); display_tick(t);
    ck(same() && host_kind == PSEL_KIND_MT32, "whole display on request");
    int s0 = sent; display_tick(t += 100); ck(sent == s0, "nothing changed, nothing sent");
    sed("\x01", 0x80); flush(); display_tick(t += 100);        // part 1 plays
    ck(sent == s0 + 1 && same() && host[0] == 1, "one change, one message");
    sed("Insert Buckazoid    ", 0x80); flush();                // longer than a line: stops at its end
    display_tick(t += 100); ck(same(), "mt32 line end");

    // a message from a game: the ROM writes the two halves one after the other
    sed("Insert Buc", 0x80); sed("kazoid! ~?", 0xC0); flush(); display_tick(t += 100);
    ck(is(0, "Insert Buckazoid! ~?") && same(), "mt32 message");
    for (int i = 0x20; i < 0x80; i += 10) {                    // every character, ten at a time
        for (int j = 0; j < 10; j++) w(1, i + j < 0x80 ? i + j : ' ');
        w(0, 0xC0); flush(); display_tick(t += 100); ck(same() && host[10] == i, "mt32 characters");
    }

    // ---- the GS2K's voices: the bank that plays and the ROM's name
    {
        const uint8_t *V = display_parts();
        #define T6 for (int i = 0; i < 8; i++) display_tick(t += 100)
        display_reset(PSEL_KIND_GS2K); display_cmd(2, t); T6;
        ck(V[0] == 0 && V[1] == 0 && !memcmp(parts, V, DISPLAY_PARTS), "voices: none without ROM data");
        voices_there = 1; T6; ck(!memcmp(V + 1, "C000      ", 10) && !memcmp(V + 11 * 15 + 1, "C000", 4), "voices: the defaults");
        display_midi((const uint8_t[]){ 0xB1, 0, 8 }, 3); display_midi((const uint8_t[]){ 0xC1, 4 }, 2); T6;
        ck(V[11] == 8 && !memcmp(V + 12, "V004", 4) && display_state()[9] == 8, "voices: a variation");
        display_midi((const uint8_t[]){ 0xC1, 5 }, 2); T6; ck(V[11] == 0 && !memcmp(V + 12, "C005", 4) && display_state()[9] == 8, "voices: no such variation");
        display_midi((const uint8_t[]){ 0xC2, 4 }, 2); display_midi((const uint8_t[]){ 0xB2, 0, 8 }, 3); T6;
        ck(!memcmp(parts, V, DISPLAY_PARTS), "voices sent");
    }

    // ---- the MT-32's text messages as received
    {
        const uint8_t *N = display_parts();
        #define TX(x, y, s_) do { uint8_t m_[60] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x20, x, y }; int l_ = (int)sizeof(s_) - 1, q_ = 0; memcpy(m_ + 8, s_, l_); \
            for (int i_ = 5; i_ < 8 + l_; i_++) { q_ += m_[i_]; } \
            m_[8 + l_] = (uint8_t)(-q_ & 127); m_[9 + l_] = 0xF7; display_midi(m_, (uint16_t)(10 + l_)); display_tick(t += 100); } while (0)
        for (int k = 0; k < 2; k++) {
            memset(parts, 0, sizeof parts);
            display_reset(k ? PSEL_KIND_CM32L : PSEL_KIND_MT32); display_cmd(2, t); display_tick(t += 100); ck(N[0] == 0 && N[1] == 0, "text: none yet");
            TX(0, 0, "  King's Quest 5\0\0\0\0"); ck(N[0] == 1 && N[1] == 1 && !memcmp(N + 2, "  King's Quest 5    ", 20) && !memcmp(parts, N, 28), "text: zeros are blanks");
            TX(0, 0, "** Quest Studios **"); ck(N[0] == 2 && !memcmp(N + 2, "** Quest Studios ** ", 20) && !memcmp(parts, N, 28), "text: a short one");
            TX(0, 3, "Queen"); ck(N[0] == 3 && !memcmp(N + 2, k ? "** Queen Studios ** " : "Queen               ", 20), "text: an address");
            TX(0, 0, "                    "); ck(N[0] == 4 && N[1] == 0, "text: cleared");
            TX(0, 0, "1234567890123456789012345"); ck(N[0] == 5 && !memcmp(N + 2, "12345678901234567890", 20) && N[22] == 0, "text: too long");
            TX(1, 0, "\0"); ck(N[0] == 6 && N[1] == 0, "text: Display Reset");
            display_midi((const uint8_t[]){ 0xF0, 0x41, 0x10, 0x16, 0x12, 0x20, 0, 0, 'A', 0, 0xF7 }, 11); ck(N[0] == 6, "text: wrong checksum");
            display_midi((const uint8_t[]){ 0xF0, 0x41, 0x10, 0x16, 0x12, 0x10, 0, 0, 'A', 0x2F, 0xF7 }, 11); display_midi((const uint8_t[]){ 0xC1, 5 }, 2); ck(N[0] == 6, "text: something else");
            TX(0, 0, "Last one"); ck(!memcmp(parts, N, 28), "text sent");
        }
    }

    // ---- the lease
    display_cmd(1, t); sed("A", 0x80); flush(); display_tick(t + DISPLAY_LEASE_MS - 1); ck(same(), "lease runs");
    t += DISPLAY_LEASE_MS; sed("B", 0x80); flush(); s0 = sent; display_tick(t); display_tick(t + 100); ck(sent == s0, "lease over");
    display_cmd(1, t += 200); display_tick(t); ck(same(), "back after a pause: everything again");
    display_cmd(0, t); sed("C", 0x80); flush(); s0 = sent; display_tick(t += 100); ck(sent == s0, "stopped");

    // ---- SC-55: function set, user character, the whole screen again and again
    display_reset(PSEL_KIND_SC55MK1); display_cmd(2, t);
    for (int i = 0; i < 6; i++) display_tick(t += 100);          // the parts, below
    w(0, 0x38); w(0, 0x0C); w(0, 0x06); w(0, 0x01);
    for (int r = 0; r < 3; r++) {
        w(0, 0x40); for (int i = 0; i < 64; i++) w(1, 0xE0 | (i & 0x1F));
        w(0, 0x80); text("ALL- SOUND Canvas -"); for (int i = 0; i < 4; i++) w(1, i);
        w(0, 0xC0); text("127  0+  0 40  0 17"); w(1, 4);
        flush(); display_tick(t += 100);
        if (r == 0) s0 = sent;
    }
    ck(is(0, "ALL- SOUND Canvas -\x00"), "sc55 line 1"); ck(is(40, "127  0+  0 40  0 17\x04"), "sc55 line 2");
    ck(display_state()[DISPLAY_CG + 33] == 1, "sc55 user characters");
    ck(same() && sent == s0, "a redraw of the same screen sends nothing");
    w(0, 0x80 | 39); w(1, 'x'); w(1, 'y'); w(0, 0x80 | 0x40 | 39); w(1, 0xFF); w(1, 'z'); flush();
    ck(display_state()[39] == 'x' && display_state()[40] == '1' && display_state()[79] == 0xFF, "sc55 line ends");

    // ---- the SC-55's parts, from the MIDI messages
    {
        #define P(...) do { const uint8_t m_[] = { __VA_ARGS__ }; display_midi(m_, sizeof m_); } while (0)
        #define DT(a, b, c, ...) do { uint8_t m_[] = { 0xF0, 0x41, 0x10, 0x42, 0x12, a, b, c, __VA_ARGS__, 0, 0xF7 }; int s_ = 0; \
            for (unsigned i_ = 5; i_ < sizeof m_ - 2; i_++) { s_ += m_[i_]; } \
            m_[sizeof m_ - 2] = (uint8_t)(-s_ & 127); display_midi(m_, sizeof m_); } while (0)
        const uint8_t *S = display_parts();
        display_reset(PSEL_KIND_MK2); display_cmd(2, t);
        memset(parts, 0, sizeof parts);        // the page starts a new copy with a new persona
        for (int i = 0; i < 6; i++) display_tick(t += 100);
        ck(!memcmp(parts, S, DISPLAY_PARTS) && S[2] == 100 && S[3] == 64 && S[4] == 40 && S[6] == 0x40 && S[75] == (0x80 | 64) && S[127] == 15, "parts: defaults");
        P(0xB2, 0, 8); ck(S[17] == 0, "parts: the bank waits"); P(0xC2, 5); P(0xB2, 7, 64); P(0xB2, 10, 20); P(0xB2, 91, 11); P(0xB2, 93, 12); P(0x92, 60, 100);
        ck(S[16] == 5 && S[17] == 8 && S[18] == 64 && S[19] == 20 && S[20] == 11 && S[21] == 12, "parts: controllers");
        P(0xB2, 10, 0); ck(S[19] == 1, "parts: pan 0 is hard left, not random"); P(0xB2, 10, 20);
        P(0xB2, 121, 0); ck(S[18] == 64 && S[19] == 20, "parts: reset all controllers keeps volume and pan");
        display_tick(t += 100); ck(!memcmp(parts, S, DISPLAY_PARTS), "parts sent");
        DT(0x40, 0x1A, 0x15, 2); ck(S[83] == (0x80 | 64), "parts: 11 as drums"); DT(0x40, 0x10, 0x00, 16, 25); ck(S[72] == 25 && S[73] == 16, "parts: tone number of part 10");
        DT(0x40, 0x13, 0x19, 33, 0, 0, 5); ck(S[18] == 33 && S[19] == 5, "parts: a run of parameters"); DT(0x40, 0x13, 0x16, 0x34); DT(0x40, 0x13, 0x21, 70, 80);
        ck(S[22] == 0x34 && S[21] == 70 && S[20] == 80, "parts: key shift and sends");
        DT(0x40, 0x14, 0x02, 2); P(0xB2, 7, 99); ck(S[18] == 99 && S[26] == 99 && S[31] == 2, "parts: two parts on one channel"); DT(0x40, 0x14, 0x02, 16); P(0xB3, 7, 1); ck(S[26] == 99 && S[31] == 16, "parts: receive off");
        P(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x13, 0x19, 1, 0, 0xF7); ck(S[18] == 99, "parts: wrong checksum");
        for (int i = 0; i < 6; i++) display_tick(t += 100);
        P(0xB2, 7, 98); room = 1; w(0, 0x80); text("zz"); flush(); display_tick(t += 100); ck(!memcmp(parts, S, DISPLAY_PARTS) && !same(), "parts go first"); room = 1000; display_tick(t += 100); ck(same(), "then the panel");
        DT(0x40, 0x00, 0x7F, 0); ck(S[16] == 0 && S[18] == 100 && S[22] == 0x40 && S[31] == 3, "parts: GS Reset");
        P(0xC2, 5); P(0xF0, 0x7E, 0x7F, 9, 1, 0xF7); ck(S[16] == 0, "parts: GM System On"); P(0xC2, 73); P(0xB2, 0, 8); P(0xC1, 48); DT(0x40, 0x12, 0x16, 0x3E);
        for (int i = 0; i < 6; i++) display_tick(t += 100);
        ck(!memcmp(parts, S, DISPLAY_PARTS), "parts at the end");
    }

    // ---- the personas without a panel: the MIDI channels
    {
        #define M(...) do { const uint8_t m_[] = { __VA_ARGS__ }; display_midi(m_, sizeof m_); } while (0)
        const uint8_t *S = display_state();
        display_midi((const uint8_t[]){ 0x90, 60, 100 }, 3); ck(S[6] != 100, "a panel persona ignores MIDI");
        display_reset(PSEL_KIND_GS2K); display_tick(t += 100);
        ck(same() && host_kind == PSEL_KIND_GS2K && S[2] == 100 && S[3] == 64 && S[4] == 40 && S[9 * 8 + 3] == (0x80 | 64), "midi defaults");
        M(0xB2, 0, 8); ck(S[17] == 8, "GS2K: the bank at once"); M(0xC2, 5); ck(S[16] == 5 && S[17] == 8, "bank and program");
        M(0xB2, 7, 64); M(0xB2, 10, 20); M(0xB2, 91, 11); M(0xB2, 93, 12); M(0xB9, 10, 1);
        ck(S[18] == 64 && S[19] == 20 && S[20] == 11 && S[21] == 12 && S[75] == 0x81, "controllers");
        int hit = S[22] & 0x80;
        M(0x92, 60, 127); M(0x92, 64, 30); M(0x92, 60, 127);
        ck((S[22] & 0x80) != hit && (S[22] & 127) == 64 && S[23] == 2, "two notes held, the louder one's level, one flip");
        display_tick(t += 100); ck(same(), "midi sent");
        M(0xB2, 11, 64); M(0x92, 67, 127); ck((S[22] & 0x80) == hit && (S[22] & 127) == 32 && S[23] == 3, "a new note after the message flips again");
        M(0x82, 60, 0); M(0x92, 64, 0); M(0x82, 1, 0); ck(S[23] == 1, "note offs"); M(0xB2, 123, 0); ck(S[23] == 0, "all notes off");
        M(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x1A, 0x15, 2, 0, 0xF7); ck(S[83] == (0x80 | 64), "GS: channel 11 as drums");
        #define GS(a, d) M(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x1A, a, d, 0, 0xF7)
        GS(0x19, 33); GS(0x1C, 5); GS(0x22, 99); GS(0x21, 77);
        ck(S[82] == 33 && S[83] == (0x80 | 5) && S[84] == 99 && S[85] == 77, "GS: part volume, pan, reverb, chorus");
        GS(0x1C, 0); ck(S[83] == (0x80 | 64), "GS: random pan plays in the middle");
        M(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x10, 0, 8, 25, 0, 0xF7); ck(S[72] == 25 && S[73] == 8, "GS: part 10's bank and program");
        GS(0x1C, 5); M(0xBA, 121, 0); ck(S[82] == 100 && S[83] == (0x80 | 64) && S[84] == 99 && S[85] == 77, "reset all controllers keeps the sends");
        M(0xF0, 0x7E, 0x7F, 9, 1, 0xF7); ck(S[16] == 0 && S[17] == 0 && S[18] == 100 && S[83] == 64, "GM System On");
        M(0xC2, 5); M(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0, 0x7F, 0, 0x41, 0xF7); ck(S[16] == 0, "GS Reset");
        for (int i = 0; i < 128; i++) M(0x9F, (uint8_t)i, 127);
        ck(S[127] == 128, "128 notes"); M(0xFF, 1); M(0xE0, 1, 2); M(0xF1, 3);
        display_tick(t += 100); ck(same(), "midi at the end");
        M(0xCF, 73); M(0xB0, 7, 127); M(0x90, 60, 127); display_tick(t += 100);
    }
    display_reset(PSEL_KIND_SC55MK1); w(0, 0x80); text("x"); flush();

    // ---- no room: nothing is lost, only late
    room = 1; display_tick(t += 100); ck(!same(), "ring full"); room = 1000; display_tick(t += 100); ck(same(), "caught up");
    // ---- a persona without a display; a damaged count
    pk[3] = 255; display_packet(pk); memset(pk, 0, sizeof pk);
    display_reset(-1); s0 = sent; w(1, 'q'); flush(); display_midi((const uint8_t[]){ 0x90, 60, 100 }, 3); display_tick(t += 100); ck(sent == s0, "no persona: nothing");
    display_reset(PSEL_KIND_CM32L); sed("1 2 3 4 5 ", 0x80); flush(); display_cmd(1, t); display_tick(t += 100);
    ck(same() && host_kind == PSEL_KIND_CM32L, "a persona switch while streaming");
    display_cmd(9, t); display_tick(t += 100);

    if (out) fclose(out);
    printf(failures ? "unit_display: FAIL\n" : "unit_display: ALL PASS (%d messages)\n", sent);
    return failures != 0;
}
