<!-- SPDX-License-Identifier: GPL-2.0-or-later -->
<!-- Copyright (C) 2026 Eivind Bøhler -->

# MCS-96 (first generation, 8x9x) instruction-set table — transcription notes

Machine-readable source-of-truth for the Rollin' Llama MCS-96 core.

**Provenance rule (hard):** everything in `mcs96_isa.tsv`, `mcs96_undefined.tsv` and
this file was transcribed from Intel's own datasheets/manuals only. No emulator,
disassembler or third-party ISA table was consulted while producing them — in
particular MAME's mcs96 source was **not** opened.
An independent cross-check against MAME is a separate exercise; the independence
is the whole point.

---

## 1. Sources

The `ref/` PDFs are third-party (Intel) documents and are NOT committed to
this repo — stage them locally (gitignored) under `sim/mcs96/isa/ref/`; the
Intel document numbers below identify them unambiguously.

| Tag | Document | Local file | Pages used |
|-----|----------|-----------|------------|
| `DS` | Intel 270014-004, *809X-90, 839X-90* datasheet (PRELIMINARY) | `ref/809x_270014.pdf` | pp. 6-59 … 6-61 (PDF pp. 12-14) |
| `HW` | Intel 8X9X User's Manual, *8X9X Hardware Design Information* §11.6-11.8 | `ref/8x9x_users_manual.pdf` | pp. 2-50 … 2-57 (PDF pp. 106-113); §7.2-7.6 pp. 2-24 … 2-27 (PDF pp. 80-83) |
| `AO` | Intel 8X9X User's Manual, *MCS-96 8X9X Architectural Overview* §2-§4, §13, Table 3 | `ref/8x9x_users_manual.pdf` | pp. 1-6 … 1-47 (PDF pp. 12-53) |
| `QR` | Intel 8X9X Quick Reference 272110-002 (Aug 1992), §6.0-§9.0 | `ref/8x9x_users_manual.pdf` | pp. 3-17 … 3-26 (PDF pp. 133-142) |
| `DS8` | Intel 270532-008, *8098/8398/8798 Commercial/Express HMOS Microcontroller* datasheet (PRELIMINARY) | `ref/8098_270532.pdf` | pp. 7-42, 7-57 (PDF pp. 1, 16). Used in §9. |
| `HB` | Intel *1991 16-Bit Embedded Controller Handbook* (bitsavers) | `ref/1991_16bit_handbook.pdf` | 8X9X chapters (PDF pp. 28-118); 80C196KC instr. set p. 3-62 (PDF p. 235). Not used for the tsv's length / state-time / flag cells at all: only for the `XCH` note in §7 and the *MCS-96 Instruction Set* chapter p. 3-1 that resolves UNCERTAIN-6 and the object-code formats. |

`DS` and `DS8` are untagged raster scans (no text layer); they were read
page-by-page as rendered images at 200 dpi with 400 dpi crops for every table
body.

`DS8` was fetched on 2026-08-23 from the datasheet4u.com mirror
(`https://datasheet4u.com/pdf/576404/8098.pdf`), which is where a copy of Intel's
own 18-page scan is reachable; it is **not** on bitsavers' `MCS96/` tree and not
in chipdb's `Intel/MCS96/DATASHTS/` index (both were checked). The mirror stamps a
`www.DataSheet4U.com` banner onto the page images; nothing else about the pages
is altered, the Intel order number `270532-008` and the figure tags `270532-N`
are intact, and every fact taken from it below was read off the Intel page body,
never off the banner. Its printed pagination is `7-42` … `7-59`.
`HW`/`AO`/`QR` live in one PDF whose OCR text layer is badly degraded, so those
pages were also read as rendered images, never from `pdftotext`.

The instruction-length / state-time table is printed **four** times across these
documents (`DS` 6-59…6-61, `HW` 2-52…2-56, `QR` 3-23…3-26, and again inside `HB`).
Every cell in `mcs96_isa.tsv` that comes from that table was read in at least two
independent typesettings, which is what makes the residual uncertainty list in §7
as short as it is.

---

## 2. Deliverables and what the columns mean

### `mcs96_isa.tsv` — 337 rows

One row per **(mnemonic, addressing-mode variant)**. That is more rows than
opcodes, because AUTO-INCREMENT and LONG-INDEXED share an opcode with NORMAL
INDIRECT and SHORT-INDEXED respectively (see §3) yet differ in length *and* in
state times — an HDL core needs them separated.

* 337 rows
* **253 distinct encodings** = 229 base-page opcodes + 24 FE-page opcodes
* 229 (instructions) + 26 (RESERVED) + 1 (`FE` prefix) = 256 base opcodes, exactly once each

| Column | Meaning |
|---|---|
| `opcode_hex` | `64`, or `FE 6C` for the signed multiply/divide prefix page |
| `mnemonic` | as printed by Intel |
| `operands` | canonical operand tokens, see §2.1 |
| `addr_mode` | `DIRECT` / `IMM` / `INDIRECT` / `INDIRECT_AI` / `INDEXED_S` / `INDEXED_L` / `NONE` |
| `bytes` | total instruction length including the `FE` prefix byte where present |
| `states_internal` | see §2.2 |
| `states_external` | see §2.2 (empty when the source prints a single figure) |
| `states_notes` | spells out what the two figures mean, plus taken/not-taken, formulas, caveats |
| `flags` | `Z=x N=x C=x V=x VT=x ST=x`, see §2.3 |
| `source_page` | the Intel document + page this row's numbers came from |

`addr_mode` describes the **data-operand** addressing mode. Register-direct
one-operand instructions (`DEC`, `SHL`, `JBC`, `DJNZ`, `NORML`, …) are `DIRECT`;
PC-relative branches, calls and the 1-byte control instructions are `NONE`.

#### 2.1 Operand tokens

Each token has a fixed byte cost; `check_isa.py` re-derives every instruction
length from them.

| Token | Bytes | Meaning |
|---|---|---|
| `Dreg` `Breg` `Areg` | 1 | register-file byte selecting the destination / second source / source |
| `wreg` `breg` `Lreg` | 1 | register-file byte, typed word / byte / long (double-word) |
| `[Areg]` | 1 | indirect; second byte even |
| `[Areg]+` | 1 | indirect auto-increment; second byte odd |
| `disp8[Areg]` | 2 | short-indexed: index-register byte (even) + sign-extended 8-bit displacement |
| `disp16[Areg]` | 3 | long-indexed: index-register byte (odd) + 16-bit displacement |
| `#data8` / `#data16` | 1 / 2 | immediate; width follows the **source** operand type, not the mnemonic's B suffix (hence `LDBSE`/`LDBZE` immediate = 1 byte) |
| `offset8` | 1 | 2's-complement relative offset |
| `offset11` | 1 | low 3 bits of the opcode ‖ the following 8 bits (SJMP/SCALL, note 4) |
| `offset16` | 2 | 2's-complement relative offset |
| `cnt` | 1 | shift-count byte (see UNCERTAIN-6) |
| `ignored8` | 1 | `SKIP`'s second byte, fetched and discarded |
| `0`…`7` | 0 | JBC/JBS bit number — lives in the low 3 bits of the opcode, costs no byte |

#### 2.2 `states_internal` / `states_external`

Intel prints many state-time cells as `x/y`. The two columns hold `x` and `y`
verbatim, and `states_notes` always says which of the two meanings applies:

* **note 1** (the common case) — `x` = operand in the internal register file,
  `y` = operand in external memory. Applies to every INDIRECT/INDEXED cell.
* **note 5** — `x` = stack internal, `y` = stack external. Applies to
  `LCALL`, `SCALL`, `RET`, `TRAP`.

Where Intel prints a single figure (DIRECT and IMMEDIATE columns, 1-byte control
instructions) it goes in `states_internal` and `states_external` is empty.

Cases where the printed figure is *not* a single number are normalised so that
`states_internal <= states_external` always holds:

* **Conditional branches** (`Jcc`, `JBC`, `JBS`, `DJNZ`) — `states_internal` holds the
  **taken** figure, `states_external` is empty, and `states_notes` carries
  `"8 taken / 4 not-taken"` (or `9/5`).
* **Stack operations** (`PUSH`, `POP`, `PUSHF`, `POPF`) — the two columns hold the
  **internal-stack** table's figures; the external-stack table's figures are in
  `states_notes` in full. Both tables are transcribed; nothing is lost.
* **Shifts** — `states_internal` = 8, the documented minimum; `states_notes` carries
  `7 + 1 per shift; min 8 states even for 0 shift`.
* **`NORML`** — `states_internal` = 11 (the base); max 42 for a 32-bit operand.
* **`RST`** — see UNCERTAIN-1.

State times are for a 16-bit bus (`DS` note 3 / `QR` note 8) with **no wait
states** (`AO` §2.7, p. 1-10). The 8098 in the CM-32L runs an 8-bit bus; the
derived 8-bit figures live in the sibling file `mcs96_isa_bus8.tsv` — see §9.

#### 2.3 Flag symbols

| Symbol | Meaning |
|---|---|
| `*` | set or cleared according to the result |
| `-` | not affected |
| `0` / `1` | always cleared / always set |
| `^` | can be set but never cleared by this instruction (the VT sticky behaviour) |
| `v` | can be cleared but never set (`Z` on `ADDC`/`ADDCB`/`SUBC`/`SUBCB`) |
| `?` | undefined / unpredictable |

`PUSHF` additionally carries `I=0` and `POPF` `I=*`, as printed in the operation
column of `AO` Table 3 / `HW` §11.6.

Flag semantics, transcribed from `AO` §3.3 "Condition Flags" (p. 1-21, PDF p. 27):

* **Z** — result equal to zero. For `ADDC`/`SUBC` the Z flag is *cleared* if the
  result is non-zero but is **never set**, so a multiple-precision sequence leaves
  Z indicating the whole calculation.
* **N** — negative result; *set to the algebraically correct state even when the
  calculation overflows*.
* **V** — result outside the destination data type's range. For `SHL`/`SHLB`/`SHLL`
  V is set if the msb of the operand changes at **any time during** the shift.
* **VT** — set whenever V is set; can only be cleared by `CLRVT`, `JVT` or `JNVT`.
* **C** — carry out of the msb of the ALU, or the last bit shifted out. After a
  subtract, borrow is the **complement** of C (borrow ⇒ C = 0).
* **ST** — sticky bit: set when, during a right shift, a 1 was shifted first into
  C and then out of it. Undefined after a multiply. C‖ST give 4-way rounding
  resolution: `00` value = 0, `01` 0 < value < ½ LSB, `10` value = ½ LSB,
  `11` value > ½ LSB.

### `mcs96_undefined.tsv` — 26 rows

`0B 10 1B 1C 1D 1E 1F  C1 C5 CD  E1 E2 E4 E5 E6  E8 E9 EA EB EC ED EE  F1 F4 F5 F6`

From `QR` §6.0 Opcode Table, which marks each `RESERVED**` with the footnote:

> \*\*Opcodes which do not have a corresponding instruction will not generate an
> interrupt if executed.

i.e. an undefined opcode is silently absorbed — there is no illegal-opcode trap
on the 8x9x. `C1`, `C5` and `CD` are the immediate slots of `ST`, `STB` and `POP`,
which have no immediate form.

### `mcs96_isa_bus8.tsv` — 337 rows, and `mkbus8.py`

The 8-bit-external-bus (8098) sibling of `mcs96_isa.tsv`, keyed row-for-row on
the same `(opcode_hex, addr_mode)` encodings. **Every number in it is derived**,
not transcribed — Intel published no 8-bit state-time table for any MCS-96 part.
`mkbus8.py` regenerates it from `mcs96_isa.tsv` plus Intel's three-clause rule;
`check_isa.py` re-checks the derivation independently of the generator. Full
treatment in §9.

### `check_isa.py`

Internal consistency only, no external reference:

* every base opcode `0x00`-`0xFF` accounted for exactly once as instruction,
  RESERVED, or the `FE` prefix; no opcode in both tables
* no duplicate `(opcode, addr_mode)` encodings
* every instruction length re-derived from `1 + (FE?) + Σ operand-token bytes` and
  compared against the `bytes` column
* the declared `addr_mode` must actually be reflected in the operand tokens
* `states_internal <= states_external` wherever both are present; no bare
  `states_external`; no row with neither a state count nor a `states_notes`
  explaining the absence
* every `INDIRECT_AI` row has the `INDIRECT` row it shares its opcode with, and
  every `INDEXED_L` row has its `INDEXED_S` partner
* flags column well-formed (all six flags present, legal symbols only)
* every FE-page opcode has a base-page unsigned counterpart
* every row cites a source page

and, for `mcs96_isa_bus8.tsv`, against `mcs96_isa.tsv` (see §9.5):

* header exact; one row per 16-bit encoding, no duplicates, none missing
* `mnemonic` and `bytes` agree with the 16-bit row
* `operand_bus8_penalty` / `stack_bus8_penalty` **are** Intel's rule: `WORD_WR`→2,
  `WORD_RD`→1, `BYTE_*`/`NONE`→0. A hand-edited cell that disagrees is an error,
  so the table cannot silently drift away from the published clauses
* `fetch_penalty_max == bytes - 1` (clause 3's worst case)
* `states_internal_8bit` is identical to the 16-bit `states_internal` — none of
  the three clauses can fire on an internal operand with an internal stack
* `states_external_8bit` populated exactly where the 16-bit one is, and equal to
  it plus the penalty selected by `ext_col_meaning`
* word traffic must cost **strictly more** on the 8-bit bus; byte traffic must
  cost **exactly the same**
* `states_internal_8bit <= states_external_8bit`
* an `addr_mode` that never reaches data memory may not declare an
  `operand_access`, and one that does (and has an external figure) must
  declare one
* any row not marked `HIGH` confidence must carry a `bus8_notes` saying why

Current output:

```
rows in mcs96_isa.tsv          : 337
distinct base-page opcodes     : 229
distinct FE-page opcodes       : 24
distinct defined encodings     : 253
undefined (RESERVED) opcodes   : 26
prefix opcodes                 : 1 (FE)
0x00-0xFF accounted for        : 256/256
rows in mcs96_isa_bus8.tsv     : 337
  8-bit external figures       : 95 slower than 16-bit, 84 identical
  derivation confidence        : 326 HIGH / 8 MEDIUM / 3 LOW

PASS - all internal consistency checks satisfied.
```

---

## 3. Encoding rules

Transcribed from `DS` p. 6-59 note \*, `AO` §3.1-§3.2 (pp. 1-17 … 1-20) and
`AO` §3.5 (p. 1-25).

### 3.1 Bit 0 of the second byte selects the mode variant

> Long indexed and Indirect + instructions have identical opcodes with Short
> indexed and Indirect modes, respectively. The second byte of instructions using
> any Indirect or indexed addressing mode specifies the exact mode used. If the
> second byte is even, use Indirect or Short indexed. If it is odd, use Indirect +
> or Long indexed. In all cases the second byte of the instruction always specifies
> an even (word) location for the address referenced.
> — `DS` p. 6-59 note \*, verbatim in `HW` p. 2-52 and `QR` p. 3-23

So the second byte is `{reg_addr[7:1], variant}`: bit 0 is the mode selector and
the pointer/index register address is `byte & 0xFE` — always word-aligned, which
is why an odd register address is not representable there.

### 3.2 The six addressing modes

| Mode | Behaviour |
|---|---|
| register-direct | 8-bit field selects a register in the 256-byte register file; up to three registers per instruction |
| indirect | a WORD register holds the address; may point anywhere in the 64K space including the register file; **only one** indirect reference per instruction, all other operands register-direct |
| indirect + auto-increment | as indirect, but the pointer WORD is incremented **after** use — by 1 for BYTE/SHORT-INTEGER operations, by 2 for WORD/INTEGER |
| immediate | 8-bit field for BYTE/SHORT-INTEGER operations, 16-bit for WORD/INTEGER; only one immediate per instruction |
| short-indexed | 8-bit field selects a WORD register holding a base; a second 8-bit field is **sign-extended** and added. Range −128 … +127 |
| long-indexed | as short-indexed but the instruction carries a **16-bit** field, added with no sign extension |

The assembler picks register-direct vs long-indexed-with-`ZERO`, and short vs long
indexing, automatically (`AO` p. 1-20) — but the hardware distinction is the one
encoded above.

### 3.3 Alignment rules

* **BYTE / SHORT-INTEGER** — no alignment restriction, anywhere in the address space.
* **WORD / INTEGER** — *"WORDS must be aligned at even byte boundaries… The address
  of a word is the address of its least significant byte. Word operations to odd
  addresses are not guaranteed to operate in a consistent manner."* (`AO` p. 1-17)
* **DOUBLE-WORD / LONG-INTEGER** — 32 bits formed from two adjacent 16-bit words,
  least-significant word at the lower address. Directly supported only for shifts,
  as the dividend of a 32-by-16 divide, the product of a 16-by-16 multiply, and
  `NORML`. For those operations the double-word **must reside in the internal
  register file and be aligned to an address evenly divisible by 4**
  (`AO` pp. 1-18, 1-25). Addressed by its least significant byte.
* On the stack, 32-bit parameters are pushed as two 16-bit values, **most
  significant half first** (`AO` p. 1-25).

### 3.4 Fixed register-file locations

* `00H`-`01H` — the ZERO register, fixed at zero by hardware. Doubles as the WORD
  variable in a long-indexed reference, which makes any location in memory directly
  addressable (`AO` p. 1-20).
* `00H`-`17H` — SFRs (many read/write asymmetric — the read map and write map differ).
* **`18H`-`19H` — the system stack pointer (SP)**, addressable as an ordinary
  register. It is *not* an SFR and can be used as plain RAM if no stack operations
  are performed. It must be initialised by software, can point anywhere in the 64K
  space, and **the stack builds down**. `PUSH [SP]` duplicates the top of stack;
  `LD AX,2[SP]` reads the next-to-top word (`AO` pp. 1-7, 1-20).
* `1AH`-`0EFH` — internal register file RAM.
* `0F0H`-`0FFH` — power-down RAM (backed by V<sub>PD</sub>).
* SFR restrictions: neither the source nor the destination of `MUL`/`DIV` may be a
  writable SFR, and SFRs may not be used as base or index registers (`AO` p. 1-7).
* No code can be executed from `0000H`-`00FFH`; an attempt fetches from *external*
  memory, a region reserved for Intel development tools.

### 3.5 PSW bit layout

`AO` Figure 16 (p. 1-20) and `HW` p. 2-57:

```
 bit  15  14  13  12  11  10  09  08  07 06 05 04 03 02 01 00
       Z   N   V  VT   C   —   I  ST   <---- Interrupt Mask Register ---->
```

* bits 15-11, 8 — condition flags Z, N, V, VT, C, ST
* bit 10 — unused
* bit 9 — **I**, the global interrupt disable (`EI` sets it, `DI` clears it).
  When clear, all interrupts are locked out except NMI, but INT_PENDING still
  collects them.
* bits 7-0 — the interrupt mask register, also readable/writable as byte SFR
  `INT_MASK` at register-file address `08H`. A `1` enables that source.
* Saved/restored as a unit by `PUSHF` / `POPF`. `PUSHF` clears the whole PSW
  (including I and the mask) after pushing.

---

## 4. Memory map, vectors, reset

From `AO` Figure 5 (p. 1-6) and `QR` §9.0 (p. 3-26).

| Range | Contents |
|---|---|
| `0000H`-`00FFH` | register file + SFRs (when accessed as data memory) |
| `0100H`-`01FFH` | internal executable RAM (XRAM) on 8X9XJF; external memory/IO otherwise |
| `1FFEH` | Port 3 |
| `1FFFH` | Port 4 |
| **`2000H`-`200FH`** | **interrupt vectors** (8 × 2 bytes) |
| **`2010H`-`2011H`** | **software TRAP vector** |
| `2012H`-`2017H` | reserved |
| **`2018H`** | **Chip Configuration Byte (CCB)** |
| `2019H` | reserved |
| `201AH`-`201BH` | self-jump opcode (`27H FEH`) |
| `201CH`-`201FH` | reserved |
| `2020H`-`202FH` | security key |
| `2030H`-`206FH` | reserved |
| `2070H`-`2071H` | signature word (879XBH = `896FH`, 839XBH = `896EH`, 809XBH undefined) |
| `2072H`-`207FH` | reserved |
| **`2080H`** | **reset entry point** — internal program storage ROM/EPROM or external memory |

### 4.1 Interrupt vector table

| Vector | High byte | Low byte | Priority |
|---|---|---|---|
| Software TRAP | `2011H` | `2010H` | n/a |
| Extint | `200FH` | `200EH` | 7 (highest) |
| Serial Port | `200DH` | `200CH` | 6 |
| Software Timers | `200BH` | `200AH` | 5 |
| HSI.0 | `2009H` | `2008H` | 4 |
| High Speed Outputs | `2007H` | `2006H` | 3 |
| HSI Data Available | `2005H` | `2004H` | 2 |
| A/D Conversion Complete | `2003H` | `2002H` | 1 |
| Timer Overflow | `2001H` | `2000H` | 0 (lowest) |

**NMI does not use a `20xxH` vector.** *"Execution of a nonmaskable interrupt (NMI)
will force a call to external location 0000H, therefore, the NMI and TRAP interrupt
are also reserved for Intel development tools."* (`AO` pp. 1-6/1-7)

### 4.2 Interrupt entry cost

`AO` §4.4 (p. 1-30), verbatim:

> When an interrupt is acknowledged, the interrupt pending bit is cleared, and a
> call is forced to the location indicated by the specified interrupt vector. This
> call occurs after the completion of the instruction in process, except as noted
> above. The procedure of getting the vector and forcing the call requires **21 state
> times**. If the stack is in external RAM an additional **3 state times** are required.

which is exactly the `21/24` printed for `TRAP`. Additional timing facts from the
same page:

* If the interrupt signal does not occur **at least 4 state times before the end of
  an instruction**, it is not acknowledged until after the *next* instruction.
* Six instructions always inhibit acknowledgement until after the next instruction:
  `EI`, `DI`, `POPF`, `PUSHF`, `SIGND` (the `FE` prefix), and the software `TRAP`.
* Worst-case response = 42 (`NORML`) + 4 + 24 = **70 state times**, excluding the
  12 states of a `PUSHF` at the head of the handler.
* A state time is 3 oscillator periods; XTAL1 must be 6.0-12.0 MHz.

### 4.3 Reset state

`AO` §13.2, Figure 42 (p. 1-47). SFRs settle within 10 XTAL1 periods after RESET
goes low with V<sub>CC</sub> and the oscillator stable; before that the I/O lines
are indeterminate.

| Register | Reset value |
|---|---|
| **Program Counter** | **`2080H`** |
| **PSW** | **`0000H`** (all flags clear, interrupts globally disabled) |
| **Stack Pointer** | **undefined — must be initialised in software** |
| Interrupt Pending | undefined — must be initialised in software |
| Interrupt Mask | `00000000B` |
| Port 1 | `XXXXXXXXB` |
| Port 2 | `XX0XXXX1B` |
| Port 3, Port 4 | `11111111B` |
| PWM Control | `00H` |
| Serial Port TX/RX, Baud Rate, A/D Command, A/D Result, HSI Status | undefined |
| Serial Port Control | `XXXX0XXXB` |
| Serial Port Status | `X00XXXXXB` |
| Timer 1, Timer 2, Watchdog Timer | `0000H` |
| HSI Mode | `XXXXXXXXB` |
| IOS0, IOS1 | `00000000B` |
| IOC0 | `X0X0X0X0B` |
| IOC1 | `X0X0XXX1B` |
| HSI FIFO, HSO CAM | empty |
| HSO SFR | `000000B` |

Bus control pins after reset: RD, WR/WRL, ALE/ADV, BHE/WRH high; INST low;
HSO lines `XX0000B`. Port 1 and P2.6/P2.7 reset to a pull-up condition; HSO.4 and
HSO.5 float (disabled by IOC1.4 and IOC1.6).

Interrupts are disabled after reset by **both** the mask register and PSW.9.

### 4.4 Chip Configuration Register (CCB at `2018H`)

`HW` p. 2-57. Loaded into the CCR at reset.

```
 bit   7     6     5     4     3        2        1       0
     LOC1  LOC0  IRC1  IRC0  ALE/ADV  WR/WRL  BUSWIDTH  reserved(=1)
```

* bit 0 — reserved, set to 1 for compatibility with future parts
* bit 1 — bus width select: 16-bit bus / 8-bit bus
* bit 2 — write strobe mode select: WR+BHE / WRL+WRH
* bit 3 — address valid strobe select: ALE / ADV
* bits 5:4 — IRC1:IRC0 internal ready control:
  `00` limit to 1 wait state, `01` 2, `10` 3, `11` disable internal ready control
* bits 7:6 — LOC1:LOC0 program lock:
  `00` read+write protected, `01` read protected, `10` write protected, `11` none

---

## 5. The FE (SIGND) prefix page

`DS` p. 6-59 note 2 / `QR` p. 3-23 note 2, verbatim:

> The opcodes for signed multiply and divide are the opcodes for the unsigned
> functions with an "FE" appended as a prefix.

So the 24 FE-page encodings are mechanically `FE` + the corresponding unsigned
opcode, and each is exactly one byte longer than its unsigned counterpart:

| Signed | = FE + | unsigned |
|---|---|---|
| `MUL` 2-op | `FE 6C/6D/6E/6F` | `MULU` 2-op `6C-6F` |
| `MUL` 3-op | `FE 4C/4D/4E/4F` | `MULU` 3-op `4C-4F` |
| `MULB` 2-op | `FE 7C/7D/7E/7F` | `MULUB` 2-op `7C-7F` |
| `MULB` 3-op | `FE 5C/5D/5E/5F` | `MULUB` 3-op `5C-5F` |
| `DIV` | `FE 8C/8D/8E/8F` | `DIVU` `8C-8F` |
| `DIVB` | `FE 9C/9D/9E/9F` | `DIVUB` `9C-9F` |

`QR` §6.0 lists `FE` as `*DIV/DIVB/MUL/MULB` with the footnote `*Two Byte
Instruction`. `AO` §4.3 names the prefix **`SIGND`** and notes it is *"not an
ASM-96 Mnemonic"*; like `EI`/`DI`/`PUSHF`/`POPF`/`TRAP`, it inhibits interrupt
acknowledgement until after the next instruction — necessarily, since the prefix
and its instruction must not be split.

There is no signed 3-operand `DIV`, and no `DIVB` 3-operand form — matching the
unsigned table, which has `DIVU`/`DIVUB` in 2-operand form only.

---

## 6. Self-check performed

The task called for re-reading each table page after transcription and verifying
five randomly chosen rows against the finished table. Done as follows — the page
image was re-rendered and re-read fresh, then rows were sampled from the *generated*
TSV with a fixed seed and checked cell-by-cell against that fresh read.

**`DS` p. 6-59 (PDF p. 12) — arithmetic table** (156 TSV rows cite it)

| sampled row | expected from the page | result |
|---|---|---|
| `FE 6E` MUL INDIRECT_AI, 4 bytes, 32/37 | MUL 2-op, AUTO-INC column: 4, 32/37 | ✓ |
| `5A` SUBB INDIRECT_AI, 4 bytes, 8/13 | SUBB 3-op, AUTO-INC: 4, 8/13 | ✓ |
| `5E` MULUB INDIRECT, 4 bytes, 20/25 | MULUB 3-op, INDIRECT NORMAL: 4, 20/25 | ✓ |
| `FE 8E` DIV INDIRECT, 4 bytes, 32/36 | DIV row, INDIRECT NORMAL: 4, 32/36 | ✓ |
| `64` ADD DIRECT, 3 bytes, 4 | ADD 2-op DIRECT: 64, 3, 4 | ✓ |

**`DS` p. 6-60 (PDF p. 13) — logical / data transfer / stack / jumps** (116 rows)

| sampled row | expected from the page | result |
|---|---|---|
| `42` AND INDIRECT, 4 bytes, 7/12 | AND 3-op INDIRECT NORMAL: 42, 4, 7/12 | ✓ |
| `20` SJMP, 2 bytes, 8 | SJMP `20-27`, 2, 8 | ✓ |
| `70` ANDB DIRECT, 3 bytes, 4 | ANDB 2-op DIRECT: 70, 3, 4 | ✓ |
| `82` OR INDIRECT_AI, 3 bytes, 7/12 | OR 2-op AUTO-INC: 3, 7/12 | ✓ |
| `B3` LDB INDEXED_L, 5 bytes, 7/12 | LDB INDEXED LONG: 5, 7/12 | ✓ |

**`DS` p. 6-61 (PDF p. 14) — conditional jumps / single register / shifts / special** (63 rows)

| sampled row | expected from the page | result |
|---|---|---|
| `DD` JV, 2 bytes, 8 taken | JV = DD; "2 byte, 8 taken / 4 not" | ✓ |
| `11` CLRB DIRECT, 2 bytes, 4 | CLRB 11, 2, 4 | ✓ |
| `05` DEC DIRECT, 2 bytes, 4 | DEC 05, 2, 4 | ✓ |
| `38` JBS bit 0, 3 bytes, 9 taken | JBS bit 0 = 38; "3-byte, 9 taken / 5 not" | ✓ |
| `39` JBS bit 1, 3 bytes, 9 taken | JBS bit 1 = 39 | ✓ |

**`QR` §6.0 opcode table (PDF pp. 133-135)** — spot-checked `0F`=NORML,
`4D`=MULU IMMEDIATE (3 OPS), `9E`=DIVUB INDIRECT, `CB`=PUSH INDEXED, `F7`=TRAP.
All ✓.

**Flags** — `AO` Table 3 (PDF pp. 29-30) and `HW` §11.6 (PDF pp. 106-107) are two
independent typesettings of the same table; both were read in full and agree
cell-for-cell. The four rows with counterintuitive symbols (`SHL` N=`?`,
`SHR` N=`?`/ST=`*`, `NORML` N=`?`, `MUL*` ST=`?`) were additionally re-read at
400 dpi to rule out a glyph misread. All ✓.

**Cross-document** — the entire length/state-time table was compared across `DS`
6-59…6-61, `HW` 2-52…2-56 and `QR` 3-23…3-26. Zero discrepancies, including the
`166` for `RST` (see below), which is identical in all of them.

---

## 7. UNCERTAIN — every cell I am not fully confident of

8 items. Read this section before trusting the corresponding cells in RTL.

### UNCERTAIN-1 — `RST` state times: printed `166`, should be `16` — **HIGH confidence it is a typo**

`DS` p. 6-61 (PDF p. 14), `HW` p. 2-56 (PDF p. 110), `QR` p. 3-26 (PDF p. 142) and
`HB` all print:

```
RST(6)   FF   1   166
```

So this is **not a scan artifact** — it survives into cleanly typeset reprints, i.e.
it is an error in Intel's own copy that was never corrected across at least three
document revisions spanning 1988-1992. The footnote arithmetic, in both of its
variants, gives 16:

* `DS` note 6: *"takes 2 states to pull RST low, then holds it low for 2 states to
  initiate a reset. The reset takes 12 states, at which time the program restarts at
  location 2080H."* → 2 + 2 + 12 = **16**
* `QR` note 6: *"takes 2 states to pull RESET low, then holds it low for at least one
  state time to initiate a reset. The reset takes 13 states…"* → 2 + 1 + 13 = **16**

`mcs96_isa.tsv` records **`states_internal = 16`** with the discrepancy spelled out in
`states_notes`. Change it to 166 only if silicon says otherwise. Note also that the
two footnotes disagree on the internal split (2/2/12 vs 2/≥1/13) while agreeing on
the total — so the *sub-phase* durations are not trustworthy even though 16 is.

### UNCERTAIN-2 — `XCH` (`04`) and `XCHB` (`14`): presence, length, states, flags — **LOW confidence**

These two opcodes are the reason the RESERVED count is 26 rather than 28, and they
are the weakest rows in the whole table.

* They appear in **exactly one** place in the 8X9X documentation: the `QR` §6.0
  Opcode Table (p. 3-17, PDF p. 133), as `04 XCH` and `14 XCHB`.
* They appear in **none** of the four printings of the instruction-length /
  state-time table, and in **none** of the three printings of the flags table.
  So Intel published no byte count, no state count and no flag effects for them
  on the 8X9X.
* `HB` (1991 handbook) documents `XCH`/`XCHB` explicitly as **"80C196KC only"**, with
  object-code formats `00000100 waop wreg` / `00001011 waop wreg` (word) and
  `00010100 baop breg` / `00011011 baop breg` (byte) — i.e. opcodes
  `04`+`0B` and `14`+`1B` — and flags all unaffected.
* **The `QR` opcode table itself contradicts this**: it lists `04`/`14` as XCH/XCHB
  but marks `0B` and `1B` `RESERVED**`. On the KC, `0B`/`1B` are the *indexed* forms
  of the very same instructions. A table that has half of an instruction pair and
  reserves the other half is a table that inherited rows from a later master.

**Reading:** `04`/`14` on first-generation silicon are most likely RESERVED, and the
`QR` entries are a leak from the 80C196KC opcode map. They are kept as defined here
because that is what Intel's own first-generation document says, and because doing
so is what produces the expected 26/253 counts — but an HDL core should treat them
as untested. The `bytes = 3` and all-unaffected `flags` in the TSV are taken from the
80C196KC object-code format, **not** from an 8X9X source, and `states_internal` /
`states_external` are deliberately **left empty**.

### UNCERTAIN-3 — `POP` state times are suspiciously uniform — **verified, but flagged**

The internal-stack table gives `POP` `14/18` for INDIRECT, AUTO-INC, SHORT-INDEXED
*and* LONG-INDEXED alike, and the external-stack table gives `16/20` for all four —
unlike every other instruction, where auto-inc/long cost one state more than
normal/short. This was re-read at 400 dpi in two independent typesettings (`DS`
p. 6-60 and `QR` p. 3-24) and both agree. Transcribed as printed. If silicon
disagrees, suspect an error in Intel's table rather than in this transcription.

Same situation, smaller: `PUSH` IMMEDIATE costs the same 8 (internal stack) / 12
(external stack) as `PUSH` DIRECT despite being one byte longer.

### UNCERTAIN-4 — `MUL`/`MULU`/`MULB`/`MULUB` set `ST = ?` — **verified, counterintuitive**

The flags table gives multiply `Z N C V VT` all `-` but `ST` = `?`. It is odd for an
instruction to leave five flags untouched and scramble a sixth. It is corroborated
by `AO` §3.3: *"The ST flag is undefined after a multiply operation."* So it is real;
it is listed here only so nobody "fixes" it later.

*`mcs96_core` has to pick a behaviour anyway, because a lockstep comparison
checks the whole PSW word. It leaves ST exactly as it was, which is what the
reference oracle does too. No tsv cell changed.*

### UNCERTAIN-5 — `SHL`/`SHLB`/`SHLL` and `SHR`/`SHRB`/`SHRL` set `N = ?`, and so does `NORML` — **verified**

Confirmed at 400 dpi in both typesettings. `SHRA`/`SHRAB`/`SHRAL` by contrast set
N normally (`*`). Real, and worth knowing when writing the ALU.

*Resolved from the HDL side by the G-SMD pass, again because a lockstep harness
that compares the whole PSW cannot leave a cell undecided. The six shifts take
N from the result's msb — i.e. the same rule `SHRA`'s printed `*` states — but
`NORML` does **not**: it clears N unconditionally, so a successful
normalisation ends with bit 31 set and N reading 0. Both match the reference
oracle. No tsv cell changed.*

### UNCERTAIN-6 — the shift-count byte (`cnt`) semantics — **RESOLVED: transcribed from Intel, `HB` p. 3-1**

*Confirmed by the rule printed in a source not consulted during the original
transcription. No cell of `mcs96_isa.tsv` changed: the reconstruction it
carries matches the printed rule exactly.*

**Original entry, kept verbatim:** the state-time tables give shifts 3 bytes and
`7 + 1 per shift`, and `AO` p. 1-21 shows the assembly form `SHR AX,#4`. Neither
of the documents read at transcription time states, in the pages read, the
encoding rule for the second byte (a literal count 0-15 versus a register address
holding the count). The rule recorded in `states_notes` — *"0-15 = literal count,
>=16 = register holding the count"* — was a reconstruction from the
`#4`/register duality of the assembly syntax. The 3-byte length and the
state-time formula themselves were transcribed and solid.

**Resolution.** `HB` — the 1991 *16-Bit Embedded Controller Handbook*,
*MCS-96 Instruction Set* chapter, **p. 3-1** — prints the rule outright:

> The indirect shift operations use registers 24 through 255 (18H-0FFH), since
> 0-15 are direct operators and registers 16 through 23 are Special Function
> Registers. Note that indirect shifts through SFRs are illegal operations.

and, on the same page:

> The maximum shift count is 31 (1FH). Count values above this will be
> truncated to the 5 least significant bits.

Three things follow, all now Intel-sourced rather than inferred:

1. The literal/register split is **transcribed**, and it is at 16 (10H), exactly
   as `states_notes` records.
2. The **5-bit truncation** of a register-supplied count, which §8 previously
   credited to MAME alone, has an Intel statement behind it. MAME's independent
   agreement is now corroboration, not the only evidence.
3. Intel additionally rules **`18H`-`0FFH`** the legal indirect range and calls
   an indirect shift through an SFR (`10H`-`17H`) an *illegal operation* — a
   constraint the tsv does not encode and the shift-group agent must decide
   about explicitly. Intel does not say what silicon does with an illegal one.

### UNCERTAIN-7 — `NORML` maximum of 42 states is derived, not printed in the table

The `NORML` row prints only `11 + 1 PER SHIFT` with no upper bound and no minimum
footnote (unlike the shifts, which carry note 7's "at least 8 states"). The 42 in
`states_notes` comes from `AO` §4.4, which calls `NORML` *"the longest instruction,
NORML (Normalize — 42 state times)"*. 11 + 31 = 42 is consistent with a 32-bit
operand shifting at most 31 places, but the two statements are from different pages
and Intel never prints "min 11" for `NORML`.

### UNCERTAIN-8 — operand *typing* labels (`wreg` / `breg` / `Lreg`) are partly editorial

`bytes` and state times are transcribed; the *type* attached to a register operand
is sometimes my inference from the operation column rather than a printed field.
Specifically:

* `EXT` — labelled `Lreg` because note 2 says *"D, D+2 are consecutive WORDS in
  memory; D is DOUBLE-WORD aligned"*. Intel's own operand column just says `D`.
* `DJNZ` — labelled `breg`; the operation column gives only `D ← D − 1`.
* `NORML Lreg,breg` — `Lreg` from note 7 (*"the 'L' (Long) suffix indicates
  double-word operation"*), `breg` from *"D ← shift count"*.
* Shift destinations `wreg`/`breg`/`Lreg` follow the WORD/BYTE/DBL-WD column headings
  of the shift table, which *is* printed.

These labels affect no byte count and no state time — they are decoding hints only —
but they are not verbatim Intel.

### Not uncertain, but worth recording

* The `HB` OCR text layer renders `NOP FD` as `Nap FO` and `SHRL` inconsistently.
  All values in this table were read from **rendered page images**, never from
  `pdftotext`, precisely because of this. The images are unambiguous: `NOP` = `FD`.
* `DS` is a scan and several digits render with broken strokes (`6/11` as `6/ll`,
  `8/13` as `8/i3`, `25` as `25.`). Every such cell was cross-read against the two
  clean typeset reprints; none survived as an ambiguity.
* `DS` is marked **PRELIMINARY** on every page. Its numbers nonetheless match the
  1991/1992 production reprints cell-for-cell.

---

## 8. Cross-check outcome (added after transcription)

Everything above §8 was written **before** MAME was opened, and is unchanged —
the provenance rule at the top of this file still holds for the transcription
itself. This section records what happened when the finished table was
collided with an independent source; it changes no cell.

The cross-check harness is not part of this repository.

* **1348 decode comparisons over all 253 encodings: zero mismatches.** The two
  opcode maps — all 256 base opcodes and all 256 FE-page followers — are
  identical, including all 26 RESERVED slots.
* **7239 instructions executed: zero cells adjudicated "tsv wrong".** Every one
  of the 319 differing observations resolved against MAME, each decided by
  re-rendering the cited Intel page.
* **Fifteen upstream MAME bugs confirmed** — six already known, nine new.

Effect on the UNCERTAIN list above:

| item | outcome |
|---|---|
| **UNCERTAIN-1** `RST` 166 vs 16 | **unresolved.** MAME charges 4, a third unsupported value, and does not clear the PSW at all. It casts no vote. The tsv keeps 16. |
| **UNCERTAIN-2** `XCH`/`XCHB` | **corroborated as suspect.** MAME independently reproduces the *same* half-pair anomaly — `04`/`14` defined, `0B`/`1B` reserved — and gives both empty opcode bodies. Rows kept, now annotated `KC-ONLY - NOT IMPLEMENTED`. |
| **UNCERTAIN-3** `POP`'s uniform 14/18 | **corroborated.** MAME independently charges 14 for all four `POP` modes. |
| **UNCERTAIN-4** multiply `ST = ?` | untested: `?` is unconstrained by construction. **Since adjudicated** against the reference oracle: ST untouched. See the note added above. |
| **UNCERTAIN-5** `SHL`/`SHR`/`NORML` `N = ?` | untested for the same reason. Note the cross-check *did* find MAME wrong on `SHL`'s V and ST; the tsv's cells are correct. **Since adjudicated**: N from the result for the six shifts, N = 0 for `NORML`. See the note added above. |
| **UNCERTAIN-6** shift-count byte encoding | **corroborated**, and since **resolved outright** — see the rewritten UNCERTAIN-6 above. MAME independently implements "< 0x10 = literal, >= 0x10 = register", the reconstruction recorded here, and masks a register-supplied count to 5 bits; `HB` p. 3-1 was subsequently found to print **both** rules directly, so neither now rests on MAME. |
| **UNCERTAIN-7** `NORML` max 42 | **corroborated.** MAME charges `11 + N` with `N` capped at 31. |
| **UNCERTAIN-8** operand typing labels | **corroborated.** MAME's `_2b`/`_2w`/`_2e` EA suffixes and its auto-increment step sizes agree with the `wreg`/`breg`/`Lreg` labels on every row that carries one. |

**Not verified by the cross-check**, and still resting on the transcription
alone: the entire `states_external` column, the external-stack figures, every
flag cell marked `*` or `?`, and the interrupt-latency rules of §4.2. MAME has
no bus model, so there was nothing to collide those against.

---

## 9. The 8098 and the 8-bit external bus

The CM-32L / LAPC-I board carries a **P8098** rather than the
old MT-32 board's C8095-90 (from inspecting the board, not an Intel source,
and cited only for *which part is on the board*). The 8098
has no 16-bit bus mode at all, so every figure in `mcs96_isa.tsv` is measured on
a bus the target part does not have. This section records what Intel publishes
about that, what had to be derived, and where the published data runs out.

Same provenance rule as everything above §8: Intel documents only. `sim/mcs96/
oracle/mame/` was not opened for this section either.

### 9.1 The 8098 is permanently an 8-bit-bus part

> The 8X98 members were designed specifically for those applications that require
> the speed of a 16-bit microcontroller but are limited by board space and cost
> requirements to an 8-bit external bus.
> — `DS8` p. 7-42 (PDF p. 1), opening description

> The 8X98 external bus must be configured as a 16-bit address/8-bit data bus.
> … The BUSWIDTH pin is not available on the 8X98. CCR.1 must be a 0 on the 8X98.
> — `AO` p. 1-13 (PDF p. 19), §BUS WIDTH

and the datasheet says the same thing from the other side, as the *first* entry
in its "DIFFERENCES BETWEEN THE 8X9XBH AND 8X98" list:

> 1. CCB.1 must be set to a logical 0 on the 8X98.
> 2. The following 8X9XBH pins and corresponding functions are not available on
>    the 8X98: BUSWIDTH, CLKOUT, INST, NMI, Port 0.0-0.3 (ACH0-3), Port 1.0-1.7,
>    Port 2.6, Port 2.7, P2.3 (T2CLK), P2.4 (T2RST).
> — `DS8` p. 7-57 (PDF p. 16)

That two-item list is the **whole** published difference between the 8X9XBH and
the 8X98. What follows it on pp. 7-57/7-58 is the "8X98 ERRATA" section, and
those are functional rather than timing: an indexed-3-operand-multiply
displacement hole at 200H-17FFH, three HSI FIFO deviations, reserved-location
errata at 2019H and 201CH, and an SP_STAT read hazard. None of them touches a
state time.
There is **no** instruction-set chapter, no opcode map and no state-time table
anywhere in `DS8` — it is pin/DC/AC/EPROM only, 18 pages. The 8098 inherits the
`AO`/`HW`/`QR` instruction documentation unchanged, which is exactly why
`mcs96_isa.tsv` applies to it at all.

### 9.2 The 16-bit baseline is explicit, and no 8-bit table exists

The state times already in `mcs96_isa.tsv` are labelled:

> 3. State times shown for 16-bit bus.
> — `DS` p. 6-59 (PDF p. 12), note 3 — re-rendered and re-read for this pass

and, from the manual side:

> The instruction execution times shown in Section 14.8 show the normal execution
> times with no wait states added and the 16-bit bus selected.
> — `AO` §2.7, p. 1-10 (PDF p. 16)

**Intel never published an 8-bit-bus state-time table for any MCS-96 part.** The
same table, printed four times across `DS`/`HW`/`QR`/`HB`, carries the same
"16-bit bus" note every time. For the second-generation parts Intel says outright
that it will not quantify it per instruction:

> The performance penalty for an 8-bit external bus is difficult to measure, but
> has shown to be between 10 and 30 percent based on the instruction mix. The
> best way to measure code performance is to actually benchmark the code and time
> it using an emulator or with TIMER1.
> — `HB`, *80C196KB User's Guide* §3.4 "Instruction Set", p. 4-17 (PDF p. 256)

That is a statement about the KB, not the 8098, and it is quoted here only to
show that the absence of an 8-bit table is deliberate rather than an oversight in
the copy we happen to have.

### 9.3 What Intel *does* publish: a three-clause rule

Printed in `AO` §BUS WIDTH, p. 1-13 — and, verbatim, in the 1991 handbook's
independently typeset reprint of the same chapter (`HB` PDF p. 24, also printed
p. 1-13). Both were rendered fresh and read as images for this pass; they agree
word for word:

> When using an 8-bit bus, some performance degradation is to be expected. On the
> 8X9X, instruction execution times with an 8-bit bus will slow down if any of
> three conditions occur. **First, word writes to external memory will cause the
> executing instruction to take two extra state times to complete. Second, word
> reads from external memory will cause a one state time extension of instruction
> execution time. Finally, if the prefetch queue is empty when an instruction
> fetch is requested, instruction execution is lengthened by one state time for
> each byte that must be externally acquired (worst case is the number of bytes
> in the instruction minus one.)**

Three things follow, and they are the entire basis of `mcs96_isa_bus8.tsv`:

| clause | effect | applies to |
|---|---|---|
| 1 | **+2** states | each WORD **write** to external memory |
| 2 | **+1** state | each WORD **read** from external memory |
| 3 | **+1** state per byte, up to `bytes - 1` | instruction fetch, when the queue is starved |

Byte accesses are not mentioned, and they should not be: a byte transfer is one
bus cycle on either bus width. Clauses 1 and 2 are the cost of splitting one
16-bit transfer into two 8-bit ones.

**Corroborated, and no longer an inference.** The hardware chapter states the
clause-1/2 mechanism outright:

> Since 8X9X memory accesses over an 8-bit wide bus are always bytes, only one
> write strobe is needed for write cycles. … When a word operation is
> requested, the bus controller performs two byte-wide bus cycles.
> — `HW` §7.6 *Address Decoding*, p. 2-27 (`8x9x_users_manual.pdf` PDF p. 83)

That is Intel saying, in its own words, that a byte access is one bus cycle on
an 8-bit bus and a word access is two. It confirms the reading above; it still
does **not** explain BUS8-1's +2/+1 asymmetry, because both directions cost the
same one extra bus cycle.

**The +2/+1 asymmetry is Intel's, not a misread.** Both typesettings were read at
high magnification; a write costs two extra states and a read one, even though
both are one extra bus cycle. Recorded as BUS8-1 below.

### 9.4 The fetch model — yes, there is a prefetch-queue statement

`AO` §2.7 *Memory Controller*, p. 1-10 (PDF p. 16), cross-read against `HB`
PDF p. 21 (same printed page, independent typesetting; identical):

> The RALU talks to the memory (except for the locations in the register file and
> SFR space) through the memory controller which is connected to the RALU by the
> A-Bus and several control lines. Since the A-Bus is eight bits wide, the memory
> controller uses a Slave Program Counter to avoid having to always get the
> instruction location from the RALU. This slave PC is incremented after each
> fetch. When a jump or call occurs, the slave PC must be loaded from the A-Bus
> before instruction fetches can continue.
>
> In addition to holding a slave PC, the memory controller contains a **4 byte
> queue** to help speed execution. This queue is transparent to the RALU and to
> the user unless wait states are forced during external bus cycles. The
> instruction execution times shown in Section 14.8 show the normal execution
> times with no wait states added and the 16-bit bus selected. **Reloading the
> slave PC and fetching the first byte of the new instruction stream takes 4 state
> times.** This is reflected in the jump taken/not-taken times shown in the table.

So the published fetch model is:

* a **4-byte** prefetch queue in the memory controller, fed by a slave PC that
  self-increments;
* instruction fetch is **byte-wide at the queue's input** regardless of bus width
  — the queue is a byte queue, and clause 3 is denominated in bytes. That a
  16-bit external cycle therefore delivers two queue bytes and an 8-bit cycle one
  is an **inference**: Intel states the queue's byte granularity and clause 3's
  byte denomination, never the per-cycle acquisition rate;
* a taken jump/call costs **4 state times** to reload the slave PC and fetch the
  first byte, and that 4 is *already inside* the taken figures in
  `mcs96_isa.tsv`. It is a **one-byte** fetch, so it is unchanged on an 8-bit bus;
* the published times assume the queue never starves. Clause 3 is what happens
  when it does.

What Intel does **not** publish for the 8X9X, and what a cycle-authentic model
needs: the queue's refill *policy* — at what occupancy the memory controller
requests a byte, and how a queue fetch arbitrates against a data access on the
same bus. (The 80C196KB guide states "a request comes from the queue when it
contains two bytes or less"; that is a *different* part and is **not** imported
here.) See BUS8-3.

### 9.5 `mcs96_isa_bus8.tsv` — columns

Keyed row-for-row on `mcs96_isa.tsv` by `(opcode_hex, addr_mode)`. Kept as a
sibling file rather than extra columns in the main table on purpose: every cell
in `mcs96_isa.tsv` is something Intel printed, and every cell here is something
computed. Mixing them in one file would erase that distinction.

| Column | Meaning |
|---|---|
| `opcode_hex`, `mnemonic`, `addr_mode`, `bytes` | join key + convenience copies; `check_isa.py` verifies they still match the 16-bit row |
| `ext_col_meaning` | what the 16-bit `states_external` column means for this row: `OPERAND` (note 1), `STACK` (note 5), `NONE` (no second figure printed) |
| `operand_access` | the single data-memory access this encoding makes: `NONE` / `BYTE_RD` / `BYTE_WR` / `WORD_RD` / `WORD_WR`. At most one — the MCS-96 permits only one indirect/indexed reference per instruction (§3.2) |
| `operand_bus8_penalty` | 0/1/2, clause 1-2 applied to `operand_access` |
| `stack_access` | `NONE` / `WORD_RD` / `WORD_WR`; the stack is always word-wide (§3.3) |
| `stack_bus8_penalty` | 0/1/2, clause 1-2 applied to `stack_access` |
| `fetch_penalty_max` | clause 3's worst case = `bytes - 1`. The minimum is 0. **This is a range, not a number** |
| `states_internal_8bit` | equal to the 16-bit `states_internal` on every row, by construction: with the operand in the register file, the stack internal and the queue fed, none of the three clauses fires |
| `states_external_8bit` | the 16-bit `states_external` plus whichever penalty `ext_col_meaning` selects |
| `confidence` | `HIGH` / `MEDIUM` / `LOW` — about the *classification* of the row's memory traffic, not about the rule (see the global caveat in §9.7) |
| `bus8_notes` | per-row caveats; mandatory on any row not `HIGH` |
| `source_page` | the derivation citation |

`states_internal_8bit` is kept even though it never differs, so that the file is
self-contained and `check_isa.py` can assert the `internal <= external` invariant
without reaching back into the 16-bit file for half of each comparison. That it
never differs is itself a finding: **on the 8098, register-file-only instructions
cost exactly what the 16-bit table says, and the entire 8-bit penalty is carried
by memory operands, the stack, and fetch.**

To compose a figure for a case the columns do not cover directly — e.g. `PUSH
[Areg]` with *both* an external operand and an external stack — take the
external-stack figure Intel prints in the 16-bit row's `states_notes` and add
both penalties; the `bus8_notes` on those eight rows spell out the arithmetic.

### 9.6 Coverage

| | rows |
|---|---|
| total | 337 |
| **with an Intel-published 8-bit figure** | **0** |
| derived, 8-bit external figure **slower** than 16-bit | 95 |
| — word operand read (+1) | 76 |
| — word operand write (+2): `ST` ×4, `POP` ×4 | 8 |
| — external stack, word write (+2): `LCALL`, `SCALL` ×8, `TRAP` | 10 |
| — external stack, word read (+1): `RET` | 1 |
| derived, external figure **identical** to 16-bit (byte operand) | 84 |
| no external figure printed at all (DIRECT / IMM / NONE / `BR [wreg]`) | 158 |
| rows with stack traffic (word write / word read) | 17 / 7 |

`fetch_penalty_max` distribution: 0 → 11 rows, 1 → 52, 2 → 125, 3 → 81, 4 → 51,
5 → 15, 6 → 2. The two 6-byte-penalty rows are the 7-byte `MUL`/`MULB` 3-operand
long-indexed encodings.

Confidence: 326 `HIGH`, 8 `MEDIUM`, 3 `LOW`.

### 9.7 UNCERTAIN — the 8-bit table's own list

**Global caveat, applying to all 337 rows:** the entire file rests on one prose
paragraph. Intel never printed a worked example, never printed an 8-bit table to
check the paragraph against, and the paragraph itself is loose about which
accesses count. Nothing here has been collided with silicon or with any second
source. Treat `mcs96_isa_bus8.tsv` as a well-founded model, not as a
transcription.

#### BUS8-1 — the +2 write / +1 read asymmetry — **verified as printed, unexplained**

Splitting a 16-bit transfer into two 8-bit ones adds one bus cycle whether it is
a read or a write, yet Intel charges a write two states and a read one. Confirmed
at high magnification in two independent typesettings (`AO` p. 1-13 and `HB`
PDF p. 24); it is not a scan artifact. A plausible reading is that the second
half of a read overlaps the instruction's remaining execution while a write must
be retired before the instruction completes — but Intel does not say that, and
this note is the only place that guess is written down. Do not "symmetrise" these
numbers.

#### BUS8-2 — clause 3 is a range, and the table can only publish its ceiling

`fetch_penalty_max = bytes - 1` is Intel's own worst case. The actual penalty on
any given execution is 0…`bytes-1` depending on queue occupancy, which depends on
the whole preceding instruction stream. **A per-encoding table cannot express
this**, which is the single biggest gap between this file and cycle-authentic
8098 timing.

Two derived consequences, both flagged as reasoning rather than transcription:

* On a **ROMless 8098** — which is what a CM-32L has — *all* code is fetched over
  the 8-bit bus, so clause 3 is live for the whole program, not just for external
  data regions.
* After every **taken** jump, call, return or interrupt entry the queue is empty
  by definition (`AO` p. 1-10: the slave PC is reloaded and only the first byte
  is fetched), so the *target* instruction should be charged at or near its
  `fetch_penalty_max`. Intel states both halves of this — the flush and the
  starvation penalty — but never joins them.

#### BUS8-3 — no queue refill policy is published for the 8X9X

`AO` p. 1-10 gives the queue's depth (4 bytes) and its purpose, and clause 3
gives the cost of it being empty. It does not say at what occupancy the memory
controller issues a fetch, nor how a queue fetch and a data access arbitrate for
the bus. The 80C196KB guide answers this for the *KB* ("a request comes from the
queue when it contains two bytes or less" — `HB` p. 4-50, PDF p. 319) — that is a
different part and has deliberately **not** been imported. Any 8098 model needs a
refill policy; whatever it picks is an approximation, and it must be labelled one.

That model now exists: `mcs96_core`'s `BUS16 = 0` mode. It imports the KB's `<= 2` threshold **as a documented approximation**,
labelled APPROX-BUS8-1 there, and pairs it with a bus-cycle length of 2 state
times derived from the AC timings (`HW` §7.2, p. 2-24/2-25: `TCHCH` = 3 Tosc =
one state time, `TAVDV` nominally a maximum of 5 Tosc). Neither number is
claimed as an Intel figure.

#### BUS8-4 — `PUSH`/`POP` in a memory addressing mode: two accesses, one row — **MEDIUM**

The eight rows `CA`/`CB` `PUSH` and `CE`/`CF` `POP` in `INDIRECT` /
`INDIRECT_AI` / `INDEXED_S` / `INDEXED_L` make *two* word accesses: the operand
and the stack. Intel's table factors these along two axes (internal/external
operand in the columns, internal/external stack in two separate tables), so the
8-bit penalties have to be composed rather than read off. `states_external_8bit`
on those rows covers the **external operand + internal stack** quadrant only; the
other quadrants are given as arithmetic in `bus8_notes`. Compounding this,
`POP`'s 16-bit figures are already flagged as suspiciously uniform
(UNCERTAIN-3), so the derived numbers inherit that doubt.

#### BUS8-5 — `XCH`/`XCHB`/`RST` have nothing to derive from — **LOW**

`04 XCH` and `14 XCHB` carry no 8X9X state times at all (UNCERTAIN-2), so their
8-bit cells are empty too. `FF RST` carries a figure Intel prints as `166` and
this table records as `16` (UNCERTAIN-1); it does no bus traffic, so its 8-bit
penalty is 0 whichever number is right, but the row is marked `LOW` so that the
underlying dispute is not lost when someone reads only the 8-bit file.

#### BUS8-6 — "external" means *memory controller reference*, not necessarily off-chip

Intel's note 1 splits operands into "internal" (register file / SFR space,
0000H-00FFH) and "external" (everything reached through the memory controller,
0100H-FFFFH). On a part with on-chip ROM/EPROM those memory-controller references
can still be on-chip and 16 bits wide, and the 8-bit clauses would not apply to
them. **On the ROMless 8098 there is no on-chip program or data memory above the
register file**, so every memory-controller reference really is an off-chip 8-bit
one and the identification is exact. This file is therefore correct *for the
8098* and would need qualifying before being used for an 8398/8798.

Corollary for the stack: `SP` may point anywhere in the 64K space (§3.4). If the
CM-32L firmware keeps its stack in the register file (`1AH`-`0EFH`) the stack
penalties never fire; if it puts the stack in external RAM they fire on every
call, return, push and pop. Which one is a firmware question, not a datasheet
question, and this file does not decide it.

#### BUS8-7 — wait states are a separate, uncounted axis

Both the 16-bit baseline and this derivation assume **no wait states** (`AO`
p. 1-10). The 8X9X can be given 1-3 internal wait states via CCR bits 5:4, or
external ones via READY. `mcs96_isa_bus8.tsv` models bus *width* only, so any
wait state is additional cost that must be added by the bus model, not by this
table.

For the CM-32L specifically the board inspection reports "**no wait states**, no DRAM
refresh" for the HG61H15B59F/-72F gate array (again
a board fact, not an Intel one). If that holds, this axis is inert on the target
board and the 8-bit width is the only bus-side correction needed.

### 9.8 Self-check

Every page transcribed for this section was re-rendered fresh — at a different
dpi from the reading pass, and from a second document where one exists — and
re-read as an image before the numbers were committed.

| page | re-rendered as | result |
|---|---|---|
| `AO` p. 1-13 (`8x9x_users_manual.pdf` PDF p. 19) — the three clauses | 200 dpi page + 200% crop | ✓ read in full |
| same paragraph, `HB` PDF p. 24 (also printed p. 1-13) | 200 dpi + 230% crop | ✓ **word-for-word identical**, including "two extra state times" / "one state time extension" |
| `AO` p. 1-10 (`8x9x_users_manual.pdf` PDF p. 16) — queue + slave PC | 200 dpi full page | ✓ read in full |
| same section, `HB` PDF p. 21 | re-rendered at **300 dpi** | ✓ identical: "4 byte queue", "16-bit bus selected", "takes 4 state times" |
| `DS8` p. 7-42 (PDF p. 1) — 8-bit-bus product statement | 150 dpi full page | ✓ order number `270532-008`, figure tag `270532-1` |
| `DS8` p. 7-57 (PDF p. 16) — the 8X9XBH/8X98 difference list | 220 dpi + 190-200% crops | ✓ both items read; page number confirmed from the footer |
| `DS` p. 6-59 (`809x_270014.pdf` PDF p. 12) — notes 1 and 3 | 200 dpi + 190% crop of the note block | ✓ "1. Number of state times shown for internal/external operands." / "3. State times shown for 16-bit bus." |

Then five rows were sampled from the *generated* `mcs96_isa_bus8.tsv` (seed
`270532`, stratified so that each penalty class is hit at least once) and
re-derived by hand from the freshly re-read rule:

| sampled row | 16-bit | hand derivation | file says | result |
|---|---|---|---|---|
| `46` `ADD` INDIRECT_AI, 4 bytes | 8/13 | word source in external memory → clause 2, +1 → 14; `fetch_max` = 4−1 = 3 | 8/14, 3 | ✓ |
| `8E` `DIVU` INDIRECT, 3 bytes | 28/32 | word divisor in external memory → +1 → 33; `fetch_max` = 2 | 28/33, 2 | ✓ |
| `87` `XOR` INDEXED_S, 4 bytes | 6/11 | word source → +1 → 12; `fetch_max` = 3 | 6/12, 3 | ✓ |
| `B6` `ADDCB` INDIRECT_AI, 3 bytes | 7/12 | **byte** source → one bus cycle either way → unchanged 12 | 7/12 | ✓ |
| `2A` `SCALL`, 2 bytes | 13/16 (note 5: internal/external **stack**) | pushes a 16-bit return address → clause 1, +2 → 18 | 13/18 | ✓ |
| `CA` `PUSH` INDIRECT, 2 bytes | 11/15 (external **operand**, internal stack) | word read from external memory → +1 → 16; external stack would add a further +2 to the 15/19 in `states_notes` | 11/16, note ✓ | ✓ |

The 16-bit base figures used above were themselves spot-re-read in `HB`'s cleanly
typeset reprint of the state-time table (PDF p. 113): `ADD` 3-op `46` = 4 bytes,
7/12 indirect and 8/13 auto-increment; `ADD` 2-op `66` = 3 bytes, 6/11 and 7/12.
Both agree with `mcs96_isa.tsv`.

Finally, `check_isa.py`'s new checks were negative-tested: corrupting one
`WORD_RD` external figure, one `BYTE_RD` external figure, one
`states_internal_8bit` and one `fetch_penalty_max` produced six errors and a
non-zero exit; restoring the file returned it to PASS. The checker re-derives the
penalties itself rather than trusting `mkbus8.py`, so a hand edit to the TSV that
contradicts Intel's clauses is caught.

### 9.9 What this means for a BUS16 parameter in the core

For the record, and for whoever writes the 8098 timing model:

1. **Fetch width.** The queue is a 4-byte byte-queue in both cases; only its
   refill rate changes — 2 bytes per external cycle at BUS16, 1 at BUS8 (an
   inference, see §9.4). The 4-state jump/call slave-PC reload is a *single-byte*
   fetch by Intel's own wording and therefore does **not** change with bus
   width.
2. **External-operand charging.** Add +1 per external word read and +2 per
   external word write, on top of the note-1 external figure. Byte operands are
   free. That is the whole of it — `operand_bus8_penalty` and
   `stack_bus8_penalty` in the sibling TSV are exactly these numbers, per row.
3. **Internal-operand charging.** Unchanged. A BUS16 parameter must not touch
   `states_internal`.
4. **Where the published data stops.** Clause 3. `fetch_penalty_max` is a
   ceiling, not a cost, and Intel publishes no queue refill policy for the 8X9X.
   A cycle-authentic 8098 needs a modelled bus controller — queue occupancy,
   refill threshold, and fetch-vs-data arbitration — and every one of those three
   is a **documented approximation**, not a transcription. Expect the
   approximation to show up as a few-percent error on straight-line code and a
   larger one on branch-dense code, where BUS8-2's post-branch starvation
   dominates.

**Implemented.** `mcs96_core` implements all four points behind
`BUS16 = 0`, with two approximations: APPROX-BUS8-1 the refill policy and
APPROX-BUS8-2 post-branch starvation. A bench measurement on a real CM-32L
could settle both.
The lockstep harness, which is not part of this repository, carries an independent implementation of the same model so
the two can disagree. On the smoke program the model costs **+13.1 %** over
the 16-bit figures; on the constrained-random lockstep stream, **+6.6 %**.
