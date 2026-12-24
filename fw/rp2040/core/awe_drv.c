// SPDX-License-Identifier: GPL-2.0-or-later
// =============================================================================
// awe_drv.c: MIDI -> EMU8000 (see awe_drv.h).
//
// Ported from the Linux sound drivers sound/synth/emux/emux_synth.c,
// emux_nrpn.c, soundfont.c and sound/isa/sb/emu8000.c, emu8000_callback.c
// (Copyright (C) 1999 Steve Ratcliffe, (c) 1999-2000 Takashi Iwai,
// (c) Jaroslav Kysela; GPL-2.0-or-later): the voice set-up and its register
// arithmetic, the volume / pan / pitch tables, the chip's init arrays and the
// chorus / reverb / equaliser presets. What differs: one MIDI port, no
// sample loading (the RAM samples are in place before the persona starts),
// no register reads (voice stealing goes by age and state alone), and the
// MIDI channel state is kept here (the kernel's seq_midi_emul).
// =============================================================================
#include "awe_drv.h"
#include "awe_bank.h"
#include <string.h>

#define NV          30          /* voices 30, 31: the FM pass-through / DRAM refresh pair */
#define NCH         16
#define MAXLAYER    8

#define LIMIT(x, a, b) do { if ((x) < (a)) (x) = (a); else if ((x) > (b)) (x) = (b); } while (0)
#define LIMITMAX(x, a) do { if ((x) > (a)) (x) = (a); } while (0)
#define LO(v) ((v) & 0xff)
#define HI(v) (((v) >> 8) & 0xff)

/* registers: (port, register) */
#define P_CPF     0, 0
#define P_PTRX    0, 1
#define P_CVCF    0, 2
#define P_VTFT    0, 3
#define P_0080    0, 4
#define P_00A0    0, 5
#define P_PSST    0, 6
#define P_CSL     0, 7
#define P_CCCA    1, 0
#define P_ENVVOL  1, 4
#define P_DCYSUSV 1, 5
#define P_ENVVAL  1, 6
#define P_DCYSUS  1, 7
#define P_ATKHLDV 2, 4
#define P_LFO1VAL 2, 5
#define P_ATKHLD  2, 6
#define P_LFO2VAL 2, 7
#define P_IP      3, 0
#define P_IFATN   3, 1
#define P_PEFE    3, 2
#define P_FMMOD   3, 3
#define P_TREMFRQ 3, 4
#define P_FM2FRQ2 3, 5

static const awe_hw *hw;
static void W16(int port, int reg, int ch, uint16_t v) { hw->w16(hw->ctx, port, reg << 5 | ch, v); }
static void W32(int port, int reg, int ch, uint32_t v) { hw->w32(hw->ctx, port, reg << 5 | ch, v); }
#define WR16(r, ch, v) W16(r, ch, v)
#define WR32(r, ch, v) W32(r, ch, v)

/* ---------------------------------------------------------------- the bank */
static const awe_bank_hdr *bk;
static const awe_preset   *bk_pre;
static const awe_zone     *bk_zone;

/* ------------------------------------------------------------ MIDI channels */
typedef struct {
    uint8_t  program, bank_msb, bank_lsb, drum;
    uint8_t  ctl[128];
    int16_t  bend;              /* -8192..8191 */
    int16_t  bend_range;        /* 1/128 semitone (2 semitones = 256) */
    int16_t  coarse, fine;      /* RPN 2 (1/128 semitone), RPN 1 (8192 = 100 cents) */
    uint8_t  pressure;
    uint16_t rpn, nrpn; uint8_t rpn_sel;   /* 1 = RPN, 2 = NRPN */
    uint8_t  held[128];         /* notes kept by the sustain pedal */
} chan_t;
static chan_t ch[NCH];
static int master_vol = 127;
static int rev_mode = 4, cho_mode = 2;      /* Hall 2, Chorus 3: the driver's defaults */

/* ------------------------------------------------------------------ voices */
enum { ST_OFF = 0, ST_LOCKED, ST_STANDBY, ST_ON = 0x10, ST_SUST = 0x11, ST_RELEASED = 0x20, ST_PENDING = 0x21 };
#define PLAYING(s) ((s) & 0x30)          /* on, sustained, released, pending */
typedef struct {
    int state; uint32_t time; uint32_t ontime;
    int chn, key, note, vel;
    const awe_zone *z;
    awe_parm parm;
    int apitch, avol, apan, aaux, acutoff, ptarget, vtarget, ftarget;
} voice_t;
static voice_t vo[NV];
static uint32_t use_time, now_ms;

/* ------------------------------------------------------------------ tables */
static const unsigned char voltab1[128] = {
   0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x63, 0x2b, 0x29, 0x28, 0x27, 0x26,
   0x25, 0x24, 0x23, 0x22, 0x21, 0x20, 0x1f, 0x1e, 0x1e, 0x1d, 0x1c, 0x1b, 0x1b, 0x1a, 0x19, 0x19,
   0x18, 0x17, 0x17, 0x16, 0x16, 0x15, 0x15, 0x14, 0x14, 0x13, 0x13, 0x13, 0x12, 0x12, 0x11, 0x11,
   0x11, 0x10, 0x10, 0x10, 0x0f, 0x0f, 0x0f, 0x0e, 0x0e, 0x0e, 0x0e, 0x0d, 0x0d, 0x0d, 0x0c, 0x0c,
   0x0c, 0x0c, 0x0c, 0x0b, 0x0b, 0x0b, 0x0b, 0x0a, 0x0a, 0x0a, 0x0a, 0x09, 0x09, 0x09, 0x09, 0x09,
   0x08, 0x08, 0x08, 0x08, 0x08, 0x07, 0x07, 0x07, 0x07, 0x06, 0x06, 0x06, 0x06, 0x06, 0x05, 0x05,
   0x05, 0x05, 0x05, 0x04, 0x04, 0x04, 0x04, 0x04, 0x03, 0x03, 0x03, 0x03, 0x03, 0x02, 0x02, 0x02,
   0x02, 0x02, 0x02, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
static const unsigned char voltab2[128] = {
   0x32, 0x31, 0x30, 0x2f, 0x2e, 0x2d, 0x2c, 0x2b, 0x2a, 0x2a, 0x29, 0x28, 0x27, 0x26, 0x25, 0x24,
   0x24, 0x23, 0x22, 0x21, 0x21, 0x20, 0x1f, 0x1e, 0x1e, 0x1d, 0x1c, 0x1c, 0x1b, 0x1a, 0x1a, 0x19,
   0x19, 0x18, 0x18, 0x17, 0x16, 0x16, 0x15, 0x15, 0x14, 0x14, 0x13, 0x13, 0x13, 0x12, 0x12, 0x11,
   0x11, 0x10, 0x10, 0x10, 0x0f, 0x0f, 0x0f, 0x0e, 0x0e, 0x0e, 0x0d, 0x0d, 0x0d, 0x0c, 0x0c, 0x0c,
   0x0b, 0x0b, 0x0b, 0x0b, 0x0a, 0x0a, 0x0a, 0x0a, 0x09, 0x09, 0x09, 0x09, 0x09, 0x08, 0x08, 0x08,
   0x08, 0x08, 0x07, 0x07, 0x07, 0x07, 0x07, 0x06, 0x06, 0x06, 0x06, 0x06, 0x06, 0x05, 0x05, 0x05,
   0x05, 0x05, 0x05, 0x05, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03,
   0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };
static const unsigned char expressiontab[128] = {
   0x7f, 0x6c, 0x62, 0x5a, 0x54, 0x50, 0x4b, 0x48, 0x45, 0x42, 0x40, 0x3d, 0x3b, 0x39, 0x38, 0x36,
   0x34, 0x33, 0x31, 0x30, 0x2f, 0x2d, 0x2c, 0x2b, 0x2a, 0x29, 0x28, 0x27, 0x26, 0x25, 0x24, 0x24,
   0x23, 0x22, 0x21, 0x21, 0x20, 0x1f, 0x1e, 0x1e, 0x1d, 0x1d, 0x1c, 0x1b, 0x1b, 0x1a, 0x1a, 0x19,
   0x18, 0x18, 0x17, 0x17, 0x16, 0x16, 0x15, 0x15, 0x15, 0x14, 0x14, 0x13, 0x13, 0x12, 0x12, 0x11,
   0x11, 0x11, 0x10, 0x10, 0x0f, 0x0f, 0x0f, 0x0e, 0x0e, 0x0e, 0x0d, 0x0d, 0x0d, 0x0c, 0x0c, 0x0c,
   0x0b, 0x0b, 0x0b, 0x0a, 0x0a, 0x0a, 0x09, 0x09, 0x09, 0x09, 0x08, 0x08, 0x08, 0x07, 0x07, 0x07,
   0x07, 0x06, 0x06, 0x06, 0x06, 0x05, 0x05, 0x05, 0x04, 0x04, 0x04, 0x04, 0x04, 0x03, 0x03, 0x03,
   0x03, 0x02, 0x02, 0x02, 0x02, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
static const unsigned char sf_vol_table[128] = {
	255,111,95,86,79,74,70,66,63,61,58,56,54,52,50,49,
	47,46,45,43,42,41,40,39,38,37,36,35,34,34,33,32,
	31,31,30,29,29,28,27,27,26,26,25,24,24,23,23,22,
	22,21,21,21,20,20,19,19,18,18,18,17,17,16,16,16,
	15,15,15,14,14,14,13,13,13,12,12,12,11,11,11,10,
	10,10,10,9,9,9,8,8,8,8,7,7,7,7,6,6,
	6,6,5,5,5,5,5,4,4,4,4,3,3,3,3,3,
	2,2,2,2,2,1,1,1,1,1,0,0,0,0,0,0 };

/* chip initialisation arrays (ADIP, via the Linux driver) */
static const uint16_t init1[128] = {
	0x03ff, 0x0030, 0x07ff, 0x0130, 0x0bff, 0x0230, 0x0fff, 0x0330, 0x13ff, 0x0430, 0x17ff, 0x0530, 0x1bff, 0x0630, 0x1fff, 0x0730,
	0x23ff, 0x0830, 0x27ff, 0x0930, 0x2bff, 0x0a30, 0x2fff, 0x0b30, 0x33ff, 0x0c30, 0x37ff, 0x0d30, 0x3bff, 0x0e30, 0x3fff, 0x0f30,
	0x43ff, 0x0030, 0x47ff, 0x0130, 0x4bff, 0x0230, 0x4fff, 0x0330, 0x53ff, 0x0430, 0x57ff, 0x0530, 0x5bff, 0x0630, 0x5fff, 0x0730,
	0x63ff, 0x0830, 0x67ff, 0x0930, 0x6bff, 0x0a30, 0x6fff, 0x0b30, 0x73ff, 0x0c30, 0x77ff, 0x0d30, 0x7bff, 0x0e30, 0x7fff, 0x0f30,
	0x83ff, 0x0030, 0x87ff, 0x0130, 0x8bff, 0x0230, 0x8fff, 0x0330, 0x93ff, 0x0430, 0x97ff, 0x0530, 0x9bff, 0x0630, 0x9fff, 0x0730,
	0xa3ff, 0x0830, 0xa7ff, 0x0930, 0xabff, 0x0a30, 0xafff, 0x0b30, 0xb3ff, 0x0c30, 0xb7ff, 0x0d30, 0xbbff, 0x0e30, 0xbfff, 0x0f30,
	0xc3ff, 0x0030, 0xc7ff, 0x0130, 0xcbff, 0x0230, 0xcfff, 0x0330, 0xd3ff, 0x0430, 0xd7ff, 0x0530, 0xdbff, 0x0630, 0xdfff, 0x0730,
	0xe3ff, 0x0830, 0xe7ff, 0x0930, 0xebff, 0x0a30, 0xefff, 0x0b30, 0xf3ff, 0x0c30, 0xf7ff, 0x0d30, 0xfbff, 0x0e30, 0xffff, 0x0f30 };
static const uint16_t init2[128] = {
	0x03ff, 0x8030, 0x07ff, 0x8130, 0x0bff, 0x8230, 0x0fff, 0x8330, 0x13ff, 0x8430, 0x17ff, 0x8530, 0x1bff, 0x8630, 0x1fff, 0x8730,
	0x23ff, 0x8830, 0x27ff, 0x8930, 0x2bff, 0x8a30, 0x2fff, 0x8b30, 0x33ff, 0x8c30, 0x37ff, 0x8d30, 0x3bff, 0x8e30, 0x3fff, 0x8f30,
	0x43ff, 0x8030, 0x47ff, 0x8130, 0x4bff, 0x8230, 0x4fff, 0x8330, 0x53ff, 0x8430, 0x57ff, 0x8530, 0x5bff, 0x8630, 0x5fff, 0x8730,
	0x63ff, 0x8830, 0x67ff, 0x8930, 0x6bff, 0x8a30, 0x6fff, 0x8b30, 0x73ff, 0x8c30, 0x77ff, 0x8d30, 0x7bff, 0x8e30, 0x7fff, 0x8f30,
	0x83ff, 0x8030, 0x87ff, 0x8130, 0x8bff, 0x8230, 0x8fff, 0x8330, 0x93ff, 0x8430, 0x97ff, 0x8530, 0x9bff, 0x8630, 0x9fff, 0x8730,
	0xa3ff, 0x8830, 0xa7ff, 0x8930, 0xabff, 0x8a30, 0xafff, 0x8b30, 0xb3ff, 0x8c30, 0xb7ff, 0x8d30, 0xbbff, 0x8e30, 0xbfff, 0x8f30,
	0xc3ff, 0x8030, 0xc7ff, 0x8130, 0xcbff, 0x8230, 0xcfff, 0x8330, 0xd3ff, 0x8430, 0xd7ff, 0x8530, 0xdbff, 0x8630, 0xdfff, 0x8730,
	0xe3ff, 0x8830, 0xe7ff, 0x8930, 0xebff, 0x8a30, 0xefff, 0x8b30, 0xf3ff, 0x8c30, 0xf7ff, 0x8d30, 0xfbff, 0x8e30, 0xffff, 0x8f30 };
static const uint16_t init3[128] = {
	0x0C10, 0x8470, 0x14FE, 0xB488, 0x167F, 0xA470, 0x18E7, 0x84B5, 0x1B6E, 0x842A, 0x1F1D, 0x852A, 0x0DA3, 0x8F7C, 0x167E, 0xF254,
	0x0000, 0x842A, 0x0001, 0x852A, 0x18E6, 0x8BAA, 0x1B6D, 0xF234, 0x229F, 0x8429, 0x2746, 0x8529, 0x1F1C, 0x86E7, 0x229E, 0xF224,
	0x0DA4, 0x8429, 0x2C29, 0x8529, 0x2745, 0x87F6, 0x2C28, 0xF254, 0x383B, 0x8428, 0x320F, 0x8528, 0x320E, 0x8F02, 0x1341, 0xF264,
	0x3EB6, 0x8428, 0x3EB9, 0x8528, 0x383A, 0x8FA9, 0x3EB5, 0xF294, 0x3EB7, 0x8474, 0x3EBA, 0x8575, 0x3EB8, 0xC4C3, 0x3EBB, 0xC5C3,
	0x0000, 0xA404, 0x0001, 0xA504, 0x141F, 0x8671, 0x14FD, 0x8287, 0x3EBC, 0xE610, 0x3EC8, 0x8C7B, 0x031A, 0x87E6, 0x3EC8, 0x86F7,
	0x3EC0, 0x821E, 0x3EBE, 0xD208, 0x3EBD, 0x821F, 0x3ECA, 0x8386, 0x3EC1, 0x8C03, 0x3EC9, 0x831E, 0x3ECA, 0x8C4C, 0x3EBF, 0x8C55,
	0x3EC9, 0xC208, 0x3EC4, 0xBC84, 0x3EC8, 0x8EAD, 0x3EC8, 0xD308, 0x3EC2, 0x8F7E, 0x3ECB, 0x8219, 0x3ECB, 0xD26E, 0x3EC5, 0x831F,
	0x3EC6, 0xC308, 0x3EC3, 0xB2FF, 0x3EC9, 0x8265, 0x3EC9, 0x8319, 0x1342, 0xD36E, 0x3EC7, 0xB3FF, 0x0000, 0x8365, 0x1420, 0x9570 };
static const uint16_t init4[128] = {
	0x0C10, 0x8470, 0x14FE, 0xB488, 0x167F, 0xA470, 0x18E7, 0x84B5, 0x1B6E, 0x842A, 0x1F1D, 0x852A, 0x0DA3, 0x0F7C, 0x167E, 0x7254,
	0x0000, 0x842A, 0x0001, 0x852A, 0x18E6, 0x0BAA, 0x1B6D, 0x7234, 0x229F, 0x8429, 0x2746, 0x8529, 0x1F1C, 0x06E7, 0x229E, 0x7224,
	0x0DA4, 0x8429, 0x2C29, 0x8529, 0x2745, 0x07F6, 0x2C28, 0x7254, 0x383B, 0x8428, 0x320F, 0x8528, 0x320E, 0x0F02, 0x1341, 0x7264,
	0x3EB6, 0x8428, 0x3EB9, 0x8528, 0x383A, 0x0FA9, 0x3EB5, 0x7294, 0x3EB7, 0x8474, 0x3EBA, 0x8575, 0x3EB8, 0x44C3, 0x3EBB, 0x45C3,
	0x0000, 0xA404, 0x0001, 0xA504, 0x141F, 0x0671, 0x14FD, 0x0287, 0x3EBC, 0xE610, 0x3EC8, 0x0C7B, 0x031A, 0x07E6, 0x3EC8, 0x86F7,
	0x3EC0, 0x821E, 0x3EBE, 0xD208, 0x3EBD, 0x021F, 0x3ECA, 0x0386, 0x3EC1, 0x0C03, 0x3EC9, 0x031E, 0x3ECA, 0x8C4C, 0x3EBF, 0x0C55,
	0x3EC9, 0xC208, 0x3EC4, 0xBC84, 0x3EC8, 0x0EAD, 0x3EC8, 0xD308, 0x3EC2, 0x8F7E, 0x3ECB, 0x0219, 0x3ECB, 0xD26E, 0x3EC5, 0x031F,
	0x3EC6, 0xC308, 0x3EC3, 0x32FF, 0x3EC9, 0x0265, 0x3EC9, 0x8319, 0x1342, 0xD36E, 0x3EC7, 0x33FF, 0x0000, 0x8365, 0x1420, 0x9570 };

static const uint16_t bass_parm[12][3] = {
	{0xD26A, 0xD36A, 0x0000}, {0xD25B, 0xD35B, 0x0000}, {0xD24C, 0xD34C, 0x0000}, {0xD23D, 0xD33D, 0x0000},
	{0xD21F, 0xD31F, 0x0000}, {0xC208, 0xC308, 0x0001}, {0xC219, 0xC319, 0x0001}, {0xC22A, 0xC32A, 0x0001},
	{0xC24C, 0xC34C, 0x0001}, {0xC26E, 0xC36E, 0x0001}, {0xC248, 0xC384, 0x0002}, {0xC26A, 0xC36A, 0x0002} };
static const uint16_t treble_parm[12][9] = {
	{0x821E, 0xC26A, 0x031E, 0xC36A, 0x021E, 0xD208, 0x831E, 0xD308, 0x0001},
	{0x821E, 0xC25B, 0x031E, 0xC35B, 0x021E, 0xD208, 0x831E, 0xD308, 0x0001},
	{0x821E, 0xC24C, 0x031E, 0xC34C, 0x021E, 0xD208, 0x831E, 0xD308, 0x0001},
	{0x821E, 0xC23D, 0x031E, 0xC33D, 0x021E, 0xD208, 0x831E, 0xD308, 0x0001},
	{0x821E, 0xC21F, 0x031E, 0xC31F, 0x021E, 0xD208, 0x831E, 0xD308, 0x0001},
	{0x821E, 0xD208, 0x031E, 0xD308, 0x021E, 0xD208, 0x831E, 0xD308, 0x0002},
	{0x821E, 0xD208, 0x031E, 0xD308, 0x021D, 0xD219, 0x831D, 0xD319, 0x0002},
	{0x821E, 0xD208, 0x031E, 0xD308, 0x021C, 0xD22A, 0x831C, 0xD32A, 0x0002},
	{0x821E, 0xD208, 0x031E, 0xD308, 0x021A, 0xD24C, 0x831A, 0xD34C, 0x0002},
	{0x821E, 0xD208, 0x031E, 0xD308, 0x0219, 0xD26E, 0x8319, 0xD36E, 0x0002},
	{0x821D, 0xD219, 0x031D, 0xD319, 0x0219, 0xD26E, 0x8319, 0xD36E, 0x0002},
	{0x821C, 0xD22A, 0x031C, 0xD32A, 0x0219, 0xD26E, 0x8319, 0xD36E, 0x0002} };

static const struct { uint16_t feedback, delay_offset, lfo_depth; uint32_t delay, lfo_freq; } chorus_parm[8] = {
	{0xE600, 0x03F6, 0xBC2C, 0x00000000, 0x0000006D},   /* chorus 1 */
	{0xE608, 0x031A, 0xBC6E, 0x00000000, 0x0000017C},   /* chorus 2 */
	{0xE610, 0x031A, 0xBC84, 0x00000000, 0x00000083},   /* chorus 3 */
	{0xE620, 0x0269, 0xBC6E, 0x00000000, 0x0000017C},   /* chorus 4 */
	{0xE680, 0x04D3, 0xBCA6, 0x00000000, 0x0000005B},   /* feedback */
	{0xE6E0, 0x044E, 0xBC37, 0x00000000, 0x00000026},   /* flanger */
	{0xE600, 0x0B06, 0xBC00, 0x0006E000, 0x00000083},   /* short delay */
	{0xE6C0, 0x0B06, 0xBC00, 0x0006E000, 0x00000083} }; /* short delay + feedback */

static const uint16_t reverb_parm[8][28] = {
{ 0xB488, 0xA450, 0x9550, 0x84B5, 0x383A, 0x3EB5, 0x72F4, 0x72A4, 0x7254, 0x7204, 0x7204, 0x7204, 0x4416, 0x4516,
  0xA490, 0xA590, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
{ 0xB488, 0xA458, 0x9558, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4448, 0x4548,
  0xA440, 0xA540, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
{ 0xB488, 0xA460, 0x9560, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4416, 0x4516,
  0xA490, 0xA590, 0x842C, 0x852C, 0x842C, 0x852C, 0x842B, 0x852B, 0x842B, 0x852B, 0x842A, 0x852A, 0x842A, 0x852A },
{ 0xB488, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7284, 0x7254, 0x7224, 0x7224, 0x7254, 0x7284, 0x4448, 0x4548,
  0xA440, 0xA540, 0x842B, 0x852B, 0x842B, 0x852B, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529 },
{ 0xB488, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7254, 0x7234, 0x7224, 0x7254, 0x7264, 0x7294, 0x44C3, 0x45C3,
  0xA404, 0xA504, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
{ 0xB4FF, 0xA470, 0x9570, 0x84B5, 0x383A, 0x3EB5, 0x7234, 0x7234, 0x7234, 0x7234, 0x7234, 0x7234, 0x4448, 0x4548,
  0xA440, 0xA540, 0x842A, 0x852A, 0x842A, 0x852A, 0x8429, 0x8529, 0x8429, 0x8529, 0x8428, 0x8528, 0x8428, 0x8528 },
{ 0xB4FF, 0xA470, 0x9500, 0x84B5, 0x333A, 0x39B5, 0x7204, 0x7204, 0x7204, 0x7204, 0x7204, 0x72F4, 0x4400, 0x4500,
  0xA4FF, 0xA5FF, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520 },
{ 0xB4FF, 0xA490, 0x9590, 0x8474, 0x333A, 0x39B5, 0x7204, 0x7204, 0x7204, 0x7204, 0x7204, 0x72F4, 0x4400, 0x4500,
  0xA4FF, 0xA5FF, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520, 0x8420, 0x8520 } };
/* where each of the 28 reverb words goes: INITn register (1..4) and channel */
static const uint8_t reverb_cmds[28][2] = {
  {1,0x03}, {1,0x05}, {4,0x1F}, {1,0x07}, {2,0x14}, {2,0x16}, {1,0x0F}, {1,0x17},
  {1,0x1F}, {2,0x07}, {2,0x0F}, {2,0x17}, {2,0x1D}, {2,0x1F}, {3,0x01}, {3,0x03},
  {1,0x09}, {1,0x0B}, {1,0x11}, {1,0x13}, {1,0x19}, {1,0x1B}, {2,0x01}, {2,0x03},
  {2,0x09}, {2,0x0B}, {2,0x11}, {2,0x13} };

/* INITn: n = 1 DATA1 reg 2, 2 DATA2 reg 2, 3 DATA1 reg 3, 4 DATA2 reg 3 */
static void init_w(int n, int c, uint16_t v) { W16((n & 1) ? 1 : 2, n <= 2 ? 2 : 3, c, v); }

/* ---------------------------------------------------------------- the chip */
static void send_array(const uint16_t *p)
{
    for (int n = 1; n <= 4; n++)
        for (int i = 0; i < 32; i++) init_w(n, i, *p++);
}

static void update_equalizer(int bass, int treble)
{
    init_w(4, 0x01, bass_parm[bass][0]);
    init_w(4, 0x11, bass_parm[bass][1]);
    init_w(3, 0x11, treble_parm[treble][0]);
    init_w(3, 0x13, treble_parm[treble][1]);
    init_w(3, 0x1b, treble_parm[treble][2]);
    init_w(4, 0x07, treble_parm[treble][3]);
    init_w(4, 0x0b, treble_parm[treble][4]);
    init_w(4, 0x0d, treble_parm[treble][5]);
    init_w(4, 0x17, treble_parm[treble][6]);
    init_w(4, 0x19, treble_parm[treble][7]);
    uint16_t w = bass_parm[bass][2] + treble_parm[treble][8];
    init_w(4, 0x15, (uint16_t)(w + 0x0262));
    init_w(4, 0x1d, (uint16_t)(w + 0x8362));
}

static void update_chorus(void)
{
    init_w(3, 0x09, chorus_parm[cho_mode].feedback);
    init_w(3, 0x0c, chorus_parm[cho_mode].delay_offset);
    init_w(4, 0x03, chorus_parm[cho_mode].lfo_depth);
    W32(1, 1, 9, chorus_parm[cho_mode].delay);       /* HWCF4 */
    W32(1, 1, 10, chorus_parm[cho_mode].lfo_freq);   /* HWCF5 */
    W32(1, 1, 13, 0x8000);                           /* HWCF6 */
    W32(1, 1, 14, 0x0000);                           /* HWCF7 */
}

static void update_reverb(void)
{
    for (int i = 0; i < 28; i++) init_w(reverb_cmds[i][0], reverb_cmds[i][1], reverb_parm[rev_mode][i]);
}

static void tweak_voice(int i)
{
    WR16(P_ENVVOL, i, 0x8000); WR16(P_ENVVAL, i, 0x8000);
    WR16(P_DCYSUS, i, 0x7F7F); WR16(P_ATKHLDV, i, 0x7F7F); WR16(P_ATKHLD, i, 0x7F7F);
    WR16(P_PEFE, i, 0); WR16(P_LFO1VAL, i, 0x8000); WR16(P_LFO2VAL, i, 0x8000);
    WR16(P_IP, i, 0xE000); WR16(P_IFATN, i, 0xFF00);
    WR16(P_FMMOD, i, 0); WR16(P_TREMFRQ, i, 0); WR16(P_FM2FRQ2, i, 0);
}

static void init_chip(void)
{
    W16(1, 1, 29, 0x0059);   /* HWCF1 */
    W16(1, 1, 30, 0x0020);   /* HWCF2 */
    W16(1, 1, 31, 0);        /* HWCF3: audio off while setting up */
    for (int c = 0; c < 32; c++) WR16(P_DCYSUSV, c, 0x0080);
    for (int c = 0; c < 32; c++) {
        WR16(P_ENVVOL, c, 0); WR16(P_ENVVAL, c, 0); WR16(P_DCYSUS, c, 0); WR16(P_ATKHLDV, c, 0);
        WR16(P_LFO1VAL, c, 0); WR16(P_ATKHLD, c, 0); WR16(P_LFO2VAL, c, 0); WR16(P_IP, c, 0);
        WR16(P_IFATN, c, 0); WR16(P_PEFE, c, 0); WR16(P_FMMOD, c, 0); WR16(P_TREMFRQ, c, 0);
        WR16(P_FM2FRQ2, c, 0); WR32(P_PTRX, c, 0); WR32(P_VTFT, c, 0); WR32(P_PSST, c, 0);
        WR32(P_CSL, c, 0); WR32(P_CCCA, c, 0);
    }
    for (int c = 0; c < 32; c++) { WR32(P_CPF, c, 0); WR32(P_CVCF, c, 0); }
    W32(1, 1, 20, 0); W32(1, 1, 21, 0); W32(1, 1, 22, 0); W32(1, 1, 23, 0);   /* SMALR/SMARR/SMALW/SMARW */
    send_array(init1);
    send_array(init2);       /* the driver waits 1024 samples before this one; the chip model does not need it */
    send_array(init3);
    W32(1, 1, 9, 0); W32(1, 1, 10, 0x83); W32(1, 1, 13, 0x8000);   /* HWCF4/5/6 */
    send_array(init4);
    /* voices 30 and 31: idle at the FM addresses (the card's FM pass-through) */
    WR16(P_DCYSUSV, 30, 0x80); WR32(P_PSST, 30, 0xFFFFFFE0); WR32(P_CSL, 30, 0x00FFFFE8);
    WR32(P_PTRX, 30, 0); WR32(P_CPF, 30, 0); WR32(P_CCCA, 30, 0x00FFFFE3);
    WR16(P_DCYSUSV, 31, 0x80); WR32(P_PSST, 31, 0x00FFFFF0); WR32(P_CSL, 31, 0x00FFFFF8);
    WR32(P_PTRX, 31, 0); WR32(P_CPF, 31, 0x8000); WR32(P_CCCA, 31, 0x00FFFFF3);
    /* no FM here: the pair stays silent (the card would mix the OPL3 in through them) */
    WR32(P_VTFT, 30, 0); WR32(P_VTFT, 31, 0); WR32(P_CVCF, 30, 0); WR32(P_CVCF, 31, 0);
    for (int c = 0; c < NV; c++) tweak_voice(c);   /* (its ATKHLDV write triggers the envelope: silenced right after) */
    for (int c = 0; c < NV; c++) { WR16(P_DCYSUSV, c, 0x807F); WR32(P_VTFT, c, 0); WR32(P_CVCF, c, 0); }
    W16(1, 1, 31, 0x4);      /* HWCF3: audio on */
    update_equalizer(5, 9);
    update_chorus();
    update_reverb();
}

/* ----------------------------------------------------------------- channels */
static void chan_reset(int c, int full)
{
    chan_t *p = &ch[c];
    if (full) { memset(p, 0, sizeof *p); p->drum = (c == 9); }
    p->ctl[7] = 100; p->ctl[10] = 64; p->ctl[11] = 127; p->ctl[1] = 0; p->ctl[64] = 0;
    p->ctl[91] = 40; p->ctl[93] = 0;
    p->bend = 0; p->pressure = 0; p->rpn = 0x3fff; p->nrpn = 0x3fff; p->rpn_sel = 0;
    if (full) { p->bend_range = 256; p->coarse = 0; p->fine = 0; }
}

static int get_bank(const chan_t *p) { return p->drum ? 128 : p->bank_msb; }

/* ------------------------------------------------------------------- zones */
static const awe_preset *find_preset(int bank, int instr)
{
    int lo = 0, hi = bk->n_presets - 1;
    while (lo <= hi) {
        int m = (lo + hi) / 2; const awe_preset *p = &bk_pre[m];
        int d = (p->bank - bank) ? (p->bank - bank) : (p->instr - instr);
        if (!d) return p;
        if (d < 0) lo = m + 1; else hi = m - 1;
    }
    return 0;
}

static int search(int key, int vel, int instr, int bank, const awe_zone **t)
{
    const awe_preset *p = find_preset(bank, instr);
    int n = 0;
    if (!p) return 0;
    for (int i = 0; i < p->n && n < MAXLAYER; i++) {
        const awe_zone *z = &bk_zone[p->first + i];
        if (key >= z->low && key <= z->high && vel >= z->vellow && vel <= z->velhigh) t[n++] = z;
    }
    return n;
}

static int get_zone(const chan_t *p, int key, int vel, const awe_zone **t)
{
    int bank = get_bank(p), preset = p->program;
    int n = search(key, vel, preset, bank, t);
    if (!n) {
        int dp = (bank == 128) ? 0 : preset, db = (bank == 128) ? 128 : 0;   /* default drum kit 0, default bank 0 */
        if (dp != preset || db != bank) n = search(key, vel, dp, db, t);
    }
    return n;
}

/* ------------------------------------------------------- parameter compute */
static int calc_pan(voice_t *v)
{
    const chan_t *p = &ch[v->chn];
    int pan;
    if (v->z->fixpan > 0) pan = 255 - (int)v->z->fixpan * 2;
    else {
        pan = p->ctl[10] - 64;
        if (v->z->pan >= 0) pan += v->z->pan - 64;
        pan = 127 - pan * 2;
    }
    LIMIT(pan, 0, 255);
    /* linear panning (the EMU8000's setting in the Linux driver) */
    if (pan != v->apan) { v->apan = pan; v->aaux = pan ? ((-pan) & 0xff) : 0xff; return 1; }
    return 0;
}

static int calc_volume(voice_t *v)
{
    const chan_t *p = &ch[v->chn];
    int ex = p->ctl[11], vel = v->vel, vol;
    LIMITMAX(vel, 127); LIMIT(ex, 0, 127);
    int mv = p->ctl[7] * v->z->amplitude / 127;
    LIMIT(mv, 0, 127);
    vol = voltab1[mv] + voltab2[vel];
    vol = (vol * 8) / 3;
    vol += v->z->attenuation;
    vol += ((0x100 - vol) * expressiontab[ex]) / 128;
    int m = master_vol; LIMIT(m, 0, 127);
    vol += sf_vol_table[m];
    LIMIT(vol, 0, 255);
    if (v->avol == vol) return 0;
    v->avol = vol;
    if (get_bank(p) != 128 && LO(v->parm.volatkhld) < 0x7d) {
        int at = vel < 70 ? 70 : vel;
        v->acutoff = (at * v->parm.cutoff + 0xa0) >> 7;
    } else v->acutoff = v->parm.cutoff;
    return 1;
}

static int calc_pitch(voice_t *v)
{
    const chan_t *p = &ch[v->chn];
    int off;
    if (v->z->fixkey >= 0) off = (v->z->fixkey - v->z->root) * 4096 / 12;
    else off = (v->note - v->z->root) * 4096 / 12;
    off = (off * v->z->scale_tuning) / 100;
    off += v->z->tune * 4096 / 1200;
    if (p->bend) off += p->bend * p->bend_range / 3072;
    off += p->coarse * 4096 / (12 * 128);
    off += p->fine / 24;
    off += 0xe000 + v->z->rate_offset;
    LIMIT(off, 0, 0xffff);
    if (off == v->apitch) return 0;
    v->apitch = off;
    return 1;
}

static void setup_voice(voice_t *v)
{
    awe_parm *pm = &v->parm;
    int pitch;
    *pm = v->z->parm;
    v->apan = -1; v->avol = -1; v->apitch = -1;
    calc_volume(v); calc_pitch(v); calc_pan(v);
    if (LO(pm->modatkhld) >= 0x80 && pm->moddelay >= 0x8000) {
        pm->moddelay = 0xbfff;
        pitch = (HI(pm->pefe) << 4) + v->apitch;
        if (pitch > 0xffff) pitch = 0xffff;
        v->ftarget = pm->cutoff + LO(pm->pefe);
        LIMIT(v->ftarget, 0, 255);
        v->ftarget <<= 8;
    } else {
        v->ftarget = pm->cutoff << 8;
        pitch = v->apitch;
    }
    if (pitch != 0xffff) {
        v->ptarget = 1 << (pitch >> 12);
        if (pitch & 0x800) v->ptarget += (v->ptarget * 0x102e) / 0x2710;
        if (pitch & 0x400) v->ptarget += (v->ptarget * 0x764) / 0x2710;
        if (pitch & 0x200) v->ptarget += (v->ptarget * 0x389) / 0x2710;
        v->ptarget += (v->ptarget >> 1);
        if (v->ptarget > 0xffff) v->ptarget = 0xffff;
    } else v->ptarget = 0xffff;
    if (LO(pm->modatkhld) >= 0x80) { pm->modatkhld &= ~0xff; pm->modatkhld |= 0x7f; }
    v->vtarget = 0;
    if (LO(pm->volatkhld) >= 0x80) { pm->volatkhld &= ~0xff; pm->volatkhld |= 0x7f; }
}

/* ------------------------------------------------------------ register sets */
#define MOD_SENSE 18
static void set_pitch(voice_t *v, int i) { WR16(P_IP, i, v->apitch); }
static void set_volume(voice_t *v, int i) { WR16(P_IFATN, i, (uint16_t)((LO(v->acutoff) << 8) | LO(v->avol))); }
static void set_pan(voice_t *v, int i) { WR32(P_PSST, i, ((uint32_t)v->apan << 24) | ((v->z->loopstart - 1) & 0xffffff)); }
static void set_fmmod(voice_t *v, int i)
{
    const chan_t *p = &ch[v->chn];
    int pitch = (int8_t)(v->parm.fmmod >> 8);
    pitch += (MOD_SENSE * (p->ctl[1] + p->pressure)) / 1200;   /* gm_modulation: the mod wheel 0..127 */
    LIMIT(pitch, -128, 127);
    WR16(P_FMMOD, i, (uint16_t)(((uint8_t)pitch << 8) | (v->parm.fmmod & 0xff)));
}
static void set_tremfreq(voice_t *v, int i) { WR16(P_TREMFRQ, i, v->parm.tremfrq); }
static void set_fm2frq2(voice_t *v, int i)
{
    const chan_t *p = &ch[v->chn];
    int pitch = (int8_t)(v->parm.fm2frq2 >> 8);
    pitch += (MOD_SENSE * (p->ctl[1] + p->pressure)) / 1200;
    LIMIT(pitch, -128, 127);
    WR16(P_FM2FRQ2, i, (uint16_t)(((uint8_t)pitch << 8) | (v->parm.fm2frq2 & 0xff)));
}

static void hw_start(voice_t *v, int i)
{
    const chan_t *p = &ch[v->chn];
    uint32_t t;
    WR16(P_DCYSUSV, i, 0x0080);
    WR32(P_VTFT, i, 0x0000FFFF);
    WR32(P_CVCF, i, 0x0000FFFF);
    WR32(P_PTRX, i, 0);
    WR32(P_CPF, i, 0);
    set_pitch(v, i);
    WR16(P_ENVVAL, i, v->parm.moddelay);
    WR16(P_ATKHLD, i, v->parm.modatkhld);
    WR16(P_DCYSUS, i, v->parm.moddcysus);
    WR16(P_ENVVOL, i, v->parm.voldelay);
    WR16(P_ATKHLDV, i, v->parm.volatkhld);
    set_volume(v, i);
    WR16(P_PEFE, i, v->parm.pefe);
    WR16(P_LFO1VAL, i, v->parm.lfo1delay);
    WR16(P_LFO2VAL, i, v->parm.lfo2delay);
    set_fmmod(v, i); set_tremfreq(v, i); set_fm2frq2(v, i); set_pan(v, i);
    t = v->parm.chorus + (int)p->ctl[93] * 9 / 10;
    LIMITMAX(t, 255);
    WR32(P_CSL, i, (t << 24) | ((v->z->loopend - 1) & 0xffffff));
    WR32(P_CCCA, i, ((uint32_t)v->parm.filterQ << 28) | ((v->z->start - 1) & 0xffffff));
    WR32(P_00A0, i, 0);
    WR32(P_0080, i, 0);
    t = (uint32_t)v->vtarget << 16;
    WR32(P_VTFT, i, t | v->ftarget);
    WR32(P_CVCF, i, t | 0xff00);
}

static void hw_trigger(voice_t *v, int i)
{
    const chan_t *p = &ch[v->chn];
    uint32_t t = v->parm.reverb + (int)p->ctl[91] * 9 / 10;
    LIMITMAX(t, 255);
    WR32(P_PTRX, i, (t << 8) | ((uint32_t)v->ptarget << 16) | v->aaux);
    WR32(P_CPF, i, (uint32_t)v->ptarget << 16);
    WR16(P_DCYSUSV, i, v->parm.voldcysus);
}

static void hw_release(voice_t *v, int i)
{
    WR16(P_DCYSUS, i, 0x8000 | LO(v->parm.modrelease));
    WR16(P_DCYSUSV, i, 0x8000 | LO(v->parm.volrelease));
}

static void hw_terminate(int i) { WR16(P_DCYSUSV, i, 0x807F); }

/* -------------------------------------------------------------- voice ops */
static int get_voice(void)
{
    enum { OFF, RELEASED, PLAYING, END };
    uint32_t bt[END]; int bv[END];
    for (int k = 0; k < END; k++) { bt[k] = 0xffffffffu; bv[k] = -1; }
    for (int i = 0; i < NV; i++) {
        int s = vo[i].state, b;
        if (s == ST_OFF) b = OFF;
        else if (s == ST_RELEASED || s == ST_PENDING) b = RELEASED;
        else if (PLAYING(s)) b = PLAYING;
        else continue;
        if (vo[i].time < bt[b]) { bt[b] = vo[i].time; bv[b] = i; }
    }
    for (int k = 0; k < END; k++) if (bv[k] >= 0) return bv[k];
    return -1;
}

static void terminate_voice(int i)
{
    hw_terminate(i);
    vo[i].time = use_time++;
    vo[i].state = ST_OFF;
    vo[i].chn = -1; vo[i].z = 0;
}

static void update_voice(int i, int what)
{
    voice_t *v = &vo[i];
    if (!PLAYING(v->state) || v->chn < 0) return;
    if (what & 1) { calc_volume(v); set_volume(v, i); }
    if (what & 2) { calc_pitch(v); set_pitch(v, i); }
    if (what & 4) { if (calc_pan(v)) set_pan(v, i); }
    if (what & 8) { set_fmmod(v, i); set_fm2frq2(v, i); }
}
static void update_channel(int c, int what) { for (int i = 0; i < NV; i++) if (vo[i].chn == c) update_voice(i, what); }

static void note_on(int c, int key, int vel)
{
    const awe_zone *t[MAXLAYER];
    int n = get_zone(&ch[c], key, vel, t);
    if (!n) return;
    for (int k = 0; k < n; k++)                       /* exclusive note off */
        if (t[k]->exclass)
            for (int i = 0; i < NV; i++)
                if (PLAYING(vo[i].state) && vo[i].z && vo[i].z->exclass == t[k]->exclass) terminate_voice(i);
    for (int k = 0; k < n; k++) {
        int i = get_voice();
        if (i < 0) continue;
        if (PLAYING(vo[i].state)) hw_terminate(i);
        voice_t *v = &vo[i];
        v->time = use_time++;
        v->chn = c; v->key = key; v->note = key; v->vel = vel; v->z = t[k];
        setup_voice(v);
        hw_start(v, i);
        v->state = ST_STANDBY;
    }
    for (int i = 0; i < NV; i++)
        if (vo[i].state == ST_STANDBY && vo[i].chn == c) {
            hw_trigger(&vo[i], i);
            vo[i].state = ST_ON; vo[i].ontime = now_ms;
        }
}

static void note_off(int c, int key)
{
    for (int i = 0; i < NV; i++) {
        voice_t *v = &vo[i];
        if (PLAYING(v->state) && v->chn == c && v->key == key) {
            if (v->ontime == now_ms) v->state = ST_PENDING;   /* a too short note: release on the next tick */
            else { v->state = ST_RELEASED; hw_release(v, i); }
        }
    }
}

static void all_sounds_off(int c)
{
    for (int i = 0; i < NV; i++) if (PLAYING(vo[i].state) && vo[i].chn == c) terminate_voice(i);
}
static void all_notes_off(int c)
{
    memset(ch[c].held, 0, sizeof ch[c].held);
    for (int i = 0; i < NV; i++)
        if (vo[i].state & 0x10 && !(vo[i].state & 0x20) && vo[i].chn == c) { vo[i].state = ST_RELEASED; hw_release(&vo[i], i); }
}

/* ------------------------------------------------------------- controllers */
static void rpn_data(int c)
{
    chan_t *p = &ch[c];
    int val = (p->ctl[6] << 7) | p->ctl[38];
    if (p->rpn_sel != 1) return;                       /* NRPN: not taken (the AWE NRPN set is not here yet) */
    switch (p->rpn) {
    case 0: p->bend_range = (p->ctl[6] * 128) + p->ctl[38]; update_channel(c, 2); break;   /* semitones, cents */
    case 1: p->fine = (int16_t)(val - 8192); update_channel(c, 2); break;
    case 2: p->coarse = (int16_t)((p->ctl[6] - 64) * 128); update_channel(c, 2); break;
    }
}

static void control(int c, int n, int v)
{
    chan_t *p = &ch[c];
    p->ctl[n] = v;
    switch (n) {
    case 0: p->bank_msb = v; break;
    case 32: p->bank_lsb = v; break;
    case 7: case 11: update_channel(c, 1); break;
    case 10: update_channel(c, 4); break;
    case 1: update_channel(c, 8); break;
    case 6: case 38: rpn_data(c); break;
    case 98: p->rpn_sel = 2; p->nrpn = (p->nrpn & 0x3f80) | v; break;
    case 99: p->rpn_sel = 2; p->nrpn = (p->nrpn & 0x7f) | v << 7; break;
    case 100: p->rpn_sel = 1; p->rpn = (p->rpn & 0x3f80) | v; break;
    case 101: p->rpn_sel = 1; p->rpn = (p->rpn & 0x7f) | v << 7; break;
    case 64:
        if (v < 64) for (int k = 0; k < 128; k++) if (p->held[k]) { p->held[k] = 0; note_off(c, k); }
        break;
    case 120: all_sounds_off(c); break;
    case 121: chan_reset(c, 0); update_channel(c, 15); break;
    case 123: case 124: case 125: case 126: case 127: all_notes_off(c); break;
    }
}

/* ------------------------------------------------------------------- API */
int awe_init(const awe_hw *h, const void *bank)
{
    const awe_bank_hdr *b = (const awe_bank_hdr *)bank;
    if (!b || b->magic != AWE_BANK_MAGIC || b->ver != AWE_BANK_VER) return -1;
    hw = h; bk = b;
    bk_pre = (const awe_preset *)((const uint8_t *)b + b->off_presets);
    bk_zone = (const awe_zone *)((const uint8_t *)b + b->off_zones);
    memset(vo, 0, sizeof vo);
    for (int i = 0; i < NV; i++) vo[i].chn = -1;
    use_time = 0; now_ms = 0;
    init_chip();
    awe_reset();
    return 0;
}

void awe_reset(void)
{
    for (int i = 0; i < NV; i++) if (vo[i].state != ST_OFF) terminate_voice(i);
    for (int c = 0; c < NCH; c++) chan_reset(c, 1);
    master_vol = 127;
}

void awe_set_master_volume(int v) { master_vol = v; for (int c = 0; c < NCH; c++) update_channel(c, 1); }
void awe_set_eq(int bass, int treble) { if (bass >= 0 && bass < 12 && treble >= 0 && treble < 12) update_equalizer(bass, treble); }

void awe_set_effects(int r, int c)
{
    if (r >= 0 && r < 8) { rev_mode = r; update_reverb(); }
    if (c >= 0 && c < 8) { cho_mode = c; update_chorus(); }
}

void awe_midi(uint8_t st, uint8_t d1, uint8_t d2)
{
    int c = st & 15;
    switch (st & 0xf0) {
    case 0x80: d2 = 0; /* fall through */
    case 0x90:
        if (d2 == 0) {
            if (ch[c].ctl[64] >= 64) { ch[c].held[d1] = 1; break; }
            note_off(c, d1);
        } else { ch[c].held[d1] = 0; note_on(c, d1, d2); }
        break;
    case 0xa0:
        for (int i = 0; i < NV; i++)
            if (vo[i].state == ST_ON && vo[i].chn == c && vo[i].key == d1) { vo[i].vel = d2; update_voice(i, 1); }
        break;
    case 0xb0: control(c, d1 & 0x7f, d2 & 0x7f); break;
    case 0xc0: ch[c].program = d1 & 0x7f; break;
    case 0xd0: ch[c].pressure = d1 & 0x7f; update_channel(c, 8); break;
    case 0xe0: ch[c].bend = (int16_t)(((d2 << 7) | d1) - 8192); update_channel(c, 2); break;
    }
}

void awe_sysex(const uint8_t *p, int n)
{
    if (n < 4 || p[0] != 0xF0) return;
    /* GM on (F0 7E xx 09 01 F7), master volume (F0 7F xx 04 01 ll mm F7) */
    if (p[1] == 0x7E && n >= 6 && p[3] == 0x09 && p[4] == 0x01) { awe_reset(); return; }
    if (p[1] == 0x7F && n >= 8 && p[3] == 0x04 && p[4] == 0x01) { master_vol = p[6]; for (int c = 0; c < NCH; c++) update_channel(c, 1); return; }
    /* Roland GS: F0 41 dd 42 12 aa aa aa vv .. sum F7 */
    if (p[1] == 0x41 && n >= 10 && p[3] == 0x42 && p[4] == 0x12) {
        int a = p[5] << 16 | p[6] << 8 | p[7], v = p[8];
        if (a == 0x40007F && v == 0x00) { awe_reset(); return; }           /* GS reset */
        if (a == 0x400004) { master_vol = v; for (int c = 0; c < NCH; c++) update_channel(c, 1); return; }
        if (a == 0x400130 && v < 8) { awe_set_effects(v, -1); return; }    /* reverb macro */
        if (a == 0x400138 && v < 8) { awe_set_effects(-1, v); return; }    /* chorus macro */
        if ((a & 0xFFF0FF) == 0x401015) {                                  /* use for rhythm part */
            static const uint8_t part2ch[16] = { 9, 0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 14, 15 };
            int c = part2ch[(a >> 8) & 15];
            ch[c].drum = v ? 1 : 0;
            return;
        }
    }
    /* Yamaha XG system on: treat as a reset */
    if (p[1] == 0x43 && n >= 9 && p[3] == 0x4C && p[4] == 0 && p[5] == 0 && p[6] == 0x7E) { awe_reset(); return; }
}

void awe_tick(void)
{
    now_ms++;
    for (int i = 0; i < NV; i++)
        if (vo[i].state == ST_PENDING && vo[i].ontime != now_ms) { vo[i].state = ST_RELEASED; hw_release(&vo[i], i); }
}

int awe_active_voices(void)
{
    int n = 0;
    for (int i = 0; i < NV; i++) if (PLAYING(vo[i].state)) n++;
    return n;
}
