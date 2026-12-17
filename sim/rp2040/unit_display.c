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
static void ck(int ok, const char *n) { if (!ok) { printf("FAIL %s\n", n); failures++; } }

int hal_midi_reply_try(const uint8_t *m, unsigned n)
{
    if (room <= 0) return 0;
    room--; sent++;
    ck(n <= 48 && m[0] == 0xF0 && m[1] == 0x7D && m[2] == 'R' && m[3] == 'L' && m[4] == 0x0D && m[n - 1] == 0xF7 && (n - 8) % 8 == 0, "frame");
    for (unsigned i = 1; i < n - 1; i++) ck(m[i] < 0x80, "7-bit");
    host_kind = m[5];
    for (unsigned i = 7, b = m[6]; i < n - 1; i += 8, b++)
        for (int j = 0; j < 7; j++) host[b * 7 + j] = (uint8_t)(m[i + 1 + j] | ((m[i] >> j & 1) << 7));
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

    // ---- no room: nothing is lost, only late
    room = 1; display_tick(t += 100); ck(!same(), "ring full"); room = 1000; display_tick(t += 100); ck(same(), "caught up");
    // ---- a persona without a display; a damaged count
    pk[3] = 255; display_packet(pk); memset(pk, 0, sizeof pk);
    display_reset(PSEL_KIND_GS2K); s0 = sent; w(1, 'q'); flush(); display_tick(t += 100); ck(sent == s0, "gs2k: nothing");
    display_reset(PSEL_KIND_CM32L); sed("1 2 3 4 5 ", 0x80); flush(); display_cmd(1, t); display_tick(t += 100);
    ck(same() && host_kind == PSEL_KIND_CM32L, "a persona switch while streaming");
    display_cmd(9, t); display_tick(t += 100);

    if (out) fclose(out);
    printf(failures ? "unit_display: FAIL\n" : "unit_display: ALL PASS (%d messages)\n", sent);
    return failures != 0;
}
