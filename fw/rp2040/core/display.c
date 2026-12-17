// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// display.c: the front-panel display copy (display.h).
// =============================================================================
#include <string.h>
#include "display.h"
#include "persona_select.h"
#include "rl_hal.h"

enum { LCD_NONE, LCD_HD44780, LCD_SED1200 };

static uint8_t  st[DISPLAY_BYTES];
static uint32_t dirty;                   // one bit per block of 7
static int      kind = -1, lcd;
static uint8_t  addr, cg_addr;           // display RAM / character generator address
static uint8_t  to_cg, two_lines, back;  // HD44780: data goes to CG RAM; both: two lines, step back
static uint8_t  fifo[20], fifo_n;        // the MT-32 gate array's data queue
static uint8_t  streaming;
static uint32_t lease_ms, tick_ms;

const uint8_t *display_state(void) { return st; }

static void put(int i, uint8_t v)
{
    if (st[i] == v) return;              // the SC-55 redraws everything all the time
    st[i] = v;
    dirty |= 1u << (i / 7);
}

void display_reset(int k)
{
    kind = k;
    lcd = (k == PSEL_KIND_SC55MK1 || k == PSEL_KIND_MK2) ? LCD_HD44780
        : (k == PSEL_KIND_MT32 || k == PSEL_KIND_CM32L)  ? LCD_SED1200 : LCD_NONE;
    memset(st, 0, sizeof st);
    memset(st, ' ', DISPLAY_CG);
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
    if (lcd == LCD_NONE) return;
    int n = p[3] > 32 ? 32 : p[3];
    for (int i = 0; i < n; i++) {
        int rs = p[6 + 2 * i] & 1;
        uint8_t d = p[7 + 2 * i];
        if (lcd == LCD_HD44780) hd_write(rs, d); else sed_write(rs, d);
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
}
