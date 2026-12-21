// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// rl_hal.h — the RP2040 firmware's hardware seam.
//
// Everything the portable firmware core touches goes through these calls.
// Implementations:
//   - sim:  sim/rp2040/hal_sim.c — requests serviced by the Verilated card
//           (tb_rl_fw.sv drives the real pins; sim time advances ONLY inside
//           HAL calls, so runs are deterministic)
//   - card: fw/rp2040/hal_pico/ (later) — pico-sdk + PIO + TinyUSB
// =============================================================================
#ifndef RL_HAL_H
#define RL_HAL_H

#include <stdint.h>

// ---- time -------------------------------------------------------------------
void hal_sleep_us(uint32_t us);
void hal_sleep_ns(uint32_t ns);      // fine-grained: bulk-link pacing

// ---- bulk link (quad, RP2040 -> FPGA) ---------------------------------------
// Frame discipline is the firmware's job (bulk_push.c); these are primitives.
// hal_bulk_pair carries the PACING CONTRACT: it sends one halfword (byte a
// then byte b, MSN first within each byte, nibbles clocked at 20 MHz) and
// guarantees >= 600 ns of clock-low gap before the next pair — the bl_hi ->
// SDRAM drain rate (sim/sc55mk1top BFM; on the card the PIO program's delay
// slots implement exactly this).
void hal_bulk_cs(int assert_low);    // 1 = assert (CS low), 0 = release
void hal_bulk_pair(uint8_t a, uint8_t b);

// Bulk payload by DMA. n must be a MULTIPLE OF 4 and data 4-byte aligned.
// MAY RETURN BEFORE THE BYTES ARE OUT — data must stay valid until
// hal_bulk_sync(), which is also implied by hal_bulk_cs(0). Returns 0 if it
// took the block, non-zero if the caller must fall back to hal_bulk_pair
// (unaligned length, or a platform without DMA).
int  hal_bulk_block(const uint8_t *data, uint32_t n);
void hal_bulk_sync(void);

// ---- MIDI UART (RP2040 -> FPGA rl_uart RX) ----------------------------------
void hal_uart_send(uint8_t b);

// Monotonic microseconds since boot (used by midi_merge's byte pacing).
uint64_t hal_time_us(void);

// Reboot into the RP2040 ROM bootloader (BOOTSEL / PICOBOOT). Does not
// return on the card; sim/unit builds stub it as a no-op.
void hal_reboot_bootsel(void);

// A note-on just passed through the merge layer. The card overlays a short
// decaying brightness pulse on the persona colour so the LED beats with the
// music; sim/unit builds stub it as a no-op.
void hal_midi_activity(void);
// Host-bound MIDI (USB-MIDI IN endpoint): a complete message, sent as-is.
// The card-manager SysEx replies use it (volume query). Card-only; the DIN
// / wavetable-header side has no return path, so those hosts get nothing.
// Dropped, not blocked, when no USB host is listening.
void hal_midi_reply(const uint8_t *msg, unsigned n);
// The same for a message that can wait: 1 queued, 0 no room or no host now.
int  hal_midi_reply_try(const uint8_t *msg, unsigned n);

// Drain every MIDI source (USB task included, once USB is up) into the
// merge layer. The main loop uses it each pass; persona_boot calls it
// throughout config/push/ready-wait so hardware FIFOs never overflow and
// the host never accumulates a backlog while the boot discard is on.
// Sim builds stub it as a no-op.
void hal_midi_pump(void);

// ---- service link RX (FPGA rl_uart TX -> RP2040) ----------------------------
// RAW link bytes — telemetry frames and audio-capture packets interleaved.
// Consumers never call this directly: core/link_rx.c demuxes and validates,
// and link_recv() hands out the telemetry stream. Blocks until a byte
// arrives or timeout_us elapses. Returns 0..255, or -1.
int hal_uart_recv(uint32_t timeout_us);

// ---- board status (sim: hierarchical peeks; card: GPIO/side-band) -----------
#define HAL_STATUS_BOOT_DONE     0
#define HAL_STATUS_EXT_MIDI_CNT  1
uint32_t hal_status(int id);

// ---- FPGA configuration port (slave serial: PROG_B/INIT_B/CCLK/DIN/DONE) ----
void hal_cfg_prog(int assert_low);   // PROG_B: 1 = drive low (clear config)
int  hal_cfg_init_b(void);           // INIT_B sense (0 while housecleaning)
int  hal_cfg_done(void);             // DONE sense
void hal_cfg_send(const uint8_t *buf, uint32_t n);  // MSB-first, CCLK rising.
                                     // MAY RETURN BEFORE THE BITS ARE OUT: the
                                     // card DMAs them. buf is copied, so the
                                     // caller may reuse it immediately, but
                                     // INIT_B/DONE are only meaningful after:
void hal_cfg_sync(void);             // ...everything queued has reached the pin
void hal_cfg_clocks(uint32_t n);     // extra CCLKs (startup / DONE pipeline)

// ---- local flash (W25Q128; XIP window on the card, test buffer in sim) ------
void hal_flash_read(uint32_t off, uint8_t *buf, uint32_t n);
// Erase + program ONE 4 KB sector (off 4K-aligned, buf 4096 bytes). Used
// for the settings sector only. 0 ok. Sim: RAM overlay on the fake flash.
// Parks core 1 (USB) for the ~50 ms of the erase; also works before core 1
// starts.
int  hal_flash_write_sector(uint32_t off, const uint8_t *buf);
// Program ONE 256-byte page (off 256-aligned, buf 256 bytes) with no erase:
// bits only go from 1 to 0. The settings log (settings.h). 0 ok. Parks
// core 1 for about a millisecond. Sim: ANDed into the same RAM overlay.
int  hal_flash_program_page(uint32_t off, const uint8_t *buf);
// JEDEC id of the boot flash (RDID 9Fh): 0x00MMTTCC, manufacturer/type/
// capacity. Board revision detection (board_rev.h). Sim: settable.
uint32_t hal_flash_jedec_id(void);

// ---- audio path control -----------------------------------------------------
void hal_mute(int muted);            // XSMT (+AMP_EN policy); 1 = muted

// Hot paths that must not stall on XIP cache misses. The RP2040 executes from
// flash through a 16 KB cache, and a miss costs ~80 system clocks; a loop
// that streams megabytes of flash data through that same cache evicts
// itself continuously. On the card this places the
// function in SRAM. On the host it is a no-op.
#if defined(PICO_ON_DEVICE) && PICO_ON_DEVICE
#include "pico.h"
#define RL_RAMFUNC(decl) __not_in_flash_func(decl)
#define RL_RAMDATA(group) __not_in_flash(group)
#else
#define RL_RAMFUNC(decl) decl
#define RL_RAMDATA(group)
#endif

// RL_RAMDATA places read-only data a RAM function reads in SRAM as well;
// const data otherwise goes to .rodata in flash, behind the same XIP cache.

// ---- status surface ---------------------------------------------------------
void     hal_led(int r, int g, int b);   // RGB LED, per channel in 1/16 of 1/255 of the PWM, 0-1023
// Blink that colour on/off at hz, rendered by a timer rather than by the
// caller: persona_boot() blocks for the whole configure-and-push, so anything
// driven from the main loop would freeze exactly when we want to show progress.
// Cancelled by the next hal_led().
void     hal_led_blink(int r, int g, int b, int hz);
// Repeating on/off pattern in that colour: `bits` played MSB-first, nbits
// (<= 64) steps of unit_ms each, then again from the top. Same timer-driven
// rendering as the blink. Cancelled by the next hal_led().
void     hal_led_pattern(int r, int g, int b, uint64_t bits, int nbits, int unit_ms);
// The same pattern, but MIDI activity shows on it as on a steady persona
// colour: while messages arrive the LED is dark and flashes per message;
// ~1.5 s without one brings the pattern back. For persona colours only
// (the BeepBlaster personas), never for an error pattern.
void     hal_led_pattern_midi(int r, int g, int b, uint64_t bits, int nbits, int unit_ms);
// How long without a MIDI message before the idle effect comes back (both
// the breath and the blink pattern); 1500 ms until set (status.c sets the
// persona's, 3 s unless the user's, and 1.5 s for a start or an error).
void     hal_led_idle_ms(uint32_t ms);
// The same effect in another colour, without starting it again.
void     hal_led_recolour(int r, int g, int b);
// What the LED does: breathing or double blink and where in its cycle (0..127),
// flashing with MIDI and the time of the last flash, or an alarm's blinking.
enum { HAL_LED_BREATHE, HAL_LED_BLINK, HAL_LED_MIDI, HAL_LED_ALARM };
int      hal_led_state(uint8_t *phase, uint32_t *flash_ms);
uint32_t hal_millis(void);
int      hal_persona_sw(void);           // GP26 switch level (card only)

// Sim only: peek a halfword from the PSRAM model to verify a push.
// The card has no implementation, so shipping firmware must not call it.
uint16_t hal_sdram_peek(uint32_t hw_addr);

#endif
