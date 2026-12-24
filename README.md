<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

> [!WARNING]
> **Hardware revision 1.1 only.** Everything in this fork
> ([Ulfenknulfen/rollin-llama](https://github.com/Ulfenknulfen/rollin-llama)):
> firmware, bitstreams, Web Llamero and the release files, is made for
> Rollin' Llama boards of revision 1.1 and does not run on revision 1.0.
> See [Board revisions](#board-revisions).

<!-- Two logos, one per GitHub theme. The #gh-*-mode-only fragments are
     matched by GitHub's own stylesheet against the theme chosen in
     Settings > Appearance (a <picture> with prefers-color-scheme follows
     the OS instead, and GitHub does not rewrite it). Renderers without
     that stylesheet show both. -->
<a href="docs/logo-black.svg#gh-light-mode-only"><img src="docs/logo-black.svg#gh-light-mode-only" alt="Rollin' Llama" width="380"></a>
<a href="docs/logo.svg#gh-dark-mode-only"><img src="docs/logo.svg#gh-dark-mode-only" alt="Rollin' Llama" width="380"></a>

<p>
  <img src="docs/board-front.png" alt="Rollin' Llama board, front" width="400">
  <img src="docs/board-back.png" alt="Rollin' Llama board, back" width="377">
</p>

# Rollin' Llama

> [!NOTE]
> **Boards are now available to order.** Head over to the
> [order page](https://eivindbohler.github.io/rollin-llama/order/) to request
> one, or to join the waitlist if they're sold out.

> [!IMPORTANT]
> **This is a fork** of [eivindbohler/rollin-llama](https://github.com/eivindbohler/rollin-llama).
> It adds the BeepBlaster, OPL3, FB-01, MU50 and AWE32 personas, the synth defaults, an output
> filter switch per synth that also works on USB audio, the MIDI mode files
> and an offline flasher for Windows. The current version is **2.5.1**, in
> `main`: the web flasher, now called [Web Llamero](#web-llamero), shows
> the synths' [displays](#display) and the board's LED live and loads OPL3
> instrument sets of your own. Use the flasher that
> comes with the firmware ([`WebLlamero.exe`](#windows-offline-flasher) or this
> repo's `docs/`): the online flasher of the original project does not know
> this firmware's flash layout and settings. Changes kept in this fork only, not
> meant for the original project, are logged in [`FORK-CHANGES.md`](FORK-CHANGES.md).

Rollin' Llama is a wavetable daughterboard for the 2×13 wavetable header
on a 1990s sound card. It also takes MIDI over USB and through a 3.5 mm
MIDI jack, so it works with anything that speaks MIDI, sound card or not.
On board are nine selectable *personas*. Three are Roland's MT-32, CM-32L
and SC-55 mk2, a fourth is Yamaha's MU50 (in this fork in place of the
SC-55 mk1). Each of them runs the original machine's control firmware on an
HDL model of its hardware inside the FPGA, so what you hear is the original
firmware driving the synth, not a sample set.
The fifth, GS2K, is this project's own GM/GS synth, playing the sample set
of a Yamaha MU2000. The sixth is the
[BeepBlaster 2.0](https://github.com/Ulfenknulfen/Beepblaster-1.0-2.0), a
lo-fi wavetable board of the fork's author (Ulfenknulfen) built from two ATmega328P, with its mode jumper as a
switch: both MCUs run the BeepBlaster's own firmware on HDL models of the
chips. The seventh, OPL3, is a Yamaha YMF262, the FM chip of the Sound Blaster 16
era, playing General MIDI the way the Windows 9x Sound Blaster 16 FM driver
did, with the DMXOPL instruments at the flip of a switch, or with instrument
sets of your own. The eighth is a Yamaha FB-01, the FM module some DOS games of
the late 1980s support, running its original firmware on HDL models of its Z80
and its YM2164. The ninth is a Creative AWE32: its EMU8000 in the FPGA, bit
for bit as a fixed-point model of it, driven by a port of the Linux
emu8000 driver on the RP2040, with the GM and GS banks of Creative's driver.

The Roland, MU50, MU2000, FB-01 and AWE32 ROMs are not included. You supply ROM dumps from your
own units through [Web Llamero](#web-llamero), the web flasher; they never leave your browser. The
BeepBlaster and the OPL3 need nothing: their firmware and instruments are
part of the release.

- [Hardware](#hardware)
- [Personas](#personas)
- [Getting started](#getting-started)
  - [Windows: one-time driver setup](#windows-one-time-driver-setup)
  - [Windows: offline flasher](#windows-offline-flasher)
- [Web Llamero](#web-llamero)
- [Using the board](#using-the-board)
  - [OPL3 instrument sets](#opl3-instrument-sets)
  - [Display](#display)
  - [Synth defaults](#synth-defaults)
- [DOS utility: ROLLIN.COM](#dos-utility-rollincom)
- [MIDI mode files](#midi-mode-files)
- [Releases](#releases)
- [Board revisions](#board-revisions)
- [What's in this repository](#whats-in-this-repository)
- [FAQ](#faq)
- [License](#license)
- [Legal](#legal)

## Hardware

<a href="docs/board-annotated-light.png#gh-light-mode-only"><img src="docs/board-annotated-light.png#gh-light-mode-only" alt="Rollin' Llama board, annotated" width="900"></a>
<a href="docs/board-annotated-dark.png#gh-dark-mode-only"><img src="docs/board-annotated-dark.png#gh-dark-mode-only" alt="Rollin' Llama board, annotated" width="900"></a>

## Personas

| Persona | Synth | Core |
|---|---|---|
| `mt32` | Roland MT-32 (v2.07 firmware) | Intel 8095 (MCS-96) control CPU, LA32 synth, reverb chip |
| `cm32l` | Roland CM-32L (v1.02 firmware) | as the MT-32, with the CM-32L's PCM set |
| `mu50` | Yamaha MU50 (v1.05 firmware), in place of the SC-55 mk1 | H8/3003 CPU + SWP00 (AWM2, 32 voices) + MEG effects, 44.1 kHz |
| `sc55mk2` | Roland SC-55 mk2 (v1.01 firmware) | H8/532 CPU + PCM engine + sub-MCU |
| `gs2k` | GS2K: own GM/GS synth on the Yamaha MU2000 (v2.01) sample set | sample engine + reverb/chorus DSP, voice control on the RP2040, 48 kHz |
| `BB_BTS` | BeepBlaster 2.0, Beeptable mode (jumper 2-3); Beep mode switch for BeepBlaster mode (jumper 1-2) | two ATmega328P (AVR cores) with the BeepBlaster firmware, its PWM-to-line-out network, 48 kHz |
| `OPL3` | Yamaha YMF262 (OPL3), General MIDI as the Windows 9x Sound Blaster 16 FM driver plays it | OPL3 core from [OPL3 FPGA](https://github.com/gtaylormb/opl3_fpga), GM driver on the RP2040, 18 voices, 48 kHz |
| `FB01` | Yamaha FB-01 (firmware v2.09 or v2.06) | Z80 CPU + YM2164 (4-operator FM, 8 voices), 48 kHz |
| `awe32` | Creative AWE32 (EMU8000), GM and GS banks of Creative's driver (SYNTHGM.SBK, SYNTHGS.SBK) | EMU8000 (32 voices, reverb, chorus, EQ), driver on the RP2040, 44.1 kHz |

The LED shows the active persona: blue MT-32, cyan CM-32L, green MU50,
purple SC-55 mk2, amber GS2K and orange AWE32 breathe slowly when idle. Yellow BB_BTS
(light pink in Beep mode) double-blinks instead and sky blue OPL3 (violet with
its other sets) blinks the number of its instrument set and dark wine red FB01
double-blinks, all at 65 % brightness. All of them light at full brightness with each
MIDI message.

Colour, idle effect (breathe, blink or off), the seconds after the last MIDI
message until the idle effect comes back (1 to 10, 3 by default) and the
brightness (10 to 100 %) can be set per persona in the web flasher, under
[Synth defaults](#synth-defaults) → *LED*; the BeepBlaster's and the OPL3's own
colour then holds in all their modes. Blinking, the OPL3 shows its instrument
set: once for SB16, twice for DMXOPL, three to six times for own sets 1 to 4.
None of this changes the red of a start or an error. The *MIDI LED* in the
*Display* section shows live what the LED on the board does, except for brightness
and off: click it to set these for the page alone, kept in this browser.

## Getting started

Use [Web Llamero](#web-llamero), the web flasher. It needs Chrome, Edge or
another Chromium-based browser, because it talks to the board over WebMIDI and
WebUSB. On Windows, start
[`WebLlamero.exe`](#windows-offline-flasher) from the release. On
macOS and Linux, serve this repo's `docs/` folder and open
`http://localhost:8000/`:

    cd docs && python3 -m http.server 8000

Then:

1. Download a firmware release (`.uf2`) from this repo's
   [Releases](../../releases) page.
2. Open the flasher. In the *Connect* section, put the board in BOOTSEL mode,
   then connect.
3. Flash the release, then upload your ROM dumps. They are verified and
   converted entirely in your browser; no ROM data leaves your machine.
   GS2K's six MU2000 files are combined into one data set, so they are
   written together once all six are there.
   *Upload from zip…* takes a zip of dumps and uploads every file inside
   whose SHA-1 matches, whatever it is named; *Erase all ROMs…* wipes them
   from the board again (after a confirmation); firmware and settings stay.
4. Optional: the *Volume* section (shown while the board is in normal MIDI
   mode) sets the headphone/line-out level live; the board stores it a few
   seconds after the last change and restores it on power-up.
5. Optional: the *Synth defaults* section (shown while the board is in
   normal MIDI mode) sets the starting values of every synth, and switches the vintage output stage, a model of the original
   unit's output circuit, for each of the MT-32, CM-32L and SC-55s (GS2K has
   none, see the [FAQ](#faq)); see [Synth defaults](#synth-defaults).
6. Optional: the *Settings* section (shown while the board is in BOOTSEL
   mode) switches the board's extra USB interfaces (audio capture stream,
   USB audio) on; both are off until you enable them. Your computer sees
   each one as its own device, so it may ask for permission once per
   interface. The USB audio input is a 48 kHz stereo source, whichever
   persona is playing.

### Windows: one-time driver setup

macOS and Linux need nothing. Windows does not attach a driver to the
bootloader's PICOBOOT interface on its own, so the flasher can see the board
but not talk to it until you do this once per computer:

- Install [Zadig](https://zadig.akeo.ie/), run it as administrator, tick
  *Options → List All Devices*, choose **RP2 Boot (Interface 1)** (interface
  1, not 0, which is the drive), pick **WinUSB** and install.
- On ARM versions of Windows, Zadig has no driver package to install and will
  fail. Use Device Manager instead: right-click **RP2 Boot**, *Update driver →
  Browse → Let me pick*, choose *Universal Serial Bus devices*, then **WinUsb
  Device**. That attaches the driver but not the device interface GUID an
  application needs, so also run these two lines in an administrator
  PowerShell:

      $d = Get-PnpDevice | Where-Object { $_.InstanceId -like 'USB\VID_2E8A&PID_0003&MI_01*' }
      New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Enum\$($d.InstanceId)\Device Parameters" -Name DeviceInterfaceGUIDs -PropertyType MultiString -Value '{86DFF346-1BBA-47A0-B5CA-18CBB02BEF80}' -Force

Then replug the board in BOOTSEL mode and connect again. Flashing firmware by
dragging a `.uf2` onto the RPI-RP2 drive works without any of this; only ROM
uploads and settings go through PICOBOOT.

### Windows: offline flasher

Each release carries `WebLlamero.exe`: the web flasher as a single
Windows program (64-bit), which works without an internet connection. Start
it and it serves the flasher on `http://localhost:8000/` (reachable only from
your own PC; the next free port is used if 8000 is taken) and opens it in
Chrome or Edge. There is no console window: a llama icon in the notification
area shows that it is running. Click it to open the flasher again,
right-click it to quit. Starting the EXE a second time just reopens the
running flasher.

You still need the firmware `.uf2` from the Releases page, and the driver
setup above still applies. The EXE is not code-signed, so Windows SmartScreen
may warn the first time: *More info → Run anyway*. Its source is in
[`windows/`](windows).

## Web Llamero

<a href="docs/llamero-black.svg#gh-light-mode-only"><img src="docs/llamero-black.svg#gh-light-mode-only" alt="Web Llamero: the llamero behind the Rollin' Llama" width="460"></a>
<a href="docs/llamero.svg#gh-dark-mode-only"><img src="docs/llamero.svg#gh-dark-mode-only" alt="Web Llamero: the llamero behind the Rollin' Llama" width="460"></a>

A *llamero* herds llamas. This one is the web flasher, version 2.5.1, in English
and German, and it does more than flash. It shows the sections that fit the
board's mode, numbered as shown.

| Board | Section | What it does |
|---|---|---|
| normal MIDI mode | *Persona* | switches the synth, the BeepBlaster's Beep mode and the OPL3's instrument set |
| | *Display* | shows the running synth's [display](#display), live |
| | *Synth defaults* | sets the [starting values](#synth-defaults) of each synth, and keeps presets as CSV files |
| | *Volume* | sets the headphone/line-out level |
| both | *Connect* | puts the board in BOOTSEL mode and connects to it |
| BOOTSEL mode | *Firmware* | flashes a `.uf2` and checks the installed one |
| | *ROMs* | verifies, converts and uploads your ROM dumps |
| | *OPL3 instrument sets* | loads up to four [sets of your own](#opl3-instrument-sets) |
| | *Settings* | switches the extra USB interfaces |

Everything runs in the browser; nothing is uploaded to the Internet.

<p align="center"><img src="screenshots/webllamero-persona-display.png" alt="Web Llamero: the persona buttons and the AWE32's channel display" width="760"></p>

The *Display* section shows what the running synth shows, live:

<table>
  <tr>
    <td><img src="screenshots/display-sc55mk2.png" alt="The SC-55 mk2's panel with its level meter" width="380"></td>
    <td><img src="screenshots/display-gs2k.png" alt="The GS2K's display, modelled on the MU2000's" width="380"></td>
  </tr>
  <tr>
    <td align="center"><sub>SC-55 mk2: its own panel, from its firmware</sub></td>
    <td align="center"><sub>GS2K: modelled on the MU2000's display</sub></td>
  </tr>
  <tr>
    <td colspan="2"><img src="screenshots/display-mt32.png" alt="The MT-32's display with a text message" width="760"></td>
  </tr>
  <tr>
    <td colspan="2" align="center"><sub>MT-32: the text messages games send, shown cleanly</sub></td>
  </tr>
</table>

<details>
<summary>Synth defaults: the AWE32's tab</summary>
<p align="center"><img src="screenshots/synth-defaults-awe32.png" alt="Synth defaults of the AWE32: bank, volume, reverb, chorus, equalizer, LED" width="640"></p>
</details>

<sub>The screenshots were taken from Web Llamero with a simulated board; the
display texts and levels are made up for the picture.</sub>

## Using the board

Switch persona with a short press on the button (cycles mt32 → cm32l →
awe32 → mu50 → sc55mk2 → gs2k → BB_BTS → FB01 → OPL3; Web Llamero's persona
buttons and synth-default tabs are in the same order), in Web Llamero,
from DOS with ROLLIN.COM, or from any MIDI player with the
[MIDI mode files](#midi-mode-files). The board remembers the last persona and the
volume and starts there on the next power-up.

The BeepBlaster starts in Beeptable mode (BTS). Its Beep mode, the real
board's mode jumper, is a switch: a long press (1 s) on the button while
BB_BTS runs, the switch in the web flasher, `ROLLIN /B1` and `/B0`, or the
two Beep mode files. The switch itself is not stored: after a power-up or
a switch to another persona the BeepBlaster starts in BTS mode, or in Beep
mode if that is its start mode under [Synth defaults](#synth-defaults).

### OPL3 instrument sets

The OPL3 starts with the instruments of the Windows 9x Sound Blaster 16 FM
driver, the *SB16 Windows Instruments*. Its second bank, [DMXOPL](https://github.com/sneakernets/DMXOPL) by Sneakernets, is
a switch the same way: a long press (1 s) on the button while OPL3 runs, the
switch in the web flasher, `ROLLIN /D1` and `/D0`, or the two DMXOPL files.
It switches live, without restarting the persona. The switch is not stored
either: the OPL3 starts with the SB16 Windows Instruments, or with DMXOPL if that
is its start bank under [Synth defaults](#synth-defaults).

Beside these two the board holds four instrument sets of your own. In the web
flasher, in BOOTSEL mode, *OPL3 instrument sets* loads a `.op2` file (the DMX
GENMIDI format) or takes the set out of a WAD: Doom, Heretic, Hexen and Strife
bring their own. The conversion runs in the browser, and no release contains
such a set. In MIDI mode the flasher lists the sets by name under the OPL3; a
long press on the button steps through all sets on the board, and *Synth
defaults* picks the one the OPL3 starts with. They use the driver of the DMXOPL
bank: up to two voices per note, no four-operator voices. Firmware updates keep
them, `rollin-llama-full.uf2` erases them.

### Display

Web Llamero shows the display of the running synth, live over USB-MIDI. The
board sends it only while the page is open and visible.

- **MT-32, CM-32L, SC-55 mk2 and MU50**: what the synth's own firmware writes to
  its front panel. The CM-32L has no display, but its firmware writes to one all
  the same.
- **Text messages** that games and MIDI files send to the MT-32 and CM-32L: with
  *Show text messages cleanly* (on by default) each stays for at least 5 seconds
  and has no old characters behind it. Switch it off to see exactly what the
  synth shows: a CM-32L, for one, does not clear behind a short text.
- **SC-55**: its panel shows one part at a time, and the board has no buttons to
  change it. Click a part in the level meter for its instrument, bank, level,
  pan, sends, key shift and MIDI channel; a second click brings the original
  panel back. These values are followed from the MIDI messages, with the General
  MIDI names.
- **GS2K**: a display modelled on the MU2000's. No Yamaha firmware runs on the
  board, so it is made from the MIDI messages. The instrument names come from
  your MU2000 ROMs, and the bank is the one that plays: 0 when there is no such
  variation. The GS2K knows GS banks only (CC 0), not XG's (CC 32).
- **FB-01**: what its firmware writes to its LCD, 16 characters.
- **BeepBlaster, OPL3 and AWE32**: a dot-matrix display of our own, made from the MIDI
  messages too.

For the GS2K, BeepBlaster and OPL3 a click on a channel, or the arrow keys, picks
the one shown.

On Windows only one program at a time can usually open the board's USB-MIDI
port, so play from the sound card, the MIDI jack or another computer while you
watch.

### Switching personas mid-song

The board keeps what the music has set up on each MIDI channel: bank and
program, volume, pan, expression, and the reverb and chorus sends (CC 0, 32,
7, 10, 11, 91, 93), and the GS reverb and chorus settings (macro, type,
level, time, ...). After a persona switch it sends them to the new persona,
right after your synth defaults: the song plays on with its instruments and
effects instead of a piano on every channel. A reset from the music (GS
Reset, GM System On, an MT-32 reset) clears what it keeps, as it does on the
synth. Notes that were held stop with the switch. An MT-32 and a GM synth
number their instruments differently, so a program carried from one to the
other sounds as the new synth's instrument of that number.

### Synth defaults

The web flasher's *Synth defaults* section sets the starting values of each
synth, for the parameters the originals take over MIDI:

| Persona | Parameters |
|---|---|
| MT-32, CM-32L | master tune, master volume, reverb mode (room, hall, plate, tap delay), reverb time and level; vintage output stage on or off (live) |
| SC-55 mk2 | master tune, master volume, transpose, master pan; reverb type, character, pre-LPF, level, time, delay feedback; chorus type, pre-LPF, level, feedback, delay, rate, depth, send to reverb; the reverb and chorus send of all parts; vintage output stage on or off (live) |
| GS2K | as the SC-55 mk2, without master tune, transpose, master pan and output stage |
| MU50 | mode (XG, TG300B, C/M, DOC, PERFORM), master tune, master volume, transpose; reverb and chorus type, return and the send of all parts |
| BeepBlaster | start mode: BTS or Beep |
| FB-01 | setup (single, mono 8, dual, split: its configurations 17 to 20), master tune, master volume; of instruments 1 and 2 the MIDI channel, voice bank, voice, octave, detune, level and pan; of instrument 1 also portamento, pitch bend range and poly or mono |
| AWE32 | bank: GS (SYNTHGS.SBK) or GM (SYNTHGM.SBK), master volume; reverb type and chorus type (the driver's eight each), bass and treble (0 to 11), the reverb and chorus send of all parts |
| OPL3 | start bank: SB16 Windows Instruments, DMXOPL or one of your own sets; SB16 output filter on or off (live) |

The FB-01 has no reset message, so it gets them once, after it starts. What a
voice or the setup brings along (bend range, portamento, poly or mono,
instrument 2's channel, voice and detune) shows as *from the voice* or *from the
setup* until you set it; picking another voice or setup keeps what you set.

Each parameter is either *Original*, the synth's own value, or yours. The
board sends yours after the persona starts and again right after every
reset a game or MIDI file sends (GS Reset, GM / GM2 System On, an MT-32
reset), so they are the synth's starting point and anything the music sets
afterwards still wins. A typical use: the GS default chorus send is 0, so
the SC-55's chorus is rarely heard unless a song asks for it; a default
send of, say, 30 brings it in for every song. Changes apply live while the
persona runs, but the board writes them to its flash only when you press
*Save*: trying values out costs no flash writes, and unsaved changes are
gone after a power-off. Every synth's tab has the same rows: name, slider or
list, current value, and *Original* as long as you have not set the
parameter. The original value is the one a reset leaves (the GS Reset
values; for the MT-32 and CM-32L the power-up state, room reverb, time 6, level 3, volume 100, 440 Hz). *Default* next to
a parameter, or *Restore defaults* for the whole synth, sets it back to
original; the flasher sends that value to the running synth at once, like
moving the slider (press *Save* to keep it). The GS2K's original reverb is a
hall of its own that no GS reverb type gives, *Hall* in the list; the board
sets it at once too.
*Export CSV* downloads the values the board holds for every synth as a CSV
file (`synth,index,parameter,value,meaning`, one row per parameter, value a
number or `original`); *Import CSV* loads such a file back into the board,
checks every value's range first, asks which of the synths in the file to
take (the others keep what the board holds), and changes only what differs. As with
any edit, *Save* keeps the imported values. The file opens in any
spreadsheet program, so presets can be kept and shared.
The vintage output stage is not a MIDI parameter: the board switches it in
the FPGA, at once and for that synth alone, on the analog output and on USB
audio alike, and it is off by default. A
board that had it on per family (MT-32/CM-32L, SC-55s) in older firmware
comes up with it on for both synths of that family.
The BeepBlaster's and the OPL3's originals have no such parameters; for
them the section sets the mode they start in after a power-up or a switch
from another persona (BB_Beep and OPL3_DMX by name, or `ROLLIN /B1` and
`/D1`, still select a mode directly, and `/B0` or `/D0` while the persona
runs switch it off). Sent from another persona, `/B0` and `/D0` start the
persona in its start mode; if that is Beep or DMXOPL, send them once more.

## DOS utility: ROLLIN.COM

`dos/ROLLIN.COM` switches the card's mode and output filters and sets its
volume from the DOS machine the card sits in, over the MPU-401 port (default
330, or give the base in hex as the last argument).

    ROLLIN mt32           select a mode: mt32, cm32l, awe32, mu50, sc55mk2,
                          gs2k, BB_BTS, FB01, OPL3
    ROLLIN mu50 300       same, on an MPU-401 at port 300
    ROLLIN /B1            BB_BTS with Beep mode on (/B0: off)
    ROLLIN /D1            OPL3 with the DMXOPL instruments (/D0: the
                          SB16 Windows Instruments)
    ROLLIN /F1 mt32       output filter of one synth on (/F0: off): mt32,
                          cm32l, sc55mk2 (the vintage output stage)
                          or opl3 (the SB16 output filter)
    ROLLIN /F1 mt32 300   same, on an MPU-401 at port 300
    ROLLIN /V100          set the headphone/line-out volume, 0..127
                          (127 = full, 0 = mute)

Nothing is echoed back over MIDI, so success shows as the card's LED
changing color (mode) or the level changing (volume). The volume is stored
on the card a few seconds after the last change and comes back on power-up.
`/F` does not change the mode: the synth named takes the filter at once if it
runs, else from its next start. It holds until power-off; to keep it, set it
in the web flasher under [Synth defaults](#synth-defaults) and press *Save*,
or put the command in `AUTOEXEC.BAT`.

## MIDI mode files

[`Midi-Modes/`](Midi-Modes/) holds one tiny Standard MIDI File per persona.
Each contains a single SysEx message (`F0 7D 52 4C 01 <mode> F7`), the same
command ROLLIN.COM sends. Play one with any MIDI player through the port the
board is on (sound card wavetable header, USB-MIDI or the 3.5 mm MIDI in), and
the board switches persona; the LED changes color to confirm. Handy on older
Windows versions (e.g. Windows 98/XP with Media Player or any sequencer),
where neither the web flasher nor ROLLIN.COM is an option.

| File | Persona | LED |
|---|---|---|
| `RollinLlama_mt32.mid` | `mt32` (MT-32) | blue |
| `RollinLlama_cm32l.mid` | `cm32l` (CM-32L) | cyan |
| `RollinLlama_mu50.mid` | `mu50` (Yamaha MU50) | green |
| `RollinLlama_sc55mk2.mid` | `sc55mk2` (SC-55 mk2) | purple |
| `RollinLlama_mu2000.mid` | `gs2k` (GS2K, MU2000 sample set) | amber |
| `RollinLlama_awe32.mid` | `awe32` (Creative AWE32) | orange |
| `RollinLlama_BB_BTS.mid` | `BB_BTS` (Beeptable mode) | yellow, double blink |
| `RollinLlama_BB_Beep_on.mid` | `BB_BTS`, Beep mode on (BeepBlaster mode) | light pink, double blink |
| `RollinLlama_BB_Beep_off.mid` | `BB_BTS`, Beep mode off (Beeptable mode) | yellow, double blink |
| `RollinLlama_OPL3.mid` | `OPL3` (Yamaha YMF262, General MIDI) | sky blue, double blink |
| `RollinLlama_OPL3_DMX_on.mid` | `OPL3`, DMXOPL instruments | violet, double blink |
| `RollinLlama_OPL3_DMX_off.mid` | `OPL3`, SB16 Windows Instruments | sky blue, double blink |
| `RollinLlama_FB01.mid` | `FB01` (Yamaha FB-01) | dark wine red (#721510), double blink |

The choice is remembered across power cycles, as with the button; Beep
mode and the DMXOPL bank are not (their start values are, under
[Synth defaults](#synth-defaults)).

## Releases

Each release carries two firmware files. Both hold the RP2040 firmware, all
six FPGA bitstreams (one serves the BeepBlaster, in both modes, the OPL3 and the FB-01)
and the OPL3's DMXOPL bank, and neither holds ROM data.

- `rollin-llama.uf2` is the update file. It replaces the firmware and the
  bitstreams and leaves the ROMs, the settings and your own OPL3 instrument
  sets alone. It is 20 MB. Use
  this one.
- `rollin-llama-full.uf2` is the recovery file. It rewrites the lower 16 MB
  of the flash, so the ROMs and your own OPL3 instrument sets have to be
  uploaded again afterwards and the settings go back to their defaults. The settings are the USB interfaces,
  the volume, the last persona and the synth defaults. It is 33.6 MB and
  takes a few minutes to flash.

The release also holds the [offline flasher](#windows-offline-flasher)
`WebLlamero.exe`, [`ROLLIN.COM`](#dos-utility-rollincom) and the
licenses of the BeepBlaster firmware, DMXOPL and S-MU2000. Flash the firmware
with the flasher of the same release: an older one may not know its settings
and would overwrite your synth defaults when it saves. Going back to an older
firmware can reset the settings, so export your synth defaults as CSV first.

When a release changes the flash layout, as v1.1.4 did, it ships as the
full file only, and its release notes say so.

Either file can be flashed with the web flasher or by dragging it onto the
RPI-RP2 drive in BOOTSEL mode. The ROMs need the web flasher, because the
GS2K samples and the SC-55 mk2's wave ROMs live in the upper 16 MB of the
flash, which a `.uf2` cannot reach.

## Board revisions

- **Rev 1.0**: 64 Mbit SDRAM, 128 Mbit flash. Runs firmware up to v1.0.x.
- **Rev 1.1**: 2 × 64 Mbit PSRAM, 256 Mbit flash, -2 speed grade FPGA. All
  personas stay resident; firmware v1.1.0 and up. GS2K needs this board.

Firmware images declare the board revision they need; the flasher reads
the board's revision and refuses an image it cannot run, and the firmware
checks the same thing at boot (LED pulses red if it finds a mismatch).

## What's in this repository

This repository holds the FPGA design for all nine personas, the RP2040
firmware, the simulations, the build scripts, the web flasher and the DOS
utility. [BUILDING.md](BUILDING.md) explains how to build and test each part.
The board design is not in this repository.

| Path | Content |
|---|---|
| `hdl/` | The FPGA design in SystemVerilog: the card tops, the 8095 CPU, the board logic of each Roland persona, the GS2K engine, the BeepBlaster (`hdl/bb`: the AVR MCU, the board, its firmware), the OPL3 (`hdl/opl3`), the FB-01 (`hdl/fb01`), the MU50 (`hdl/mu50`) and the AWE32's EMU8000 (`hdl/awe32`). |
| `fw/rp2040/` | The RP2040 firmware. |
| `sim/` | The Verilator test benches. |
| `build/`, `board/` | The Vivado build scripts and the pin and timing constraints. |
| `tools/` | The table generators, the ROM staging, the flash image builder and the GS2K pack builder. |
| `design/` | Design notes on the analog output stage and the PSRAM. |
| `docs/` | Web Llamero, the web flasher, a static page. |
| `windows/` | The source of `WebLlamero.exe`, the offline flasher. |
| `dos/` | `ROLLIN.COM` and its source. |
| `Midi-Modes/` | MIDI files that switch the persona from any MIDI player. |
| `screenshots/` | The pictures of Web Llamero in this README. |
| `ext/` | The mt32-hdl and sc55-hdl submodules. |

### mt32-hdl and sc55-hdl

The models of Roland's custom chips live in two separate repositories. This
one includes them as git submodules under `ext/`.

- [mt32-hdl](https://github.com/eivindbohler/mt32-hdl) has the LA32 synthesis
  chip and the Boss reverb chip of the MT-32 and CM-32L. They were written
  from specifications, and the specifications were written from the source
  code of [Munt](https://github.com/munt/munt). The register interface
  between the CPU and the LA32 comes from an analysis of the control ROM,
  because Munt does not model it.
- [sc55-hdl](https://github.com/eivindbohler/sc55-hdl) has the SC-55's
  H8/532 CPU, its PCM chip in both generations, and the mk2's M37450 sub-MCU.
  Everything in it derives from
  [Nuked-SC55](https://github.com/nukeykt/Nuked-SC55).

Both repositories hold the test vectors the chip models must pass, generated
from the emulators. Each README says where each part came from and lists the
behavior that follows the emulator rather than the chip.

The Roland personas in this repository add the rest of each machine around
those chips: the MT-32's Intel 8095 CPU, the memory maps, the gate arrays,
the MIDI and display paths, and the connection to the card's PSRAM, DAC and
RP2040.

## FAQ

**Where do I get the ROMs?**

From units you own: dump them yourself. The flasher checks each file you
upload against the reference hash and refuses anything else. If you own
the real units but find it hard to dump the ROMs, they should also be
available for download at archive.org: try searching for "sc 55 rom set"
and "mt 32 rom set", and on mdk.cab: mu2000 -> "standalone set".

**Which ROM versions are supported?**

Exactly these, byte for byte. File names do not matter: you pick which
ROM you are uploading, and the file is checked against the expected size
and hash.

| Persona | ROM | Size | SHA-1 |
|---|---|---|---|
| MT-32 v2.07 | Control ROM | 128 KiB | `47b52adefedaec475c925e54340e37673c11707c` |
| | PCM ROM | 512 KiB | `f6b1eebc4b2d200ec6d3d21d51325d5b48c60252` |
| CM-32L v1.02 | Control ROM | 64 KiB | `a439fbb390da38cada95a7cbb1d6ca199cd66ef8` |
| | PCM ROM | 1 MiB | `289cc298ad532b702461bfc738009d9ebe8025ea` |
| SC-55 mk2 v1.01 | ROM 1 (CPU) | 32 KiB | `b91bb1d9dccffe831b7cfde7800a3fe32b2fbda6` |
| | Sub-MCU ROM | 4 KiB | `4d48578d811a762a8e7bfaf18989bcac70ae1ba4` |
| | ROM 2 | 512 KiB | `078cb5feea05e80bb9a1bb857a2163ee434fd053` |
| | Wave ROM 1 | 2 MiB | `96708cb21381c2fd03de4babbf7aea301c7594a6` |
| | Wave ROM 2 | 1 MiB | `4d91cdeaed048d653dbf846a221003c3a3f08279` |
| GS2K (MU2000 v2.01) | Program ROM (high) | 2 MiB | `00d008b6a2536a71681ce2f4fd1a5853406f82f2` |
| | Program ROM (low) | 2 MiB | `fd8fe6a5cbba028d847453c004cb2dcf9ba02013` |
| | Wave ROM 1 (IC49) | 8 MiB | `e7098246b33c3cf22ed8cc15ed6383f8a06d17e9` |
| | Wave ROM 2 (IC50) | 8 MiB | `d45a2e85859e05046f3ede8317a9bb0b88898116` |
| | Wave ROM 3 (IC53) | 8 MiB | `9e8b55c2cbac3f69cc0b17aeaf02053145bfaeda` |
| | Wave ROM 4 (IC54) | 8 MiB | `7670d672e24d6388fa92799175f35869a140c451` |
| MU50 v1.05 | Program ROM (xr174c0.ic7) | 512 KiB | `9ca892920598f9fdf08544dac4c0e54e7d46ee3c` |
| | Wave ROM 1 (xq057c0.ic18) | 2 MiB | `32f653c7644d060f5a6d63a435ae3a7412386d92` |
| | Wave ROM 2 (xq058c0.ic19) | 2 MiB | `adf68689b4842ec5bc9b0ea1bb99cf66d2dec4de` |
| FB-01 v2.09 | Program ROM (IC11) | 32 KiB | `049c482d6c91b7e2846757dd0f5138e0d8b687f0` |
| FB-01 v2.06 (either one) | Program ROM (IC11) | 32 KiB | `4916469e1d40692c0a1de09fed0b95e2ceccc01e` |
| AWE32 | `awe32.raw` (sound ROM dump with its header word, as AWE-DUMP writes it) | 1 MiB | `6ac3c1317c1acb83902397d7767763cca4de357a` |
| | `SYNTHGM.SBK` (GM bank of Creative's driver) | 34,832 B | `41d5d208afdd39c0b2b2041d7835f254e7b44761` |
| | `SYNTHGS.SBK` (GS bank of Creative's driver) | 577,322 B | `a4c2b6b31395f141baa0170b84ab0d5efc535914` |

**Does it work without a wavetable header, or outside a PC?**

Yes. USB-C power plus USB-MIDI or the 3.5 mm MIDI in is all it needs; the
wavetable header is just one of the three MIDI inputs.

**My MT-32 or CM-32L persona stays silent.**

Like the originals, they ignore MIDI channel 1. Play on channels 2 to 10.
The SC-55 mk2, the MU50 and the AWE32 respond on all 16.

**The LED is red.**

The firmware could not start the selected persona: a ROM set is missing or
incomplete, or the image was built for a different board revision. Put the
board in BOOTSEL mode and open the flasher; its ROM section shows what is on
the board. Pressing the button retries with the next persona.

**The LED blinks SOS in red** (three short, three long, three short).

The firmware found its own flash contents damaged (it checks a CRC at every
power-up, from v1.1.3). The board still shows up over USB, so open the
flasher, connect, and flash the firmware again; the Firmware section shows
the same check for the board and for the file before it is written.

**Can I use it as a USB audio interface?**

Yes, as a 48 kHz stereo input to the computer, whichever persona is
playing. It is off by default; turn it on in the flasher's Settings section.  
There's also support for a separate capture stream interface. This is primarily
meant as a debugging tool, and is not a sound device. It is bit-exact as long
as the vintage output stage is off; with the stage on it carries the filtered
signal.

**How is this different from a software emulator?**

For the Roland personas, it is the original control firmware running on
hardware models of the original chips at their native clocks, inside the
FPGA. Timing, mixing and the DAC rate are the synth's own, not an
approximation of them.

**What is the BeepBlaster persona?**

The [BeepBlaster 2.0](https://github.com/Ulfenknulfen/Beepblaster-1.0-2.0)
is a Wave Blaster board by Ulfenknulfen, the author of this fork: board,
firmware and modes are his. Two ATmega328P play General MIDI with a small
wavetable synth, each MCU driving one channel through PWM pins and a
resistor network. Parts of the firmware are based on Daniel Lehenbauer's
[arduino-midi-sound-module](https://github.com/DLehenbauer/arduino-midi-sound-module)
(MIT License), changed and extended. Its
jumper selects Beeptable mode or BeepBlaster mode; here that is `BB_BTS`
and its Beep mode switch.
The card runs the BeepBlaster's own firmware on two AVR models, cycle for
cycle, and turns their PWM duty into the line output the board's resistors
and capacitors make of it. Both MCUs run the same program on the same input;
they differ only in when they start (U2 7.3 ms after U1), which gives the
board its wide, slightly drifting stereo. A MIDI byte sounds 20 ms after it
reaches the card.

**What is the OPL3 persona?**

A Yamaha YMF262 (OPL3), the FM synthesizer of the Sound Blaster Pro 2 and
Sound Blaster 16, as a General MIDI synth. The chip is Greg Taylor's
reverse-engineered [OPL3 FPGA](https://github.com/gtaylormb/opl3_fpga),
built to match the chip's arithmetic bit for bit, running at 48 kHz instead
of the chip's 49.7 kHz. The firmware turns MIDI into register writes as the
FM synth driver of Windows 9x on a Sound Blaster 16 did: it is a port of the
"Windows OPL" synth of Nuke.YKT's
[WinOPL3Driver](https://github.com/nukeykt/WinOPL3Driver), with its
timbres, drum map, volume table, pitch bend and voice allocation, so a MIDI
file sounds as it did in the Media Player of 1996, at the real card's pitch
(the driver assumed 50 kHz, the card ran at 49.7 kHz, and the notes are
computed to match). 18 two-operator voices, pan left, centre or right, no
expression (CC 11) and a fixed two-semitone pitch bend, as in the original.
The second bank is [DMXOPL](https://github.com/sneakernets/DMXOPL) by Sneakernets, a
modern General MIDI set in the DMX GENMIDI format, played by its own driver:
double-voice instruments, expression, a pitch-bend range (RPN 0). Its
instruments do not fit the firmware next to the Windows ones, so they are a
block in flash (0xF30000) that every release UF2 writes and the firmware
checks before it uses them.
`hdl/opl3/README.md` has the details.

**Why does the FB-01 not play my General MIDI file properly?**

Because it is not a General MIDI synth: it came out in 1986, has eight voices in
all and its own sound banks, no drum channel, and how its eight instruments
share the voices and MIDI channels is set by SysEx. After its start all eight
voices listen to channel 1 with one sound. Software with FB-01 support
sends that setup itself. The persona has no panel keys. Its battery is the
board's flash: the board stores the FB-01's memory when you switch to another
persona, and 10 seconds after SysEx went to it once no MIDI comes, and its next
start begins with it, setups and voices included. Until then, or after
*Remove battery* in Web Llamero's synth defaults, it starts as after a dead
battery: all eight voices on channel 1 with one sound. Like the original it
takes 3.4 s before it plays.

**What is the GS2K persona?**

A General MIDI / GS synth of this project's own design. It plays the
waveforms of a Yamaha MU2000 and uses the MU2000's GS voice data (tones,
variation tones, sound effects and drum kits), read from your own ROM
dumps, on a sample engine in the FPGA at 48 kHz, with reverb and chorus
modelled on the MU2000's. No Yamaha firmware runs on the board, so it is
not an MU2000 emulation: it covers the GS sound set only (no XG), and it is
not meant to match an MU2000 bit for bit.

**What is the AWE32 persona?**

A Creative Sound Blaster AWE32 as a GM/GS synth. Its EMU8000 runs in the
FPGA: 32 voices with interpolation, filter, envelopes and LFOs, and its
reverb, chorus and bass/treble, bit-exact against a fixed-point model of
the chip. What Creative's DOS and Windows drivers did on the PC, turning
MIDI into register writes, runs on the RP2040: a port of the Linux emu8000
driver. It plays the 1 MB sound ROM of your own card (`awe32.raw`, dumped
for example with AWE-DUMP) and the GM or GS bank of Creative's driver
(`SYNTHGM.SBK`, `SYNTHGS.SBK`). Web Llamero converts the three files in the
browser and writes them to the board; nothing of them is in the release.
The bank is a switch under [Synth defaults](#synth-defaults), GS by default.

**Why the MT-32 with ROM 2.07, not 1.07?**

Fewer problems in the games. The 1.07 firmware of the first MT-32s is known for
its *Exc. Buffer overflow*: SysEx that comes in faster than it can take it
(a game uploading its instruments and texts at the start, say) overruns its
buffer, the message is lost and some instruments sound wrong for the rest of
the game. It also handles the text messages games send to its display
poorly: a text vanishes at the next instrument change. 2.07, from the later
MT-32s, takes the same SysEx without overflowing and keeps the display text
as it was sent. It is still an MT-32 with the MT-32's PCM samples, not a
CM-32L. In Web Llamero the MT-32's
ROMs are the 2.07 control ROM (128 KiB) and the PCM ROM.

**What is the MU50 persona?**

A Yamaha MU50 (XG, with its TG300B GS mode), running its own firmware v1.05
on an HDL model of its H8/3003, its SWP00 tone generator and its MEG effects,
at 44.1 kHz. In this fork it takes the SC-55 mk1's place (its flash slot,
bitstream and button position). Web Llamero shows its LCD live.

**Is this based on an existing emulator, or on Roland's designs?**

The Roland chip models are based on emulators. Roland's custom chips have no
public documentation. What is known about them comes from the
reverse-engineering work behind [Munt](https://github.com/munt/munt) and
[Nuked-SC55](https://github.com/nukeykt/Nuked-SC55). The LA32 and reverb
models in mt32-hdl derive from Munt. The H8/532 CPU, the PCM chip and the
sub-MCU in sc55-hdl derive from Nuked-SC55.

The MT-32's CPU, an Intel 8095, was written from Intel's documentation.
MAME's implementation was used later, as a cross-check.

No Roland HDL or firmware source was used. The vintage output stage uses
component values from Roland's service manuals. The only Roland code or
data in the system is the ROM set you upload, which is why the ROMs are not
included.

**How was GS2K made?**

Differently from the Roland personas. No original firmware runs, so there
is no model of the MU2000's hardware either. The synth engine and its voice
control are the project's own, written to behave like the MU2000. That
behavior was worked out by studying the unit's program ROM and measuring
what it does. The samples, voice data and conversion tables come from your
own ROM dumps, converted in your browser.

The firmware carries a reverb and chorus program for the GS2K effects DSP,
and MU2000 effect parameters measured on hardware. Both, and some of the
voice-control rules, come by way of
[S-MU2000](https://github.com/tarboh/S-MU2000), a software MU2000 by tarboh.

**Was AI used in this project?**

Yes. Claude Fable and Opus wrote most of the HDL, the firmware and the
tools, including the chip models in mt32-hdl and sc55-hdl. The READMEs of
those two repositories describe how each model was written. What the LLMs
wrote was held to the same tests as anything else: simulation against
recorded reference output, bit-exact checks of the audio stream, and
listening tests and measurements on real hardware.

The board design is 100% human work.

**Does it sound exactly like the real hardware?**

Digitally, it matches Munt and Nuked-SC55 bit for bit. The card runs the
original control firmware on models of the original chips, and the sample
stream that reaches the DAC is the one those emulators compute. Where an
emulator differs from the real chip, the card differs the same way. The
mt32-hdl and sc55-hdl READMEs list the known cases.

What differs is everything after the digital stage. The originals have
output paths from the late 1980s and early 1990s: their DACs roll off
towards the top of the band, the MT-32 and CM-32L have a resonant output
filter that lifts the presence region by 4 to 5 dB, and some units let
through hum and noise. The card plays the same samples through a modern
DAC, so by default it is flat, quieter and cleaner than the real thing.

If you want the original's tone, switch on the synth's vintage output stage
in the web flasher, under [Synth defaults](#synth-defaults), or with
`ROLLIN /F1`. It is a digital filter in the FPGA that applies the frequency
response of the original unit's output circuit, taken from the component
values in Roland's service manuals. It works on the analog output and on USB
audio alike.
The MT-32, CM-32L and SC-55 mk2 each have their own switch. For the MT-32 and CM-32L it adds
the lift around 12 kHz that their output filter gave every sound, followed
by a steep roll-off above that; the difference is easy to hear. For the
SC-55 mk2 it adds the gentle loss of treble from its DAC, about 2 dB at
12 kHz; the difference is subtle. Off, the output is the flat, bit-exact
signal described above.

GS2K is not a model of an MU2000, so none of this applies to it: it plays
the MU2000's samples through its own engine, and it has no vintage output
stage.

**Can I switch persona from a game or a player?**

From DOS, with ROLLIN.COM; from Windows or any other system with a MIDI
player, with the [MIDI mode files](#midi-mode-files); otherwise the button. The last choice is
remembered across power cycles.

**Do firmware updates keep my ROMs?**

Usually, yes. A release normally includes an update file that leaves the
ROM data and the settings alone; only the `-full` recovery file wipes them.
When a release changes the flash layout, as v1.1.4 did, it ships as the
full file only and its release notes say so. In that case, upload your
ROMs again with the web flasher afterwards.

**Is there a volume control?**

A digital one in 0.5 dB steps, from the flasher's Volume section or
ROLLIN.COM. The board stores it a few seconds after the last change and
restores it on power-up.

**Where can I buy one?**

On the **[order page](https://eivindbohler.github.io/rollin-llama/order/)**.
It shows the current price and how many boards are in stock. Leave your email
address there, and I'll get in touch when it's your turn. Requests are handled
first come, first served. If the boards are sold out, the same form puts you on
the waitlist for the next batch.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) describes the test script, which tests
to run for a change and what to put in a pull request. The chip HDL lives in
the mt32-hdl and sc55-hdl submodules, which have their own CONTRIBUTING.md.

## License

Rollin' Llama is free software. You can redistribute it and modify it under
the terms of the GNU General Public License, version 2 or any later version.
See [LICENSE](LICENSE). The license covers the HDL, the firmware, the tools,
the web flasher and the DOS utility.

    Copyright (C) 2026 Eivind Bøhler

The Roland personas include the chip models in mt32-hdl and sc55-hdl, which
are also GPL-2.0-or-later.

mt32-hdl derives from Munt, which is under the GNU Lesser General Public
License, version 2.1 or later. Section 3 of that license permits
distribution under the GNU General Public License, version 2 or later.

    Copyright (C) 2003, 2004, 2005, 2006, 2008, 2009 Dean Beeler, Jerome Fisher
    Copyright (C) 2011-2026 Dean Beeler, Jerome Fisher, Sergey V. Mikayev

sc55-hdl derives from Nuked-SC55, in the fork by J.C. Moyer, which is
GPL-2.0-or-later.

    Copyright (C) 2021, 2024 nukeykt
    Copyright (C) 2024-2026 J.C. Moyer

The OPL3 persona's chip, in `hdl/opl3/vendor`, is OPL3 FPGA by Greg Taylor,
under the GNU Lesser General Public License, version 3 or any later version
([hdl/opl3/vendor/COPYING.LESSER](hdl/opl3/vendor/COPYING.LESSER);
[hdl/opl3/README.md](hdl/opl3/README.md) lists the files and the one
change). The LGPL-3.0 does not combine with code that is GPL-2.0 only; the
rest of the project is GPL-2.0-or-later, so the bitstream that contains the
OPL3 (`bb_card.bit`, shared with the BeepBlaster) is distributed
under the GNU General Public License, version 3 or later.

    Copyright (C) 2014 Greg Taylor

The FB01 persona's FM chip, in `hdl/fb01/ikaopm`, is IKAOPM by Sehyeon Kim
(Raki), changed here, under the BSD 2-Clause License; its Z80, in
`hdl/fb01/tv80`, is TV80 by Guy Hutchison, after T80 by Daniel Wallner, under the
MIT License. Each directory has its `LICENSE`; `hdl/fb01/README.md` lists the
changes.

Its MIDI driver, `fw/rp2040/core/opl3_ctl.c` with `opl3_bank.h`, is a port
of the "Windows OPL" synth of WinOPL3Driver, GPL-2.0-or-later.

    Copyright (C) 1994-1995 Apogee Software, Ltd. (the timbre format)
    Copyright (C) 2015-2016 Alexey Khokholov (Nuke.YKT)

The OPL3's second bank, DMXOPL by Sneakernets (`build/opl3-dmxopl.bin`, made by
`tools/opl3_mkdmx.py` from its GENMIDI.op2), is under the MIT License.
[LICENSE-DMXOPL](LICENSE-DMXOPL) has its notice; the block in flash carries
it too.

    Copyright (c) 2017 (DMXOPL, https://github.com/sneakernets/DMXOPL)

The BeepBlaster persona runs the BeepBlaster 2.0 firmware
(`hdl/bb/firmware/BeepBlaster.hex`, as `hdl/bb/bb_fw.mem` a ROM in the bb
bitstream). It is not under the GPL: it extends Daniel Lehenbauer's
arduino-midi-sound-module, which is under the MIT License, and the
BeepBlaster's own additions are under the Creative Commons
Attribution-NonCommercial-ShareAlike 4.0 International License (CC BY-NC-SA
4.0), so the firmware may not be used commercially.
[LICENSE-BeepBlaster](LICENSE-BeepBlaster) has both licenses. The firmware
is a separate program that runs on the bitstream's AVR models; its license
covers the firmware image only, not the HDL around it.

    Copyright (c) 2018 Daniel Lehenbauer (arduino-midi-sound-module)
    BeepBlaster 2.0 (board, firmware changes and additions): Ulfenknulfen,
    https://github.com/Ulfenknulfen/Beepblaster-1.0-2.0

The GS2K effects data and some of its voice-control rules derive from
S-MU2000, which is under the BSD 3-Clause License.
[LICENSE-S-MU2000](LICENSE-S-MU2000) has its notice and names the files it
covers.

    Copyright (c) 2026, tarboh
    Portions Copyright (c) MAME contributors

`sim/rp2040js/bootrom.mjs` is the Raspberry Pi RP2040 bootrom, under the
BSD 3-Clause License. It is only used in simulation.

## Legal

Roland, Sound Canvas and GS are trademarks or registered trademarks of
Roland Corporation, and MT-32, CM-32L and SC-55 are Roland product names.
Roland Corporation has no connection with this project. The project
contains no Roland code or data; the ROMs it needs come from hardware you
own.

Yamaha, XG and MU2000 are trademarks or product names of Yamaha
Corporation. Yamaha Corporation has no connection with this project. No
Yamaha ROM data ships with the project; the GS2K's samples and voice data
come from MU2000 ROMs you own. The firmware does carry a reverb and chorus
program and effect parameters derived from the MU2000, by way of S-MU2000.
YMF262 and OPL3 are Yamaha product names too; the OPL3 persona is a
reverse-engineered model of the chip and contains no Yamaha code.

Sound Blaster is a trademark of Creative Technology Ltd., and Windows a
trademark of Microsoft Corporation. Neither has any connection with this
project; the OPL3 persona plays MIDI as their FM driver did, from the
independent re-implementation in WinOPL3Driver.
