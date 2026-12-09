// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
#ifndef _TUSB_CONFIG_H_
#define _TUSB_CONFIG_H_
#define CFG_TUSB_RHPORT0_MODE  OPT_MODE_DEVICE
#define CFG_TUD_ENDPOINT0_SIZE 64
#define CFG_TUD_MIDI           1
#define CFG_TUD_MIDI_RX_BUFSIZE 128
#define CFG_TUD_MIDI_TX_BUFSIZE 128
// vendor interface (class 0xFF): the audio capture stream, verified link
// packets forwarded verbatim. TX FIFO holds ~120 audio packets (~120 ms of
// host read jitter). EPSIZE is NOT the wire packet size (64, set in the
// descriptor) but the per-transfer staging buffer: the class driver moves
// one such buffer per tud_task() call, so at 64 the drain needs > 2300
// task calls/s and starves as soon as the main loop slows (UAC2 resampler
// running); at 2048 each transfer carries 32 packets, chained in the dcd
// IRQ.
#define CFG_TUD_VENDOR         1
#define CFG_TUD_VENDOR_EPSIZE  2048
#define CFG_TUD_VENDOR_RX_BUFSIZE 64
#define CFG_TUD_VENDOR_TX_BUFSIZE 16384

// USB Audio Class 2 input (the card as a stereo 16-bit sound source, fed
// from the same link packets as the capture stream). Default: fixed 48 kHz
// (core/resample.c converts the persona rate, so a persona switch is
// seamless for every host app). Native mode (settings flag): the clock
// reports the persona's own rate (32000 / 33103) and announces a change on
// the AC interrupt endpoint. Asynchronous iso IN, each 1 ms packet carries
// exactly the paced count (49 max at 48 kHz).
#define CFG_TUD_AUDIO          1
#define RL_UAC2_DESC_LEN       125            // usb_descriptors.c: RL_UAC2_DESC()
#define CFG_TUD_AUDIO_FUNC_1_DESC_LEN          RL_UAC2_DESC_LEN
#define CFG_TUD_AUDIO_FUNC_1_N_AS_INT          1
#define CFG_TUD_AUDIO_FUNC_1_CTRL_BUF_SZ       64
#define CFG_TUD_AUDIO_ENABLE_EP_IN             1
#define CFG_TUD_AUDIO_FUNC_1_N_CHANNELS_TX     2
#define CFG_TUD_AUDIO_FUNC_1_N_BYTES_PER_SAMPLE_TX 2
#define CFG_TUD_AUDIO_FUNC_1_EP_IN_SZ_MAX      196    // (48 + 1) frames x 4 bytes
#define CFG_TUD_AUDIO_FUNC_1_EP_IN_SW_BUF_SZ   392    // two packets: usb_audio.c paces the load
#define CFG_TUD_AUDIO_EP_IN_FLOW_CONTROL       0      // async source: send what arrived
#define CFG_TUD_AUDIO_ENABLE_INTERRUPT_EP      1
#endif
