// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// display.c: the front-panel display copy (display.h).
// =============================================================================
#include <string.h>
#include "display.h"
#include "persona_select.h"
#include "synth_ctl.h"
#include "rl_hal.h"

enum { LCD_NONE, LCD_HD44780, LCD_SED1200, LCD_MIDI };

static uint8_t  st[DISPLAY_BYTES];
static uint32_t dirty;                   // one bit per block of 7
static uint8_t  pt[DISPLAY_PARTS];       // the SC-55's parts, the GS2K's voices, the MT-32's text
static uint32_t pt_dirty;
static uint16_t voice_of[16];            // GS2K: bank << 8 | program its name was looked up for
static int      kind = -1, lcd;
static uint8_t  addr, cg_addr;           // display RAM / character generator address
static uint8_t  to_cg, two_lines, back;  // HD44780: data goes to CG RAM; both: two lines, step back
static uint8_t  fifo[20], fifo_n;        // the MT-32 gate array's data queue
static uint8_t  held[16][16];            // LCD_MIDI: the notes held, one bit each
static uint8_t  bank[16], expr[16], lsb[16];      // ...the bank the next program change takes, expression
static uint16_t struck;                  // ...channels with a new note since the last message
static uint8_t  streaming;
static uint32_t lease_ms, tick_ms;

const uint8_t *display_state(void) { return st; }
const uint8_t *display_parts(void) { return pt; }

static void put(int i, uint8_t v)
{
    if (st[i] == v) return;              // the SC-55 redraws everything all the time
    st[i] = v;
    dirty |= 1u << (i / 7);
}

static uint32_t pt_all(void)             // every block of it this persona sends
{
    return kind == PSEL_KIND_FB01 ? 0 : lcd == LCD_HD44780 ? (1u << 19) - 1 : kind == PSEL_KIND_GS2K ? (1u << (DISPLAY_PARTS / 7)) - 1 : lcd == LCD_SED1200 ? 0x0F : 0;
}

static void ptput(int i, uint8_t v)
{
    if (pt[i] == v) return;
    pt[i] = v;
    pt_dirty |= 1u << (i / 7);
}

static void parts_defaults(void)
{
    for (int c = 0; c < 16; c++) {
        const uint8_t d[8] = { 0, 0, 100, (uint8_t)(c == 9 ? 0x80 | 64 : 64), 40, 0, (uint8_t)(kind == PSEL_KIND_MU50 ? 0 : 0x40), (uint8_t)c };
        for (int i = 0; i < 8; i++) ptput(8 * c + i, d[i]);
        bank[c] = 0; lsb[c] = 0;
    }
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
    lcd = (k == PSEL_KIND_SC55MK1 || k == PSEL_KIND_MK2 || k == PSEL_KIND_FB01 || k == PSEL_KIND_MU50) ? LCD_HD44780
        : (k == PSEL_KIND_MT32 || k == PSEL_KIND_CM32L)  ? LCD_SED1200
        : (k == PSEL_KIND_GS2K || k == PSEL_KIND_BB_BTS || k == PSEL_KIND_OPL3 || k == PSEL_KIND_AWE32) ? LCD_MIDI : LCD_NONE;
    memset(st, 0, sizeof st);
    memset(pt, 0, sizeof pt); pt_dirty = pt_all();
    memset(voice_of, 0xFF, sizeof voice_of);
    if (lcd == LCD_HD44780 && k != PSEL_KIND_FB01) parts_defaults();
    if (lcd == LCD_MIDI) midi_defaults(); else memset(st, ' ', DISPLAY_CG);
    struck = 0;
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
    int n = p[3] > 32 ? 32 : p[3];
    for (int i = 0; i < n; i++) {
        int rs = p[6 + 2 * i] & 1;
        uint8_t d = p[7 + 2 * i];
        if (lcd == LCD_HD44780) hd_write(rs, d); else sed_write(rs, d);
    }
}

// ---- the MIDI channels (GS2K, BeepBlaster, OPL3) --------------------------------
// the GS2K: the same messages with the same effect as in synth_ctl.c
static void gs2k_sysex(const uint8_t *b, uint16_t n)
{
    if (n >= 6 && b[1] == 0x7E && b[3] == 0x09) { midi_defaults(); return; }           // GM System On
    if (n < 11 || b[1] != 0x41 || b[3] != 0x42 || b[4] != 0x12) return;                // GS DT1
    if (b[5] == 0x40 && b[6] == 0 && b[7] == 0x7F) { midi_defaults(); return; }        // GS Reset
    if (b[5] != 0x40 || ((b[6] & 0xF0) != 0x10 && (b[6] & 0xF0) != 0x20)) return;      // else: one part
    int p = b[6] & 15, o = 8 * (p == 0 ? 9 : p <= 9 ? p - 1 : p), d = b[8] & 127;
    switch (b[7]) {
    case 0x00: put(o + 1, (uint8_t)d); if (n > 11) put(o, b[9] & 127); break;          // bank, program
    case 0x15: put(o + 3, (uint8_t)((st[o + 3] & 0x7F) | (d ? 0x80 : 0))); break;      // use for rhythm part
    case 0x19: put(o + 2, (uint8_t)d); break;
    case 0x1C: put(o + 3, (uint8_t)((st[o + 3] & 0x80) | (d ? d : 64))); break;        // 0 = random: played in the middle
    case 0x21: put(o + 5, (uint8_t)d); break;
    case 0x22: put(o + 4, (uint8_t)d); break;
    }
}

static void midi_sysex(const uint8_t *b, uint16_t n)
{
    if (kind == PSEL_KIND_GS2K) { gs2k_sysex(b, n); return; }
    if (n == 6 && b[1] == 0x7E && b[3] == 0x09 && (b[4] == 1 || b[4] == 3)) {          // GM / GM2 System On
        midi_defaults();
    } else if (n == 11 && b[1] == 0x41 && b[3] == 0x42 && b[4] == 0x12) {              // GS DT1, one byte
        if ((b[5] == 0x40 || b[5] == 0x00) && b[6] == 0 && b[7] == 0x7F) midi_defaults();
    } else if (n == 9 && b[1] == 0x43 && b[3] == 0x4C && b[4] == 0 && b[5] == 0 && b[6] == 0x7E) {
        midi_defaults();                                                               // XG System On
    }
}

// ---- the SC-55's parts -----------------------------------------------------------
static void parts_dt1(const uint8_t *b, uint16_t n)        // GS DT1: F0 41 10 42 12 a a a data.. sum F7
{
    uint8_t sum = 0;
    for (int i = 5; i < n - 1; i++) sum += b[i];
    if (b[2] != 0x10 || (sum & 127)) return;
    if ((b[5] == 0x40 || b[5] == 0x00) && b[6] == 0 && b[7] == 0x7F) { parts_defaults(); return; }
    if (b[5] != 0x40 || (b[6] & 0xF0) != 0x10) return;
    int p = b[6] & 15, o;
    p = p == 0 ? 9 : p <= 9 ? p - 1 : p;                   // the part number the panel shows, less 1
    o = 8 * p;
    for (int i = 8; i < n - 2; i++) {
        uint8_t d = b[i] & 127;
        switch (b[7] + i - 8) {
        case 0x00: ptput(o + 1, d); bank[p] = d; break;    // tone number: bank, program
        case 0x01: ptput(o, d); break;
        case 0x02: ptput(o + 7, d > 16 ? 16 : d); break;
        case 0x15: ptput(o + 3, (uint8_t)((pt[o + 3] & 0x7F) | (d ? 0x80 : 0))); break;
        case 0x16: ptput(o + 6, d); break;
        case 0x19: ptput(o + 2, d); break;
        case 0x1C: ptput(o + 3, (uint8_t)((pt[o + 3] & 0x80) | d)); break;
        case 0x21: ptput(o + 5, d); break;
        case 0x22: ptput(o + 4, d); break;
        }
    }
}

static void parts_midi(const uint8_t *b, uint16_t n)
{
    if (b[0] == 0xF0) {
        if (n == 6 && b[1] == 0x7E && b[3] == 0x09 && b[4] == 1) parts_defaults();     // GM System On
        else if (n == 9 && b[1] == 0x43 && (b[2] & 0xF0) == 0x10 && b[3] == 0x4C && b[6] == 0x7E) parts_defaults();   // XG System On
        else if (n >= 11 && b[1] == 0x41 && b[3] == 0x42 && b[4] == 0x12) parts_dt1(b, n);
        return;
    }
    if (b[0] > 0xEF || n < 2) return;
    uint8_t d1 = b[1] & 127, d2 = n > 2 ? b[2] & 127 : 0;
    for (int p = 0; p < 16; p++) {
        int o = 8 * p;
        if (pt[o + 7] != (b[0] & 15)) continue;
        if ((b[0] & 0xF0) == 0xC0) {
            ptput(o, d1); ptput(o + 1, bank[p]);
            if (kind == PSEL_KIND_MU50) {          // XG: bank 127 a drum kit, any part
                ptput(o + 6, lsb[p]);
                ptput(o + 3, (uint8_t)((pt[o + 3] & 0x7F) | (bank[p] == 127 || (bank[p] == 0 && p == 9 && pt[o + 3] & 0x80) ? 0x80 : 0)));
            }
        }
        else if ((b[0] & 0xF0) == 0xB0) switch (d1) {
        case 0:  bank[p] = d2; break;                      // taken by the next program change
        case 32: if (kind == PSEL_KIND_MU50) lsb[p] = d2; break;   // the MU50: XG's variation bank, in the key's place
        case 7:  ptput(o + 2, d2); break;
        case 10: ptput(o + 3, (uint8_t)((pt[o + 3] & 0x80) | (d2 ? d2 : 1))); break;   // 0 = random, by SysEx only
        case 91: ptput(o + 4, d2); break;
        case 93: ptput(o + 5, d2); break;
        }
    }
}

// ---- a text for the MT-32's display: F0 41 10 16 12 20 00 <at> <text> <sum> F7 ------
static void mt32_text(const uint8_t *b, uint16_t n)
{
    if (n < 11 || b[0] != 0xF0 || b[1] != 0x41 || b[2] != 0x10 || b[3] != 0x16 || b[4] != 0x12 || b[5] != 0x20) return;
    uint8_t sum = 0;
    for (int i = 5; i < n - 1; i++) sum += b[i];
    if (sum & 127) return;
    uint8_t *t = pt + 2;
    int at = 0;
    if (kind == PSEL_KIND_CM32L) {       // it minds the whole address, the MT-32 only the first byte
        at = b[7];
        if (b[6] == 1 && at == 0) memset(t, ' ', 20);                  // Display Reset
        else if (b[6] || at > 19) return;
    }
    if (at == 0) memset(t, ' ', 20);
    if (b[6] != 1 || kind != PSEL_KIND_CM32L)
        for (int i = 8; i < n - 2 && at < 20; i++, at++) t[at] = b[i] >= 0x20 && b[i] < 0x7F ? b[i] : ' ';
    pt[0] = (uint8_t)(pt[0] % 127 + 1);
    pt[1] = 0;
    for (int i = 0; i < 20; i++) if (t[i] > ' ') pt[1] = 1;
    pt_dirty = pt_all();                 // always whole
}

void display_midi(const uint8_t *b, uint16_t n)
{
    if (lcd == LCD_SED1200) { mt32_text(b, n); return; }
    if (lcd == LCD_HD44780) { if (kind != PSEL_KIND_FB01) parts_midi(b, n); return; }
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
        case 0:   bank[c] = (uint8_t)d2; if (kind == PSEL_KIND_GS2K) put(o + 1, bank[c]); break;   // the GS2K does not wait for the program
        case 7:   put(o + 2, (uint8_t)d2); break;
        case 10:  put(o + 3, (uint8_t)((st[o + 3] & 0x80) | d2)); break;
        case 11:  if (kind != PSEL_KIND_OPL3) expr[c] = (uint8_t)d2; break;   // the OPL3 has no expression
        case 91:  put(o + 4, (uint8_t)d2); break;
        case 93:  put(o + 5, (uint8_t)d2); break;
        case 121:
            expr[c] = 127;
            if (kind == PSEL_KIND_GS2K) { put(o + 2, 100); put(o + 3, (uint8_t)((st[o + 3] & 0x80) | 64)); }
            break;
        default:
            if (d1 == 120 || d1 >= 123) { memset(held[c], 0, sizeof held[c]); put(o + 7, 0); }
        }
        break;
    case 0xC0:
        put(o, (uint8_t)d1); if (kind != PSEL_KIND_GS2K) put(o + 1, bank[c]);
        break;
    }
}

// ---- to the host ---------------------------------------------------------------
void display_cmd(uint8_t n, uint32_t now_ms)
{
    if (n > 2) return;
    if (n == 2 || !streaming) { dirty = (1u << DISPLAY_BLOCKS) - 1; pt_dirty = pt_all(); }
    streaming = n != 0;
    lease_ms = now_ms;
}

// the GS2K's voices, looked up when bank or program changed
static void voices_update(void)
{
    for (int c = 0; c < 16; c++) {
        uint16_t key = (uint16_t)(st[8 * c + 1] << 8 | st[8 * c]);
        if (key == voice_of[c]) continue;
        char name[10];
        int b = synth_ctl_voice(key >> 8, key & 0xFF, name);
        if (b < 0) { memset(name, 0, sizeof name); b = 0; }  // and again with the next tick
        else voice_of[c] = key;
        ptput(11 * c, (uint8_t)b);
        for (int i = 0; i < 10; i++) ptput(11 * c + 1 + i, (uint8_t)name[i]);
    }
}

// The next run of changed blocks, up to 5 of them: 48 bytes, so two messages fit
// the reply ring (usb_core1.c). 0 = no room.
static int send_run(uint8_t cmd, const uint8_t *from, uint32_t *d)
{
    uint8_t m[7 + 5 * 8 + 1];
    int b = 0, k = 0, n = 0;
    while (!(*d >> b & 1)) b++;
    m[k++] = 0xF0; m[k++] = 0x7D; m[k++] = 'R'; m[k++] = 'L'; m[k++] = cmd;
    m[k++] = (uint8_t)kind; m[k++] = (uint8_t)b;
    for (; n < 5 && (*d >> (b + n) & 1); n++) {
        const uint8_t *s = from + 7 * (b + n);
        uint8_t top = 0;
        for (int i = 0; i < 7; i++) top |= (uint8_t)((s[i] >> 7) << i);
        m[k++] = top;
        for (int i = 0; i < 7; i++) m[k++] = s[i] & 0x7F;
    }
    m[k++] = 0xF7;
    if (!hal_midi_reply_try(m, (unsigned)k)) return 0;
    *d &= ~(((1u << n) - 1) << b);
    return 1;
}

void display_tick(uint32_t now_ms)
{
    if (!streaming) return;
    if (now_ms - lease_ms >= DISPLAY_LEASE_MS) { streaming = 0; return; }
    if (lcd == LCD_NONE || now_ms - tick_ms < DISPLAY_TICK_MS) return;
    tick_ms = now_ms;
    if (kind == PSEL_KIND_GS2K) voices_update();
    // the parts first, one message a tick: the panel of an SC-55 always has more to say
    if (pt_dirty && !send_run(0x0F, pt, &pt_dirty)) return;
    while (dirty) if (!send_run(0x0D, st, &dirty)) return;  // no room: the rest with the next tick
    struck = 0;
}
