# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
cmake_minimum_required(VERSION 3.13)
include($ENV{PICO_SDK_PATH}/external/pico_sdk_import.cmake)
project(rl_tierb C CXX ASM)
set(CMAKE_C_STANDARD 11)
pico_sdk_init()

add_executable(rl_tierb
    main.c
    hal_pico.c
    usb_descriptors.c
    usb_audio.c
    usb_core1.c
    ../core/midi_pump.c
    ../core/midi_merge.c
    ../core/bulk_push.c
    ../core/fpga_config.c
    ../core/persona.c
    ../core/persona_select.c
    ../core/telemetry.c
    ../core/link_rx.c
    ../core/settings.c
    ../core/volume.c
    ../core/resample.c
    ../core/status.c
    ../core/flash_layout.c
    ../core/board_rev.c
    ../core/fw_check.c
    ../core/synth_ctl.c
    ../core/opl3_ctl.c
    ../core/opl3_dmx.c
    ../core/synthdef.c
    fw_trailer.c
)
pico_generate_pio_header(rl_tierb ${CMAKE_CURRENT_LIST_DIR}/bulk_link.pio)
pico_generate_pio_header(rl_tierb ${CMAKE_CURRENT_LIST_DIR}/cfg_ser.pio)
pico_generate_pio_header(rl_tierb ${CMAKE_CURRENT_LIST_DIR}/uart_rx.pio)
# Size over speed (-Os) for the code that never runs per sample, so the
# firmware stays inside its 128 KB slot with room to grow: the OPL3 GM drivers
# and the synth defaults (once per MIDI event or reset), and the boot, select
# and bookkeeping code (manifest, persona boot and select, settings, volume,
# status LED, telemetry, USB descriptors, board revision). The bulk transfers
# during a persona boot run in bulk_push.c and hal_pico.c (DMA, flash reads),
# and the image CRCs in fw_check.c: those stay at -O3, as do the audio, USB,
# link, MIDI and GS2K paths.
set_source_files_properties(
    ../core/opl3_ctl.c ../core/opl3_dmx.c ../core/synthdef.c
    ../core/flash_layout.c ../core/persona.c ../core/persona_select.c
    ../core/settings.c ../core/volume.c ../core/status.c ../core/telemetry.c
    ../core/board_rev.c usb_descriptors.c
    PROPERTIES COMPILE_OPTIONS "-Os")
target_include_directories(rl_tierb PRIVATE ${CMAKE_CURRENT_LIST_DIR})
target_link_libraries(rl_tierb pico_stdlib pico_multicore pico_flash hardware_uart hardware_pio hardware_pwm hardware_dma hardware_flash hardware_vreg tinyusb_device tinyusb_board)
# No console: the firmware never initialises stdio (UART0 is the MIDI jack,
# GP0 / GP1 the FPGA configuration pins), so it links no stdio driver and no
# printf. persona.c's BOOT_TRACE prints in the sims only (RL_SIM_TRACE).
pico_enable_stdio_uart(rl_tierb 0)
pico_enable_stdio_usb(rl_tierb 0)
target_compile_definitions(rl_tierb PRIVATE PICO_PRINTF_SUPPORT_FLOAT=0 PICO_PRINTF_SUPPORT_EXPONENTIAL=0)
# Diagnostic UAC2 builds (usb_audio.c), off by default; never for a release.
# RL_UAC2_TEST_COUNTER: the USB audio input carries a sample counter (L) and
#   packet/index numbers (R) instead of audio, to find frames a host drops.
# RL_UAC2_TEST_STATS: on top of that, marks zero-padded frames and puts the
#   delivery state (ring level, feed packets, link errors, main-loop timing,
#   gs2k starvation counters) into the first frames of every packet. Implies
#   RL_UAC2_TEST_COUNTER. Record with tools/rl_uac2_record.py --diag.
#   cmake .. -DCMAKE_BUILD_TYPE=Release -DRL_UAC2_TEST_STATS=ON
option(RL_UAC2_TEST_COUNTER "UAC2 input carries counters instead of audio (diagnostic)" OFF)
option(RL_UAC2_TEST_STATS "UAC2 counters plus delivery state (diagnostic)" OFF)
if(RL_UAC2_TEST_COUNTER)
    target_compile_definitions(rl_tierb PRIVATE RL_UAC2_TEST_COUNTER)
endif()
if(RL_UAC2_TEST_STATS)
    target_compile_definitions(rl_tierb PRIVATE RL_UAC2_TEST_STATS)
endif()
# Firmware self-check trailer (core/fw_check.h): patch length + CRC-32 into
# the linked ELF. Must precede pico_add_extra_outputs so the .bin/.uf2 the
# SDK derives from the ELF carry the patched trailer (POST_BUILD commands
# run in the order they are added).
add_custom_command(TARGET rl_tierb POST_BUILD
    COMMAND python3 ${CMAKE_CURRENT_LIST_DIR}/../../../tools/rl_fwcrc.py
            --objcopy ${CMAKE_OBJCOPY} $<TARGET_FILE:rl_tierb>
    COMMENT "Patching firmware CRC trailer")
pico_add_extra_outputs(rl_tierb)

# bulk-link waveform smoke: pushes one known frame at boot, then idles
add_executable(rl_bulk_test
    bulk_test_main.c
    hal_pico.c
    ../core/bulk_push.c
)
pico_generate_pio_header(rl_bulk_test ${CMAKE_CURRENT_LIST_DIR}/bulk_link.pio)
pico_generate_pio_header(rl_bulk_test ${CMAKE_CURRENT_LIST_DIR}/uart_rx.pio)
target_include_directories(rl_bulk_test PRIVATE ${CMAKE_CURRENT_LIST_DIR})
target_link_libraries(rl_bulk_test pico_stdlib hardware_uart hardware_pio hardware_pwm hardware_dma hardware_flash hardware_vreg)
pico_add_extra_outputs(rl_bulk_test)
