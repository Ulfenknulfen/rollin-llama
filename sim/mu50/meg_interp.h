// meg_interp.h: runs hdl/mu50 meg_ucode (mkmeg.py) the way swp00_meg.sv does;
// the reference the HDL is checked against, itself checked bit-exact against
// swp00_model (tb_megc).
#pragma once
#include <cstdint>
#include <cstring>
#include <vector>
#include "meg_ucode.h"
struct meg_interp {
    int32_t R[512] = {};
    uint16_t cst[0xc0] = {}, off[0x40] = {};
    uint8_t control = 0;
    uint32_t bufoff = 0;
    std::vector<int32_t> mem[3] = { std::vector<int32_t>(0x20000), std::vector<int32_t>(0x8000), std::vector<int32_t>(0x20000) };
    uint64_t reads = 0, writes = 0, instrs = 0;
    static int32_t rext(uint16_t c) { int32_t v = c & 0x3ff; if (v > 0x200) v |= ~0x3ff; return v; }
    int32_t gstep(int k) const { uint32_t e = (cst[k] >> 7) & 7; return (cst[k] & 0x7f) << (e == 7 ? 15 : e); }
    static uint32_t lwrap(int32_t ph, int32_t d) { int32_t p = (int32_t)((uint32_t)ph - ((uint32_t)d << 13)) & 0x7fffff; if (p & 0x400000) p ^= 0x7fffff; return p; }
    static int32_t lsat(int32_t p) { return p < -0x400000 ? -0x400000 : p >= 0x400000 ? 0x3fffff : p; }
    static int32_t sat18(int32_t v) { return v <= -0x20000 ? -0x20000 : v > 0x1ffff ? 0x1ffff : v; }
    void write(uint16_t a, uint8_t d) {
        a &= 0x7ff;
        if (a == 0x04) control = d;
        else if (a >= 0x180 && a <= 0x1ff) { int i = (a - 0x180) >> 1; off[i] = (a & 1) ? (off[i] & 0xff00) | d : (off[i] & 0x00ff) | (d << 8); }
        else if (a >= 0x200 && a <= 0x37f) { int i = (a - 0x200) >> 1; cst[i] = (a & 1) ? (cst[i] & 0xff00) | d : (cst[i] & 0x00ff) | (d << 8); }
    }
    void run(const int32_t bus[7], int32_t &l, int32_t &r) {
        static const uint32_t mask[3] = { 0x1ffff, 0x7fff, 0x1ffff };
        for (int i = 0; i < 7; i++) R[1 + i] = bus[i];
        int64_t acc = 0; unsigned pc = 0;
        for (;;) {
            uint64_t w = meg_ucode[pc++]; instrs++;
            int op = w & 63, d = (w >> 6) & 511, a = (w >> 15) & 511, b = (w >> 24) & 511, k = (w >> 33) & 255; int32_t x = (int16_t)((w >> 41) & 0xffff);
            int32_t A = R[a], B = R[b], v = 0; bool wr = true;
            switch (op) {
            case 0: wr = false; break;
            case 1: v = (int32_t)(((int64_t)A * rext(cst[k])) >> x); break;
            case 2: v = (int32_t)(((int64_t)A * (int64_t)B) >> x); break;
            case 3: v = (int32_t)((uint32_t)A + (uint32_t)B); break;
            case 4: v = (int32_t)((uint32_t)A - (uint32_t)B); break;
            case 5: v = cst[k]; break;
            case 6: v = (int32_t)((uint32_t)x << k); break;
            case 7: v = (int32_t)((uint32_t)A & ((1u << k) - 1)); break;
            case 8: v = (int32_t)((uint32_t)A << k); break;
            case 9: v = A >> k; break;
            case 10: v = (int32_t)((uint32_t)A >> k); break;
            case 11: v = lsat(A); break;
            case 12: v = sat18(A); break;
            case 13: v = gstep(k); break;
            case 14: v = lwrap(A, B); break;
            case 15: v = lwrap(A, x); break;
            case 16: { int32_t bamp = ((A & 0x1ff) | 0x200) << ((A >> 9) & 15); bamp >>= 8; if (bamp <= -0x200) bamp = -0x1ff; else if (bamp >= 0x200) bamp = 0x200; v = bamp; break; }
            case 17: v = (int32_t)((uint32_t)A * (uint32_t)B); break;
            case 18: acc = 0; wr = false; break;
            case 19: acc += (int64_t)A * (int64_t)B; wr = false; break;
            case 20: v = (int32_t)(acc >> k); break;
            case 21: v = mem[x][(bufoff + off[k] + (uint32_t)A + (uint32_t)b) & mask[x]]; reads++; break;
            case 22: mem[x][(bufoff + off[k]) & mask[x]] = A; writes++; wr = false; break;
            case 23: wr = false; if ((control >> 6) == k) pc = x & 0xffff; break;
            case 24: wr = false; pc = x & 0xffff; break;
            case 25: goto end;
            case 26: v = rext(cst[k]); break;
            case 27: v = (int32_t)((uint32_t)A + (uint32_t)x); break;
            case 28: v = A; break;
            }
            if (wr && d) R[d] = v;
        }
    end:
        auto cl = [](int32_t s) { s >>= 6; return s < -0x20000 ? -0x20000 : s > 0x1ffff ? 0x1ffff : s; };
        l = cl(R[8]); r = cl(R[9]);
        bufoff--;
    }
};
