; SPDX-License-Identifier: GPL-2.0-or-later
; Copyright (C) 2026 Eivind Bøhler
; rollin.asm — ROLLIN.COM: select the Rollin' Llama's mode
; (persona, in the firmware's vocabulary) from DOS.
;
;   ROLLIN <mode> [port]
;   ROLLIN /V<n>  [port]
;   ROLLIN /B1 | /B0 [port]
;   ROLLIN /D1 | /D0 [port]
;   ROLLIN /F1 | /F0 <synth> [port]
;     mode: mt32 | cm32l | sc55mk1 | sc55mk2 | gs2k | BB_BTS | FB01 | OPL3
;           (as named in the manifest, any case: the name is sent
;           lowercased, the card matches it either way)
;     /V<n>: DAC (headphone/line) volume 0..127, 127 = full, 0 = mute
;     /B1, /B0: the BeepBlaster's Beep mode (its mode jumper) on / off:
;           selects BB_BTS in that mode
;     /D1, /D0: the OPL3's DMXOPL instruments on / off (off = the Windows
;           9x SB16 FM driver's): selects the OPL3 with that bank; a
;           running OPL3 switches live
;     /F1, /F0: the output filter of one synth on / off: mt32, cm32l,
;           sc55mk1, sc55mk2 (the vintage output stage, off by default) or
;           opl3 (the SB16's filter, on by default). Live if that synth
;           runs, else from its next start; no mode change. Kept until
;           power-off: the web flasher's Save stores it
;     port: MPU-401 base in hex, default 330
;
; Beep mode and DMXOPL are switches of BB_BTS and OPL3, not modes of their
; own. On the wire they are the names bb_beep and opl3_dmx; typed as a mode
; those two still work, for batch files written before the switches.
;
; Sends the card's vendor SysEx  F0 7D 'R' 'L' 01 <name> F7  (mode) or
; F0 7D 'R' 'L' 03 <n> F7  (volume) or
; F0 7D 'R' 'L' 08 <kind> <param> <set> <value> F7  (filter, synthdef.h) out the MPU-401 UART. The card's RP2040
; consumes the message in its merge layer (fw/rp2040/core/persona_select.c)
; and reboots the FPGA into the named persona, or sets the volume live
; (ramped, click-free; persisted by the firmware's idle auto-save). Nothing
; is echoed back (the wavetable header has no return MIDI), so success is
; the card's LED changing to the persona colour, or the level changing.
;
; MPU-401 handling: reset (0xFF) then enter UART mode (0x3F), each with a
; bounded DSR wait for the 0xFE ACK — a controller already in UART mode
; swallows the reset ACK, so a timeout there is NOT an error. We stay in
; UART mode on exit (games expect to re-init anyway).
;
; Build:  nasm -f bin rollin.asm -o ROLLIN.COM
;
; Exit codes: 0 ok, 1 usage, 2 MPU-401 not responding.

        cpu 8086                ; strict 8086/8088 — no 186/V20 encodings
        org 0x100

TIMEOUT equ 0x8000              ; DRR/DSR spin bound (~fast even on a 4.77 MHz XT)

start:
        ; ---- parse command line: skip blanks, copy persona name ----
        mov     si, 0x81
.skip1: lodsb
        cmp     al, ' '
        je      .skip1
        cmp     al, 0x0D
        je      usage
        cmp     al, '/'         ; "/V<n>" = volume; any other switch -> help
        je      .switch
        ; copy name (lowercased) into namebuf until blank/CR
.name:  mov     di, namebuf
        xor     cx, cx
.copy:  call    lower
        stosb
        inc     cx
        cmp     cx, 8
        ja      usage
        lodsb
        cmp     al, 0x0D
        je      .named
        cmp     al, ' '
        jne     .copy
.named: mov     [namelen], cl

        ; ---- optional port argument (hex) ----
.portarg:
        cmp     al, 0x0D
        je      .validate
.skip2: lodsb
        cmp     al, ' '
        je      .skip2
        cmp     al, 0x0D
        je      .validate
        xor     bx, bx
.hex:   call    hexval
        jc      badport
        mov     cl, 4           ; 8086 has no shift-by-imm8
        shl     bx, cl
        or      bl, al
        lodsb
        cmp     al, 0x0D
        je      .gotport
        cmp     al, ' '
        jne     .hex
.gotport:
        mov     [port], bx

.validate:
        cmp     byte [vmode], 1
        je      .ok             ; volume: no name to validate
        ; ---- validate the name against the known set ----
        mov     si, names
        xor     bx, bx          ; bytes behind each name
        cmp     byte [vmode], 2
        jne     .vloop
        mov     si, fnames
        mov     bl, 3
.vloop: lodsb                   ; entry length, 0 = end of table
        or      al, al
        jz      badname
        mov     cl, al
        xor     ch, ch
        cmp     cl, [namelen]
        jne     .vskip
        push    si
        mov     di, namebuf
        repe    cmpsb
        pop     si
        je      .match
        mov     cl, [si-1]      ; restore full length for the skip
        xor     ch, ch
.vskip: add     si, cx
        add     si, bx
        jmp     .vloop
.match: cmp     byte [vmode], 2
        jne     .ok
        ; ---- filter: <kind> <param> <set> <value> into fbody. The default
        ; goes out as "back to original" (0 0), so the web flasher shows it
        ; as such ----
        mov     cl, [namelen]
        xor     ch, ch
        add     si, cx
        lodsw                   ; kind, parameter
        mov     [fbody], ax
        lodsb                   ; default
        mov     ah, [fval]
        cmp     al, ah
        je      .ok             ; fbody+2 is 0 0
        mov     al, 1
        mov     [fbody+2], ax   ; set, value
.ok:

        ; ---- MPU-401: reset, then UART mode ----
        mov     dx, [port]
        inc     dx              ; command/status port = base+1
        mov     al, 0xFF        ; reset
        call    mpu_cmd         ; ACK timeout tolerated (already-UART case)
        mov     al, 0x3F        ; enter UART mode
        call    mpu_cmd
        jc      mpu_fail        ; no ACK for 3F = nothing out there

        ; ---- send the SysEx ----
        mov     byte [in_syx], 1   ; from here on, a failure must try to
                                   ; close the message (F7 abort guard)
        mov     si, syx_head
        mov     cx, 5              ; F0 7D 'R' 'L' <cmd> (cmd patched for /V, /F)
.hdr:   lodsb
        call    midi_out
        jc      mpu_fail
        loop    .hdr
        cmp     byte [vmode], 0
        je      .nbody
        cmp     byte [vmode], 2
        je      .fbody
        mov     al, [volval]       ; volume: one data byte
        call    midi_out
        jc      mpu_fail
        jmp     .tail
.fbody: mov     si, fbody
        mov     cx, 4
        jmp     .body
.nbody: mov     si, namebuf
        mov     cl, [namelen]
        xor     ch, ch
.body:  lodsb
        call    midi_out
        jc      mpu_fail
        loop    .body
.tail:  mov     al, 0xF7
        call    midi_out
        jc      mpu_fail

        ; ---- report ("Mode <name> selected" / "Volume <n> set") and exit 0; a
        ; switch turned on is named with its persona ----
        mov     bl, [namelen]      ; name chars, or the volume digits as typed
        xor     bh, bh
        mov     byte [namebuf+bx], '$'
        mov     dx, msg_ok1
        cmp     byte [vmode], 0
        je      .rep1
        mov     dx, msg_vol1
        cmp     byte [vmode], 1
        je      .rep1
        mov     dx, msg_f1
        cmp     byte [fval], 1
        je      .rep1
        mov     dx, msg_f0
.rep1:  mov     ah, 9
        int     0x21
        mov     dx, namebuf
        cmp     byte [vmode], 0
        jne     .repn
        mov     al, [namebuf+4]    ; tells the two names from all others
        mov     bx, msg_beep
        cmp     al, 'e'            ; bb_beep
        je      .repsw
        mov     bx, msg_dmx
        cmp     al, '_'            ; opl3_dmx
        jne     .repn
.repsw: mov     dx, bx
.repn:  mov     ah, 9
        int     0x21
        mov     dx, msg_ok2
        cmp     byte [vmode], 0
        je      .rep2
        mov     dx, msg_vol2
        cmp     byte [vmode], 1
        je      .rep2
        mov     dx, msg_f2
.rep2:  mov     ah, 9
        int     0x21
        mov     ax, 0x4C00
        int     0x21

        ; ---- "/V<n>" (or "/V n"): decimal 0..127 into volval, digits kept in
        ; namebuf for the report; falls into the port parser with AL = the
        ; terminating char ----
.switch:
        lodsb
        call    lower
        cmp     al, 'b'
        je      .bsw
        cmp     al, 'd'
        je      .dsw
        cmp     al, 'f'
        je      .fsw
        cmp     al, 'v'
        jne     usage
        mov     byte [vmode], 1
        mov     byte [syx_head+4], 0x03
        lodsb
        cmp     al, ' '
        jne     .vdig0
.vblank: lodsb
        cmp     al, ' '
        je      .vblank
.vdig0: xor     bx, bx          ; accumulated value
        xor     cx, cx          ; digit count
        mov     di, namebuf
.vdig:  cmp     al, '0'
        jb      .vend
        cmp     al, '9'
        ja      .vend
        stosb
        inc     cx
        cmp     cx, 3
        ja      badvol
        sub     al, '0'
        xor     ah, ah
        push    ax
        mov     ax, bx
        mov     bx, 10
        mul     bx              ; DX:AX = AX*10 (DX unused yet)
        mov     bx, ax
        pop     ax
        add     bx, ax
        lodsb
        jmp     .vdig
.vend:  jcxz    usage           ; "/V" with no digits
        cmp     bx, 127
        ja      badvol
        mov     [volval], bl
        mov     [namelen], cl
        jmp     .portarg

        ; ---- "/B1" / "/B0": the BeepBlaster's Beep mode on / off, sent as a
        ; select of bb_beep / bb_bts (the card starts the BeepBlaster in that
        ; mode); falls into the port parser with AL = the terminating char ----
.bsw:   lodsb
        mov     dx, s_beep
        mov     cx, 7
        cmp     al, '1'
        je      .bset
        mov     dx, s_bts
        mov     cx, 6
        cmp     al, '0'
        jne     usage
        jmp     .bset

        ; ---- "/D1" / "/D0": the OPL3's DMXOPL bank on / off, sent as a
        ; select of opl3_dmx / opl3 ----
.dsw:   lodsb
        mov     dx, s_dmx
        mov     cx, 8
        cmp     al, '1'
        je      .bset
        mov     dx, s_opl3
        mov     cx, 4
        cmp     al, '0'
        jne     usage
.bset:  mov     [namelen], cl
        push    si
        mov     si, dx
        mov     di, namebuf
        rep     movsb
        pop     si
        lodsb
        jmp     .portarg

        ; ---- "/F1 <synth>" / "/F0 <synth>": its output filter on / off; on to
        ; the name parser with AL = the name's first char ----
.fsw:   mov     byte [vmode], 2
        mov     byte [syx_head+4], 0x08
        lodsb
        sub     al, '0'
        cmp     al, 1
        ja      usage
        mov     [fval], al
        lodsb
        cmp     al, 0x0D
        je      badname            ; which synth?
        cmp     al, ' '
        jne     usage
.fblank: lodsb
        cmp     al, ' '
        je      .fblank
        cmp     al, 0x0D
        je      badname
        jmp     .name

usage:
        mov     dx, msg_usage
        jmp     err1
badname:
        mov     dx, msg_badname
        cmp     byte [vmode], 2
        jne     err1
        mov     dx, msg_badfilt
        jmp     err1
badport:
        mov     dx, msg_badport
        jmp     err1
badvol:
        mov     dx, msg_badvol
err1:   mov     ah, 9
        int     0x21
        mov     ax, 0x4C01
        int     0x21

mpu_fail:
        ; If we died mid-SysEx, best-effort a terminating F7 so the card's
        ; parser is not left holding an open message. Bounded (one wait_drr)
        ; and the outcome is ignored; an orphan F7 is ignored by receivers.
        cmp     byte [in_syx], 0
        je      .msg
        mov     al, 0xF7
        call    midi_out
.msg:   mov     dx, msg_nompu
        mov     ah, 9
        int     0x21
        mov     ax, 0x4C02
        int     0x21

; ---- helpers ----------------------------------------------------------------

; AL = command for base+1 (DX must hold base+1). Waits DRR before sending,
; then polls DSR for the 0xFE ACK. CF set on ACK timeout.
; PRESERVES CX — the SysEx send loops count in CX across these calls, and
; the first build clobbering it here spun the send loop forever (endless
; garbage MIDI, machine needed a reboot: a real-hardware bench find).
mpu_cmd:
        push    cx
        push    ax
        call    wait_drr
        pop     ax
        jc      .done           ; CF=1 from wait_drr propagates
        out     dx, al
        mov     cx, TIMEOUT
.ack:   in      al, dx          ; status: bit7 DSR=0 -> data ready
        test    al, 0x80
        jz      .rd
        loop    .ack
        jmp     .fail
.rd:    push    dx
        dec     dx              ; data port
        in      al, dx
        pop     dx
        cmp     al, 0xFE
        je      .gotack
        jcxz    .fail           ; junk byte: keep draining until ACK/timeout
        loop    .ack
.fail:  stc
        jmp     .done
.gotack:
        clc
.done:  pop     cx              ; pop does not touch CF
        ret

; AL = MIDI byte to data port (DX holds base+1). CF set on DRR timeout.
midi_out:
        push    ax
        call    wait_drr
        pop     ax
        jc      .out
        push    dx
        dec     dx
        out     dx, al
        pop     dx
        clc
.out:   ret

; wait for DRR (status bit6 = 0). DX = base+1. CF on timeout. Preserves CX.
wait_drr:
        push    cx
        mov     cx, TIMEOUT
.w:     in      al, dx
        test    al, 0x40
        jz      .ok
        loop    .w
        stc
        pop     cx
        ret
.ok:    clc
        pop     cx
        ret

; lowercase AL if 'A'..'Z'
lower:
        cmp     al, 'A'
        jb      .out
        cmp     al, 'Z'
        ja      .out
        or      al, 0x20
.out:   ret

; AL hex digit -> value in AL, CF on non-hex
hexval:
        call    lower
        cmp     al, '0'
        jb      .bad
        cmp     al, '9'
        jbe     .num
        cmp     al, 'a'
        jb      .bad
        cmp     al, 'f'
        ja      .bad
        sub     al, 'a' - 10
        clc
        ret
.num:   sub     al, '0'
        clc
        ret
.bad:   stc
        ret

; ---- data -------------------------------------------------------------------

syx_head:   db 0xF0, 0x7D, 'R', 'L', 0x01
port:       dw 0x330
in_syx:     db 0                ; 1 = SysEx started; failure sends F7 guard
vmode:      db 0                ; 1 = /V volume command (syx_head+4 patched to 03)
                                ; 2 = /F filter command (patched to 08)
fval:       db 0                ; /F1: 1, /F0: 0
fbody:      db 0, 0, 0, 0       ; kind, parameter, set, value
volval:     db 0                ; volume 0..127
namelen:    db 0
namebuf:    times 9 db 0        ; 8 name chars + room for the '$' terminator

; length-prefixed valid names, 0-terminated table: the manifest names and the
; two switches' names
names:      db 4, 'mt32'
            db 5, 'cm32l'
            db 7, 'sc55mk1'
            db 7, 'sc55mk2'
            db 4, 'gs2k'
            db 6, 'bb_bts'          ; lowercase: the typed name is lowercased
            db 4, 'opl3'            ; (the card matches names in any case)
            db 7, 'bb_beep'         ; BB_BTS with Beep mode on
            db 8, 'opl3_dmx'        ; OPL3 with the DMXOPL bank
            db 4, 'fb01'
            db 0
; /F: name, persona kind (persona_select.h PSEL_KIND_*), the filter's parameter
; (synthdef.h), its default
fnames:     db 4, 'mt32',    1, 5, 0
            db 5, 'cm32l',   2, 5, 0
            db 7, 'sc55mk1', 0, 20, 0
            db 7, 'sc55mk2', 3, 20, 0
            db 4, 'opl3',    7, 1, 1
            db 0
s_bts:      db 'bb_bts'             ; /B0
s_beep:     db 'bb_beep'            ; /B1
s_opl3:     db 'opl3'               ; /D0
s_dmx:      db 'opl3_dmx'           ; /D1

msg_usage:  db "ROLLIN 1.2.1B2 - Rollin' Llama mode select", 0x0D, 0x0A
            db 0x0D, 0x0A
            db 'Usage: ROLLIN <mode> [port]', 0x0D, 0x0A
            db '       ROLLIN /V<n>  [port]', 0x0D, 0x0A
            db '       ROLLIN /B1|/B0 [port]', 0x0D, 0x0A
            db '       ROLLIN /D1|/D0 [port]', 0x0D, 0x0A
            db '       ROLLIN /F1|/F0 <synth> [port]', 0x0D, 0x0A
            db '       mode: mt32, cm32l, sc55mk1, sc55mk2, gs2k,', 0x0D, 0x0A
            db '             BB_BTS, FB01, OPL3', 0x0D, 0x0A
            db '       /V<n>: volume 0..127 (127 = full, 0 = mute)', 0x0D, 0x0A
            db '       /B1, /B0: BB_BTS with Beep mode on / off', 0x0D, 0x0A
            db '       /D1, /D0: OPL3 with DMXOPL instruments on / off', 0x0D, 0x0A
            db '       /F1, /F0: output filter of mt32, cm32l, sc55mk1, sc55mk2', 0x0D, 0x0A
            db '                 or opl3 on / off (until power-off)', 0x0D, 0x0A
            db '       port: MPU-401 base in hex (default 330)', 0x0D, 0x0A
            db 0x0D, 0x0A
            db 'Example: ROLLIN cm32l', 0x0D, 0x0A
            db '         ROLLIN sc55mk1 300', 0x0D, 0x0A
            db '         ROLLIN /F1 mt32', 0x0D, 0x0A
            db '         ROLLIN /V100', 0x0D, 0x0A, '$'
msg_badname: db 'Unknown mode (valid: mt32, cm32l, sc55mk1, sc55mk2, gs2k,', 0x0D, 0x0A
            db '              BB_BTS, FB01, OPL3)', 0x0D, 0x0A, '$'
msg_badfilt: db '/F1 and /F0 need a synth: mt32, cm32l, sc55mk1, sc55mk2 or', 0x0D, 0x0A
            db 'opl3, e.g. ROLLIN /F1 mt32', 0x0D, 0x0A, '$'
msg_badport: db 'Bad port (hex, e.g. 330 or 300)', 0x0D, 0x0A, '$'
msg_badvol: db 'Bad volume (0..127)', 0x0D, 0x0A, '$'
msg_nompu:  db 'MPU-401 not responding on that port', 0x0D, 0x0A, '$'
msg_ok1:    db 'Mode ', '$'
msg_beep:   db 'BB_BTS (Beep mode on)', '$'
msg_dmx:    db 'OPL3 (DMXOPL instruments)', '$'
msg_ok2:    db ' selected', 0x0D, 0x0A, '$'
msg_vol1:   db 'Volume ', '$'
msg_vol2:   db ' set', 0x0D, 0x0A, '$'
msg_f1:     db 'Output filter on for ', '$'
msg_f0:     db 'Output filter off for ', '$'
msg_f2:     db 0x0D, 0x0A, '$'
