# Fork-only changes

Changes kept in this fork (`display` and `main`) that are **not** meant for
a pull request to [eivindbohler/rollin-llama](https://github.com/eivindbohler/rollin-llama).
Newest first. Each entry names the commit, what changed and why.

## 2026-12-21 — A persona switch keeps the music's instruments and effects

- Commit: `Persona switch: the music's instruments and effects go to the new persona` (in `main` with the merge's tap from `display`, `midi_merge.c/.h`)
- Files: `fw/rp2040/core/midi_state.c/.h` (new), `fw/rp2040/tierb/main.c`,
  `fw/rp2040/tierb/CMakeLists.txt`, `sim/rp2040/unit_midistate.c` (new),
  `sim/rp2040/Makefile`, README.
- The merge's tap keeps per channel CC 0, 32,
  program, CC 7, 10, 11, 91, 93, and the GS effect block 40 01 30..3F from
  DT1 writes. After a switch, behind the user's synth defaults, the board
  injects them on the USB queue: effects first (one DT1 per byte), then per
  channel bank, program, controllers. GS Reset, GM / GM2 System On and an
  MT-32 reset (DT1 to 7F) clear it; CC 121 brings expression back to full.
  The OPL3 sends them again after a change of its instrument set too (its
  driver starts over).
- Why: after a switch mid-song every channel played piano with the
  persona's own effects until the music sent its setup again.
- Upstream: Eivind wants it, setting-less and always on (issue #19); PR from
  branch `pr/persona-state`, on his main without the fork's synth defaults.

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
