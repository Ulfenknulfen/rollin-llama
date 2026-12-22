// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// =============================================================================
// persona.c: full persona bring-up: mute, configure the FPGA, push the
// persona's data images over the bulk link, select, DONE, wait for the
// card's boot_done via telemetry, unmute.
//
// Audio-pop discipline: XSMT stays muted from the moment reconfiguration
// starts until the persona reports boot_done (telemetry payload[37] bit 0).
// =============================================================================
#include "persona.h"
#include "flash_layout.h"
#include "fpga_config.h"
#include "bulk_push.h"
#include "telemetry.h"
#include "link_rx.h"
#include "midi_merge.h"
#include "volume.h"
#include "synthdef.h"
#include "persona_select.h"
#include "rl_hal.h"

// Boot-stage trace for the sim/rp2040 tests only (-DRL_SIM_TRACE); the
// card has g_boot_diag over SWD instead.
#ifdef RL_SIM_TRACE
#include <stdio.h>
#define BOOT_TRACE(...) do { printf("fw: boot "); printf(__VA_ARGS__); printf(" @%ums\n", (unsigned)hal_millis()); } while (0)
#else
#define BOOT_TRACE(...) do { } while (0)
#endif

// Bring-up diagnostic, readable over SWD like g_cfg_diag:
//   [0] ms in the image-push loop  [1] bytes pushed  [2] ms in flash reads
//   [3:4] the hash actually reported, when it did not match
volatile uint32_t g_push_diag[5];

// Boot phase decomposition, readable over SWD after any persona switch:
// hal_millis() at [0] entry, [1] config done, [2] push done, [3] push hash
// verified, [4] boot_done seen, [5] ready-wait done (bit31 SET = it timed
// out rather than seeing the signal), [6] return. A slow switch cannot be
// broken down into phases from outside the RP2040, so this records them.
volatile uint32_t g_boot_diag[7];

// mk2 ready-probe forensics (SWD): [0] probes sent, [1] ms from first probe
// to voiced (0x80000000 = timed out), [2] non-zero audio packets seen during
// the probe phase, [3] ms the post-kill silence wait took.
volatile uint32_t g_probe_diag[4];

// mk2 post-kill silence window after the probe has voiced: this long with
// no non-zero sample in the capture stream before the unmute. 50 ms leaves
// no probe leak in the USB capture and Master Tune applied (440.7 Hz), and
// a host note landing 12 ms after the discard lifts is served.
#define QUIET_MS 50
#define CHUNK 4096        // per-chunk link framing + DMA wait is ~10 us; 1 KB chunks cost ~85 ms on the 8.7 MB cold fill

// Resident map state (persona.h). res_mask: bit i = manifest persona i's
// PSRAM data is in place and hash-proven since the RP2040 came up. A full
// cold fill sets every bit, a solo fill (RLSH) its own. solo_only: the full
// cold fill cannot match this power-up (a data slot reads blank, or it was
// tried and missed), so personas come in one at a time from their own ROMs.
// g_resident_diag (SWD): [0] full cold fills, [1] warm switches, [2] warm
// hash misses, [3] solo fills, [4] failed full or solo fills.
static uint32_t res_mask;
static int solo_only, probed, retry;
volatile uint32_t g_resident_diag[5];
int  persona_resident(void)      { return res_mask != 0; }
void persona_invalidate(void)    { res_mask = 0; solo_only = 0; probed = 0; }
int  persona_take_retry(void)    { int r = retry; retry = 0; return r; }

static int persona_index(const rl_persona_t *p)
{
    for (int q = 0; q < rl_manifest_count(); q++)
        if (rl_manifest_persona(q) == p) return q;
    return 0;
}

// An erased data slot: 256 bytes at the start and at the middle all FF (the
// web flasher's blank probe; real ROM data is never FF at both).
static int image_blank(const rl_image_t *im)
{
    static uint8_t b[256] __attribute__((aligned(4)));
    uint32_t offs[2] = { im->flash_off, (im->flash_off + im->bytes / 2) & ~0xFFu };
    for (int k = 0; k < 2; k++) {
        uint32_t n = im->bytes < sizeof b ? im->bytes : sizeof b;
        hal_flash_read(offs[k], b, n);
        for (uint32_t j = 0; j < n; j++)
            if (b[j] != 0xFF) return 0;
    }
    return 1;
}

// A volatile persona (RLRM fmt 3) anywhere in the manifest: no cold fill at
// all, every persona fills solo (its hash_cold is not made for it).
static int any_volatile(void)
{
    for (int q = 0; q < rl_manifest_count(); q++)
        if (rl_manifest_persona(q)->ps_volatile) return 1;
    return 0;
}

// p's PSRAM range overlaps q's, and they do not simply share a base (the
// MT-32 / CM-32L PCM half, which both hold the same way)
static int overlaps(const rl_persona_t *p, const rl_persona_t *q)
{
    if (p == q || !p->ps_ext_hw || !q->ps_ext_hw || p->ps_base_hw == q->ps_base_hw) return 0;
    return p->ps_base_hw < q->ps_base_hw + q->ps_ext_hw && q->ps_base_hw < p->ps_base_hw + p->ps_ext_hw;
}
// a fill of p's data happened (or failed half-way): the personas whose data
// it overlaps are no longer in place
static void drop_overlapped(const rl_persona_t *p)
{
    for (int q = 0; q < rl_manifest_count(); q++)
        if (overlaps(p, rl_manifest_persona(q))) res_mask &= ~(1u << q);
}

// Once per power-up: does every persona's PSRAM data read non-blank? If not,
// the full cold fill's hash cannot match, and trying it would only cost the
// whole fill before the solo fallback.
static int all_data_present(void)
{
    static int present;
    if (!probed) {
        present = 1;
        for (int q = 0; q < rl_manifest_count() && present; q++) {
            const rl_persona_t *pq = rl_manifest_persona(q);
            for (int i = 0; i < pq->n_images; i++)
                if (pq->images[i].hw_addr < RL_BRAM_WINDOW_HW && image_blank(&pq->images[i]))
                    { present = 0; break; }
        }
        probed = 1;
    }
    return present;
}

// Bounded by the CLOCK, not by how often the read times out. Accumulating
// the recv timeout never terminates when bytes keep arriving but never
// satisfy the condition, which is what a persona whose telemetry format does
// not match its manifest entry produces: an endless stream of well-formed
// frames of the wrong kind, and a card that hangs in bring-up with no error
// and no way out.
static int wait_boot_telemetry(uint8_t fmt, uint32_t timeout_ms)
{
    telemetry_t t;
    telemetry_reset(&t);
    uint32_t start = hal_millis();
    for (;;) {
        hal_midi_pump();
        int b = link_recv(5000);
        if (b >= 0 && telemetry_feed(&t, (uint8_t)b)) {
            const uint8_t *pl = TELEMETRY_PAYLOAD(&t);
            if (t.fmt == fmt && (pl[37] & 1))
                return 0;
        }
        if ((uint32_t)(hal_millis() - start) >= timeout_ms)
            return -1;
    }
}

// Firmware MIDI-ready gate. boot_done means "push accepted, synth CPU
// released". The persona's FIRMWARE then boots for 0.9 s (mt32 sign-on)
// to 4.1 s (sc55mk1: H8 sets SCR.RE), and notes sent before its own ready
// moment are DISCARDED on mt32/sc55mk1 (shown in simulation with
// +signon_probe; cm32l queues, mk2 is ready at 44.8 ms). Each format reports
// readiness in its telemetry:
//   0x33/0x34 mt32/cm32l, 0x35/0x36 instrumented: signon_sticky, [4] bit 1
//   0x51/0x52 sc55mk1/mk2, 0x53/0x54 instrumented, 0x56 jv880: RX-enable latch, [37] bit 1
//   0x60/0x61 gs2k: [37] bit 1, equal to boot_done (no synth firmware)
//   0x70 BB_BTS: [37] bit 1, both BeepBlaster MCUs up and settled; FB01: its
//        firmware has switched the MIDI receiver on, but see FB01_SPLASH_MS
// Any other format counts as ready at once (boot_done is its only signal).
static int wait_fw_ready(uint8_t fmt, uint32_t timeout_ms)
{
    telemetry_t t;
    telemetry_reset(&t);
    uint32_t start = hal_millis();
    for (;;) {
        hal_midi_pump();
        int b = link_recv(5000);
        if (b >= 0 && telemetry_feed(&t, (uint8_t)b) && t.fmt == fmt) {
            const uint8_t *pl = TELEMETRY_PAYLOAD(&t);
            int ready;
            switch (fmt) {
            case 0x33: case 0x34:
            case 0x35: case 0x36: ready = (pl[4]  & 2) != 0; break;
            case 0x51: case 0x52:
            case 0x53: case 0x54:
            case 0x56:                         // the JV-880 (the mk1's layout)
            case 0x60: case 0x61:
            case 0x70:            ready = (pl[37] & 2) != 0; break;
            default:              ready = 1;                 break;
            }
            if (ready)
                return 0;
        }
        if ((uint32_t)(hal_millis() - start) >= timeout_ms)
            return -1;
    }
}

// Read the receiver's running content hash. Valid between the last image chunk
// and DONE: the FPGA latches it at every frame end (CS rising), and while
// boot_done is low the telemetry hash field carries it instead of the audio
// hash — the core has not started, so that field is dead anyway.
//
// The receive path MUST be drained first. Telemetry free-runs, so by the time
// the push finishes the buffer holds a queue of frames captured before and
// during it — all reporting the pre-push counters. Parsing "the next frame"
// returns one of those, and waiting for two identical frames does not help:
// a queue of identical idle frames satisfies that too. So: flush everything
// received so far (the demux queue and the raw link bytes behind it; audio
// packets stream continuously, so the link never idles and there is no gap
// to drain to), then take the first frame built afterwards.
static int read_push_hash(uint8_t fmt, uint32_t timeout_ms, uint64_t *out)
{
    link_rx_flush();
    telemetry_t t;
    telemetry_reset(&t);
    uint32_t start = hal_millis();
    for (;;) {
        hal_midi_pump();
        int b = link_recv(5000);
        if (b >= 0 && telemetry_feed(&t, (uint8_t)b)) {
            const uint8_t *pl = TELEMETRY_PAYLOAD(&t);
            if (t.fmt == fmt && !(pl[37] & 1)) {
                uint64_t v = 0;
                for (int i = 7; i >= 0; i--) v = (v << 8) | pl[9 + i];
                *out = v;
                return 0;
            }
        }
        if ((uint32_t)(hal_millis() - start) >= timeout_ms)
            return -1;
    }
}

// One image, flash -> link. Two buffers, 4-aligned so hal_bulk_block will
// take them: the CPU reads the NEXT chunk out of flash while the DMA sends
// this one. Run back to back, the two phases add up: 453 ms of flash read
// plus 749 ms of feeding, 3.09 MB/s on a link whose slower half runs at
// 4.96 MB/s.
static void push_image(const rl_image_t *im)
{
    static uint8_t buf[2][CHUNK] __attribute__((aligned(4)));
    int cur = 0;
    // One frame PER CHUNK (not per image): the link has no flow control
    // and an rx fifo overrun drops a halfword silently. Re-anchoring the
    // write address every chunk bounds any hole to the tail of one chunk
    // instead of leaving stale bytes at arbitrary later addresses, and
    // gives every chunk a fresh header resync. A 600 ns pacing floor gives
    // 200+ overrun drops per 16 MB push on hardware, so bulk_link.pio also
    // paces wider than that.
    uint32_t n0 = im->bytes < CHUNK ? im->bytes : CHUNK;
    uint32_t t_rd0 = hal_millis();
    hal_flash_read(im->flash_off, buf[cur], n0);      // prime the pipeline
    g_push_diag[2] += hal_millis() - t_rd0;

    for (uint32_t off = 0; off < im->bytes; off += CHUNK) {
        uint32_t n    = (im->bytes - off < CHUNK) ? (im->bytes - off) : CHUNK;
        uint32_t next = off + CHUNK;

        // starts the DMA and returns; the frame is closed by bulk_stream_end
        bulk_stream_begin(im->hw_addr + off / 2);
        bulk_stream(buf[cur], n);

        if (next < im->bytes) {                       // ...overlap the read
            uint32_t nn = (im->bytes - next < CHUNK) ? (im->bytes - next) : CHUNK;
            uint32_t t_rd = hal_millis();
            hal_flash_read(im->flash_off + next, buf[cur ^ 1], nn);
            g_push_diag[2] += hal_millis() - t_rd;
        }
        bulk_stream_end();                            // waits for the DMA
        g_push_diag[1] += n;
        cur ^= 1;
        hal_midi_pump();                              // boot discard is on
    }
}

// The PSRAM base register (rl_bulk_rx, 64 K-halfword units). Ordered with
// the data through the receiver's fifo: everything after it lands base up.
/* Cold-fill dedup (RLRM fmt 2): image i of persona q was already sent by an
 * earlier image of the fill — same flash bytes to the same physical PSRAM
 * address. The MT-32 and CM-32L share a base and the CM-32L's PCM lower
 * half IS the MT-32 PCM (one flash copy), so that half goes over the link
 * once. rl_mkflash's hash_cold models the same rule. A no-op for images
 * whose personas all have their own base (fmt 1). */
static int fill_dup(int q, int i)
{
    const rl_persona_t *pq = rl_manifest_persona(q);
    const rl_image_t *a = &pq->images[i];
    uint32_t pa = (pq->ps_base_hw + a->hw_addr) & 0x7FFFFFu;
    for (int r = 0; r <= q; r++) {
        const rl_persona_t *pr = rl_manifest_persona(r);
        int n = (r == q) ? i : pr->n_images;
        for (int j = 0; j < n; j++) {
            const rl_image_t *b = &pr->images[j];
            if (b->hw_addr < RL_BRAM_WINDOW_HW && b->flash_off == a->flash_off &&
                b->bytes == a->bytes && ((pr->ps_base_hw + b->hw_addr) & 0x7FFFFFu) == pa)
                return 1;
        }
    }
    return 0;
}

static int has_psram(const rl_persona_t *p)
{
    for (int i = 0; i < p->n_images; i++)
        if (p->images[i].hw_addr < RL_BRAM_WINDOW_HW) return 1;
    return 0;
}
static void push_base(uint32_t base_hw)
{
    bulk_write_halfword(RL_BASE_REG_HW, (uint16_t)(base_hw >> RL_BASE_UNIT_SHIFT));
}

static void (*confirmed_hook)(const rl_persona_t *p);
void persona_set_confirmed_hook(void (*fn)(const rl_persona_t *p)) { confirmed_hook = fn; }

static uint16_t sel_bits;              // persona.h
void persona_set_sel_bits(uint16_t bits) { sel_bits = bits; }

// A persona whose record has a BRAM image but no expected hash (FB01: its ROM
// exists in two versions, so the image builder cannot know it). The web
// flasher has checked the ROM against its SHA-1; what is left is the link, so
// the hash the card must report is made here from the flash itself, as
// rl_mkflash.py push_hash does.
static int own_hash(const rl_persona_t *p)
{
    return p->n_images && !p->push_hash && p->ps_base_valid && !has_psram(p);
}
// An image of the board's own after the persona's (the FB-01's battery RAM,
// fb01_bat.h): pushed behind them and in the hash.
static int (*extra_image)(const rl_persona_t *p, rl_image_t *im);
void persona_set_extra_image(int (*fn)(const rl_persona_t *p, rl_image_t *im)) { extra_image = fn; }

static uint64_t flash_hash(const rl_persona_t *p, const rl_image_t *extra)
{
    static uint8_t b[256] __attribute__((aligned(4)));
    uint64_t h = 0;
    uint16_t seq = 0;
    for (int i = 0; i < p->n_images + (extra != 0); i++) {
        const rl_image_t *im = i < p->n_images ? &p->images[i] : extra;
        for (uint32_t off = 0; off < im->bytes; off += sizeof b) {
            hal_flash_read(im->flash_off + off, b, sizeof b);
            for (unsigned j = 0; j < sizeof b; j += 2) {
                uint64_t v = ((uint64_t)(im->hw_addr + (off + j) / 2) << 16) + (uint32_t)(b[j + 1] << 8 | b[j]) + seq++;
                h = (h << 1 | h >> 63) ^ v;
            }
        }
    }
    return h;
}

// The FB-01 shows "FB-01 ready !!!" for 3.1 s after power-up and then throws away
// all the MIDI that came meanwhile. Its firmware does that with a counted loop,
// v2.06 and v2.09 alike; both are done 3375 ms after boot_done (sim/fb01).
#define FB01_SPLASH_MS 3450

persona_status_t persona_boot(const rl_persona_t *p)
{
    hal_mute(1);
    g_boot_diag[0] = hal_millis();
    for (int i = 1; i < 7; i++) g_boot_diag[i] = 0;
    // Boot discard: keep pumping and PARSING every MIDI source
    // for the whole bring-up — FIFOs never overflow, hosts never back up,
    // framing stays aligned — but deliver nothing until firmware-ready.
    midi_merge_set_discard(1);

    fpga_cfg_status_t cs = fpga_configure(p->bit_off, p->bit_bytes,
                                          p->bit_codec, p->bit_raw_bytes);
    if (cs != FPGA_CFG_OK)
        { midi_merge_set_discard(0); return PERSONA_ERR_CONFIG; }
    g_boot_diag[1] = hal_millis();
    BOOT_TRACE("configured");

    // The fabric holds the bulk-link drain in reset for ~7.1 ms after DONE
    // (rl_clkgen 2^18 reset stretcher + 271 us SDRAM init); pushing into that
    // window silently drops everything past the rx fifo's 64 halfwords and
    // leaves a damaged region at the head of image 0. The sim testbench
    // waits 12 ms for the same reason. 15 ms bounds the whole window with
    // margin.
    hal_sleep_us(15000);

    g_push_diag[0] = g_push_diag[1] = g_push_diag[2] = 0;
    g_push_diag[3] = g_push_diag[4] = 0;
    uint32_t t_push = hal_millis();
    uint64_t expect;
    enum { FILL_NONE, FILL_WARM, FILL_FULL, FILL_SOLO } mode = FILL_NONE;
    int idx = persona_index(p);
    if (own_hash(p)) {
        // no PSRAM data of its own and none sent for the others: the next
        // persona that has some fills. An empty slot has nothing to start.
        for (int i = 0; i < p->n_images; i++) {
            if (image_blank(&p->images[i])) { midi_merge_set_discard(0); return PERSONA_ERR_PUSH_HASH; }
            push_image(&p->images[i]);
        }
        rl_image_t ex;
        int have_ex = extra_image && extra_image(p, &ex);
        if (have_ex) push_image(&ex);
        expect = flash_hash(p, have_ex ? &ex : 0);
    } else if (p->ps_base_valid) {
        // Resident map: the 16 MB holds every persona's PSRAM data, each at
        // its own base (rl_bulk_rx's base register, applied by the bridge to
        // fill and run time alike). The data of a persona already in place
        // is not sent again: WARM pushes only this persona's BRAM windows.
        // Otherwise the first choice is the FULL cold fill: every persona's
        // PSRAM data in manifest order, through THIS persona's bitstream
        // (every top forwards non-window addresses to the PSRAM), a shared
        // image once (fill_dup). Its hash covers all five ROM sets, so with
        // any of them missing (a user who owns only some of the originals)
        // it cannot match: then, and after a full fill that missed, SOLO
        // fills this persona's own data only, against its RLSH hash. The
        // register writes are ordinary payload halfwords (rl_mkflash hashes
        // them too).
        if (res_mask & (1u << idx))
            mode = FILL_WARM;
        else if (p->solo_valid && (solo_only || any_volatile() || !all_data_present()))
            mode = FILL_SOLO;
        else
            mode = FILL_FULL;
        if (mode == FILL_FULL) {
            for (int q = 0; q < rl_manifest_count(); q++) {
                const rl_persona_t *pq = rl_manifest_persona(q);
                // a persona with no PSRAM data (BB_BTS, OPL3: their
                // firmware is in the bitstream) adds nothing to the fill,
                // not even its base write (rl_mkflash.py resident_map)
                if (!has_psram(pq)) continue;
                push_base(pq->ps_base_hw);
                for (int i = 0; i < pq->n_images; i++)
                    if (pq->images[i].hw_addr < RL_BRAM_WINDOW_HW && !fill_dup(q, i))
                        push_image(&pq->images[i]);   // (RL_FW_TABLE_HW is above the window: never pushed)
            }
        } else if (mode == FILL_SOLO) {
            push_base(p->ps_base_hw);
            for (int i = 0; i < p->n_images; i++)
                if (p->images[i].hw_addr < RL_BRAM_WINDOW_HW) push_image(&p->images[i]);
        }
        push_base(p->ps_base_hw);
        for (int i = 0; i < p->n_images; i++)
            if (p->images[i].hw_addr >= RL_BRAM_WINDOW_HW && p->images[i].hw_addr != RL_FW_TABLE_HW) push_image(&p->images[i]);
        expect = mode == FILL_WARM ? p->hash_warm : mode == FILL_SOLO ? p->hash_solo : p->hash_cold;
    } else {
        for (int i = 0; i < p->n_images; i++)
            if (p->images[i].hw_addr != RL_FW_TABLE_HW) push_image(&p->images[i]);
        expect = p->push_hash;
    }
    g_push_diag[0] = hal_millis() - t_push;
    g_boot_diag[2] = hal_millis();
    BOOT_TRACE("pushed %u bytes (%s)", (unsigned)g_push_diag[1],
               mode == FILL_WARM ? "warm" : mode == FILL_FULL ? "cold" : mode == FILL_SOLO ? "solo" : "full");

    // Content check BEFORE the select write and DONE: the select write would
    // fold into the hash, and checking first gives one expected value per
    // persona whatever sel_val the record holds (0x0010 in the Roland
    // personas' flash records, 0x0000 in the sim tests). expect == 0 means the flash image has no
    // RLPH table.
    if (expect) {
        uint64_t got = 0;
        int rc = read_push_hash(p->telem_fmt, 500, &got);
        BOOT_TRACE("push hash rc=%d match=%d", rc, got == expect);
        if (rc || got != expect) {
            g_push_diag[3] = (uint32_t)got;
            g_push_diag[4] = (uint32_t)(got >> 32);
            if (mode == FILL_WARM) {
                // the map may be gone: one retry refills (full or solo, as above)
                res_mask = 0; retry = 1; g_resident_diag[2]++;
            } else if (mode == FILL_FULL) {
                // what the fill left in the PSRAM is unknown. With solo hashes
                // the retry fills this persona alone, and so does every later
                // switch until the next power-up.
                res_mask = 0; g_resident_diag[4]++;
                if (p->solo_valid) { solo_only = 1; retry = 1; }
            } else if (mode == FILL_SOLO) {
                // this persona's own data is wrong or missing; personas
                // sharing its base (the MT-32 / CM-32L PCM half) may have
                // had bytes overwritten by the failed push
                for (int q = 0; q < rl_manifest_count(); q++)
                    if (rl_manifest_persona(q)->ps_base_hw == p->ps_base_hw) res_mask &= ~(1u << q);
                drop_overlapped(p);
                g_resident_diag[4]++;
            }
            { midi_merge_set_discard(0); return PERSONA_ERR_PUSH_HASH; }
        }
    }
    if (mode == FILL_WARM)      g_resident_diag[1]++;
    else if (mode == FILL_FULL) { res_mask = (1u << rl_manifest_count()) - 1u; g_resident_diag[0]++; }
    else if (mode == FILL_SOLO) { drop_overlapped(p); res_mask |= 1u << idx; g_resident_diag[3]++; }

    // the board's own image of a resident-map persona (the JV-880's NVRAM
    // battery): after the content check, so the tables' hashes stay those of
    // the ROM data alone
    if (p->ps_base_valid && !own_hash(p) && extra_image) {
        rl_image_t ex;
        if (extra_image(p, &ex)) push_image(&ex);
    }

    g_boot_diag[3] = hal_millis();
    bulk_write_halfword(p->sel_hw, (uint16_t)(p->sel_val | sel_bits));
    bulk_done();
    vol_push();                        // DAC volume register, after DONE (not in the push hash)
    synthdef_stage_push(psel_kind(idx));   // vintage output stage: this synth's switch, same path

    if (wait_boot_telemetry(p->telem_fmt, 2000))
        { BOOT_TRACE("boot_done TIMEOUT"); midi_merge_set_discard(0); return PERSONA_ERR_BOOT_TIMEOUT; }

    g_boot_diag[4] = hal_millis();
    BOOT_TRACE("boot_done");
    // Hold here (LED stays in the bring-up blink, MIDI drain stays parked)
    // until the persona's FIRMWARE is actually serving MIDI. The 50 ms
    // margin covers the mk1's serve edge, measured somewhere in RE+0..42 ms.
    // A timeout falls through rather than bricking the switch: a persona
    // whose ready bit never comes still comes up, and its LED then means
    // only "push done".
    int ready = wait_fw_ready(p->telem_fmt, 10000) == 0;
    if (ready && own_hash(p))              // FB01, the only persona with that
        while ((uint32_t)(hal_millis() - g_boot_diag[4]) < FB01_SPLASH_MS) {
            hal_midi_pump();
            link_rx_service();
            hal_sleep_us(1000);
        }
    // The confirmed hook only notes the persona; the firmware writes the
    // settings later from its main loop (tierb/main.c save_persona_confirmed:
    // a flash write in this window left the sc55mk1 with a low-frequency
    // rumble). The sleep below holds the 50 ms post-ready margin.
    uint32_t t_margin = hal_millis();
    if (confirmed_hook) confirmed_hook(p);
    if (ready) {
        g_boot_diag[5] = t_margin;
        BOOT_TRACE("fw ready");
        uint32_t spent = hal_millis() - t_margin;
        if (spent < 50) hal_sleep_us((50 - spent) * 1000);
    } else {
        g_boot_diag[5] = hal_millis() | 0x80000000u;   // TIMED OUT
        BOOT_TRACE("fw ready TIMEOUT");
    }

    // The mk2 needs a GS Reset before it is in tune.
    //
    // A real SC-55mk2 keeps its system parameters — Master Tune among them — in
    // battery-backed memory. The core sweeps its SRAM to zero before releasing
    // the CPUs, so from a cold start Master Tune sits off-centre and EVERY note
    // is flat by roughly a semitone, with tempo untouched. Sending the tune
    // by hand corrects the pitch at once; other SC-55 emulations show the
    // same cold-boot behaviour. It goes out while still muted, so it is
    // never audible.
    //
    // Live mode only (sel bit 4, which rl_mkflash sets for the SC-55s). The
    // simulation tests boot with sel 0x0000 (acceptance mode) and compare
    // audio against goldens rendered from the same cold, zeroed state; a
    // tune write would break that comparison.
    if (p->needs_gs_reset && (p->sel_val & 0x0010)) {
        // A targeted Master Tune DT1, not a full GS Reset. The SRAM sweep
        // leaves Master Tune zeroed and the mk2 plays a semitone flat; a GS
        // Reset fixes that but costs ~4.65 s of SM digestion, most of the
        // mk2 switch time. An SRAM final-state diff shows everything else
        // the reset writes beyond cold init is part flags and order tables
        // with no audible effect. The SM applies a DT1 in milliseconds.
        static const uint8_t gs_reset[] = {
            0xF0, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x00,
            0x00, 0x04, 0x00, 0x00, 0x3C, 0xF7
        };
        // On the mk2 the DT1 goes out AFTER the probe has voiced (below),
        // not here: a DT1 landing in the SM's early boot costs ~200 ms of
        // digestion before the first note. The mk1 serves it at once and
        // gets it here.
        int dt1_now = (p->telem_fmt != 0x52 && p->telem_fmt != 0x54);
        if (dt1_now)
            for (unsigned i = 0; i < sizeof gs_reset; i++)
                hal_uart_send(gs_reset[i]);
        // No passive bus event marks when the mk2's SM can play (intake
        // never stalls; the SM PC never leaves its main loop), so ready is
        // probed by its definition: the synth audibly voicing. Send a probe
        // note (inaudible, still muted) and watch the capture stream for a
        // non-zero sample (below); the first probe that shows one is the
        // ready moment. This waits as long as the SM needs, however fast it
        // runs.
        // Formats 0x52 and 0x54 (mk2) only: on the mk1 the loop would burn
        // its full 10 s timeout on every switch. The mk1 serves the DT1
        // at once; 10 ms is all it needs.
        if (p->telem_fmt != 0x52 && p->telem_fmt != 0x54) {
            hal_sleep_us(10000);           // DT1 digestion
        } else {
            // The SM's rx-enable fires early in its own boot, so unmuting
            // on it or on a fixed delay leaves an audible gap before the
            // first notes play. The probe waits as long as the SM needs,
            // typically a few hundred ms.
            static const uint8_t probe_on[]  = { 0x90, 0x3C, 0x40 };
            static const uint8_t probe_off[] = { 0x80, 0x3C, 0x00 };
            // Voiced = the CAPTURE STREAM carries a non-zero sample: that
            // stream is the DAC-bound audio itself (post-saturation), so
            // this is audibility with ~1 ms latency. The telemetry nz
            // counter does not work here: on hardware it counts raw
            // pre-saturation engine activity and never rests, so the first
            // fresh frame would look "voiced" before any probe was digested
            // and the probe would escape the kill.
            // Probe DRY: the channel's reverb send (CC 91, default 40) would
            // otherwise ring ~1 s after the kill and past the unmute; All
            // Sound Off cuts the voice, not the reverb tail. Restored after
            // the kill.
            static const uint8_t rev_off[] = { 0xB0, 91, 0 };
            static const uint8_t rev_dflt[] = { 0xB0, 91, 40 };
            for (unsigned i = 0; i < sizeof rev_off; i++)
                hal_uart_send(rev_off[i]);
            uint32_t base_nz, nz, pkts;
            link_rx_service();
            link_rx_audio_pkts(&pkts, &base_nz);
            int voiced = 0;
            uint32_t start = hal_millis(), last_probe = hal_millis() - 100;
            g_probe_diag[0] = 0; g_probe_diag[1] = 0x80000000u; g_probe_diag[2] = 0;
            while (!voiced && (uint32_t)(hal_millis() - start) < 10000) {
                hal_midi_pump();
                if ((uint32_t)(hal_millis() - last_probe) >= 100) {
                    for (unsigned i = 0; i < sizeof probe_on; i++)
                        hal_uart_send(probe_on[i]);
                    last_probe = hal_millis();
                    g_probe_diag[0]++;
                }
                link_rx_service();
                link_rx_audio_pkts(&pkts, &nz);
                if (nz != base_nz) { voiced = 1; g_probe_diag[1] = hal_millis() - start; }
                g_probe_diag[2] = nz - base_nz;
            }
            // Probe notes STACK: the synth firmware allocates one voice per
            // note-on and needs one off per on, so a lone off would release
            // one of N stacked probes and the rest would sound as a middle C
            // after the unmute. Kill the key outright: All Sound Off cuts
            // with no release tail, All Notes Off covers any deferred ons.
            static const uint8_t probe_kill[] = { 0xB0, 120, 0,
                                                  0xB0, 123, 0 };
            for (unsigned i = 0; i < sizeof probe_off; i++)
                hal_uart_send(probe_off[i]);
            for (unsigned i = 0; i < sizeof probe_kill; i++)
                hal_uart_send(probe_kill[i]);
            for (unsigned i = 0; i < sizeof rev_dflt; i++)
                hal_uart_send(rev_dflt[i]);
            if (!dt1_now)                       // Master Tune, now that the SM voices
                for (unsigned i = 0; i < sizeof gs_reset; i++)
                    hal_uart_send(gs_reset[i]);
            // Then require digital silence at the DAC before the mute
            // lifts: QUIET_MS of audio packets with no non-zero sample means
            // the kill has been acted on and nothing deferred is sounding.
            // Bounded so a stream-less bitstream still unmutes.
            {
                uint32_t t0 = hal_millis(), t_quiet = hal_millis(), last_nz;
                link_rx_audio_pkts(&pkts, &last_nz);
                for (;;) {
                    hal_midi_pump();
                    link_rx_service();
                    link_rx_audio_pkts(&pkts, &nz);
                    if (nz != last_nz) { last_nz = nz; t_quiet = hal_millis(); }
                    if ((uint32_t)(hal_millis() - t_quiet) >= QUIET_MS) break;
                    if ((uint32_t)(hal_millis() - t0) >= 1500) break;
                    hal_sleep_us(1000);
                }
                g_probe_diag[3] = hal_millis() - t0;
            }
            // a probe timeout falls through like the other ready waits: a
            // bitstream with no capture stream must not brick the switch
        }
    }

    midi_merge_set_discard(0);
    g_boot_diag[6] = hal_millis();
    hal_mute(0);
    return PERSONA_OK;
}
