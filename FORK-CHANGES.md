# Fork-only changes

Changes kept in this fork (`main`; developed in `display` up to 2.5) that are **not** meant for
a pull request to [eivindbohler/rollin-llama](https://github.com/eivindbohler/rollin-llama).
Newest first. Each entry names the commit, what changed and why.


## 2026-12-27 — persona switch: the review of PR #20

- The replay goes to its own queue (MIDI_SRC_REPLAY, here 2048 bytes:
  the synth defaults first, then the music's state), which the merge empties
  before any live source; live music can no longer overtake it.
- The tap also runs during a persona boot: those messages are dropped, but
  midi_state keeps them (a new song's reset and setup).
- midi_merge_tap_origin(): midi_state keeps only the music's messages, not
  the board's own (the replay itself, the synth defaults); the display and
  the FB-01's battery see what reaches the persona, as before. Upstream (#20)
  the injected messages are simply not tapped; the fork needs them on the
  display.
- unit_midistate_merge.c: midi_state.c with the real midi_merge.c.
## 2026-12-24 — 2.5.1

- The firmware's second slot (below) in `main`, after a test on the board.
- Web Llamero: the line of counters under the MU50's display is gone (core
  speed, frames without sound, lost MIDI bytes, program fetches). It was for
  finding the MU50's stutters and hung notes. The firmware still answers
  SysEx 14 with the card's last telemetry frame.
- Version 2.5.1 for firmware, Web Llamero, WebLlamero.exe and ROLLIN.COM.

## 2026-12-24 — Firmware: a second slot for the persona drivers

- The 128 KB slot was full (392 bytes free). The AWE32's, OPL3's and GS2K's
  drivers with their tables now lie in a second slot, 256 KB at 0x050000 (part
  of the old mt32 bitstream slot, empty since the MT-32 runs on the CM-32L's
  bitstream), and run there in place, out of the same flash and cache.
- Size (gcc 13.2.1): 130,680 -> 75,564 bytes in the first slot, 55,508 free;
  55,488 bytes in the second, 206,656 free.
- `fw/rp2040/tierb/flash_ext.ld`: which files go there. Only code that runs
  while a persona does. Boot, USB, LED, settings and the way into BOOTSEL stay
  in the first slot.
- The first slot names the second's place, length and CRC-32 (`rl_fw_ext_t`,
  fw_check.h) under its own CRC, so both must come from one build. If the second
  is missing, damaged or old: red SOS, no persona, USB and BOOTSEL work.
- `rl_tierb.bin` holds both (a gap between them), `rl_mkflash.py` puts both
  into the UF2s, `rl_manifest_check.py` and Web Llamero check both. One file to
  flash, as before. ROMs and settings stay.
- Web Llamero before this flashes such a UF2 correctly, but checks only the
  first slot.

## 2026-12-24 — 2.5: `display` becomes `main`

- `main` is now what `display` was: the beta line 1.2.1B2 with the displays
  in Web Llamero, the FB-01, MU50 (in place of the SC-55 mk1) and AWE32
  personas, the LED settings and the FB-01's battery, on top of 1.2.0_RC1.
  main's own commits since the split (persona-switch state, the 48-tap
  resampler, GS2K fixes, the fork log) were already in `display`; the merge
  changed no file.
- One version for everything: 2.5 (firmware release, Web Llamero and
  WebLlamero.exe, ROLLIN.COM); before, the firmware was 1.2.x and Web Llamero 2.1.
- Persona order (button, Web Llamero's persona buttons and synth-default
  tabs, ROLLIN's help): mt32, cm32l, awe32, mu50, sc55mk2, gs2k, BB_BTS,
  FB01, OPL3. The synth tabs carry the persona buttons' names (BB_BTS).
- Web Llamero: the persona buttons and the synth tabs a little narrower, so
  the nine fit one row on a desktop screen; the output-stage text without the
  SC-55 mk1.
- README: screenshots of Web Llamero (`screenshots/`, taken with a simulated
  board) and why the MT-32 runs ROM 2.07 (no Exc. Buffer overflow, display
  texts kept).
- README: the BeepBlaster is Ulfenknulfen's own board and firmware; parts of
  the firmware are based on Daniel Lehenbauer's arduino-midi-sound-module.
- README: a warning at the very top: the whole fork is for hardware
  revision 1.1 only.

## 2026-12-24 — Creative AWE32 (EMU8000) as the ninth persona

- Commits: `AWE32: ...` (driver, bank converter, fixed-point model, HDL,
  card core and top, firmware, tools).
- FPGA (new bitstream `awe32_card.bit`, build/awe32): `hdl/awe32`.
  `emu8k_voice` (32 voices: B-spline interpolation, Chamberlin filter,
  envelopes, LFOs, the ISA volume slot), `emu8k_fxu` (reverb rooms and echo,
  chorus, bass/treble shelves, level), both bit-exact against
  `sim/awe32/emu8k_fx.c`; the MU50's wave cache. `awe32_card`: PSRAM ROM at
  hw 0, RAM at 0x080000, a 2048-deep register-write queue at boot-link window
  0x700000 (halfword pairs {port, hi, cmd}, data), the effect set-up at
  0x710000. `rl_top_awe32`: the MU50's clocks (44.1 kHz), telemetry fmt 0x41.
- The MIDI side runs on the RP2040: `fw/rp2040/core/awe_drv.c` (after the
  Linux emux / emu8000 driver), `awe_ctl.c` (MIDI in, link frames out),
  `awe_fxdec.c` (which reverb/chorus/EQ preset the driver loaded, as 86Box).
  Persona kind 10, LED orange (provisional), the MIDI display.
- Firmware slot: the GS2K's synth control and main.c at -Os (were -O3 / -O2)
  so the driver fits the 128 KB slot (130,220 bytes).
- Flash/manifest v8, nine records: `awe32` bitstream 0x8D0000, sound ROM
  0xA90000 (awe32.raw without its header word), GS RAM samples 0xF60000
  (PSRAM hw 0x080000), the GM + GS bank tables 0xFD9000 (read in place,
  RLFT). PSRAM base 0x100000, volatile (over the MU50's only).
  `tools/awe/awe_images.py` makes the images from awe32.raw and the AWEB tables
  (`tools/awe/awe_mkbank`, awesfx's AWElib); `rl_mkflash.py --awe32-*` adds the
  record to a v7 data sector.
  AWE32 data never goes into a UF2: Web Llamero uploads it. Web Llamero: manifest v8 / nine records, an AWE32
  persona card: awe32.raw, SYNTHGM.SBK and SYNTHGS.SBK are converted in the
  browser (docs/awe32pack.js with awe_mkbank as WebAssembly, `make awe-wasm`;
  the same bytes as awe_images.py) and written together, as the MU2000 ROMs.
- Synth settings (synth defaults, as the other personas): bank GS/GM (the
  driver restarts with the other table), master volume, reverb and chorus
  type, bass/treble (0..11), reverb and chorus send for all parts, the LED.
  `awe_ctl_param`; synth bytes 161..174 (RL_SYNTH_BYTES 175), stored as a
  tagged "AW" block at 195 behind the MU50's (record 214 bytes, still v7).
  Upload rows named after the files. fb01_bat.c and fpga_config.c at -Os
  (firmware 130,788 bytes).
- README: nine personas (MU50 in the mk1's place, AWE32, MT-32 v2.07), LED,
  button cycle, synth defaults, ROM table. `ROLLIN.COM` knows mu50 and awe32
  (sc55mk1 gone); `Midi-Modes/`: RollinLlama_mu50.mid and RollinLlama_awe32.mid
  in place of RollinLlama_sc55mk1.mid.

## 2026-12-22 — Yamaha MU50 in place of the SC-55 mk1

- Commits: `MU50: ...` (reference, HDL, simulation), `MU50: card core, top,
  firmware, tools, Web Llamero; the mk1's place`
- Reference: `ref/mu50` (a patch to MAME f8e4e45 with logging and two
  determinism switches: the HD44780 busy flag counted in CPU cycles, MIDI
  bytes on SCI1's line at fixed times).
- FPGA (new bitstream `mu50_card.bit`, build/mu50): `hdl/mu50`. The H8/3003
  core is generated from MAME's h8.lst (`mkh8.py`); `h83003_io` (intc, ITU,
  SCI, ports, A/D, refresh) keeps MAME's event rules; `mu50_board` (ports,
  LCD's HD44780); the SWP00 (`swp00_awm` 32 AWM2 channels with a wave cache,
  `swp00_meg` the effects as microcode from `mkmeg.py`). `mu50_core` joins
  them with MAME's stream rule for the CPU-to-sample time. `mu50_card`: ROM
  cache, PSRAM hub, MIDI onto SCI1's line, battery RAM window 0x710000,
  read-out 0x718000+q, keys 0x719000. `rl_top_mu50`: VCO 903.168 MHz, sys
  64.512, PSRAM 129.024, audio 11.2896 MHz = 256 x 44.1 kHz; telemetry fmt
  0x57.
- Simulation (`sim/mu50`): every unit bit-exact against MAME; the whole MU50
  8 s with 2400 notes: every sample equal. The card core with a bridge
  stand-in: real-time pacing, battery read-out.
- Flash/manifest: record 2 is `mu50` (was `sc55mk1`): bitstream 0x3B0000,
  program ROM 0x850000 (PSRAM hw 0x200000), waves 0x1B80000 (4 MB, PSRAM hw
  0), battery 0xF48000 (64 + 4 KB). `tools/rl_mu50_sector.py` writes it into
  `build/v8-data-sector.hex` from the MU50 ROMs alone. RLRM fmt 3 (volatile
  persona: the MU50's PSRAM runs into others'; every persona fills solo).
- Firmware: kind 9 `mu50` (LED green, LCD in the display section);
  `fb01_bat` takes a descriptor (FB-01 16 KB, MU50 64 KB in four quarters,
  stored in two 32 KB pieces); the RAM is pushed after the content check; an
  empty one sets itself up.
- Web Llamero: MU50 ROMs (MAME's mu50 set, v1.05), its LCD as the glass has
  it (`docs/mu50lcd.js`: the dot cells, symbols and legends where MAME's mulcd
  puts them); the
  SC-55 mk1 is gone from the ROM list.
- MIDI into the MU50 card: the stop bit lasts its time (bytes close together
  were framing errors, "Illegal Data!" and no sound); bytes only once the
  MU50 listens (SCI1 RE and RIE), from a status byte on.
- Synth start values for the MU50 (kind 9, synthdef.c mu_par): master tune,
  volume, transpose, reverb and chorus type and return, the parts' sends, and
  its LED; XG parameter changes, again behind XG System On / GM On / GS Reset.
  Stored in the settings record as an "MU" block behind the FB01's (offset 174,
  record 194 bytes; docs/settings.js the same). Web Llamero: the MU50 tab in
  place of the SC-55 mk1's.
- Batteries (FB-01, MU50) are not saved automatically while the host takes
  USB audio: the flash write parks USB, and Windows crackled after the gap.
- MU50 effects memory: the reverb's cache 16 K words (was 1 K, as chorus and
  variation still): the PSRAM accesses of a sample 32.7 -> 22, the MEG frame
  989 -> 770 clocks average (Cl45, bit-exact); dense passages stuttered on the
  card, whose one PSRAM serves effects, samples and program code.
- psram bridge: only a burst's words go into the burst FIFO.
- MU50 AWM: at most 256 DPCM steps a sample (swp00_awm DPCM_MAX). MAME decodes
  every byte up to the stream position, from byte 1 again after each loop wrap;
  a voice reprogrammed with a loop far behind its position (Cl45: loop 73 at
  13,000) then took 150,000 clocks a frame for ~190 samples and the card went
  silent for a third of a second. Cl45: frame max 208,038 -> 2,406 clocks,
  1,251 of 2,029,322 samples differ from MAME. The benches define
  RL_DPCM_EXACT and stay bit-exact.
- MU50 AWM: the envelope's decay target is live (swp00_awm, register 0x29).
  The firmware releases a voice as decay speed (bit 7), then target ff; MAME
  ends the decay when the level meets the target, so with a sample between the
  two writes a sustaining voice (level 0, target 0) stopped at full volume for
  good: the hanging notes, at random as they hang on the sample phase. Now a
  voice that stopped moves on when the target is raised. Cl45 in MAME: 6
  voices still at full volume 10 s after the end; with the fix none. The
  benches define RL_ENV_MAME (and the model the same) and stay bit-exact.
- Why: the user drops the SC-55 mk1 (later the MT-32) for GM/XG synths; the
  MU50 is the DB50XG's sibling with a display.

## 2026-12-21 — FB01: a battery

- Commit: `FB01: a battery, its RAM kept in the board's flash`
- FPGA (bb bitstream): `rl_fb01.sv` gets a second port on its 16 KB RAM:
  halfword writes before the start (bulk 0x704000..0x705FFF) and reads while
  it runs. `fb_ram_dump.sv` (new) sends the RAM on a bulk write to 0x706000
  as 256 packets 0xAA (sync, seq, page, 64 bytes, CRC-16), through a second
  `rl_aux_mux` next to the capture and display packets.
- Firmware: `fb01_bat.c/.h` (new). Stores the RAM at 0xF40000 (16 KB, then a
  header sector "RLFB" with CRC-32, written last); only sectors that differ.
  Saves when the board switches away from the FB01, and 10 s after the last
  SysEx to it once 10 s passed without MIDI; only if SysEx went to it since
  the last save (the board's own SysEx at the start does not count).
  `persona.c` pushes the image after the ROM and hashes it with it
  (`persona_set_extra_image`). `link_rx` routes 0xAA to its own sink. SysEx
  13 <op> (0 ask, 1 save now, 2 take it out), answer 13 <op> <result>
  <stored>.
- Web Llamero: FB-01 synth defaults get a "Battery" block (state, "Store
  now", "Remove battery").
- Tests: `sim/bbtop` mode 4 pushes a pattern into the RAM before the start
  and checks a full dump (256 good packets, equal to the RAM); the audio hash
  is unchanged. `unitfb01bat` (new), `unitlink` (0xAA).
- Why: the FB-01 kept its setups and voices in battery RAM; without it every
  start was a dead battery, and software that sets up the FB-01 only once
  (or files like canyon_fb-01.mid, whose setup assumes free notes) failed.

## 2026-12-21 — LED: a picked colour looks on the board as in Web Llamero

- Files: `fw/rp2040/core/status.c` (`led_mix`), `fw/rp2040/core/rl_hal.h`,
  `fw/rp2040/tierb/hal_pico.c`, `docs/app.js`, `sim/rp2040/unit_status.c`.
- The conversion took 60 / 16 / 40 for white. Those are the levels at which red, green
  and blue look equally bright one by one; mixed they are lavender, so every
  mixed colour had too much blue and red. White is 36 / 16 / 8 now, taken from the
  palette's own yellow (36, 16, 0) and cyan (0, 10, 5): with it the page's
  cyan, yellow, amber and purple are those, before they were green, lime, yellow and pink.
- The colour's hue at the brightness the palette has for it, so pure blue stays
  at 40. 1/16 steps on the way to the PWM: whole ones turned dark and dimmed colours.
- The persona colours in Web Llamero follow. FB01 (and an unknown persona) is
  white now, no longer lavender. The other personas' colours on the board are unchanged.
- Computed, not measured on the card yet.
- Not for upstream: part of the fork's LED settings.

## 2026-12-21 — FB01: a Yamaha FB-01 as the eighth persona

- Simulated with both Yamaha ROMs. Vivado 2025.2: WNS
  0.994 ns, 15,339 LUTs, 31 block RAMs in all. Runs on a board; no systematic test there yet.
- Known: pan left and right come out swapped. The ROM's display calls value 0 "L", it
  sets bit 7 of the chip's channel register for it, and that is the chip's right output
  here. The fix is in the bitstream (swap `opp_l` / `opp_r` in `rl_fb01.sv`).
- Files: `hdl/fb01/` (new), `sim/fb01/` (new), `tools/fb01_mkfir.py` (new),
  `hdl/card/rl_top_bb.sv`, `build/bb/build_bb.tcl`, `build/v8-data-sector.hex`,
  `tools/rl_mkflash.py` and the checks, `fw/rp2040/core` (persona, selection,
  LED, display), `docs/` (ROM slot, display), `dos/`, `Midi-Modes/`.
- The original firmware on a Z80 and a YM2164 in the BeepBlaster / OPL3
  bitstream (select bit 2), so no other persona had to go. BeepBlaster and OPL3 make the same samples as
  before (`sim/bbtop`).
- Flash: the bitstream is 1,603,024 bytes now, so its slot grew to the front: it
  starts at 0xD98000 instead of 0xDA0000, in the unused end of the GS2K tables' slot
  (1,605,632 bytes, 2,608 spare). The 32 KB ROM sits at 0xB98000, the unused end
  of the SC-55 mk1 data. No uploaded ROM moved. The free 4.5 MB of the upper
  half are no place for a bitstream: no UF2 reaches it.
- The ROM exists in two versions, so the image holds no push hash for it: Web
  Llamero checks the SHA-1, the firmware makes the hash of the link check from the
  flash (`persona.c`).
- The FB-01 drops all MIDI of its first 3.4 s (its power-up display), so a switch
  to it takes that long.
- Synth defaults and LED settings for it (`synthdef.c` `fb_par`, 20 parameters and
  the LED's six). They sit in a block of their own behind the version 7 settings
  record, which stays as it was: older firmware and flashers read the record and
  skip the block (and drop it with their next save).
- Its place is between the BeepBlaster and the OPL3 on the button, in Web
  Llamero and in `ROLLIN.COM`; its manifest record is still the last.
- Not for upstream so far: fork only.

## 2026-12-21 — A persona switch keeps the music's instruments and effects

- Commit: `Persona switch: the music's instruments and effects go to the new persona`
- Files: `fw/rp2040/core/midi_state.c/.h` (new), `fw/rp2040/tierb/main.c`,
  `fw/rp2040/tierb/CMakeLists.txt`, `sim/rp2040/unit_midistate.c` (new),
  `sim/rp2040/Makefile`, README.
- The merge's tap (next to the display copy) keeps per channel CC 0, 32,
  program, CC 7, 10, 11, 91, 93, and the GS effect block 40 01 30..3F from
  DT1 writes. After a switch, behind the user's synth defaults, the board
  injects them on the USB queue: effects first (one DT1 per byte), then per
  channel bank, program, controllers. GS Reset, GM / GM2 System On and an
  MT-32 reset (DT1 to 7F) clear it; CC 121 brings expression back to full.
  The OPL3 sends them again after a change of its instrument set too (its
  driver starts over).
- Why: after a switch mid-song every channel played piano with the
  persona's own effects until the music sent its setup again.
- Size: +632 bytes (124,580 → 125,212 of 131,072).
- Upstream: Eivind wants it, setting-less and always on (issue #19); PR from
  branch `pr/persona-state`, on his main without the fork's synth defaults.

## 2026-12-21 — GS2K: the original reverb is "Hall", in the list and back at once

- Commit: `GS2K reverb: the original is "Hall", can be picked in the list and comes back at once`
- Files: `docs/app.js`, `docs/i18n.js`, `README.md`, `fw/rp2040/core/synthdef.c`,
  `fw/rp2040/core/synth_ctl.c`, `sim/rp2040/unit_synthdef.c`.
- Web Llamero: the default was a locked entry, "Hall, MU2000", so the list led
  away from it but not back. Now it is "Hall" and can be picked; that is the
  same as *Default*. The pre-LPF slider had the same fault: its default is 8,
  the slider ended at 7. Now it goes to 8.
- Firmware: a reverb parameter back to original (SysEx 08) or all of them (0A)
  sets the hall of the reset at once. Before, it came back with the next reset
  or start. No GS message gives that hall, so the board asks its own synth for it
  with reverb macro 8 (GS has 0 to 7; 8 was read as 0 before).
- With an older firmware the page still works, but the sound follows only with
  the next reset or start.

## 2026-12-21 — Firmware: no printf, no serial output

- Commit: `Firmware: printf and the serial output are out, 5.5 KB of the slot free again`
- Files: `fw/rp2040/tierb/main.c`, `fw/rp2040/tierb/CMakeLists.txt`.
- Out: the two messages in `main.c` (firmware CRC wrong, board too old for the
  image), the SDK's printf and stdio, and the text of the SDK's panic(), which
  now stops at a breakpoint. No port ever carried any of it: stdio was never
  started, and both UARTs are in use (MIDI in, FPGA link). Those stay as they are.
- The LED shows both errors as before (SOS, red at 2 Hz); `fw_check_diag` over
  SWD still has the CRC result. `BOOT_TRACE` in `persona.c` stays: it exists
  only in the `sim/rp2040` tests, never in the firmware.
- Size: 130,128 → 124,468 of 131,072 bytes (xPack 14.2.1), 6,604 free
  instead of 944.
- The build stops if printf, puts or putchar get into the firmware again.
- Why: room for the display module. Not for upstream: Eivind's firmware keeps them.

## 2026-12-21 — Web Llamero: the page's LED has a menu of its own

- Commits: `Web Llamero: the page's LED no longer follows the board's LED settings, a click sets its brightness or turns it off`,
  `Web Llamero: the page's LED follows the board's colour and effect again, all but brightness and off`
- Files: `docs/app.js`, `docs/index.html`, `docs/i18n.js`, `README.md`. No
  firmware change.
- The LED in the Display card no longer takes brightness and off from the
  board's LED settings. Colour, breathe or blink, the idle time, MIDI flashes
  and the red of a start or an error still come live from the board. With the
  board's LED off, which it reports as black, the page takes the colour from the
  persona's synth defaults and shows the persona's own idle effect.
- A click on it opens a menu: brightness (10–100 %) and off. Kept in the browser
  (`page-led`), for all personas alike. The red shows even when it is off.
- Why: turning the board's LED down or off should not take the one on the
  screen with it.
- Not for upstream: part of the fork's LED settings.

## 2026-12-21 — LED: off, idle time, brightness, OPL3 set by blinks, colour picker

- Commit: `LED: off, idle time and brightness per persona, the OPL3's set by its blinks; Web Llamero sends the picked colour whole`
- Firmware: the LED's idle effect gets a third choice, off (dark, MIDI
  flashes too). Two new parameters per persona: seconds without MIDI before
  the idle effect returns (1–10, original 3; it was a fixed 1.5 before) and
  brightness in tenths (1–10, original full; squared on the LED like the
  breath, a linear scale barely showed). Blinking, the OPL3 shows its instrument set:
  set + 1 blinks of 200 ms on / 100 ms off, then 400 ms off (2 blinks =
  the old double blink). An error or a start resets the idle time and
  ignores the brightness: every error code looks as before.
- Settings record version 7 (143 bytes, 119 synth bytes: the idle times at
  105, the brightness at 112, one byte per persona each). Versions 1–6 are
  still read; what they lack is original. Older firmware does not read v7.
- LED report (SysEx 10, card → host) is 12 bytes: the brightness before F7.
- Colour: the board showed a new colour only when its blue part changed, so
  every pick between red and yellow (blue 0 throughout) stayed unshown. Now
  any LED parameter that changes shows at once.
- Web Llamero: the colour picker sends one colour at a time and always the
  newest after it. Before, a 60 ms limit dropped the last pick while dragging,
  and two sends at once mixed red/green of one colour with blue of another.
  The page's LED shows brightness, off and the OPL3's blink count.
- Web Llamero's persona colours (LED picker default and the Display card's
  LED) are now the board's colours as they look: the palette in status.c
  through the LED calibration (white 60/16/40). The old screen colours were
  10–22° of hue off (CM-32L, mk2, BeepBlaster, OPL3, GS2K worst).
- GS2K reverb after a reset: the synth defaults show its values (hall,
  character 0, pre-LPF 8, time 64) instead of "MU2000".
- Not for upstream: our own LED features on top of the fork's LED settings.

## 2026-12-21 — USB audio: 48-tap resampler, steep edge at 16 kHz

- Commit: `USB audio: 48-tap resampler that ends at 16 kHz like the original, no crackle on MT-32 attacks`
- Files: `tools/rl_mkresample.py` (TAPS 32 → 48, FC 0.475 → 0.455,
  Kaiser beta 6.5 → 7.5), `fw/rp2040/core/resample_coef.h` (regenerated),
  `fw/rp2040/core/resample.h` (RS_HIST 32 → 64, cost and response notes),
  `sim/rp2040/unit_resample.c` (priming counted in RS_TAPS; 14 kHz within
  2 dB; new check: 15 kHz image below -70 dB).
- Why: on USB audio the MT-32 crackled on every note attack, with or without
  a persona switch. A recording of the card next to a real MT-32 with the same
  ROM showed no extra noise from 4 to 15 kHz, but 9 dB more at 15–16 kHz and
  about 20 dB more at 16–17 kHz, in bursts at the attacks. The MT-32 runs at
  32 kHz; a real one ends at 16 kHz in its analog stage. The old 32-tap kernel
  was only -16 dB at 16 kHz, so the edge and its images passed. The card's
  recording cut steeply above 15 kHz had no crackle (listening test).
- Response at 32 kHz in: -1.6 dB at 14 kHz, -13 dB at 15 kHz, -54 dB at
  16 kHz (was -1 / -5 / -16 dB). Affects MT-32, CM-32L, SC-55 mk1 and mk2 on
  USB audio. GS2K (48 kHz, unity) and the line output are unchanged.
- Cost: about 1.5× the resampler time on core 0 (estimated ~23–29 % of the
  core instead of ~15–19 %, not measured). Firmware 129,760 of 131,072
  bytes. Fallback if USB audio drops out: 32 taps, FC 0.44, beta 7 (same
  cost as before, -46 dB at 16 kHz, -5 dB at 14 kHz).
- Not for upstream: our own choice of sound against Eivind's flat-to-14-kHz
  design.
- MT-32 2.07 on the CM-32L bitstream (in place of the MT-32 1.07 and its own
  bitstream). The 2.0x control ROM is 128 KB (upper half: the demo songs) on
  the same gen-2 board: cm32l_board takes bank[2] as A16 when `rom128`.
  rl_top_cm32l sets that bit itself when the pushed control ROM runs past
  64 KB (`mt32v2`), and with it the MT-32 reverb tables (mt32_la32 rev_mt32)
  and a knob turned up from 0 over ~200 ms after the sign-on: 2.07 takes the
  VOLUME knob only when it moves, in steps (simulated: a knob at full scale
  from the start, or a jump 0 -> full, leaves it at vol:0 with the VCA
  shut). Flash: record 0 points at the cm32l bitstream (telemetry 0x34), its
  control ROM sits in the old mt32 bitstream slot 0x030000
  (tools/rl_mt32v2_sector.py); the release UF2 no longer writes that slot.
  Web Llamero: MT32_CONTROL.ROM is the v2.07 (131072 bytes, sha1 47b52ade).
  sim/mt32v2top: the cm32ltop bench with 2.07 (+lcdlog, +banklog,
  +knobmove, +sysexvol; disable-free waits for Verilator 5.032).
