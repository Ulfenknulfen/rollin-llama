# Fork-only changes

Changes kept in this fork (`display` and `main`) that are **not** meant for
a pull request to [eivindbohler/rollin-llama](https://github.com/eivindbohler/rollin-llama).
Newest first. Each entry names the commit, what changed and why.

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
- Size: 122,920 → 117,244 of 131,072 bytes (xPack 14.2.1), 13,828 free
  instead of 8,152.
- The build stops if printf, puts or putchar get into the firmware again.
- Why: room for the display module. Not for upstream: Eivind's firmware keeps them.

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
