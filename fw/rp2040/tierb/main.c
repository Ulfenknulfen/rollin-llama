// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// main.c: the production RP2040 firmware.
//
// Boot checks the firmware CRC and the flash manifest, configures the FPGA
// with the selected persona and pushes its ROM data. The main loop merges
// MIDI from USB, the DIN jack and the wavetable header and forwards it to
// the FPGA over the uart1 link at 4.096 Mbaud, reads telemetry and the
// audio capture stream back on the same link, and handles the persona
// button and the status LED. The MIDI routing and persona logic live in
// ../core and also run against the Verilated card in sim/rp2040;
// hal_pico.c is the hardware HAL.
// =============================================================================
#include <string.h>
#include "pico/stdlib.h"
#include "hardware/uart.h"
#include "tusb.h"
#include "../core/midi_pump.h"
#include "../core/rl_hal.h"
#include "../core/midi_merge.h"
#include "../core/flash_layout.h"
#include "../core/board_rev.h"
#include "../core/fw_check.h"
#include "../core/persona.h"
#include "../core/persona_select.h"
#include "../core/synth_ctl.h"
#include "../core/opl3_ctl.h"
#include "../core/opl3_dmx.h"
#include "../core/awe_ctl.h"
#include "../core/synthdef.h"
#include "../core/display.h"
#include "../core/midi_state.h"
#include "../core/fb01_bat.h"
#include "../core/status.h"
#include "../core/telemetry.h"
#include "../core/link_rx.h"
#include "../core/settings.h"
#include "../core/volume.h"
#include "usb_audio.h"
#include "../core/bulk_push.h"
#include "usb_core1.h"

static telemetry_t telem;
// SWD-readable snapshot: the last COMPLETE frame,
// copied atomically per frame, plus a monotonic frame count. Reading the
// live parse buffer `telem` mid-frame returns a half-assembled mix.
telemetry_t       telem_last;
volatile uint32_t telem_frames;
static int running = -1;               // manifest idx of the live persona (-1 = none)
static int usb_up = 0;                 // tusb_init has run
static rl_settings_t settings;         // persistent: USB interfaces, last persona
uint32_t rl_usb_flags;                 // read by usb_descriptors.c at enumeration
volatile uint32_t loop_max[4];         // diag: worst us per main-loop section
volatile uint32_t loop_hist[4], loop_passes;   // passes >1/>2/>4 ms apart, max period
static int loop_hist_rearm;                    // boot_current: restart the max, skip the boot pass (2 = this pass and the next)

void hal_link_rx_init(void);

// Firmware self-check (fw_check.h). The trailer (fw_trailer.c, its own
// translation unit so the compiler cannot constant-fold the zero len/crc
// the source carries) is patched by tools/rl_fwcrc.py
// in the linked ELF before the SDK derives the .bin and .uf2, so an
// unpatched build fails the check (len 0) rather than passing by accident.
// The CRC runs over the whole flash image straight from XIP, boot2 included.
extern uint8_t __flash_binary_start[], __flash_binary_end[];
extern uint8_t __flash_ext_start[], __flash_ext_end[];     // the second slot (flash_ext.ld)
extern const rl_fw_trailer_t rl_fw_trailer;
extern const rl_fw_ext_t rl_fw_ext;
static int fw_ok;                       // both slots good; without it nothing in the second may run
volatile uint32_t fw_check_diag[3];    // SWD: [0] RL_FW_* result, [1] computed CRC, [2] us spent

// Audio capture: every CRC-good link packet (0xA6 audio / 0xA7 checkpoint)
// goes out verbatim on the vendor bulk endpoint when a host is listening.
// A full USB FIFO drops the packet whole (never a partial packet — the host
// resyncs on packet boundaries) and counts it; the stream's own seq/hash
// checkpoints make the loss visible host-side.
volatile uint32_t cap_dropped, cap_sent;
static void capture_sink(const uint8_t *pkt, unsigned len)
{
    if (pkt[0] == 0xA9) display_packet(pkt);   // the panel copy (display.h), USB or not
    if (!usb_up) return;
    usb_audio_feed(pkt, len);              // UAC2 input, when a host streams
    if (usb_vendor_push(pkt, len) < 0) { cap_dropped++; return; }
    cap_sent++;
}

// Host-side context the FPGA packets lack: which persona is streaming and
// at what frame rate (the mk2 runs 33,103.45 Hz natively, gs2k and the
// BeepBlaster and OPL3 personas 48 kHz, the others 32 kHz), and whether the
// frames are tapped after the vintage output stage. An 0xA8 info packet —
// [A8][seq][telem fmt][rate*100 LE32][CRC16], 9 bytes, same CRC as the FPGA
// packets — goes out once a second so a capture joined at any point learns its
// rate within a second. Bit 7 of the fmt byte = after the stage (the fmts
// themselves are below 0x80); a change of it goes out at once.
#define CAP_INFO_POST 0x80u
static void capture_info(void)
{
    static uint32_t last_ms; static uint8_t seq, last_post;
    if (!usb_up || running < 0) return;
    uint8_t post = synthdef_stage_post() ? CAP_INFO_POST : 0;
    if (post == last_post && (uint32_t)(hal_millis() - last_ms) < 1000) return;
    last_ms = hal_millis();
    last_post = post;
    uint8_t fmt = rl_manifest_persona(running)->telem_fmt;
    uint32_t r100 = (fmt == 0x52 || fmt == 0x54) ? 3310345u : (fmt == 0x60 || fmt == 0x61 || fmt == 0x70) ? 4800000u : 3200000u;
    uint8_t pk[9] = { 0xA8, seq++, (uint8_t)(fmt | post), (uint8_t)r100, (uint8_t)(r100 >> 8),
                      (uint8_t)(r100 >> 16), (uint8_t)(r100 >> 24), 0, 0 };
    uint16_t c = 0xFFFF;
    for (int i = 0; i < 7; i++) c = link_crc16(c, pk[i]);
    pk[7] = (uint8_t)c; pk[8] = (uint8_t)(c >> 8);
    capture_sink(pk, sizeof pk);
}

int hal_midi_jack_recv(void);
int hal_midi_wt_recv(void);

// Drain every MIDI source into the merge layer (rl_hal.h contract). Safe to
// call before tusb_init — the USB half is skipped until usb_up.
void hal_midi_pump(void)
{
    int c;
    if (usb_up)
        while (midi_merge_room(MIDI_SRC_USB) && (c = usb_midi_pop()) >= 0)
            midi_merge_byte(MIDI_SRC_USB, (uint8_t)c);
    while ((c = hal_midi_jack_recv()) >= 0)
        midi_merge_byte(MIDI_SRC_JACK, (uint8_t)c);
    while ((c = hal_midi_wt_recv()) >= 0)
        midi_merge_byte(MIDI_SRC_WT, (uint8_t)c);
}

// Remember the persona for the next power-up, plus the DAC volume (which
// also retires a pending idle auto-save). persona_boot calls the hook the
// moment the persona is confirmed up (push hash + boot_done); it only notes
// the name, and the main loop saves PERSONA_SAVE_DELAY_MS later. Writing
// inside the boot's post-ready window, even the one-page append of the
// settings log (about 1 ms with core 1 parked), left the sc55mk1 with a
// strong low-frequency rumble and DC wander in its output on hardware (#7);
// one second after the unmute the append is harmless: the jack UART FIFO
// covers its stall and the UAC2 IN endpoint misses no frame. settings_save
// is a no-op when nothing changed, so a same-persona reboot costs no flash
// wear, and a full log waits for settings_service.
#define PERSONA_SAVE_DELAY_MS 1000
static char     save_name[sizeof settings.last_persona];
static int      save_due;
static uint32_t save_due_ms;

static void save_persona(const char *name)
{
    int changed = strncmp(settings.last_persona, name, sizeof settings.last_persona) != 0;
    if (changed) {
        strncpy(settings.last_persona, name, sizeof settings.last_persona - 1);
        settings.last_persona[sizeof settings.last_persona - 1] = 0;
    }
    if (changed || vol_dirty()) {
        settings.volume = vol_get();
        if (settings_save(&settings) == 0) vol_saved();
    }
}

static void save_persona_confirmed(const rl_persona_t *p)
{
    // the modes (Beep, DMXOPL) are not saved: only the persona's own name
    strncpy(save_name, p->name, sizeof save_name - 1);
    save_name[sizeof save_name - 1] = 0;
    save_due = 1;
    save_due_ms = hal_millis();
}

// A persona's in-place table image (gs2k's control tables) against the RLFT
// entry rl_mkflash wrote: CRC-32 over the flash bytes, once per power-up
// (~25 ms for the 222 KB of gs2k tables), the result kept for later switches.
// No RLFT entry: not checked. A mismatch keeps the tables unused (the persona
// stays silent) and the LED red: the flasher shows the MU2000 ROMs as needing
// an upload again.
volatile uint32_t g_fwtab_diag[3];          // checks run, failures, last CRC computed
static uint8_t fwtab_state[RL_MAX_PERSONAS];  // 0 unknown, 1 good, 2 bad
static int fwtab_ok(int idx, const rl_persona_t *p, const rl_image_t *im)
{
    if (!p->fwtab_valid) return 1;
    if (!fwtab_state[idx]) {
        uint32_t crc = im->bytes == p->fwtab_bytes ? rl_crc32(0, (const uint8_t *)(XIP_BASE + im->flash_off), im->bytes) : 0;
        g_fwtab_diag[0]++; g_fwtab_diag[2] = crc;
        int good = im->bytes == p->fwtab_bytes && crc == p->fwtab_crc;
        if (!good) g_fwtab_diag[1]++;
        fwtab_state[idx] = good ? 1 : 2;
    }
    return fwtab_state[idx] == 1;
}

// The start values of the switches (synthdef.h): the BeepBlaster in Beep
// mode and the OPL3 with DMXOPL, if the user set them. Applied when one of
// the two is entered from another persona (power-up, the button cycle, a
// SysEx select by its plain name); BB_Beep and OPL3_DMX by name are
// explicit, and a plain name while it already runs switches the mode off.
static void start_modes(void)
{
    int k = psel_kind(psel_current());
    if (k == PSEL_KIND_BB_BTS && synthdef_get(PSEL_KIND_BB_BTS, 0) == 1)
        psel_set_beep(1);
    if (k == PSEL_KIND_OPL3)
        psel_set_bank(synthdef_get(PSEL_KIND_OPL3, 0));
}

// The OPL3's banks (persona_select.c psel_bank): 0 is the default driver with
// the Windows 9x SB16 FM timbres in the firmware; 1 (DMXOPL) and 2..5 (the
// user's own) are flash blocks of the second driver, one slot after the other.
// A block is checked once (magic, sizes, CRC); without it the OPL3 stays on
// the default bank.
_Static_assert(PSEL_BANK_MAX == 1 + RL_FLASH_OPL3_USER_N, "banks and slots");
static const uint8_t *bank_blk(int b)
{
    return (const uint8_t *)(XIP_BASE + RL_FLASH_OPL3_DMX_OFF + (uint32_t)(b - 1) * RL_FLASH_OPL3_DMX_SLOT);
}
static int bank_ok(int b)
{
    static int8_t seen[PSEL_BANK_MAX + 1];     // 0 unchecked, 1 good, -1 missing or damaged
    if (b < 1 || b > PSEL_BANK_MAX) return 0;
    if (!seen[b]) seen[b] = opl3_dmx_check(bank_blk(b), RL_FLASH_OPL3_DMX_SLOT) ? 1 : -1;
    return seen[b] > 0;
}
static int bank_info(int b, char name[17]) { return fw_ok && bank_ok(b) && (opl3_dmx_name(bank_blk(b), name), 1); }

// the LED colour of a persona kind: the OPL3 with one of its other banks and the BeepBlaster
// in Beep mode have their own
static int led_kind(int idx)
{
    int k = psel_kind(idx);
    status_set_blinks(k == PSEL_KIND_OPL3 ? psel_bank() + 1 : 0);   // the OPL3's set by its blinks
    return (k == PSEL_KIND_OPL3 && psel_bank()) ? STATUS_PERSONA_OPL3_DMX
         : (k == PSEL_KIND_BB_BTS && psel_beep()) ? STATUS_PERSONA_BB_BEEP : k;
}

// FPGA-bound MIDI, us per byte (main). In OPL3 mode the MIDI goes to the
// driver here, not to the card, and is not paced: paced, a burst of more than
// the merge queue's ~200 messages (a player's stop: a note off for every key)
// lost its tail, and the notes whose offs were in it hung.
#define MIDI_PACE_US 325

static void opl3_start(void)
{
    midi_merge_set_sink(0);
    midi_merge_set_pace_us(0);             // the driver takes messages as fast as they come
    if (bank_ok(psel_bank())) {
        opl3_dmx_init(bank_blk(psel_bank()));
        midi_merge_set_sink(opl3_dmx_byte);
    } else {
        psel_set_bank(0);
        opl3_ctl_init();
        midi_merge_set_sink(opl3_ctl_byte);
    }
}

// The running OPL3 to the other bank, live: its notes end, the other driver
// takes the chip from a clean init. Reported either way, so the host sees
// the bank it got (the default one if the block is missing).
// every message the persona gets: the display copy and the music's state
static void midi_tap(const uint8_t *b, uint16_t n)
{
    int o = midi_merge_tap_origin();
    if (o != MIDI_TAP_BOARD) midi_state_tap(b, n);                    // the music's, also during a boot
    if (o != MIDI_TAP_BOOT) { display_midi(b, n); fb01_bat_tap(b, n); }   // what reaches the persona
}

// the batteries (fb01_bat.h): the FB-01's RAM behind its ROM, the MU50's
// RAM behind its ROMs at the start (an empty one sets itself up), SysEx 13 from the host, run from the
// main loop
static const bat_desc_t *bat_of(int kind)
{
    return kind == PSEL_KIND_FB01 ? &FB01_BAT : kind == PSEL_KIND_MU50 ? &MU50_BAT : 0;
}
static int bat_image(const rl_persona_t *p, rl_image_t *im)
{
    for (int i = 0; i < rl_manifest_count(); i++)
        if (rl_manifest_persona(i) == p) return fb01_bat_image(bat_of(psel_kind(i)), im);
    return 0;
}
static volatile int bat_op = -1;
static void bat_cmd(int op) { bat_op = op; }
// SysEx 14: the last telemetry frame, from the main loop
static volatile int diag_req;
static void diag_cmd(void) { diag_req = 1; }
// SysEx 15: the MU50's panel keys (the card samples them as its key matrix)
static volatile int keys_req = -1;
static void keys_cmd(uint16_t k) { keys_req = k; }
// The MU50's sound module mode by its panel (synthdef_take_mu_keys): MODE,
// VALUE - four times (the list starts at XG), VALUE + to the mode, EXIT; each
// key held 120 ms, 250 ms between. Simulated on mu50_card: the mode changes
// with each VALUE step, as on the original.
static uint16_t mk_seq[16]; static int mk_n, mk_i, mk_down; static uint32_t mk_ms;
static void mu_keys_run(void)
{
    int m = synthdef_take_mu_keys();
    if (m && running >= 0 && psel_kind(running) == PSEL_KIND_MU50) {
        mk_n = 0; mk_seq[mk_n++] = 1u << 10;
        for (int i = 0; i < 4; i++) mk_seq[mk_n++] = 1u << 13;
        for (int i = 1; i < m; i++) mk_seq[mk_n++] = 1u << 14;
        mk_seq[mk_n++] = 1u << 12;
        mk_i = 0; mk_down = 0; mk_ms = hal_millis() - 1000;
    }
    if (mk_i >= mk_n) return;
    if (running < 0 || psel_kind(running) != PSEL_KIND_MU50) { mk_i = mk_n = 0; return; }
    uint32_t now = hal_millis();
    if (!mk_down && now - mk_ms >= 250) { bulk_write_halfword(0x719000u, mk_seq[mk_i]); mk_down = 1; mk_ms = now; }
    else if (mk_down && now - mk_ms >= 120) { bulk_write_halfword(0x719000u, 0); mk_down = 0; mk_ms = now; mk_i++; }
}
static void keys_run(void)
{
    int k = keys_req;
    if (k < 0) return;
    keys_req = -1;
    if (running >= 0 && psel_kind(running) == PSEL_KIND_MU50) bulk_write_halfword(0x719000u, (uint16_t)k);
}
static void diag_run(void)
{
    if (!diag_req) return;
    diag_req = 0;
    uint8_t m[5 + 4 + 80 + 3 + 1] = { 0xF0, 0x7D, 'R', 'L', 0x14 };
    uint32_t n = telem_frames;
    for (int i = 0; i < 4; i++) m[5 + i] = (uint8_t)(n >> (7 * (3 - i)) & 0x7F);
    const uint8_t *pl = TELEMETRY_PAYLOAD(&telem_last);
    for (int i = 0; i < 40; i++) { m[9 + 2 * i] = pl[i] >> 4; m[10 + 2 * i] = pl[i] & 15; }
    uint32_t dr = midi_merge_dropped(MIDI_SRC_USB) + midi_merge_dropped(MIDI_SRC_JACK) + midi_merge_dropped(MIDI_SRC_WT);   // messages the board dropped itself
    m[89] = (uint8_t)(dr >> 14 & 0x7F); m[90] = (uint8_t)(dr >> 7 & 0x7F); m[91] = (uint8_t)(dr & 0x7F);
    m[sizeof m - 1] = 0xF7;
    hal_midi_reply(m, sizeof m);
}
// SysEx 13 acts on the running persona's battery (the FB-01's when none runs)
static void bat_run(void)
{
    int op = bat_op;
    if (op < 0) return;
    bat_op = -1;
    const bat_desc_t *d = running >= 0 ? bat_of(psel_kind(running)) : 0;
    int r = op == 1 ? (!d ? 3 : fb01_bat_save(1) ? 2 : 0) : op == 2 ? (fb01_bat_clear(d ? d : &FB01_BAT) ? 2 : 0) : 0;
    uint8_t m[] = { 0xF0, 0x7D, 'R', 'L', 0x13, (uint8_t)op, (uint8_t)r, (uint8_t)fb01_bat_stored(d ? d : &FB01_BAT), 0xF7 };
    hal_midi_reply(m, sizeof m);
}

// the link: audio to USB inside the feed, telemetry to the status failsafe
static void link_drain(void)
{
    int c;
    link_rx_service();
    while ((c = link_rx_get()) >= 0)
        if (telemetry_feed(&telem, (uint8_t)c)) {
            telem_last = telem;
            telem_frames++;
            status_telemetry_frame(&telem);
        }
}
// what an FB-01 battery save runs while it waits: without the telemetry the
// failsafe went red and muted the DAC after a save (> 500 ms without a frame)
static void bat_service(void) { link_drain(); hal_midi_pump(); }
static void replay_out(const uint8_t *b, uint16_t n) { midi_merge_inject(MIDI_SRC_REPLAY, b, n); }

static void opl3_switch(int b)
{
    if (psel_bank()) opl3_dmx_all_off(); else opl3_ctl_all_off();
    psel_set_bank(bank_ok(b) ? b : 0);
    opl3_start();
    midi_state_replay(replay_out);         // the new set: the music's programs and controllers again
    status_persona_running(led_kind(running));
    psel_report(running, PSEL_STATE_RUNNING);
}

// bring up the cycle's current persona; on failure the LED goes red and the
// next button press / SysEx select retries from there
static void boot_current(void)
{
    int idx = psel_current();
    // away from the FB-01 / MU50: its RAM to the battery, if SysEx changed it.
    // Not while the host takes USB audio: a flash write parks core 1 (USB) for
    // ~50 ms a sector, and Windows' playback crackled after that gap until it
    // was restarted. Then only SysEx 13 (Web Llamero's "Store now") saves.
    if (running >= 0 && bat_of(psel_kind(running)) && !usb_audio_streaming)
        fb01_bat_save(0);
    fb01_bat_running(0);
    midi_merge_set_pace_us(MIDI_PACE_US);
    midi_merge_set_sink(0);                // a gs2k / OPL3 switching away: its voices die with the bitstream
    synthdef_running(-1);
    status_persona_starting(led_kind(idx));
    psel_report(idx, PSEL_STATE_STARTING);
    usb_audio_pause(1);                    // UAC2: zeros until the new persona is up
    persona_set_sel_bits(psel_beep() ? PSEL_SEL_BEEP : 0);
    display_reset(psel_kind(idx));
    int ok = persona_boot(rl_manifest_persona(idx)) == PERSONA_OK;
    // A warm switch whose BRAM push did not hash (the resident map is gone),
    // or a full cold fill that missed because another persona's ROMs are not
    // on the board: one retry refills, the second case this persona alone.
    if (!ok && persona_take_retry()) {
        display_reset(psel_kind(idx));
        ok = persona_boot(rl_manifest_persona(idx)) == PERSONA_OK;
    }
    if (!ok) display_reset(-1);
    link_rx_flush_audio();                 // drop the boot-time link backlog, but not the display's part
    loop_hist_rearm = 2;                   // worst pass period: per persona, boot pass excluded
    if (ok) {
        // persona_boot returns at FIRMWARE-ready; the boot discard it ran
        // under kept the queues empty, so the drain starts clean here.
        status_persona_running(led_kind(idx));
        running = idx;
        // gs2k: the synth control runs HERE (core/synth_ctl.c) on the merged
        // MIDI stream and the card only takes register writes; the pack's
        // control tables are the manifest image record at RL_FW_TABLE_HW,
        // read in place from the XIP window.
        midi_merge_set_sink(0);
        int synth_ok = 1;                  // gs2k: only with its control tables checked and loaded
        if (psel_kind(idx) == PSEL_KIND_OPL3) {
            // OPL3: the GM driver runs HERE as gs2k's does and writes the
            // chip's registers: core/opl3_ctl.c with its timbres in the
            // firmware, or with DMXOPL on core/opl3_dmx.c (opl3_start).
            opl3_start();
            status_persona_running(led_kind(idx));   // the default colour if the bank is missing
        }
        if (psel_kind(idx) == PSEL_KIND_AWE32) {
            // AWE32: the EMU8000 driver runs HERE as the OPL3's does
            // (core/awe_ctl.c); its two banks (GM, GS) are the persona's
            // table image, read in place. GS unless the user's start value
            // says GM.
            synth_ok = 0;
            const rl_persona_t *p = rl_manifest_persona(idx);
            for (int i = 0; i < p->n_images; i++) {
                if (p->images[i].hw_addr != RL_FW_TABLE_HW) continue;
                if (!fwtab_ok(idx, p, &p->images[i])) { status_error(); continue; }
                if (awe_ctl_init((const uint8_t *)(XIP_BASE + p->images[i].flash_off), p->images[i].bytes,
                                 synthdef_get(PSEL_KIND_AWE32, 0) != 1) == 0) {
                    midi_merge_set_pace_us(0);     // the driver takes messages as fast as they come
                    midi_merge_set_sink(awe_ctl_byte);
                    synth_ok = 1;
                }
            }
        }
        if (psel_kind(idx) == PSEL_KIND_GS2K) {
            synth_ok = 0;
            const rl_persona_t *p = rl_manifest_persona(idx);
            for (int i = 0; i < p->n_images; i++) {
                if (p->images[i].hw_addr != RL_FW_TABLE_HW) continue;
                if (!fwtab_ok(idx, p, &p->images[i])) { status_error(); continue; }
                if (synth_ctl_init((const uint8_t *)(XIP_BASE + p->images[i].flash_off), p->images[i].bytes) == 0) {
                    midi_merge_set_sink(synth_ctl_byte);
                    synth_ok = 1;
                }
            }
        }
        {
            uint8_t fmt = rl_manifest_persona(idx)->telem_fmt;
            usb_audio_set_rate((fmt == 0x52 || fmt == 0x54) ? 33103 : (fmt == 0x57 || fmt == 0x41) ? 44100 : (fmt == 0x60 || fmt == 0x61 || fmt == 0x70) ? 48000 : 32000);
            usb_audio_pause(0);            // new ratio in place, ring flushed
        }
        // the user's synth defaults (synthdef.h), behind the boot's own setup
        if (synth_ok) {
            synthdef_running(psel_kind(idx));
            synthdef_apply(MIDI_SRC_REPLAY);   // ahead of live music, the replay behind it
            midi_state_replay(replay_out);   // the music's instruments and effects, behind them
        }
        fb01_bat_running(bat_of(psel_kind(idx)));   // after the board's own SysEx: that changes nothing to keep
        psel_report(idx, synth_ok ? PSEL_STATE_RUNNING : PSEL_STATE_FAILED);
    } else {
        status_error();
        psel_report(idx, PSEL_STATE_FAILED);
        running = -1;
        usb_audio_pause(0);
    }
}

void hal_sys_init(void);
void hal_cfg_init(void);
void hal_midi_src_init(void);
int  hal_midi_jack_recv(void);
int  hal_midi_wt_recv(void);
void hal_status_init(void);
int  hal_persona_sw(void);

int main(void)
{
    hal_sys_init();
    hal_cfg_init();
    // Service link: 4.096 Mbaud both ways (MIDI out, telemetry + audio
    // capture stream in) — rl_uart BAUD in every persona top.
    uart_init(uart1, 4096000);
    gpio_set_function(4, GPIO_FUNC_UART);   // GP4 = UART1 TX -> FPGA_UART_RX
    gpio_set_function(5, GPIO_FUNC_UART);   // GP5 = UART1 RX <- FPGA_UART_TX
    hal_link_rx_init();                     // DMA ring on UART1 RX
    link_rx_init();
    link_rx_set_sink(capture_sink);
    link_rx_set_ram_sink(fb01_bat_packet);
    fb01_bat_init();
    fb01_bat_set_service(bat_service);
    persona_set_extra_image(bat_image);

    void hal_bulk_init(void);
    hal_bulk_init();
    hal_midi_src_init();
    hal_status_init();
    midi_merge_init();
    // Pace the FPGA-bound drain a hair slower than the FPGA pacing FIFO's own
    // 322 us/byte, so a bulk SysEx (largest seen: 266 B) can never overflow
    // its 64-byte depth. This is also the cadence a real MT-32's DIN jack sees.
    midi_merge_set_pace_us(MIDI_PACE_US);
    status_init();

    // Persona bring-up from the flash manifest (absent in the bare-firmware
    // emulator smokes: skip straight to the USB loop). Boot restores
    // settings.last_persona if the manifest still has it, else the first
    // cycle entry. A short button press cycles in persona_select.c's order
    // (mt32, cm32l, sc55mk1, sc55mk2, gs2k, BB_BTS, OPL3, then unknown names
    // in manifest order); a long one switches the BeepBlaster's Beep mode;
    // the RL SysEx selects by name.
    int have_card = 0;
    settings_load(&settings);           // defaults if the sector is blank
    status_set_led_cfg(synthdef_led);
    synthdef_init(settings.synth);      // edited live in RAM, written only on the flasher's Save
    settings_compact();                  // log back to one slot: the erase runs here,
                                         // before core 1 (USB) starts
    rl_usb_flags = settings.flags;
    vol_init(settings.volume, hal_millis());   // pushed to the card at persona boot
    // Board-revision gate: the image says which board it needs (RLVR fmt 2;
    // rl_mkflash writes 1.1), and the boot flash's JEDEC id says which board
    // this is (W25Q128 = 1.0, W25Q256 = 1.1). A PSRAM image on the SDRAM
    // board would drive the wrong balls and boot mute. The firmware refuses
    // it, keeps USB up so the flasher can write a matching image, and shows
    // the error on the LED. An unknown flash id or an image without the
    // field skips the gate, so images without the field still boot.
    uint16_t hw_min = 0, hw_rev = board_rev_from_jedec(hal_flash_jedec_id());
    // Firmware CRC first: a corrupt image boots no persona and shows SOS on
    // the LED, USB stays up so the flasher can read the same verdict and
    // reflash. (About 6 ms for a 64 KB image, XIP-read bound.)
    uint64_t t_crc = hal_time_us();
    uint32_t fw_len = (uint32_t)(__flash_binary_end - __flash_binary_start);
    uint32_t crc_got;
    int fw_rc = rl_fw_verify(__flash_binary_start, rl_fw_trailer.len, &rl_fw_trailer, fw_len, &crc_got);
    if (fw_rc == RL_FW_OK)
        fw_rc = rl_fw_verify_ext((const uint8_t *)XIP_BASE, &rl_fw_ext, (uint32_t)__flash_ext_start - XIP_BASE,
                                 (uint32_t)(__flash_ext_end - __flash_ext_start));
    fw_ok = fw_rc == RL_FW_OK;
    fw_check_diag[0] = (uint32_t)fw_rc;
    fw_check_diag[1] = crc_got;
    fw_check_diag[2] = (uint32_t)(hal_time_us() - t_crc);
    int manifest_ok = 0;
    if (fw_rc != RL_FW_OK)
        status_fw_corrupt();
    else
        manifest_ok = (rl_manifest_load() == 0);
    if (manifest_ok) {
        hw_min = rl_manifest_min_hw();
        if (hw_min && hw_rev && hw_rev < hw_min) {
            status_hw_mismatch();
            manifest_ok = 0;
        }
    }
    // The RL SysEx filter is installed whether or not a persona can boot:
    // the flasher's BOOTSEL doorbell (0x02) must work from the firmware-
    // corrupt and board-mismatch states, or the only way out is the button.
    // With no manifest the select
    // op finds no name and the volume ops have nothing to push: harmless.
    midi_merge_set_sysex_filter(psel_sysex_filter);
    psel_set_bank_info(bank_info);
    psel_set_bat_cmd(bat_cmd);
    psel_set_diag_cmd(diag_cmd);
    psel_set_keys_cmd(keys_cmd);
    midi_merge_set_tap(midi_tap);
    midi_merge_set_sysex_post(synthdef_post);   // a reset from the music: the synth defaults again
    if (manifest_ok && psel_init() > 0) {
        have_card = 1;
        persona_set_confirmed_hook(save_persona_confirmed);
        // start where we left off, if that persona is still in the manifest
        for (int i = 0; settings.last_persona[0] && i < rl_manifest_count(); i++)
            if (strncmp(rl_manifest_persona(i)->name, settings.last_persona, 8) == 0) {
                psel_set(i);
                break;
            }
        start_modes();                          // unless the user's start value says Beep / DMXOPL
        boot_current();
    }

    usb_core1_start();                   // TinyUSB on core 1 from here on
    usb_up = 1;
    while (1) {
        // worst-case section times (SWD diag): pump, merge, link, status
        uint64_t t0 = hal_time_us();
        hal_midi_pump();
        uint64_t t1 = hal_time_us();
        midi_merge_poll();
        if (running >= 0 && psel_kind(running) == PSEL_KIND_OPL3) {
            for (int n = 0; n < 32 && midi_merge_poll(); n++) { }
            if (psel_bank()) opl3_dmx_tick(); else opl3_ctl_tick();
        }
        if (running >= 0 && psel_kind(running) == PSEL_KIND_AWE32) {
            for (int n = 0; n < 32 && midi_merge_poll(); n++) { }
            awe_ctl_tick();
        }
        uint64_t t2 = hal_time_us();

        if (have_card) {
            // link service: drain the DMA ring through the demux every pass
            // (audio packets go to USB from inside the feed), then
            // telemetry supervision (nonblocking) + persona switching
            link_drain();
            uint64_t t3 = hal_time_us();
            status_poll();
            capture_info();
            usb_audio_watch();
            synth_ctl_tick(hal_millis());
            display_tick(hal_millis());
            if (synthdef_take_led()) status_led_refresh();
            bat_run();
            diag_run();
            keys_run();
            mu_keys_run();
            if (!usb_audio_streaming) fb01_bat_poll(hal_millis());   // the idle save: not under USB audio (above, boot_current)
            status_led_tick(hal_millis());
            {   // DAC volume idle auto-save (volume.h: never on the change itself)
                static uint32_t midi_seen, last_midi_ms;
                uint32_t n = midi_merge_bytes_in(), now = hal_millis();
                if (n != midi_seen) { midi_seen = n; last_midi_ms = now; }
                if (save_due && now - save_due_ms >= PERSONA_SAVE_DELAY_MS) {
                    save_due = 0;
                    save_persona(save_name);
                }
                if (synthdef_take_save() || vol_save_due(now, last_midi_ms, usb_audio_streaming)) {
                    // the synth defaults: on the flasher's Save only (synthdef.h)
                    settings.volume = vol_get();
                    if (settings_save(&settings) == 0) vol_saved();
                }
                // A full settings log: erase and rewrite only while neither
                // USB audio nor MIDI would notice the ~50 ms stall.
                settings_service(usb_audio_streaming || now - last_midi_ms < VOL_SAVE_MIDI_QUIET_MS);
            }
            uint64_t t4 = hal_time_us();
            // pass-period histogram (time since the previous pass began)
            {
                static uint64_t prev;
                // after a persona switch: drop the max, and measure neither the
                // pass that ran the boot nor the one after it (its period spans the boot)
                if (loop_hist_rearm) { loop_hist_rearm--; loop_hist[3] = 0; prev = 0; }
                if (prev) {
                    uint32_t per = (uint32_t)(t0 - prev);
                    if (per > 1000) loop_hist[0]++;
                    if (per > 2000) loop_hist[1]++;
                    if (per > 4000) loop_hist[2]++;
                    if (per > loop_hist[3]) loop_hist[3] = per;
                }
                prev = t0;
                loop_passes++;
            }
            if (t1 - t0 > loop_max[0]) loop_max[0] = (uint32_t)(t1 - t0);
            if (t2 - t1 > loop_max[1]) loop_max[1] = (uint32_t)(t2 - t1);
            if (t3 - t2 > loop_max[2]) loop_max[2] = (uint32_t)(t3 - t2);
            if (t4 - t3 > loop_max[3]) loop_max[3] = (uint32_t)(t4 - t3);

            // button (active low on the pulled-up GP26): a short press cycles;
            // a long one (PSEL_LONG_MS) switches the BeepBlaster's Beep mode
            // or goes to the OPL3's next bank (live), and cycles on any other
            // persona. A SysEx direct-select in the same tick wins over the
            // button.
            int want = -1;
            int btn = psel_button(!hal_persona_sw(), hal_millis());
            if (btn == PSEL_BTN_LONG) {
                want = psel_toggle_beep();
                if (want < 0 && running >= 0 && psel_kind(running) == PSEL_KIND_OPL3) {
                    int b = psel_bank() + 1;
                    while (b <= PSEL_BANK_MAX && !bank_ok(b)) b++;
                    opl3_switch(b);            // past the last: the default one
                    btn = PSEL_BTN_NONE;
                }
            }
            if (btn == PSEL_BTN_SHORT || (btn == PSEL_BTN_LONG && want < 0)) {
                want = psel_advance();
                start_modes();
            }
            int req = psel_take_pending();
            int req_mode = psel_take_pending_mode();
            if (req >= 0 && req == running) {
                // runs already: the switch only. The OPL3's bank changes live,
                // Beep mode with a new boot.
                want = -1;
                if (psel_kind(req) == PSEL_KIND_OPL3 && req_mode >= 0 && req_mode != psel_bank())
                    opl3_switch(req_mode);
                else if (psel_kind(req) == PSEL_KIND_BB_BTS && req_mode >= 0 && req_mode != psel_beep())
                    want = psel_toggle_beep();
            } else if (req >= 0) {
                want = psel_set(req);
                if (req_mode >= 1) {       // BB_Beep, OPL3_DMX, OPL3_U1..: boot it in that mode
                    psel_set_beep(1);
                    psel_set_bank(req_mode);       // each only on its own persona
                } else
                    start_modes();         // a plain name from another persona: the start value
            }
            if (want >= 0)
                boot_current();
        }
    }
}
