// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// hal_sim.c: simulation HAL. The firmware core runs on its own pthread; every HAL
// call posts a request and blocks. The Verilated testbench (tb_rl_fw.sv)
// pulls requests through zero-time DPI functions and performs the timed pin
// work in SV, so simulation time advances ONLY while a request is serviced.
// Fully deterministic: the sim thread blocks (wall-clock) in fw_next() while
// the firmware computes; no sim time passes between requests.
//
// Verilator can't put timing controls inside DPI-exported tasks, hence this
// request-queue inversion instead of direct C -> SV task calls.
// =============================================================================
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "../../fw/rp2040/core/rl_hal.h"

// request kinds (mirrored in tb_rl_fw.sv)
enum {
    REQ_NONE = 0,
    REQ_SLEEP_US,
    REQ_SLEEP_NS,
    REQ_BULK_CS,
    REQ_BULK_PAIR,     // arg0 = (a << 8) | b
    REQ_UART_SEND,
    REQ_UART_RECV,     // arg0 = timeout_us; result = byte or -1
    REQ_STATUS,        // arg0 = status id;  result = value
    REQ_EXIT,          // arg0 = fw exit code
    REQ_PEEK,          // arg0 = sdram halfword addr; result = halfword
    REQ_CFG_PROG,      // arg0 = 1 assert (low)
    REQ_CFG_SENSE,     // arg0 = 0 INIT_B, 1 DONE; result = level
    REQ_CFG_BYTE,      // arg0 = byte, MSB first on 8 CCLKs
    REQ_CFG_CLKS,      // arg0 = n bare CCLKs
    REQ_MUTE,          // arg0 = 1 muted
    REQ_MILLIS,        // result = sim time in ms
    REQ_LED            // arg0 = r<<16 | g<<8 | b
};

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  cv_req  = PTHREAD_COND_INITIALIZER;   // fw -> sim
static pthread_cond_t  cv_done = PTHREAD_COND_INITIALIZER;   // sim -> fw
static int      req_kind = REQ_NONE;
static int64_t  req_arg0;
static int64_t  req_result;
static int      req_pending = 0, req_served = 0;

// ---- firmware side ----------------------------------------------------------
static int64_t request(int kind, int64_t a0)
{
    pthread_mutex_lock(&mu);
    req_kind = kind; req_arg0 = a0;
    req_pending = 1; req_served = 0;
    pthread_cond_signal(&cv_req);
    while (!req_served)
        pthread_cond_wait(&cv_done, &mu);
    int64_t r = req_result;
    pthread_mutex_unlock(&mu);
    return r;
}

void hal_sleep_us(uint32_t us)  { request(REQ_SLEEP_US, us); }
void hal_sleep_ns(uint32_t ns)  { request(REQ_SLEEP_NS, ns); }
void hal_bulk_cs(int a)         { request(REQ_BULK_CS, a); }
void hal_bulk_pair(uint8_t a, uint8_t b) { request(REQ_BULK_PAIR, ((int64_t)a << 8) | b); }
void hal_uart_send(uint8_t b)   { request(REQ_UART_SEND, b); }
uint64_t hal_time_us(void)      { return (uint64_t)request(REQ_MILLIS, 0) * 1000u; }
void hal_midi_activity(void)    { }   // LED pulse: card-only
void hal_midi_reply(const uint8_t *m, unsigned n) { (void)m; (void)n; }   // USB-MIDI IN: card-only
int  hal_midi_reply_try(const uint8_t *m, unsigned n) { (void)m; (void)n; return 1; }
void hal_reboot_bootsel(void)   { }   // BOOTSEL reboot: card-only
void hal_midi_pump(void)        { }   // MIDI intake: card-only
int  hal_uart_recv(uint32_t timeout_us) { return (int)request(REQ_UART_RECV, timeout_us); }
uint32_t hal_status(int id)     { return (uint32_t)request(REQ_STATUS, id); }
uint16_t hal_sdram_peek(uint32_t a) { return (uint16_t)request(REQ_PEEK, a); }
void hal_cfg_prog(int a)        { request(REQ_CFG_PROG, a); }
int  hal_cfg_init_b(void)       { return (int)request(REQ_CFG_SENSE, 0); }
int  hal_cfg_done(void)         { return (int)request(REQ_CFG_SENSE, 1); }
void hal_cfg_send(const uint8_t *buf, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++)
        request(REQ_CFG_BYTE, buf[i]);
}
void hal_cfg_clocks(uint32_t n) { request(REQ_CFG_CLKS, n); }
void hal_cfg_sync(void) { }          // the sim driver sends synchronously
// No DMA in the sim: refuse the block so bulk_push falls back to pairs, which
// is what the driver's timed BFM models anyway.
int  hal_bulk_block(const uint8_t *d, uint32_t n) { (void)d; (void)n; return -1; }
void hal_bulk_sync(void) { }
void hal_mute(int m)            { request(REQ_MUTE, m); }
uint32_t hal_millis(void)       { return (uint32_t)request(REQ_MILLIS, 0); }
void hal_led_recolour(int r, int g, int b) { hal_led(r, g, b); }
void hal_led_idle_ms(uint32_t ms) { (void)ms; }
int hal_led_state(uint8_t *p, uint32_t *f) { *p = 0; *f = 0; return 0; }
void hal_led(int r, int g, int b) { request(REQ_LED, ((int64_t)(r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF)); }

// sim flash: a test-registered buffer (flash is MCU-local; zero sim time)
static const uint8_t *flash_buf;
static uint32_t flash_len;
void fw_test_flash_set(const uint8_t *buf, uint32_t len)
{
    flash_buf = buf; flash_len = len;
}
// One writable 4 KB sector overlaid on the read-only test image: the
// settings sector (the only thing the firmware ever writes).
static uint8_t  ovl[4096];
static uint32_t ovl_off = 0xFFFFFFFFu;
// The W25Q256's upper 16 MB (flash offsets >= 0x1000000): on silicon a
// 4-byte-address read under flash_safe_execute (hal_pico.c); here an
// optional second buffer a test maps there.
static const uint8_t *flash_up_buf; static uint32_t flash_up_len;
void fw_test_flash_set_upper(const uint8_t *buf, uint32_t len)
{
    flash_up_buf = buf; flash_up_len = len;
}
void hal_flash_read(uint32_t off, uint8_t *buf, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        uint32_t a = off + i;
        if (a >= 0x1000000u) buf[i] = (flash_up_buf && a - 0x1000000u < flash_up_len) ? flash_up_buf[a - 0x1000000u] : 0xFF;
        else if (a >= ovl_off && a < ovl_off + 4096) buf[i] = ovl[a - ovl_off];
        else buf[i] = (flash_buf && a < flash_len) ? flash_buf[a] : 0xFF;
    }
}
uint32_t sim_flash_jedec = 0xEF4018u;        // W25Q128 = rev 1.0 board; tests may set
uint32_t hal_flash_jedec_id(void) { return sim_flash_jedec; }

int hal_flash_write_sector(uint32_t off, const uint8_t *buf)
{
    if (off & 0xFFF) return -1;
    ovl_off = off;
    for (int i = 0; i < 4096; i++) ovl[i] = buf[i];
    return 0;
}
// A page program only clears bits. The first write to a sector copies the
// image under it into the overlay.
int hal_flash_program_page(uint32_t off, const uint8_t *buf)
{
    if (off & 0xFF) return -1;
    uint32_t sec = off & ~0xFFFu;
    if (ovl_off != sec) {
        uint8_t cur[4096];
        hal_flash_read(sec, cur, 4096);
        for (int i = 0; i < 4096; i++) ovl[i] = cur[i];
        ovl_off = sec;
    }
    for (int i = 0; i < 256; i++) ovl[off - sec + i] &= buf[i];
    return 0;
}

// ---- firmware entry (scenarios live in fw_tests.c) --------------------------
extern int fw_main(int test_id);

static void *fw_thread(void *arg)
{
    int rc = fw_main((int)(intptr_t)arg);
    request(REQ_EXIT, rc);
    return NULL;
}

// ---- sim side (DPI, called from tb_rl_fw.sv on the sim thread) --------------
// Verilator compiles this file as C++; the DPI wrappers want C linkage.
#ifdef __cplusplus
extern "C" {
#endif
static pthread_t th;

void fw_start(int test_id)
{
    pthread_create(&th, NULL, fw_thread, (void *)(intptr_t)test_id);
}

// Blocks (wall time only) until the firmware posts its next request.
// Returns the request kind; REQ_EXIT means fw_main returned (arg0 = rc).
int fw_next(long long *a0)
{
    pthread_mutex_lock(&mu);
    while (!req_pending)
        pthread_cond_wait(&cv_req, &mu);
    req_pending = 0;
    int k = req_kind;
    *a0 = req_arg0;
    pthread_mutex_unlock(&mu);
    return k;
}

void fw_complete(long long result)
{
    pthread_mutex_lock(&mu);
    req_result = result; req_served = 1;
    pthread_cond_signal(&cv_done);
    pthread_mutex_unlock(&mu);
}

#ifdef __cplusplus
}
#endif
