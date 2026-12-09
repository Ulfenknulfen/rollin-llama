# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# rom_check.tcl — per-memory presence AND data assertions, post-synthesis.
#
# WHY THIS EXISTS. A total block-RAM count cannot catch a memory that occupied
# NO block: with the mk2's rom32 missing, the total stays plausible and the
# design meets timing, boots and telemeters, but makes no sound, because the
# M37450 fetches a ROM that is not in the bitstream. Vivado reports nothing;
# $readmemh still prints "read successfully" at elaboration.
#
# TWO things must be true, and they fail INDEPENDENTLY, so both are checked:
#   1. presence — the memory occupies block RAM at all;
#   2. data     — those blocks carry a non-zero INIT, i.e. the contents were
#                 actually baked in. Vivado needs a memory INFERRED before it
#                 will apply an initialisation, and drops the $readmemh
#                 silently when inference fails. A ROM can be present and
#                 empty.
#
# Run POST-SYNTH ONLY. Post-implementation counts differ (the mk2 is 32+5 after
# synth, 33+4 after impl), and an impl number asserted at a synth checkpoint
# aborts a good build.

# Strict: use where the primitive is MEASURED, not assumed.
proc assert_rom_bram {pat min_blocks} {
    set cells [get_cells -hier -filter "NAME =~ *$pat* && \
        (REF_NAME =~ RAMB36E1 || REF_NAME =~ RAMB18E1)"]
    set n [llength $cells]
    if {$n < $min_blocks} {
        error "ROMCHK $pat: $n block RAM (expected >= $min_blocks) - absent, \
optimised away, or inferred as something other than block RAM"
    }
    # Contents, not just inference. NOTE: a ROM whose contents are legitimately
    # all-zero would trip this — none of ours are. If one ever is, exempt it by
    # name here rather than deleting the check.
    set seeded 0
    foreach c $cells {
        foreach p [list_property $c] {
            if {[string match INIT_* $p] &&
                [regexp {[1-9a-fA-F]} [get_property $p $c]]} {
                incr seeded
                break
            }
        }
    }
    if {$seeded == 0} {
        error "ROMCHK $pat: $n blocks present but every INIT is zero - the \
memory inferred but its contents were never applied"
    }
    puts "ROMCHK $pat: $n blocks, $seeded carry data - OK"
}

# PRESENCE ONLY, no data check. For a memory that is legitimately EMPTY in the
# bitstream: the mt32 persona's control ROM and SRAM are filled at run time
# (the RP2040 pushes MT32_CONTROL.ROM over the bulk link into BRAM), so there
# is nothing for assert_rom_bram's INIT scan to find and its absence is the
# whole licensing point. Everything else in that proc's rationale still
# applies -- a memory that inferred as LUTRAM, or vanished entirely, is
# invisible in timing and fatal to audio.
proc assert_bram_present {pat min_blocks} {
    set cells [get_cells -hier -filter "NAME =~ *$pat* && \
        (REF_NAME =~ RAMB36E1 || REF_NAME =~ RAMB18E1)"]
    set n [llength $cells]
    if {$n < $min_blocks} {
        error "BRAMCHK $pat: $n block RAM (expected >= $min_blocks) - absent, \
optimised away, or inferred as something other than block RAM"
    }
    puts "BRAMCHK $pat: $n blocks present (contents filled at run time) - OK"
}

# =============================================================================
# LUT ROMs, and why the procs above cannot check them
# =============================================================================
# Small tables such as la32_chip's ALOG and LSIN (512-word localparam arrays)
# map to LUT ROMs, not block RAM. A LUT ROM's cells are named after the nets
# they drive (`p_0_out_inferred*`), not after the RTL array, so no name
# pattern finds them.
#
# A LUT ROM CANNOT HIDE either: if its data were zero the ROM would fold to a
# constant, the constant would propagate through the arithmetic that reads it,
# and the enclosing instance would lose most of its logic. That collapse is
# what this measures. Zeroing one 512-word exp table of an LA32 wave generator
# built out of context cuts it from 3712 to 2075 LUTs (-44%). Set the floor
# well under the healthy count and well over the collapsed one; never lower
# it to make a build pass.
proc assert_lut_floor {inst min_luts} {
    set n [llength [get_cells -hier -filter "NAME =~ $inst/* && \
        PRIMITIVE_GROUP == LUT"]]
    if {$n == 0} {
        error "LUTCHK $inst: no LUT cells under that instance - the path is\
 wrong, so this check proves nothing"
    }
    if {$n < $min_luts} {
        error "LUTCHK $inst: $n LUTs (floor $min_luts) - the logic collapsed,\
 which is what a table that inferred but carries no data looks like"
    }
    puts "LUTCHK $inst: $n LUTs (floor $min_luts) - OK"
}

# -----------------------------------------------------------------------------
# CDC gate. Run POST-ROUTE (report_cdc needs real structure).
#
# A crossing that is unsynchronized AND excluded from timing by
# set_clock_groups -asynchronous is invisible to STA. On an audio path it shows
# up only as faint, position-varying artefacts and acceptance hashes that
# differ between boots. The mt32 and cm32l builds run this check.
#
# Reports always; errors only if unsafe endpoints exceed the baseline you pass
# in, so an existing design can be gated at its current number and driven down
# rather than blocking every build on day one.
proc assert_cdc {max_critical} {
    report_cdc -details -file cdc.rpt
    # Parse the PER-RULE totals ("CDC-13  Critical  32  ..."), not the summary
    # table: a regex on the summary table can match NOTHING, sum to zero, and
    # pass a design carrying 112 Critical endpoints. A check that cannot fail
    # is worse than no check: validate any change to this against a real
    # cdc.rpt before trusting it.
    set critical 0
    set matched 0
    set fh [open cdc.rpt r]
    while {[gets $fh line] >= 0} {
        if {[regexp {^CDC-[0-9]+\s+Critical\s+([0-9]+)\s} $line -> n]} {
            incr critical $n
            incr matched
        }
    }
    close $fh
    # If we matched no rule rows at all, the report format changed underneath us
    # and "0 critical" is meaningless. Fail loudly rather than pass silently.
    if {$matched == 0} {
        error "CDCCHK: parsed no CDC rule rows from cdc.rpt - parser is stale,\
 NOT a clean design"
    }
    puts "CDCCHK critical endpoints: $critical across $matched rules\
 (baseline $max_critical) - see cdc.rpt"
    if {$critical > $max_critical} {
        error "CDCCHK: $critical critical CDC endpoints exceeds baseline $max_critical"
    }
}
