// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// display.c: the front-panel display copy (display.h).
// =============================================================================
#include <string.h>
#include "display.h"
#include "persona_select.h"
#include "rl_hal.h"

enum { LCD_NONE, LCD_HD44780, LCD_SED1200, LCD_MIDI };

static uint8_t  st[DISPLAY_BYTES];
static uint32_t dirty;                   // one bit per block of 7
static int      kind = -1, lcd;
static uint8_t  addr, cg_addr;           // display RAM / character generator address
static uint8_t  to_cg, two_lines, back;  // HD44780: data goes to CG RAM; both: two lines, step back
static uint8_t  fifo[20], fifo_n;        // the MT-32 gate array's data queue
static uint8_t  held[16][16];            // LCD_MIDI: the notes held, one bit each
static uint8_t  bank[16], expr[16];      // ...the bank the next program change takes, expression
static uint16_t struck;                  // ...channels with a new note since the last message
static struct { uint8_t count, flags, n; char text[20]; } note[8];   // text messages for the host
static uint8_t  note_w, note_r;          // ...free-running
static uint8_t  lost, seq_known, seq;    // display packets lost, the next one's number
static uint8_t  streaming;
static uint32_t lease_ms, tick_ms;

const uint8_t *display_state(void) { return st; }

static void put(int i, uint8_t v)
{
    if (st[i] == v) return;              // the SC-55 redraws everything all the time
    st[i] = v;
    dirty |= 1u << (i / 7);
}

// what GM System On and GS Reset leave
static void midi_defaults(void)
{
    for (int c = 0; c < 16; c++) {
        static const uint8_t d[6] = { 0, 0, 100, 64, 40, 0 };
        for (int i = 0; i < 6; i++) put(8 * c + i, d[i] | (i == 3 && c == 9 ? 0x80 : 0));
        put(8 * c + 7, 0);
        expr[c] = 127; bank[c] = 0;
    }
    memset(held, 0, sizeof held);
}

void display_reset(int k)
{
    kind = k;
    lcd = (k == PSEL_KIND_SC55MK1 || k == PSEL_KIND_MK2) ? LCD_HD44780
        : (k == PSEL_KIND_MT32 || k == PSEL_KIND_CM32L)  ? LCD_SED1200
        : (k == PSEL_KIND_GS2K || k == PSEL_KIND_BB_BTS || k == PSEL_KIND_OPL3) ? LCD_MIDI : LCD_NONE;
    memset(st, 0, sizeof st);
    if (lcd == LCD_MIDI) midi_defaults(); else memset(st, ' ', DISPLAY_CG);
    struck = 0;
    note_r = note_w = 0; lost = seq_known = 0;
    addr = cg_addr = to_cg = two_lines = back = fifo_n = 0;
    dirty = (1u << DISPLAY_BLOCKS) - 1;
}

// ---- HD44780 (SC-55) -----------------------------------------------------------
static void hd_write(int rs, uint8_t d)
{
    if (rs) {
        if (to_cg) {
            put(DISPLAY_CG + cg_addr, d & 0x1F);
            cg_addr = (uint8_t)((cg_addr + (back ? -1 : 1)) & 0x3F);
            return;
        }
        int line2 = two_lines && (addr & 0x40), col = two_lines ? addr & 0x3F : addr;
        if (col < (two_lines ? 40 : 80)) put(col + (line2 ? 40 : 0), d);
        addr = (uint8_t)((addr + (back ? -1 : 1)) & 0x7F);
    } else if (d & 0x80) {
        addr = d & 0x7F; to_cg = 0;
    } else if (d & 0x40) {
        cg_addr = d & 0x3F; to_cg = 1;
    } else if (d & 0x20) {
        two_lines = (d & 0x08) != 0;
    } else if (d & 0x10) {
        ;                                // cursor / display shift: not used by the SC-55
    } else if (d & 0x08) {
        put(DISPLAY_ON, (d & 0x04) != 0);
    } else if (d & 0x04) {
        back = !(d & 0x02);
    } else if (d & 0x02) {
        addr = 0; to_cg = 0;
    } else if (d & 0x01) {
        for (int i = 0; i < DISPLAY_CG; i++) put(i, ' ');
        addr = 0; to_cg = 0; back = 0;
    }
}

// ---- SED1200 (MT-32, CM-32L) ---------------------------------------------------
static void sed_step(void)
{
    if (back) {
        if (addr != 0 && !(two_lines && addr == 10)) addr--;
    } else if (addr != 19 && !(two_lines && addr == 9)) addr++;
}

static void sed_command(uint8_t d)
{
    if (d & 0x80) {
        int a = d & 0x3F;
        if (two_lines) addr = (uint8_t)((d & 0x40 ? 10 : 0) + (a > 9 ? 9 : a));
        else           addr = (uint8_t)(a > 19 ? 19 : a);
    } else if ((d & 0xE0) == 0x40) {     // one row of a user character
        put(DISPLAY_CG + cg_addr, d & 0x1F);
        cg_addr = (uint8_t)((cg_addr + 1) & 0x1F);
    } else if ((d & 0xF0) == 0x20) {
        cg_addr = (uint8_t)((d & 3) * 8);
    } else if ((d & 0xFE) == 0x04) {
        back = d & 1;
    } else if ((d & 0xFE) == 0x06) {
        sed_step();
    } else if ((d & 0xFE) == 0x0C) {
        put(DISPLAY_ON, d & 1);
    } else if ((d & 0xFE) == 0x12) {
        two_lines = d & 1;
    } else if (d == 0x10) {              // reset: the RAMs keep their contents
        put(DISPLAY_ON, 0);
        addr = cg_addr = two_lines = back = 0;
    }
}

static void sed_write(int rs, uint8_t d)
{
    if (rs) {
        if (fifo_n < sizeof fifo) fifo[fifo_n++] = d;
        return;
    }
    sed_command(d);
    for (int i = 0; i < fifo_n; i++) { put(addr, fifo[i]); sed_step(); }
    fifo_n = 0;
}

void display_packet(const uint8_t *p)
{
    if (lcd != LCD_HD44780 && lcd != LCD_SED1200) return;
    int gone = (seq_known ? (uint8_t)(p[1] - seq) : 0) + (p[2] & 1);     // missing here, or dropped in the FPGA
    lost = (uint8_t)(lost + gone > 127 ? 127 : lost + gone);
    seq = (uint8_t)(p[1] + 1); seq_known = 1;
    int n = p[3] > 32 ? 32 : p[3];
    for (int i = 0; i < n; i++) {
        int rs = p[6 + 2 * i] & 1;
        uint8_t d = p[7 + 2 * i];
        if (lcd == LCD_HD44780) hd_write(rs, d); else sed_write(rs, d);
    }
}

// ---- the MIDI channels (GS2K, BeepBlaster, OPL3) --------------------------------
static void midi_sysex(const uint8_t *b, uint16_t n)
{
    if (n == 6 && b[1] == 0x7E && b[3] == 0x09 && (b[4] == 1 || b[4] == 3)) {          // GM / GM2 System On
        midi_defaults();
    } else if (n == 11 && b[1] == 0x41 && b[3] == 0x42 && b[4] == 0x12) {              // GS DT1, one byte
        if ((b[5] == 0x40 || b[5] == 0x00) && b[6] == 0 && b[7] == 0x7F) midi_defaults();
        else if (kind == PSEL_KIND_GS2K && b[5] == 0x40 && (b[6] & 0xF0) == 0x10 && b[7] == 0x15) {              // use for rhythm part
            int p = b[6] & 15, c = p == 0 ? 9 : p <= 9 ? p - 1 : p;
            put(8 * c + 3, (uint8_t)((st[8 * c + 3] & 0x7F) | (b[8] ? 0x80 : 0)));
        }
    } else if (n == 9 && b[1] == 0x43 && b[3] == 0x4C && b[4] == 0 && b[5] == 0 && b[6] == 0x7E) {
        midi_defaults();                                                               // XG System On
    }
}

// a text for the MT-32's display: F0 41 <dev> 16 12 20 <addr> <addr> <text> <sum> F7
static void mt32_text(const uint8_t *b, uint16_t n)
{
    if (n < 11 || b[0] != 0xF0 || b[1] != 0x41 || b[3] != 0x16 || b[4] != 0x12 || b[5] != 0x20 || b[6] != 0) return;
    uint8_t sum = 0;
    for (int i = 5; i < n - 1; i++) sum += b[i];
    int k = note_w & 7, len = n - 10 > 20 ? 20 : n - 10;
    note[k].count = note_w & 127;
    note[k].flags = (uint8_t)(((sum & 127) != 0) | (b[2] != 0x10) << 1);
    note[k].n = (uint8_t)len;
    for (int i = 0; i < len; i++) note[k].text[i] = (char)(b[8 + i] >= 0x20 ? b[8 + i] & 127 : ' ');
    note_w++;
    if ((uint8_t)(note_w - note_r) > 8) note_r = (uint8_t)(note_w - 8);
}

void display_midi(const uint8_t *b, uint16_t n)
{
    if (lcd == LCD_SED1200) { mt32_text(b, n); return; }
    if (lcd != LCD_MIDI || n < 2) return;
    if (b[0] == 0xF0) { midi_sysex(b, n); return; }
    int c = b[0] & 15, o = 8 * c, d1 = b[1] & 127, d2 = n > 2 ? b[2] & 127 : 0;
    uint8_t *h = &held[c][d1 >> 3], bit = (uint8_t)(1u << (d1 & 7));
    switch (b[0] & 0xF0) {
    case 0x90:
        if (d2) {
            uint8_t lv = (uint8_t)(d2 * st[o + 2] / 127 * expr[c] / 127), old = st[o + 6];
            if (!(struck >> c & 1)) { struck |= (uint16_t)(1u << c); put(o + 6, (uint8_t)(((old & 0x80) ^ 0x80) | lv)); }
            else if (lv > (old & 127)) put(o + 6, (uint8_t)((old & 0x80) | lv));
            if (!(*h & bit)) { *h |= bit; put(o + 7, (uint8_t)(st[o + 7] + 1)); }
            break;
        }                                // velocity 0: a note off
        /* fall through */
    case 0x80:
        if (*h & bit) { *h &= (uint8_t)~bit; put(o + 7, (uint8_t)(st[o + 7] - 1)); }
        break;
    case 0xB0:
        switch (d1) {
        case 0:   bank[c] = (uint8_t)d2; break;
        case 7:   put(o + 2, (uint8_t)d2); break;
        case 10:  put(o + 3, (uint8_t)((st[o + 3] & 0x80) | d2)); break;
        case 11:  if (kind != PSEL_KIND_OPL3) expr[c] = (uint8_t)d2; break;   // the OPL3 has no expression
        case 91:  put(o + 4, (uint8_t)d2); break;
        case 93:  put(o + 5, (uint8_t)d2); break;
        case 121: expr[c] = 127; break;
        default:
            if (d1 == 120 || d1 >= 123) { memset(held[c], 0, sizeof held[c]); put(o + 7, 0); }
        }
        break;
    case 0xC0:
        put(o, (uint8_t)d1); put(o + 1, bank[c]);
        break;
    }
}

// ---- to the host ---------------------------------------------------------------
void display_cmd(uint8_t n, uint32_t now_ms)
{
    if (n > 2) return;
    if (n == 2 || !streaming) dirty = (1u << DISPLAY_BLOCKS) - 1;
    streaming = n != 0;
    lease_ms = now_ms;
}

void display_tick(uint32_t now_ms)
{
    if (!streaming) return;
    if (now_ms - lease_ms >= DISPLAY_LEASE_MS) { streaming = 0; return; }
    while (note_r != note_w) {
        int k = note_r & 7;
        uint8_t m[29] = { 0xF0, 0x7D, 'R', 'L', 0x0F, note[k].count, note[k].flags, lost };
        memcpy(m + 8, note[k].text, note[k].n);
        m[8 + note[k].n] = 0xF7;
        if (!hal_midi_reply_try(m, 9u + note[k].n)) return;
        note_r++;
    }
    if (lcd == LCD_NONE || !dirty || now_ms - tick_ms < DISPLAY_TICK_MS) return;
    tick_ms = now_ms;
    while (dirty) {
        // a run of changed blocks, up to 5 of them: 48 bytes, so two messages
        // fit the reply ring (usb_core1.c)
        uint8_t m[7 + 5 * 8 + 1];
        int b = 0, k = 0, n = 0;
        while (!(dirty >> b & 1)) b++;
        m[k++] = 0xF0; m[k++] = 0x7D; m[k++] = 'R'; m[k++] = 'L'; m[k++] = 0x0D;
        m[k++] = (uint8_t)kind; m[k++] = (uint8_t)b;
        for (; n < 5 && (dirty >> (b + n) & 1); n++) {
            const uint8_t *s = st + 7 * (b + n);
            uint8_t top = 0;
            for (int i = 0; i < 7; i++) top |= (uint8_t)((s[i] >> 7) << i);
            m[k++] = top;
            for (int i = 0; i < 7; i++) m[k++] = s[i] & 0x7F;
        }
        m[k++] = 0xF7;
        if (!hal_midi_reply_try(m, (unsigned)k)) return;   // no room: the rest with the next tick
        dirty &= ~(((1u << n) - 1) << b);
    }
    struck = 0;
}
