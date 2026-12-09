// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Eivind Bøhler
// usb_descriptors.c — minimal USB-MIDI device (modeled on TinyUSB's
// midi_test example, MIT). One MIDI interface, one cable, EP1 out / EP1 in.
#include "tusb.h"

static tusb_desc_device_t const desc_device = {
    .bLength            = sizeof(tusb_desc_device_t),
    .bDescriptorType    = TUSB_DESC_DEVICE,
    .bcdUSB             = 0x0200,
    .bDeviceClass       = 0x00,
    .bDeviceSubClass    = 0x00,
    .bDeviceProtocol    = 0x00,
    .bMaxPacketSize0    = CFG_TUD_ENDPOINT0_SIZE,
    .idVendor           = 0x2E8A,          // Raspberry Pi
    .idProduct          = 0x10AA,          // (project-local, not registered)
    .bcdDevice          = 0x0100,
    .iManufacturer      = 0x01,
    .iProduct           = 0x02,
    .iSerialNumber      = 0x03,
    .bNumConfigurations = 0x01
};
uint8_t const *tud_descriptor_device_cb(void) { return (uint8_t const *)&desc_device; }

// Composite: USB-MIDI (the instrument) + a vendor-specific interface (class
// 0xFF, bulk pair) carrying the audio capture stream — the FPGA's verified
// link packets forwarded verbatim; hosts reach it via libusb/WebUSB.
// The optional interfaces are switchable (settings sector, edited from the
// web flasher): the configuration descriptor is assembled at enumeration
// from rl_usb_flags. MIDI is always interfaces 0/1; the vendor interface,
// when enabled, follows.
#include "../core/settings.h"
extern uint32_t rl_usb_flags;

enum { ITF_NUM_MIDI = 0, ITF_NUM_MIDI_STREAMING };
#define EPNUM_MIDI      0x01
#define EPNUM_VENDOR    0x02
#define EPNUM_AUDIO_IN  0x83   // iso IN, the frames
#define EPNUM_AUDIO_INT 0x84   // AC interrupt: clock-rate change

uint8_t rl_usb_audio_itf;      // AC interface number, for interrupt messages

// UAC2 stereo 16-bit input: IAD + AC (clock 4 -> input terminal 1 -> output
// terminal 3, AC interrupt EP) + one AS interface (alt 0 idle, alt 1 async
// iso IN). Entity ids are shared with usb_audio.c. RL_UAC2_DESC_LEN
// (tusb_config.h) must equal this block's length — checked at build time.
#define RL_UAC2_DESC(_itf, _stridx) \
    TUD_AUDIO_DESC_IAD(_itf, 0x02, _stridx), \
    TUD_AUDIO_DESC_STD_AC(_itf, 0x01, _stridx), \
    TUD_AUDIO_DESC_CS_AC(0x0200, AUDIO_FUNC_PRO_AUDIO, \
        TUD_AUDIO_DESC_CLK_SRC_LEN + TUD_AUDIO_DESC_INPUT_TERM_LEN + TUD_AUDIO_DESC_OUTPUT_TERM_LEN, 0x00), \
    TUD_AUDIO_DESC_CLK_SRC(0x04, AUDIO_CLOCK_SOURCE_ATT_INT_FIX_CLK, \
        (AUDIO_CTRL_R << AUDIO_CLOCK_SOURCE_CTRL_CLK_FRQ_POS) | (AUDIO_CTRL_R << AUDIO_CLOCK_SOURCE_CTRL_CLK_VAL_POS), 0x01, 0x00), \
    TUD_AUDIO_DESC_INPUT_TERM(0x01, AUDIO_TERM_TYPE_IN_GENERIC_MIC, 0x03, 0x04, 0x02, \
        AUDIO_CHANNEL_CONFIG_FRONT_LEFT | AUDIO_CHANNEL_CONFIG_FRONT_RIGHT, 0x00, \
        AUDIO_CTRL_R << AUDIO_IN_TERM_CTRL_CONNECTOR_POS, 0x00), \
    TUD_AUDIO_DESC_OUTPUT_TERM(0x03, AUDIO_TERM_TYPE_USB_STREAMING, 0x01, 0x01, 0x04, 0x0000, 0x00), \
    TUD_AUDIO_DESC_STD_AC_INT_EP(EPNUM_AUDIO_INT, 0x10), \
    TUD_AUDIO_DESC_STD_AS_INT((uint8_t)((_itf) + 1), 0x00, 0x00, 0x00), \
    TUD_AUDIO_DESC_STD_AS_INT((uint8_t)((_itf) + 1), 0x01, 0x01, 0x00), \
    TUD_AUDIO_DESC_CS_AS_INT(0x03, AUDIO_CTRL_NONE, AUDIO_FORMAT_TYPE_I, AUDIO_DATA_FORMAT_TYPE_I_PCM, 0x02, \
        AUDIO_CHANNEL_CONFIG_FRONT_LEFT | AUDIO_CHANNEL_CONFIG_FRONT_RIGHT, 0x00), \
    TUD_AUDIO_DESC_TYPE_I_FORMAT(2, 16), \
    TUD_AUDIO_DESC_STD_AS_ISO_EP(EPNUM_AUDIO_IN, \
        (uint8_t)((uint8_t)TUSB_XFER_ISOCHRONOUS | (uint8_t)TUSB_ISO_EP_ATT_ASYNCHRONOUS | (uint8_t)TUSB_ISO_EP_ATT_DATA), \
        CFG_TUD_AUDIO_FUNC_1_EP_IN_SZ_MAX, 0x01), \
    TUD_AUDIO_DESC_CS_AS_ISO_EP(AUDIO_CS_AS_ISO_DATA_EP_ATT_NON_MAX_PACKETS_OK, AUDIO_CTRL_NONE, \
        AUDIO_CS_AS_ISO_DATA_EP_LOCK_DELAY_UNIT_UNDEFINED, 0x0000)

static uint8_t desc_configuration[TUD_CONFIG_DESC_LEN + TUD_MIDI_DESC_LEN + TUD_VENDOR_DESC_LEN + RL_UAC2_DESC_LEN];

uint8_t const *tud_descriptor_configuration_cb(uint8_t index) {
    (void)index;
    uint8_t n_itf = 2;
    uint16_t total = TUD_CONFIG_DESC_LEN + TUD_MIDI_DESC_LEN;
    if (rl_usb_flags & RL_SET_USB_VENDOR) { n_itf += 1; total += TUD_VENDOR_DESC_LEN; }
    if (rl_usb_flags & RL_SET_USB_AUDIO)  { n_itf += 2; total += RL_UAC2_DESC_LEN; }
    uint8_t *p = desc_configuration;
    {
        uint8_t const cfg[] = { TUD_CONFIG_DESCRIPTOR(1, n_itf, 0, total, 0x00, 100) };
        memcpy(p, cfg, sizeof cfg); p += sizeof cfg;
    }
    {
        uint8_t const midi[] = { TUD_MIDI_DESCRIPTOR(ITF_NUM_MIDI, 0, EPNUM_MIDI, (0x80 | EPNUM_MIDI), 64) };
        memcpy(p, midi, sizeof midi); p += sizeof midi;
    }
    uint8_t itf = 2;
    if (rl_usb_flags & RL_SET_USB_VENDOR) {
        uint8_t const vnd[] = { TUD_VENDOR_DESCRIPTOR(itf, 4, EPNUM_VENDOR, (0x80 | EPNUM_VENDOR), 64) };
        memcpy(p, vnd, sizeof vnd); p += sizeof vnd;
        itf += 1;
    }
    if (rl_usb_flags & RL_SET_USB_AUDIO) {
        rl_usb_audio_itf = itf;
        uint8_t const aud[] = { RL_UAC2_DESC(itf, 5) };
        TU_VERIFY_STATIC(sizeof aud == RL_UAC2_DESC_LEN, "RL_UAC2_DESC_LEN mismatch");
        memcpy(p, aud, sizeof aud); p += sizeof aud;
    }
    return desc_configuration;
}

static char const *string_desc_arr[] = {
    (const char[]){0x09, 0x04},            // 0: English (US)
    "Rollin' Llama",                       // 1: manufacturer
    "Rollin' Llama",                       // 2: product
    "RL0001",                              // 3: serial
    "Rollin' Llama capture",               // 4: vendor interface (audio stream)
    "Rollin' Llama",                       // 5: UAC2 function (the device name hosts show)
};
static uint16_t _desc_str[32];
uint16_t const *tud_descriptor_string_cb(uint8_t index, uint16_t langid) {
    (void)langid;
    uint8_t chr_count;
    if (index == 0) {
        memcpy(&_desc_str[1], string_desc_arr[0], 2);
        chr_count = 1;
    } else {
        if (index >= sizeof(string_desc_arr) / sizeof(string_desc_arr[0])) return NULL;
        const char *str = string_desc_arr[index];
        chr_count = (uint8_t)strlen(str);
        if (chr_count > 31) chr_count = 31;
        for (uint8_t i = 0; i < chr_count; i++) _desc_str[1 + i] = str[i];
    }
    _desc_str[0] = (uint16_t)((TUSB_DESC_STRING << 8) | (2 * chr_count + 2));
    return _desc_str;
}
