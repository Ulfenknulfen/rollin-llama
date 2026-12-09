<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# RP2040 pin map

Read from the board schematic, rev 1.1, including the BAY header pins. The
schematic is not in this repository. Update this file after any schematic
change that touches the RP2040.

## FPGA configuration (slave serial, not SPI)
| GPIO | net         | role                          |
|------|-------------|-------------------------------|
| GP0  | FPGA_INIT_B | S7 INIT_B (open-drain, sense) |
| GP1  | FPGA_PROG_B | S7 PROGRAM_B (drive low = clear) |
| GP2  | FPGA_CCLK   | slave-serial clock            |
| GP3  | FPGA_DIN    | slave-serial data             |
| GP6  | FPGA_DONE   | config DONE (sense)           |

## FPGA links
| GPIO   | net          | role |
|--------|--------------|------|
| GP4    | FPGA_UART_TX | uart1 TX: MIDI bytes -> rl_uart RX @ 4.096 Mbaud |
| GP5    | FPGA_UART_RX | uart1 RX (DMA ring): telemetry frames + audio capture packets <- rl_uart TX |
| GP8-11 | BL_D0..BL_D3 | bulk link data nibble (contiguous: PIO OUT pins) |
| GP12   | BL_CLK       | bulk link clock (PIO side-set) |
| GP13   | BL_CS        | bulk link frame CS (active low) |

## MIDI inputs
| GPIO | net       | role |
|------|-----------|------|
| GP17 | MIDI_JACK | DIN/TRS jack MIDI in — uart0 RX @ 31.25 kbaud |
| GP23 | MIDI_WT   | Wavetable header MIDI in — plain GPIO: needs PIO-UART RX |
| GP24 | MUX_STAT  | MIDI source mux status |

## Front-panel BAY header (rev 1.1 only; unconnected on rev 1.0)
| GPIO | net          | role |
|------|--------------|------|
| GP16 | BAY_SW       | encoder push / button |
| GP18 | BAY_SPI_SCK  | display SPI clock |
| GP19 | BAY_SPI_MOSI | display SPI data |
| GP20 | BAY_ENC_A    | rotary encoder A |
| GP21 | BAY_ENC_B    | rotary encoder B |
| GP22 | BAY_RST      | display reset |

No firmware uses these yet.

## Audio / system
| GPIO | net        | role |
|------|------------|------|
| GP7  | XSMT       | PCM5102A soft-mute (high = unmute) |
| GP15 | AMP_EN     | amp enable |
| GP14 | VBUS_DET   | USB VBUS presence |
| GP25 | RESET_DET  | host reset detect |
| GP26 | PERSONA_SW | persona select switch (ADC0-capable pad) |
| GP27 | LED_B      | RGB LED blue  |
| GP28 | LED_R      | RGB LED red   |
| GP29 | LED_G      | RGB LED green |

USB: USB_DM/USB_DP on pads 46/47 (USB-MIDI device). QSPI pads 51-56: boot
flash. SWD on pads 24/25. RUN on pad 26.

## Firmware implications
- Bulk link: GP8-11 contiguous data + GP12 side-set clock is a natural PIO
  program; GP13 CS can be plain GPIO (frame granularity).
- FPGA config is SLAVE SERIAL (one bit per CCLK), not SPI — PIO or bit-bang.
- The wavetable-header MIDI input (GP23) is not a hardware UART pin: PIO
  RX state machine at 31.25 kbaud, merged in firmware with uart0 (jack) and
  USB-MIDI, all forwarded to uart1.
