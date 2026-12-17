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
static uint8_t note[40]; static int notes;                // SysEx 0F
static void ck(int ok, const char *n) { if (!ok) { printf("FAIL %s\n", n); failures++; } }

int hal_midi_reply_try(const uint8_t *m, unsigned n)
{
    if (room <= 0) return 0;
    room--;
    if (m[4] == 0x0F) { notes++; memset(note, 0, sizeof note); memcpy(note, m, n); for (unsigned i = 1; i < n - 1; i++) ck(m[i] < 0x80, "7-bit text"); ck(m[n - 1] == 0xF7 && n <= 29, "text frame"); return 1; }
    sent++;
    ck(n <= 48 && m[0] == 0xF0 && m[1] == 0x7D && m[2] == 'R' && m[3] == 'L' && m[4] == 0x0D && m[n - 1] == 0xF7 && (n - 8) % 8 == 0, "frame");
    for (unsigned i = 1; i < n - 1; i++) ck(m[i] < 0x80, "7-bit");
    host_kind = m[5];
    for (unsigned i = 7, b = m[6]; i < n - 1; i += 8, b++)
        for (int j = 0; j < 7; j++) host[b * 7 + j] = (uint8_t)(m[i + 1 + j] | ((m[i] >> j & 1) << 7));
    if (out) { for (unsigned i = 0; i < n; i++) fprintf(out, "%02x", m[i]); fprintf(out, "\n"); }
    return 1;
}

static uint8_t pk[72]; static int pn;
static void flush(void) { if (pn) { static uint8_t seq; pk[0] = 0xA9; pk[1] = seq++; pk[3] = (uint8_t)pn; display_packet(pk); memset(pk, 0, sizeof pk); pn = 0; } }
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

    // ---- the texts as received, shown or not
    {
        uint8_t syx[30] = { 0xF0, 0x41, 0x10, 0x16, 0x12, 0x20, 0, 0 };
        memcpy(syx + 8, "Hello\x01" "World", 11); uint8_t sum = 0x20; for (int i = 8; i < 19; i++) sum += syx[i];
        syx[19] = (uint8_t)(-sum & 127); syx[20] = 0xF7;
        display_midi(syx, 21); display_tick(t += 1);
        ck(notes == 1 && note[5] == 0 && note[6] == 0 && note[7] == 0 && !memcmp(note + 8, "Hello World\xF7", 12), "text message");
        syx[19] ^= 1; syx[2] = 0x11; display_midi(syx, 21); display_tick(t += 1); ck(notes == 2 && note[5] == 1 && note[6] == 3, "text: checksum and device flags");
        syx[6] = 1; display_midi(syx, 21); syx[6] = 0; syx[5] = 0x10; display_midi(syx, 21); syx[5] = 0x20;
        display_midi(syx, 10); display_midi((const uint8_t[]){ 0x90, 60, 100 }, 3); display_tick(t += 1); ck(notes == 2, "not a text");
        for (int i = 0; i < 11; i++) display_midi(syx, 21);
        room = 0; display_tick(t += 1); ck(notes == 2, "text: no room"); room = 1000; display_tick(t += 1);
        ck(notes == 10 && note[5] == 12, "text: the newest eight");
        // lost display packets: a gap in the numbers, or the FPGA's own flag
        uint8_t q[72] = { 0xA9, 9 }; display_reset(PSEL_KIND_MT32); display_packet(q); q[1] = 10; display_packet(q);
        display_midi(syx, 21); display_tick(t += 1); ck(note[7] == 0, "nothing lost");
        q[1] = 13; display_packet(q); q[1] = 14; q[2] = 1; display_packet(q);
        display_midi(syx, 21); display_tick(t += 1); ck(note[7] == 3, "three lost");
        display_tick(t += 100);
    }

    // ---- the lease
    display_cmd(1, t); sed("A", 0x80); flush(); display_tick(t + DISPLAY_LEASE_MS - 1); ck(same(), "lease runs");
    t += DISPLAY_LEASE_MS; sed("B", 0x80); flush(); s0 = sent; display_tick(t); display_tick(t + 100); ck(sent == s0, "lease over");
    display_cmd(1, t += 200); display_tick(t); ck(same(), "back after a pause: everything again");
    display_cmd(0, t); sed("C", 0x80); flush(); s0 = sent; display_tick(t += 100); ck(sent == s0, "stopped");

    // ---- SC-55: function set, user character, the whole screen again and again
    display_reset(PSEL_KIND_SC55MK1); display_cmd(2, t);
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

    // ---- the personas without a panel: the MIDI channels
    {
        #define M(...) do { const uint8_t m_[] = { __VA_ARGS__ }; display_midi(m_, sizeof m_); } while (0)
        const uint8_t *S = display_state();
        display_midi((const uint8_t[]){ 0x90, 60, 100 }, 3); ck(S[6] != 100, "a panel persona ignores MIDI");
        display_reset(PSEL_KIND_GS2K); display_tick(t += 100);
        ck(same() && host_kind == PSEL_KIND_GS2K && S[2] == 100 && S[3] == 64 && S[4] == 40 && S[9 * 8 + 3] == (0x80 | 64), "midi defaults");
        M(0xB2, 0, 8); ck(S[17] == 0, "the bank waits for the program"); M(0xC2, 5); ck(S[16] == 5 && S[17] == 8, "bank and program");
        M(0xB2, 7, 64); M(0xB2, 10, 20); M(0xB2, 91, 11); M(0xB2, 93, 12); M(0xB9, 10, 1);
        ck(S[18] == 64 && S[19] == 20 && S[20] == 11 && S[21] == 12 && S[75] == 0x81, "controllers");
        int hit = S[22] & 0x80;
        M(0x92, 60, 127); M(0x92, 64, 30); M(0x92, 60, 127);
        ck((S[22] & 0x80) != hit && (S[22] & 127) == 64 && S[23] == 2, "two notes held, the louder one's level, one flip");
        display_tick(t += 100); ck(same(), "midi sent");
        M(0xB2, 11, 64); M(0x92, 67, 127); ck((S[22] & 0x80) == hit && (S[22] & 127) == 32 && S[23] == 3, "a new note after the message flips again");
        M(0x82, 60, 0); M(0x92, 64, 0); M(0x82, 1, 0); ck(S[23] == 1, "note offs"); M(0xB2, 123, 0); ck(S[23] == 0, "all notes off");
        M(0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x1A, 0x15, 2, 0, 0xF7); ck(S[83] == (0x80 | 64), "GS: channel 11 as drums");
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
