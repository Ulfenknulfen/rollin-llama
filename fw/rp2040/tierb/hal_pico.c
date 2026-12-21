// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// hal_pico.c: the hardware HAL (clocks, MIDI inputs, the uart1 link, PIO
// bulk link and config port, flash reads, mute, status LED).
#include "pico/stdlib.h"
#include "pico/bootrom.h"
#include "hardware/uart.h"
#include "hardware/pio.h"
#include "hardware/pwm.h"
#include "hardware/dma.h"
#include "hardware/clocks.h"
#include "hardware/vreg.h"
#include "hardware/flash.h"
#include "pico/flash.h"
#include "pico/multicore.h"
#include "hardware/regs/dreq.h"
#include "hardware/structs/ssi.h"
#include "hardware/structs/timer.h"
#include "hardware/sync.h"
#include "pico/assert.h"
#include <string.h>
#include "../core/rl_hal.h"
#include "bulk_link.pio.h"
#include "cfg_ser.pio.h"
#include "uart_rx.pio.h"
#include "usb_core1.h"

// 160 MHz system clock at 1.15 V core. The RP2040 datasheet guarantees
// 133 MHz at the 1.10 V default across PVT and, since SDK 2.1.1, certifies
// 200 MHz at 1.15 V — 160 sits inside that envelope, and the regulator step
// is what makes it in-spec rather than an overclock. 160 divides every
// consumer: bulk-link PIO 160/80 = 2 (an INTEGER divider; a fractional one
// dithers between two divisors and jitters the link clock); WT MIDI PIO RX
// 160e6/(31250*8) = 640 exact; the 4.096 M service UART lands +0.16 % off
// (PL011 1/64 fraction, well inside 8N1 tolerance); config serialiser CCLK
// 80 MHz (DS189 slave max 100, see cfg_ser.pio); QSPI flash clk_sys/2 =
// 80 MHz (W25Q128JV rated 133). USB and the ADC have their own 48 MHz PLL.
void hal_sys_init(void)
{
    vreg_set_voltage(VREG_VOLTAGE_1_15);
    busy_wait_us(10000);                       // let the regulator settle
    set_sys_clock_khz(160000, true);
    // clk_peri defaults to the 48 MHz USB PLL, which caps the hardware UART
    // at 3 Mbaud (divisor >= 1.0): the 4.096 M service link needs clk_peri
    // on clk_sys. Must precede every uart_init (they read clk_peri then).
    clock_configure(clk_peri, 0, CLOCKS_CLK_PERI_CTRL_AUXSRC_VALUE_CLK_SYS,
                    160 * MHZ, 160 * MHZ);
}

// pins per fw/rp2040/PINOUT.md
#define PIN_BL_D0   8      // BL_D0..BL_D3 = GP8..GP11
#define PIN_BL_CLK  12
#define PIN_BL_CS   13

static PIO  bl_pio = pio0;
static uint bl_sm;
static uint bl_off;              // program offset — the PC to restore on a retune

// DMA for bulk payload. Same reasoning as the config port: the CPU pushing one
// halfword per FIFO word measured ~48 cycles/halfword, which capped the push
// near 5 MB/s regardless of the wire gap — gap 2 (8 MB/s) produced no gain at
// all. With DMA the CPU is free to read the NEXT chunk from flash while this
// one goes out, so the two phases overlap instead of adding.
//
// The PIO normally autopulls at 16 (one halfword per FIFO word) because short
// writes exist — the 2-byte piece-select. DMA needs 32-bit words with a byte
// swap, so hal_bulk_block retunes the pull threshold to 32 for the duration
// and puts it back after. Safe because the SM is idle between frames: every
// caller syncs before CS moves.
static int bl_dma = -1;
static int bl_block_mode;        // a DMA block is in flight / threshold is 32

static void bl_pull_thresh(uint bits)      // 32 is encoded as 0 in the field
{
    // Retuning PULL_THRESH on a RUNNING state machine is silent corruption.
    // The output shift counter is not reset by the write, so after a 16-bit
    // halfword completes the counter reads 16 with an exhausted OSR; raise the
    // threshold to 32 and the sm concludes 16 valid bits remain and clocks
    // them onto the wire before it autopulls. That put one bogus halfword in
    // front of every DMA block — every 1024-byte chunk landed 2 bytes late,
    // all three personas went mute, and drop_cnt stayed 0 because nothing
    // overran.
    //
    // Waiting for the shifter to drain does NOT fix this — the counter is at
    // 16 either way; that was the first attempt and it changed the FPGA's
    // halfword count by exactly nothing. The counter has to be reset, which
    // means stopping the sm: retune, restart (clears the shift counters), put
    // the PC back at the top of the program, re-enable. Every caller syncs
    // first, so the wire is idle and CS is parked when this runs.
    pio_sm_set_enabled(bl_pio, bl_sm, false);
    hw_write_masked(&bl_pio->sm[bl_sm].shiftctrl,
                    ((bits == 32u) ? 0u : bits) << PIO_SM0_SHIFTCTRL_PULL_THRESH_LSB,
                    PIO_SM0_SHIFTCTRL_PULL_THRESH_BITS);
    pio_sm_restart(bl_pio, bl_sm);
    pio_sm_exec(bl_pio, bl_sm, pio_encode_jmp(bl_off));
    pio_sm_set_enabled(bl_pio, bl_sm, true);
}

void hal_bulk_sync(void)
{
    if (bl_dma >= 0)
        dma_channel_wait_for_finish_blocking(bl_dma);
    while (!pio_sm_is_tx_fifo_empty(bl_pio, bl_sm))
        tight_loop_contents();
    // An empty TX FIFO only means the last word reached the OSR — it is still
    // being shifted onto the wire, four bits at a time. Callers retune the
    // pull threshold right after this returns, and doing that mid-shift is
    // silent corruption: the shift counter sits below the NEW threshold, so
    // the SM keeps clocking out an exhausted OSR instead of autopulling, and
    // one bogus halfword goes out ahead of the DMA's first word. That
    // displaced every 1024-byte chunk by 2 bytes and made all three personas
    // mute with drop_cnt still reading zero (the FPGA's payload
    // halfword counter ran exactly one chunk-count high, which is what
    // finally identified it).
    //
    // TXSTALL is the only exact "the SM has run dry" signal the PIO offers:
    // it latches when the SM blocks on an OUT with both OSR and FIFO empty.
    // Clear it, then wait for it to come back.
    const uint32_t stall = 1u << (PIO_FDEBUG_TXSTALL_LSB + bl_sm);
    bl_pio->fdebug = stall;
    while (!(bl_pio->fdebug & stall))
        tight_loop_contents();
}

int hal_bulk_block(const uint8_t *data, uint32_t n)
{
    if (bl_dma < 0 || (n & 3u) || (((uintptr_t)data) & 3u))
        return -1;                          // caller falls back to pairs
    hal_bulk_sync();       // shifter genuinely dry — see the TXSTALL note
    bl_pull_thresh(32);
    bl_block_mode = 1;
    dma_channel_set_read_addr(bl_dma, data, false);
    dma_channel_set_trans_count(bl_dma, n / 4, true);
    return 0;
}

void hal_bulk_init(void)
{
    gpio_init(PIN_BL_CS);
    gpio_put(PIN_BL_CS, 1);            // idle: CS released
    gpio_set_dir(PIN_BL_CS, GPIO_OUT);

    uint off = pio_add_program(bl_pio, &bulk_link_program);
    bl_off = off;
    bl_sm = pio_claim_unused_sm(bl_pio, true);
    pio_sm_config c = bulk_link_program_get_default_config(off);
    sm_config_set_out_pins(&c, PIN_BL_D0, 4);
    sm_config_set_sideset_pins(&c, PIN_BL_CLK);
    // shift LEFT (MSB first), autopull at 16 bits: halfword in the top half
    sm_config_set_out_shift(&c, false, true, 16);
    // 80 MHz PIO clock: nibble = 2 cycles = 25 ns, a 40 MHz bl_clk. The gap
    // (bulk_link.pio BL_GAP_DELAY) comes from a sweep on hardware against
    // the receiver's drain, with the push hash as the judge.
    // The divider must be INTEGER or the PIO dithers the bulk clock — a
    // future sys-clock change must keep clk_sys a multiple of 80 MHz.
    uint32_t sys = clock_get_hz(clk_sys);
    hard_assert(sys % 80000000u == 0);
    sm_config_set_clkdiv_int_frac(&c, sys / 80000000u, 0);
    for (uint p = PIN_BL_D0; p < PIN_BL_D0 + 4; p++)
        pio_gpio_init(bl_pio, p);
    pio_gpio_init(bl_pio, PIN_BL_CLK);
    pio_sm_set_consecutive_pindirs(bl_pio, bl_sm, PIN_BL_D0, 4, true);
    pio_sm_set_consecutive_pindirs(bl_pio, bl_sm, PIN_BL_CLK, 1, true);
    pio_sm_init(bl_pio, bl_sm, off, &c);
    pio_sm_set_enabled(bl_pio, bl_sm, true);

    bl_dma = dma_claim_unused_channel(true);
    dma_channel_config dc = dma_channel_get_default_config(bl_dma);
    channel_config_set_transfer_data_size(&dc, DMA_SIZE_32);
    channel_config_set_read_increment(&dc, true);
    channel_config_set_write_increment(&dc, false);
    channel_config_set_dreq(&dc, pio_get_dreq(bl_pio, bl_sm, true));
    channel_config_set_bswap(&dc, true);       // LE word -> wire byte order
    dma_channel_configure(bl_dma, &dc, &bl_pio->txf[bl_sm], NULL, 0, false);
}

void hal_bulk_cs(int assert_low)
{
    if (assert_low) {
        gpio_put(PIN_BL_CS, 0);
        busy_wait_us(1);               // CS setup before first clock
    } else {
        // drain: DMA done, FIFO empty and OSR consumed before releasing the frame
        hal_bulk_sync();
        busy_wait_us(2);               // last halfword + gap flush
        bl_pull_thresh(16);            // back to one halfword per FIFO word
        bl_block_mode = 0;
        gpio_put(PIN_BL_CS, 1);
        busy_wait_us(1);
    }
}

void hal_bulk_pair(uint8_t a, uint8_t b)
{
    // A pair after a block: the DMA may still be running and the threshold is
    // 32, which would mis-frame this halfword. Settle first. Costs nothing in
    // the normal path (whole 4-byte chunks never mix the two).
    if (bl_block_mode) {
        hal_bulk_sync();
        bl_pull_thresh(16);
        bl_block_mode = 0;
    }
    // pacing contract enforced by the PIO program's delay slots
    pio_sm_put_blocking(bl_pio, bl_sm, ((uint32_t)a << 24) | ((uint32_t)b << 16));
}

void hal_uart_send(uint8_t b) { uart_putc_raw(uart1, b); }
uint64_t hal_time_us(void) { return time_us_64(); }
void hal_reboot_bootsel(void) { reset_usb_boot(0, 0); }
void hal_sleep_us(uint32_t us) { sleep_us(us); }
void hal_sleep_ns(uint32_t ns) { busy_wait_us((ns + 999) / 1000); }

// ---- FPGA slave-serial config port (pins per PINOUT.md) ---------------------
#define PIN_CFG_INIT_B  0
#define PIN_CFG_PROG_B  1
#define PIN_CFG_CCLK    2
#define PIN_CFG_DIN     3
#define PIN_CFG_DONE    6
// PIO clock divider for the config serialiser. Bit rate = clk_sys / div / 2:
// 80 Mbit/s (CCLK 80 MHz) at div 1 and 160 MHz, under the DS189 slave
// ceiling of 100 MHz with 6.25 ns per PIO cycle (see cfg_ser.pio). 2 halves
// it if a board ever fails to configure.
#define CFG_CLKDIV_DEFAULT 1
#define PIN_XSMT        7
#define PIN_AMP_EN      15

// Config serialiser: its own state machine on pio0, alongside the bulk link.
// They never run at the same time (configure, THEN push data), but giving each
// a permanent SM costs nothing — 6 of 8 were idle — and avoids any teardown
// dance. pio1 is left alone: the WT MIDI UART there must keep receiving.
static PIO  cfg_pio = pio0;
static uint cfg_sm;
static uint cfg_clkdiv = CFG_CLKDIV_DEFAULT;

// DMA feeds the config FIFO so the CPU can read the next flash chunk while
// bits go out. A CPU pushing one byte per FIFO word is the limit at ~39
// cycles/byte, and doubling the PIO clock then buys almost nothing.
//
// The PIO takes 32-bit words (autopull 32, shift left) and the DMA byte-swaps,
// so a little-endian word of b0,b1,b2,b3 goes out MSB-first as b0 then b1...
// That means whole words only, hence the staging buffers: callers hand over
// arbitrary run lengths from a ring, which is neither 4-aligned nor a multiple
// of 4. Copying into an aligned buffer costs ~1 cycle/byte — nothing next to
// the 39 it replaces — and it also frees the caller to reuse its buffer at
// once. Any 1-3 byte remainder carries into the next buffer; a bitstream's
// total length is always a multiple of 4, so the carry is always empty at the
// end.
#define CFG_STAGE 1024
static uint8_t  cfg_stage[2][CFG_STAGE] __attribute__((aligned(4)));
static int      cfg_cur;
static uint32_t cfg_fill;
static int      cfg_dma = -1;

static void cfg_kick(void)
{
    uint32_t words = cfg_fill / 4;
    if (words) {
        dma_channel_wait_for_finish_blocking(cfg_dma);   // previous buffer done
        dma_channel_set_read_addr(cfg_dma, cfg_stage[cfg_cur], false);
        dma_channel_set_trans_count(cfg_dma, words, true);
    }
    uint32_t rem = cfg_fill - words * 4;
    int nxt = words ? (cfg_cur ^ 1) : cfg_cur;
    for (uint32_t i = 0; i < rem; i++)
        cfg_stage[nxt][i] = cfg_stage[cfg_cur][words * 4 + i];
    cfg_cur  = nxt;
    cfg_fill = rem;
}

// Wait until every queued bit has actually left the pin. INIT_B and DONE only
// mean anything once the wire has caught up with the DMA and the FIFO.
void hal_cfg_sync(void)
{
    cfg_kick();                   // push out whatever whole words are staged
    if (cfg_dma >= 0)
        dma_channel_wait_for_finish_blocking(cfg_dma);
    while (!pio_sm_is_tx_fifo_empty(cfg_pio, cfg_sm))
        tight_loop_contents();
    busy_wait_us(4);              // last word still shifting out of the OSR
}

void hal_cfg_init(void)
{
    gpio_init(PIN_CFG_INIT_B);                 // sense (external pull-up)
    gpio_init(PIN_CFG_DONE);                   // sense
    gpio_init(PIN_CFG_PROG_B);
    gpio_put(PIN_CFG_PROG_B, 1);
    gpio_set_dir(PIN_CFG_PROG_B, GPIO_OUT);
    // CCLK + DIN belong to the PIO from here on
    uint off = pio_add_program(cfg_pio, &cfg_ser_program);
    cfg_sm = pio_claim_unused_sm(cfg_pio, true);
    pio_sm_config c = cfg_ser_program_get_default_config(off);
    sm_config_set_out_pins(&c, PIN_CFG_DIN, 1);
    sm_config_set_sideset_pins(&c, PIN_CFG_CCLK);
    sm_config_set_out_shift(&c, false, true, 32);  // shift LEFT (MSB first), autopull at 32
    sm_config_set_clkdiv_int_frac(&c, cfg_clkdiv, 0);
    pio_gpio_init(cfg_pio, PIN_CFG_DIN);
    pio_gpio_init(cfg_pio, PIN_CFG_CCLK);
    pio_sm_set_consecutive_pindirs(cfg_pio, cfg_sm, PIN_CFG_DIN, 1, true);
    pio_sm_set_consecutive_pindirs(cfg_pio, cfg_sm, PIN_CFG_CCLK, 1, true);
    pio_sm_init(cfg_pio, cfg_sm, off, &c);
    pio_sm_set_enabled(cfg_pio, cfg_sm, true);

    cfg_dma = dma_claim_unused_channel(true);
    dma_channel_config dc = dma_channel_get_default_config(cfg_dma);
    channel_config_set_transfer_data_size(&dc, DMA_SIZE_32);
    channel_config_set_read_increment(&dc, true);
    channel_config_set_write_increment(&dc, false);
    channel_config_set_dreq(&dc, pio_get_dreq(cfg_pio, cfg_sm, true));
    channel_config_set_bswap(&dc, true);           // LE word -> MSB-first bytes
    dma_channel_configure(cfg_dma, &dc, &cfg_pio->txf[cfg_sm], NULL, 0, false);
    cfg_cur = 0; cfg_fill = 0;
    gpio_init(PIN_XSMT);
    gpio_put(PIN_XSMT, 0);                     // muted until a persona boots
    gpio_set_dir(PIN_XSMT, GPIO_OUT);
    gpio_init(PIN_AMP_EN);
    gpio_put(PIN_AMP_EN, 0);
    gpio_set_dir(PIN_AMP_EN, GPIO_OUT);
}

void hal_cfg_prog(int assert_low) { gpio_put(PIN_CFG_PROG_B, !assert_low); }
int  hal_cfg_init_b(void)         { return gpio_get(PIN_CFG_INIT_B); }
int  hal_cfg_done(void)           { return gpio_get(PIN_CFG_DONE); }

void RL_RAMFUNC(hal_cfg_send)(const uint8_t *buf, uint32_t n)
{
    while (n) {
        uint32_t space = CFG_STAGE - cfg_fill;
        uint32_t k = n < space ? n : space;
        memcpy(cfg_stage[cfg_cur] + cfg_fill, buf, k);
        cfg_fill += k;
        buf      += k;
        n        -= k;
        if (cfg_fill == CFG_STAGE)
            cfg_kick();           // returns while the DMA is still running
    }
}

// Extra CCLKs with DIN low, for the startup sequence. One zero byte = 8 clocks;
// rounding up is harmless here — the FPGA only needs AT LEAST this many.
void hal_cfg_clocks(uint32_t n)
{
    // whole words only, and rounding up is harmless: the FPGA needs AT LEAST
    // this many startup clocks, and DIN is low throughout
    static const uint8_t zeros[4] = { 0, 0, 0, 0 };
    for (uint32_t sent = 0; sent < (n + 7) / 8; sent += 4)
        hal_cfg_send(zeros, 4);
    hal_cfg_sync();
}

// ---- flash: memory-mapped XIP window ----------------------------------------
// Read through the NON-CACHED, NON-ALLOCATING alias. These reads are bulk
// STREAMS — a whole bitstream or persona image, megabytes of it, touched once
// — so caching them buys nothing and costs a great deal: every line they
// allocate evicts something that IS reused, namely the code doing the reading.
// The RP2040's XIP cache is 16 KB and a miss costs ~80 system clocks.
// Measured over 1 MB of ROM data: this byte loop 11.4 MB/s, a word
// loop 11.6, memcpy through the cached alias 11.3 — the XIP/SSI path is the
// limit, not the loop; a DMA from the uncached alias never completes. Only
// a raw SSI burst read (XIP parked, code in RAM) would go faster.
// ---- flash: the upper 16 MB (W25Q256) -------------
// No XIP and no 3-byte command reaches flash offsets >= 16 MB. The part stays
// in its power-up 3-byte address mode; the dedicated 4-byte-address opcodes
// work in that mode. Read with 0Ch FAST READ (4-byte address + 8 dummy
// clocks): 13h READ DATA is specified to 50 MHz only and the SSI runs the
// flash faster. THE EAR TRAP (datasheet 7.2): every 4-byte-address command
// also loads the Extended Address Register with A31-A24, after which 3-byte
// XIP reads land in the UPPER half and the firmware would execute garbage.
// So, inside one flash_safe_execute (core 1 runs TinyUSB from flash and is
// parked; interrupts masked here):
//   [1] 0Ch read of the chunk (EAR := 1)        — flash_do_cmd re-enters XIP
//   [2] 0Ch read of 1 byte at address 0 (EAR := 0)  on return, but nothing
//   [3] C8h read EAR; if not 0: 06h + C5h 00 and   touches flash between [1]
//       read it again                              and [2]: this function is
// in RAM and every byte it sends or receives is a RAM static (an inline
// initialiser could become a copy out of .rodata = a flash read with EAR set).
// The copy into the caller's buffer runs after [2], with XIP sane again.
#define RL_FLASH_LOWER   (16u << 20)
#define RL_UP_CHUNK      4096u
static uint8_t up_tx[RL_UP_CHUNK + 6], up_rx[RL_UP_CHUNK + 8] __attribute__((aligned(4)));   // tx tail stays 0; rx word-aligned for the DMA
static uint8_t ear0_tx[7] = { 0x0C, 0, 0, 0, 0, 0, 0 }, ear0_rx[7];
static uint8_t earq_tx[2] = { 0xC8, 0 }, earq_rx[2];
static uint8_t wren_tx[1] = { 0x06 }, wren_rx[1];
static uint8_t earw_tx[2] = { 0xC5, 0 }, earw_rx[2];
typedef struct { uint32_t off, n; int rc; int fast; uint32_t *dst; int stalled; uint32_t baud; } up_arg_t;
// [0] read sessions (32 KB quad windows, or 4 KB single-bit pieces),
// [1] EAR fix-ups needed, [2] failures, [3] read mode this
// boot (0 not yet decided, 1 quad, 2 single-bit fallback); [9] the quad
// divider chosen (2 = 80 MHz, 4 = 40 MHz), [12] quad windows that failed
// mid-boot and were re-read single-bit; the self-test
// when quad lost: [4] quad session rc | stalled << 8 | words not received << 16,
// [5] first differing byte offset (0xFFFFFFFF none), [6]/[7] the quad /
// single-bit 32-bit words there, [8] differing byte count, [9] SSI BAUDR,
// [10] SSI RX_SAMPLE_DLY, [11] SSI SR after the read (| 0x100 = RX overrun)
volatile uint32_t g_flash_upper_diag[13];
static uint32_t up_dma_left, up_ssi_sr;
// timing, us: [0] quad transfer loops, [1] whole quad read_op (XIP off -> XIP back),
// [2] whole upper_session incl. the safe-zone entry, [3] sessions timed
volatile uint32_t g_flash_upper_time[4];

// EAR back to 0 (and XIP back on) after a 4-byte-address command, verified.
// Every byte sent or received is a RAM static; flash_do_cmd is in RAM.
static void RL_RAMFUNC(upper_ear_reset)(up_arg_t *a)
{
    flash_do_cmd(ear0_tx, ear0_rx, 7);                // 0Ch read of address 0: EAR := 0
    flash_do_cmd(earq_tx, earq_rx, 2);                // C8h: read it back
    if (earq_rx[1] != 0) {
        g_flash_upper_diag[1]++;
        flash_do_cmd(wren_tx, wren_rx, 1);
        flash_do_cmd(earw_tx, earw_rx, 2);            // C5h 00
        flash_do_cmd(earq_tx, earq_rx, 2);
    }
    a->rc = earq_rx[1] == 0 ? 0 : -1;
}

// Single-bit: 0Ch through flash_do_cmd's byte loop (~2.2 MB/s measured, the
// fallback when the quad self-test fails). Data lands at up_rx + 6.
static void RL_RAMFUNC(upper_read_slow)(up_arg_t *a)
{
    up_tx[0] = 0x0C;
    up_tx[1] = (uint8_t)(a->off >> 24); up_tx[2] = (uint8_t)(a->off >> 16);
    up_tx[3] = (uint8_t)(a->off >> 8);  up_tx[4] = (uint8_t)a->off;
    up_tx[5] = 0;                                     // 8 dummy clocks
    flash_do_cmd(up_tx, up_rx, a->n + 6);             // EAR := 1 here
    upper_ear_reset(a);                               // nothing touches flash in between
}

// Quad: 6Ch FAST READ QUAD OUTPUT with 4-byte address — instruction and
// address single-bit, 8 dummy clocks, data on all four lines — with the SSI
// in EEPROM-read mode (it holds CS for the whole transfer, like XIP). The
// CPU drains the RX FIFO itself: a DMA paced by DREQ_XIP_SSIRX runs unpaced
// on hardware (1,024 transfers done, the FIFO left full, every word after
// the first read as 0), and nothing in the SDK drives that DREQ. The SSI
// does not stall SCLK on a full RX FIFO, so the read runs at an EXPLICIT
// divider (a->baud): the bootrom's exit_xip leaves the SSI on its own slow
// one (doubling it gives ~13 MHz, 4.9 ms per 32 KB). The self-test picks BAUDR 2
// (80 MHz at clk_sys 160 = boot2's own; 16 sys clocks per 32-bit frame for
// the drain loop) if it reads clean, else BAUDR 4 (40 MHz, 20 MB/s), else
// single-bit. The loop drains the FIFO by its fill level. RX_SAMPLE_DLY 1
// as boot2 sets it.
// The overrun flag is checked: a lost word fails the read and the self-test
// falls back to single-bit. The SSI
// assembles a frame MSB-first (the first flash byte in bits 31:24): REV puts
// the bytes back in flash order. Data lands at a->dst (word-aligned).
static void RL_RAMFUNC(upper_read_fast)(up_arg_t *a)
{
    rom_connect_internal_flash_fn connect = (rom_connect_internal_flash_fn)rom_func_lookup_inline(ROM_FUNC_CONNECT_INTERNAL_FLASH);
    rom_flash_exit_xip_fn exit_xip = (rom_flash_exit_xip_fn)rom_func_lookup_inline(ROM_FUNC_FLASH_EXIT_XIP);
    uint32_t words = (a->n + 3) / 4;
    connect(); exit_xip();                            // XIP off, SSI in serial command state
    uint32_t baud = ssi_hw->baudr, sdly = ssi_hw->rx_sample_dly;
    ssi_hw->ssienr = 0;
    ssi_hw->baudr = a->baud;
    ssi_hw->rx_sample_dly = 1u;
    ssi_hw->ctrlr0 = (SSI_CTRLR0_SPI_FRF_VALUE_QUAD << SSI_CTRLR0_SPI_FRF_LSB) |
                     (31u << SSI_CTRLR0_DFS_32_LSB) |
                     (SSI_CTRLR0_TMOD_VALUE_EEPROM_READ << SSI_CTRLR0_TMOD_LSB);
    ssi_hw->ctrlr1 = words - 1;
    ssi_hw->spi_ctrlr0 = (8u << SSI_SPI_CTRLR0_ADDR_L_LSB) |          // 32-bit address
                         (8u << SSI_SPI_CTRLR0_WAIT_CYCLES_LSB) |     // 8 dummy clocks
                         (SSI_SPI_CTRLR0_INST_L_VALUE_8B << SSI_SPI_CTRLR0_INST_L_LSB) |
                         (SSI_SPI_CTRLR0_TRANS_TYPE_VALUE_1C1A << SSI_SPI_CTRLR0_TRANS_TYPE_LSB);
    ssi_hw->dmacr = 0;
    ssi_hw->ssienr = 1;
    (void)ssi_hw->rxoicr;                             // clear any stale RX overrun
    uint32_t *dst = a->dst, left = words, spin = 0;
    uint32_t t_x0 = timer_hw->timerawl;
    ssi_hw->dr0 = 0x6Cu;
    ssi_hw->dr0 = a->off;                             // EAR := 1 here
    while (left && spin < 4000000u) {                 // bounded: never hang with interrupts masked
        uint32_t lvl = ssi_hw->rxflr;
        if (lvl) {
            if (lvl > left) lvl = left;
            left -= lvl; spin = 0;
            while (lvl--) *dst++ = __builtin_bswap32(ssi_hw->dr0);
        } else {
            spin++;
        }
    }
    while ((ssi_hw->sr & SSI_SR_BUSY_BITS) && ++spin < 4000000u) ;
    g_flash_upper_time[0] += timer_hw->timerawl - t_x0;
    up_dma_left = left;                               // words never received
    up_ssi_sr = ssi_hw->sr | ((ssi_hw->risr & SSI_RISR_RXOIR_BITS) ? 0x100u : 0u);
    if (left || (ssi_hw->risr & SSI_RISR_RXOIR_BITS)) a->stalled = 1;
    ssi_hw->ssienr = 0;                               // back to plain serial 8-bit for flash_do_cmd
    ssi_hw->baudr = baud;
    ssi_hw->rx_sample_dly = sdly;
    ssi_hw->ctrlr0 = (7u << SSI_CTRLR0_DFS_32_LSB);
    ssi_hw->spi_ctrlr0 = 0;
    ssi_hw->ssienr = 1;
    (void)ssi_hw->rxoicr;
    upper_ear_reset(a);
    if (a->stalled) a->rc = -1;
}

static void RL_RAMFUNC(upper_read_op)(void *p)
{
    up_arg_t *a = (up_arg_t *)p;
    uint32_t t0 = timer_hw->timerawl;
    if (a->fast) upper_read_fast(a); else upper_read_slow(a);
    if (a->fast) g_flash_upper_time[1] += timer_hw->timerawl - t0;
}

// One chunk inside a safe zone: flash_safe_execute when core 1 runs TinyUSB
// from flash (it is parked), plain masked interrupts before usb_core1_start —
// the power-up cold fill — when core 1 is still in the bootrom's launch wait
// and flash_safe_execute would refuse every chunk with
// PICO_ERROR_NOT_PERMITTED.
static int upper_session_(up_arg_t *a);
static int upper_session(up_arg_t *a)
{
    uint32_t t0 = timer_hw->timerawl;
    int rc = upper_session_(a);
    if (a->fast) { g_flash_upper_time[2] += timer_hw->timerawl - t0; g_flash_upper_time[3]++; }
    return rc;
}
static int upper_session_(up_arg_t *a)
{
    if (multicore_lockout_victim_is_initialized(1))
        return flash_safe_execute(upper_read_op, a, 2000) == PICO_OK && a->rc == 0 ? 0 : -1;
    uint32_t irq = save_and_disable_interrupts();
    upper_read_op(a);
    restore_interrupts(irq);
    return a->rc == 0 ? 0 : -1;
}

// Read-ahead: the persona push asks for 4 KB at a time, but every session
// pays a fixed price (XIP off, the EAR reset and verify, XIP back through
// boot2). At 4 KB per session the quad read manages ~4.4 MB/s effective on
// hardware, below the link's rate. One quad session fills a 32 KB window
// instead and the next seven requests come from RAM. Nothing on the card
// ever writes the upper half (only the flasher, in BOOTSEL), so the window
// cannot go stale within a boot.
#define RL_UP_WIN 32768u
static uint8_t up_cache[RL_UP_WIN] __attribute__((aligned(4)));
static uint32_t up_c_off = 0xFFFFFFFFu, up_c_len;

static int upper_fill_slow(uint32_t off, uint32_t len)
{
    for (uint32_t o = 0; o < len; o += RL_UP_CHUNK) {
        uint32_t k = len - o < RL_UP_CHUNK ? len - o : RL_UP_CHUNK;
        up_arg_t a = { off + o, k, -1, 0, 0, 0, 0 };
        if (upper_session(&a) != 0) return -1;
        memcpy(up_cache + o, up_rx + 6, k);
        g_flash_upper_diag[0]++;
    }
    return 0;
}

static void upper_selftest_record(up_arg_t *t, int frc)
{
    g_flash_upper_diag[4] = (uint32_t)(frc & 0xFF) | ((uint32_t)t->stalled << 8) | (up_dma_left << 16);
    uint32_t first = 0xFFFFFFFFu, cnt = 0;
    for (uint32_t i = 0; i < RL_UP_CHUNK; i++)
        if (up_cache[i] != up_rx[6 + i]) { if (first == 0xFFFFFFFFu) first = i; cnt++; }
    g_flash_upper_diag[5] = first;
    uint32_t at = first == 0xFFFFFFFFu ? 0 : first & ~3u, qw, sw;
    memcpy(&qw, up_cache + at, 4); memcpy(&sw, up_rx + 6 + at, 4);
    g_flash_upper_diag[6] = qw; g_flash_upper_diag[7] = sw;
    g_flash_upper_diag[8] = cnt;
    g_flash_upper_diag[10] = ssi_hw->rx_sample_dly;
    g_flash_upper_diag[11] = up_ssi_sr;
}

static int upper_fill(uint32_t off, uint32_t len)
{
    up_c_off = 0xFFFFFFFFu; up_c_len = 0;
    if (g_flash_upper_diag[3] == 0) {
        // Self-test, once per boot: the proven single-bit read of 4 KB, then
        // the quad read of the same 4 KB at 80 MHz, then at 40 MHz; the
        // first quad divider that agrees byte for byte is used from here on,
        // else single-bit for the rest of the boot. [4..8], [10], [11] keep
        // the last failed attempt's detail.
        up_arg_t t = { off, RL_UP_CHUNK, -1, 0, 0, 0, 0 };
        if (upper_session(&t) != 0) return -1;
        static const uint8_t try_baud[2] = { 2, 4 };
        g_flash_upper_diag[3] = 2;
        for (int i = 0; i < 2; i++) {
            up_arg_t q = { off, RL_UP_CHUNK, -1, 1, (uint32_t *)up_cache, 0, try_baud[i] };
            int frc = upper_session(&q);
            if (frc == 0 && memcmp(up_cache, up_rx + 6, RL_UP_CHUNK) == 0) {
                g_flash_upper_diag[3] = 1; g_flash_upper_diag[9] = try_baud[i];
                break;
            }
            upper_selftest_record(&q, frc);
        }
    }
    if (g_flash_upper_diag[3] == 1) {
        up_arg_t a = { off, len, -1, 1, (uint32_t *)up_cache, 0, g_flash_upper_diag[9] };
        if (upper_session(&a) == 0) {
            g_flash_upper_diag[0]++;
        } else {
            // A quad window failed after the self-test passed (overrun, stall,
            // EAR): this window again single-bit, and single-bit for the rest
            // of the boot — a marginal divider costs speed, never data.
            g_flash_upper_diag[12]++;
            g_flash_upper_diag[3] = 2;
            if (upper_fill_slow(off, len) != 0) return -1;
        }
    } else {
        if (upper_fill_slow(off, len) != 0) return -1;
    }
    up_c_off = off; up_c_len = len;
    return 0;
}

static void hal_flash_read_upper(uint32_t off, uint8_t *buf, uint32_t n)
{
    while (n) {
        if (!(off >= up_c_off && off - up_c_off < up_c_len)) {
            uint32_t len = RL_UP_WIN;
            if (off + len > 2u * RL_FLASH_LOWER) len = 2u * RL_FLASH_LOWER - off;
            if (upper_fill(off, len) != 0) {
                uint32_t k = n < RL_UP_CHUNK ? n : RL_UP_CHUNK;
                g_flash_upper_diag[2]++;
                memset(buf, 0xFF, k);                 // the push hash catches it
                off += k; buf += k; n -= k;
                continue;
            }
        }
        uint32_t k = up_c_off + up_c_len - off;
        if (k > n) k = n;
        memcpy(buf, up_cache + (off - up_c_off), k);
        off += k; buf += k; n -= k;
    }
}

void RL_RAMFUNC(hal_flash_read)(uint32_t off, uint8_t *buf, uint32_t n)
{
    if (off + n > RL_FLASH_LOWER) {                   // upper half (or a straddle)
        uint32_t lo = off < RL_FLASH_LOWER ? RL_FLASH_LOWER - off : 0;
        if (lo) hal_flash_read(off, buf, lo);
        hal_flash_read_upper(off + lo, buf + lo, n - lo);
        return;
    }
    const uint8_t *src = (const uint8_t *)(XIP_NOCACHE_NOALLOC_BASE + off);
    for (uint32_t i = 0; i < n; i++) buf[i] = src[i];
}


// RDID through the SSI: flash_do_cmd parks XIP for the exchange. Called once
// at boot, before core 1 exists (it would have to be locked out otherwise).
uint32_t hal_flash_jedec_id(void)
{
    uint8_t tx[4] = { 0x9F, 0, 0, 0 }, rx[4] = { 0, 0, 0, 0 };
    flash_do_cmd(tx, rx, 4);
    return ((uint32_t)rx[1] << 16) | ((uint32_t)rx[2] << 8) | rx[3];
}

// Settings sector writes. XIP is unusable during an erase or a program, and
// core 1 runs TinyUSB from flash, so flash_safe_execute parks core 1 (it
// registered multicore_lockout_victim_init) and masks interrupts on this
// core: ~50 ms for an erase + program of the sector, about 1 ms for one
// page. The link DMA ring keeps filling on its own and is drained
// afterwards. Before usb_core1_start (settings_compact at power-up) core 1
// is still in the bootrom's launch wait and flash_safe_execute refuses with
// PICO_ERROR_NOT_PERMITTED; masked interrupts alone are safe there, as in
// upper_session_.
static void flash_sector_op(void *p)
{
    uint32_t *a = (uint32_t *)p;
    flash_range_erase(a[0], 4096);
    flash_range_program(a[0], (const uint8_t *)a[1], 4096);
}
static void flash_page_op(void *p)
{
    uint32_t *a = (uint32_t *)p;
    flash_range_program(a[0], (const uint8_t *)a[1], FLASH_PAGE_SIZE);
}
static int flash_safe(void (*op)(void *), uint32_t *arg)
{
    if (multicore_lockout_victim_is_initialized(1))
        return flash_safe_execute(op, arg, 2000) == PICO_OK ? 0 : -1;
    uint32_t irq = save_and_disable_interrupts();
    op(arg);
    restore_interrupts(irq);
    return 0;
}
int hal_flash_write_sector(uint32_t off, const uint8_t *buf)
{
    if (off & 0xFFF) return -1;
    uint32_t arg[2] = { off, (uint32_t)buf };
    return flash_safe(flash_sector_op, arg);
}
int hal_flash_program_page(uint32_t off, const uint8_t *buf)
{
    if (off & (FLASH_PAGE_SIZE - 1)) return -1;
    uint32_t arg[2] = { off, (uint32_t)buf };
    return flash_safe(flash_page_op, arg);
}

// ---- audio path -------------------------------------------------------------
void hal_mute(int muted)
{
    // Sequenced, not simultaneous: flipping XSMT and AMP_EN together made
    // the amp power up right as the DAC ramped onto the persona's idle
    // level — an audible click on the mk1, whose output stage idles on its
    // authentic +4096 DC pedestal (the mk2 idles at zero, hence no click
    // there). Unmute: amp up into DAC silence, settle, then the PCM5102A's
    // soft-mute ramp delivers the pedestal gently. Mute: ramp down first,
    // then drop the amp.
    if (muted) {
        gpio_put(PIN_XSMT, 0);
        hal_sleep_us(3000);          // soft-mute ramp completes
        gpio_put(PIN_AMP_EN, 0);
    } else {
        gpio_put(PIN_AMP_EN, 1);
        hal_sleep_us(20000);         // amp settles into silence
        gpio_put(PIN_XSMT, 1);
    }
}

// ---- service link RX: DMA ring on UART1 -------------------------------------
// At 4.096 Mbaud the 32-byte UART FIFO lasts ~80 us and the main loop cannot
// promise that (persona bring-up sleeps for tens of ms), so DMA fills a
// 32 KB ring forever: two channels chained to each other, each moving one
// ring's worth with address wrap, so every hand-over lands exactly at the
// ring start. hal_uart_recv drains it; a lap by the writer loses bytes
// silently, which the link demux (core/link_rx.c) resyncs from.
#define LINK_RING_LOG2 15
static uint8_t link_ring[1u << LINK_RING_LOG2] __attribute__((aligned(1u << LINK_RING_LOG2)));
static int      link_dma_a = -1, link_dma_b = -1;
static uint32_t link_rd;

static void link_dma_setup(int ch, int chain_to)
{
    dma_channel_config c = dma_channel_get_default_config(ch);
    channel_config_set_transfer_data_size(&c, DMA_SIZE_8);
    channel_config_set_read_increment(&c, false);
    channel_config_set_write_increment(&c, true);
    channel_config_set_ring(&c, true, LINK_RING_LOG2);     // wrap the write side
    channel_config_set_dreq(&c, DREQ_UART1_RX);
    channel_config_set_chain_to(&c, chain_to);
    dma_channel_configure(ch, &c, link_ring, &uart1_hw->dr, sizeof link_ring, false);
}

void hal_link_rx_init(void)
{
    uart_set_fifo_enabled(uart1, true);
    link_dma_a = dma_claim_unused_channel(true);
    link_dma_b = dma_claim_unused_channel(true);
    link_dma_setup(link_dma_a, link_dma_b);
    link_dma_setup(link_dma_b, link_dma_a);
    hw_set_bits(&uart1_hw->dmacr, UART_UARTDMACR_RXDMAE_BITS);
    link_rd = 0;
    dma_channel_start(link_dma_a);
}

static inline uint32_t link_wpos(void)
{
    int ch = dma_channel_is_busy(link_dma_a) ? link_dma_a : link_dma_b;
    return (uint32_t)(dma_channel_hw_addr(ch)->write_addr - (uintptr_t)link_ring)
           & (sizeof link_ring - 1);
}

int RL_RAMFUNC(hal_uart_recv)(uint32_t timeout_us)
{
    // Non-blocking poll (the link drain, once per byte): no deadline math.
    if (timeout_us == 0) {
        if (link_wpos() == link_rd) return -1;
        uint8_t b = link_ring[link_rd];
        link_rd = (link_rd + 1) & (sizeof link_ring - 1);
        return b;
    }
    absolute_time_t deadline = make_timeout_time_us(timeout_us);
    for (;;) {
        if (link_wpos() != link_rd) {
            uint8_t b = link_ring[link_rd];
            link_rd = (link_rd + 1) & (sizeof link_ring - 1);
            return b;
        }
        if (absolute_time_diff_us(get_absolute_time(), deadline) <= 0)
            return -1;
        tight_loop_contents();
    }
}

// ---- MIDI inputs: DIN jack (uart0/GP17) + WT header (PIO UART on GP23) ------
#define PIN_MIDI_JACK 17
#define PIN_MIDI_WT   23

static PIO  wt_pio = pio1;
static uint wt_sm;

void hal_midi_src_init(void)
{
    uart_init(uart0, 31250);
    gpio_set_function(PIN_MIDI_JACK, GPIO_FUNC_UART);

    uint off = pio_add_program(wt_pio, &uart_rx_program);
    wt_sm = pio_claim_unused_sm(wt_pio, true);
    pio_sm_config c = uart_rx_program_get_default_config(off);
    sm_config_set_in_pins(&c, PIN_MIDI_WT);
    sm_config_set_jmp_pin(&c, PIN_MIDI_WT);
    sm_config_set_in_shift(&c, true, false, 32);   // shift right, no autopush
    sm_config_set_fifo_join(&c, PIO_FIFO_JOIN_RX);
    sm_config_set_clkdiv_int_frac(&c, clock_get_hz(clk_sys) / (31250u * 8u), 0);
    pio_gpio_init(wt_pio, PIN_MIDI_WT);
    gpio_pull_up(PIN_MIDI_WT);
    pio_sm_set_consecutive_pindirs(wt_pio, wt_sm, PIN_MIDI_WT, 1, false);
    pio_sm_init(wt_pio, wt_sm, off, &c);
    pio_sm_set_enabled(wt_pio, wt_sm, true);
}

int hal_midi_jack_recv(void)
{
    return uart_is_readable(uart0) ? uart_getc(uart0) : -1;
}

int hal_midi_wt_recv(void)
{
    if (pio_sm_is_rx_fifo_empty(wt_pio, wt_sm))
        return -1;
    return (int)(pio_sm_get(wt_pio, wt_sm) >> 24);
}

// ---- status surface ---------------------------------------------------------
#define PIN_LED_B 27
#define PIN_LED_R 28
#define PIN_LED_G 29
#define PIN_PERSONA_SW 26

// Common-anode RGB unit: cathodes on GP27/28/29, LED lit when pin LOW.
// PWM with inverted output polarity, so duty = brightness; hal_led() takes
// 1/16 steps of 1/255, 0-1023 (63.9/255, above the brightest there is), per channel. GP27=5B, GP28=6A, GP29=6B. PWM at 39 kHz (160 MHz /
// 4096): ULTRASONIC on purpose — any switching noise that couples into
// the audio path stays above the audible band (1-2 kHz would sit at peak
// hearing sensitivity) — which caps the hardware resolution at 12 bits.
// The persona colours are tiny (cyan is 0/10/5 of 255: the LED is bright),
// so even 12 bits leave the dim end of the breath a handful of steps,
// stepping visibly and pulling the hue (visible on cyan at a 10 % floor).
// The renderer therefore works
// in 16 bits and error-diffuses the low 4 bits across the 5 ms ticks
// (200 Hz, invisible): 16-bit effective levels at a 39 kHz carrier.
//
// A 5 ms repeating timer renders whatever effect is active. It has to be a
// timer and not the main loop: persona_boot() configures the FPGA and pushes
// 8 MB over the bulk link without ever returning to the loop, and that stretch
// is precisely when a "still working" indication is worth having.
#define LED_TICK_MS 5
#define LED_PACK(r, g, b) \
    (((uint32_t)((r) & 1023) << 20) | ((uint32_t)((g) & 1023) << 10) | ((b) & 1023))

enum { LED_STEADY, LED_BLINK, LED_PATTERN, LED_PATTERN_MIDI };

static volatile uint32_t led_colour;    // LED_PACK: 10 bits each
static volatile uint32_t led_period;    // blink period, ms
static volatile uint64_t led_bits;      // pattern, MSB first
static volatile uint32_t led_nbits, led_unit;   // pattern length (steps) and step, ms
static volatile uint8_t  led_effect;
static repeating_timer_t led_timer;

#define LED_PWM_WRAP 4095
static uint16_t led_dither[3];          // error carried to the next tick, per channel
static void led_render16(uint32_t r, uint32_t g, uint32_t b)   // 0..65535 each
{
    const int pins[3] = { PIN_LED_R, PIN_LED_G, PIN_LED_B };
    const uint32_t lv[3] = { r, g, b };
    for (int i = 0; i < 3; i++) {
        uint32_t v = lv[i] + led_dither[i];
        led_dither[i] = (uint16_t)(v & 15u);
        pwm_set_gpio_level((uint)pins[i], (uint16_t)(v >> 4));   // <= 4095
    }
}
static void led_render(uint32_t c)                               // packed
{
    led_render16((c >> 20 & 1023) * 16, (c >> 10 & 1023) * 16, (c & 1023) * 16);
}

// MIDI activity on the STEADY effect (boot/error blinks are untouched).
// Three sub-states, rendered by the 5 ms tick from the ms clock:
//   IDLE    no MIDI: the persona colour breathes slowly (triangle over
//           BREATHE_MS between GAIN_MIN and full, squared for a perceptual
//           curve), fading in over FADE_IN_MS when entered.
//   FADE    first message after idle: quick fade to black over FADE_OUT_MS.
//   ACTIVE  LED dark; every message (midi_merge's activity hook) lights it
//           at full colour and it decays over FLASH_MS — traffic SHOWS the
//           LED, like the MT-32's MIDI MESSAGE lamp. Dense traffic keeps it
//           lit. No message for IDLE_AFTER_MS -> back to IDLE.
#define BREATHE_MS     3000
#define GAIN_MIN       81       // pre-gamma; ~10 % after squaring (72 steps visibly and drifts the hue)
#define FADE_IN_MS     300
#define FADE_OUT_MS    200
#define FLASH_MS       60
static volatile uint32_t led_idle_ms = 1500;   // IDLE_AFTER: hal_led_idle_ms, the user's idle time
#define LED_PAT_GAIN   166      // LED_PATTERN_MIDI: the idle blink at 65 % brightness, pre-gamma like the
                                // breath (65 % of the plain duty still looked like 80 %)

enum { ST_IDLE, ST_FADE, ST_ACTIVE };
static volatile uint8_t  led_st;
static volatile uint32_t led_t0;            // sub-state entry time, ms
static volatile uint32_t led_last_midi_ms;
static volatile uint32_t led_flash_ms;
static volatile uint8_t  led_fade_from;     // gain at the start of FADE
static volatile uint8_t  led_gain;          // last rendered gain, pre-gamma
static volatile uint8_t  led_pat_midi;      // LED_PATTERN_MIDI: MIDI flashes showing

static bool led_tick(repeating_timer_t *t)
{
    (void)t;
    uint32_t c = led_colour;
    uint32_t now = to_ms_since_boot(get_absolute_time());
    if (led_effect == LED_BLINK) {
        // phase off the ms clock, not off a tick count, so the period stays
        // honest regardless of when the timer actually fires
        uint32_t p = led_period;
        if (now % p >= p / 2)
            c = 0;
        led_render(c);
        return true;
    }
    uint32_t g = 255;
    if (led_effect == LED_PATTERN || led_effect == LED_PATTERN_MIDI) {
        // LED_PATTERN_MIDI (the BeepBlaster personas): while MIDI flows the
        // pattern gives way to the same per-message flashes as ST_ACTIVE;
        // IDLE_AFTER_MS without a message brings the pattern back.
        if (led_effect == LED_PATTERN_MIDI && led_pat_midi
            && now - led_last_midi_ms < led_idle_ms) {
            uint32_t age = now - led_flash_ms;
            g = age < FLASH_MS ? 255 - (255 * age) / FLASH_MS : 0;
            goto render;
        }
        led_pat_midi = 0;
        uint32_t step = (now / led_unit) % led_nbits;
        if (!((led_bits >> (led_nbits - 1 - step)) & 1)) c = 0;
        if (led_effect == LED_PATTERN_MIDI) {
            // the idle blink of the BeepBlaster and OPL3 personas, dimmed on
            // the same curve as the breath; their MIDI flashes stay at full
            g = LED_PAT_GAIN;
            goto render;
        }
        led_render(c);
        return true;
    }
    switch (led_st) {
    case ST_IDLE: {
        uint32_t age = now - led_t0;
        uint32_t ph = age % BREATHE_MS, half = BREATHE_MS / 2;
        uint32_t tri = ph < half ? 255 - (255 * ph) / half        // full -> min
                                 : (255 * (ph - half)) / half;     // min -> full
        g = GAIN_MIN + ((255 - GAIN_MIN) * tri) / 255;
        if (age < FADE_IN_MS) g = (g * age) / FADE_IN_MS;
        break;
    }
    case ST_FADE: {
        uint32_t age = now - led_t0;
        if (age >= FADE_OUT_MS) {
            led_st = ST_ACTIVE;
            led_flash_ms = now;                 // first flash right after the fade
            g = 255;
        } else
            g = led_fade_from - (led_fade_from * age) / FADE_OUT_MS;
        break;
    }
    default: {                                  // ST_ACTIVE
        if (now - led_last_midi_ms >= led_idle_ms) {
            led_st = ST_IDLE;
            led_t0 = now;
            g = 0;
            break;
        }
        uint32_t age = now - led_flash_ms;
        g = age < FLASH_MS ? 255 - (255 * age) / FLASH_MS : 0;
        break;
    }
    }
    led_gain = (uint8_t)g;
render:;
    // perceptual curve (gain squared), applied per channel in 16-bit:
    // level = c * g^2 * 16 / 255^2, max 1023*255*255*16 = 1.06e9 fits 32 bits
    uint32_t gg = g * g;
    uint32_t r = ((c >> 20 & 1023) * gg * 16u) / (255u * 255u);
    uint32_t gr = ((c >> 10 & 1023) * gg * 16u) / (255u * 255u);
    uint32_t b = ((c & 1023) * gg * 16u) / (255u * 255u);
    led_render16(r, gr, b);
    return true;
}

void hal_midi_reply(const uint8_t *msg, unsigned n)
{
    if (usb_core1_up()) usb_midi_reply_push(msg, n);   // else: no host yet, drop
}

int hal_midi_reply_try(const uint8_t *msg, unsigned n)
{
    return usb_core1_up() && usb_midi_reply_push(msg, n) == 0;
}

void hal_midi_activity(void)
{
    uint32_t now = to_ms_since_boot(get_absolute_time());
    led_last_midi_ms = now;
    if (led_effect == LED_PATTERN_MIDI) {
        led_flash_ms = now;                     // flash at once, no fade-out first
        led_pat_midi = 1;
        return;
    }
    switch (led_st) {
    case ST_IDLE:
        led_fade_from = led_gain;
        led_st = ST_FADE;
        led_t0 = now;
        break;
    case ST_ACTIVE:
        led_flash_ms = now;                     // retrigger: dense traffic = lit
        break;
    default:                                    // ST_FADE: finish the fade first
        break;
    }
}

void hal_status_init(void)
{
    const int pins[3] = { PIN_LED_R, PIN_LED_G, PIN_LED_B };
    for (int i = 0; i < 3; i++) {
        gpio_set_function(pins[i], GPIO_FUNC_PWM);
        uint slice = pwm_gpio_to_slice_num(pins[i]);
        uint chan  = pwm_gpio_to_channel(pins[i]);
        pwm_set_wrap(slice, LED_PWM_WRAP);          // 12-bit levels
        pwm_set_clkdiv_int_frac(slice, 1, 0);       // 39 kHz (160 MHz / 4096), as before
        // invert BOTH channels of the slice: common anode, duty = brightness
        pwm_set_output_polarity(slice, true, true);
        pwm_set_chan_level(slice, chan, 0);
        pwm_set_enabled(slice, true);
    }
    gpio_init(PIN_PERSONA_SW);
    gpio_pull_up(PIN_PERSONA_SW);
    add_repeating_timer_ms(-LED_TICK_MS, led_tick, NULL, &led_timer);
}

void hal_led(int r, int g, int b)
{
    led_colour = LED_PACK(r, g, b);
    led_st = ST_IDLE;
    led_t0 = to_ms_since_boot(get_absolute_time());   // breathe from full, after the fade-in
    led_effect = LED_STEADY;                           // rendered by the next tick (<= 5 ms)
}

void hal_led_recolour(int r, int g, int b) { led_colour = LED_PACK(r, g, b); }
void hal_led_idle_ms(uint32_t ms) { led_idle_ms = ms; }

int hal_led_state(uint8_t *phase, uint32_t *flash_ms)
{
    uint32_t now = to_ms_since_boot(get_absolute_time());
    *phase = 0; *flash_ms = led_flash_ms;
    if (led_effect == LED_STEADY) {
        if (led_st != ST_IDLE) return HAL_LED_MIDI;
        *phase = (uint8_t)((now - led_t0) % BREATHE_MS * 128 / BREATHE_MS);
        return HAL_LED_BREATHE;
    }
    if (led_effect != LED_PATTERN_MIDI) return HAL_LED_ALARM;
    if (led_pat_midi && now - led_last_midi_ms < led_idle_ms) return HAL_LED_MIDI;
    uint32_t cycle = led_unit * led_nbits;
    *phase = (uint8_t)(now % cycle * 128 / cycle);
    return HAL_LED_BLINK;
}

void hal_led_blink(int r, int g, int b, int hz)
{
    uint32_t period = hz > 0 ? 1000u / (uint32_t)hz : 0;
    if (period < 2 * LED_TICK_MS)   // can't resolve faster than two ticks
        period = 2 * LED_TICK_MS;
    led_colour = LED_PACK(r, g, b);
    led_period = period;
    led_effect = LED_BLINK;
}

void hal_led_pattern(int r, int g, int b, uint64_t bits, int nbits, int unit_ms)
{
    if (nbits < 1) nbits = 1;
    if (nbits > 64) nbits = 64;
    if (unit_ms < 2 * LED_TICK_MS) unit_ms = 2 * LED_TICK_MS;
    led_colour = LED_PACK(r, g, b);
    led_bits = bits;
    led_nbits = (uint32_t)nbits;
    led_unit = (uint32_t)unit_ms;
    led_effect = LED_PATTERN;
}

void hal_led_pattern_midi(int r, int g, int b, uint64_t bits, int nbits, int unit_ms)
{
    hal_led_pattern(r, g, b, bits, nbits, unit_ms);
    led_pat_midi = 0;
    led_effect = LED_PATTERN_MIDI;
}

uint32_t hal_millis(void) { return to_ms_since_boot(get_absolute_time()); }

int hal_persona_sw(void) { return gpio_get(PIN_PERSONA_SW); }

// sim-only surface
uint16_t hal_sdram_peek(uint32_t a) { (void)a; return 0; }
uint32_t hal_status(int id) { (void)id; return 0; }
