/* SPDX-License-Identifier: GPL-2.0-or-later
   The second firmware slot (flash_layout.h RL_FLASH_FW_EXT_OFF): added to the
   SDK's memmap_default.ld, whose own rules see only what is not taken here.
   Everything in it runs only while a persona does; what boots the board, the
   USB, the LED and the way into BOOTSEL stay in the 128 KB slot, so a board
   whose second slot is missing or old still comes up (red SOS, main.c). Code
   in RAM (.time_critical) stays the SDK script's. */
MEMORY
{
    FLASH_EXT(rx) : ORIGIN = 0x10050000, LENGTH = 256k
}
SECTIONS
{
    .flash_ext : ALIGN(4)
    {
        __flash_ext_start = .;
        *awe_drv.c.o(.text* .rodata*)
        *awe_ctl.c.o(.text* .rodata*)
        *awe_fxdec.c.o(.text* .rodata*)
        *opl3_ctl.c.o(.text* .rodata*)
        *opl3_dmx.c.o(.text* .rodata*)
        *synth_ctl.c.o(.text* .rodata*)
        . = ALIGN(4);
        __flash_ext_end = .;
    } > FLASH_EXT
}
INSERT BEFORE .boot2;
