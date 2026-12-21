# Fork-only changes

Changes kept in this fork (`display` and `main`) that are **not** meant for
a pull request to [eivindbohler/rollin-llama](https://github.com/eivindbohler/rollin-llama).
Newest first. Each entry names the commit, what changed and why.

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
