# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
# source_stamp.tcl: records the source a bitstream was built from.
#
# A persona TCL calls source_stamp before it reads any source, and
# write_source_stamp after write_bitstream. write_source_stamp writes a
# <name>.src file next to the bitstream:
#
#   commit <the repository's HEAD, or "unknown" without git>
#   dirty no|yes
#   args <the -tclargs, or "-">
#   override <variable>=<path>     one line per RTL override set in the environment
#   bit <file> crc32 <hex>         the bitstream this stamp belongs to
#
# "dirty yes" means tracked files differed from HEAD, or that HEAD or the
# tracked files changed while Vivado ran. Untracked files do not count.
# A submodule checked out at another commit than the one HEAD pins counts as
# a change. tools/rl_bits_check.py, run by make release, refuses a bitstream
# whose stamp names another commit, a dirty tree, build arguments or an
# override. The stamp does not change the bitstream.

proc source_stamp {repo envvars} {
    global argv env
    if {[catch {exec -ignorestderr git -C $repo rev-parse HEAD} commit]} { set commit unknown }
    if {[catch {exec -ignorestderr git -C $repo status --porcelain --untracked-files=no} st]} {
        set dirty yes
    } else {
        set dirty [expr {$st eq "" ? "no" : "yes"}]
    }
    set lines [list "commit $commit" "dirty $dirty" "args [expr {[llength $argv] ? [join $argv { }] : {-}}]"]
    foreach v $envvars {
        if {[info exists env($v)]} { lappend lines "override $v=$env($v)" }
    }
    return [join $lines "\n"]
}

# before: what source_stamp returned before the build read its sources
# bit: the bitstream just written; name: the stamp file to write
proc write_source_stamp {repo envvars before bit name} {
    set stamp $before
    if {[source_stamp $repo $envvars] ne $before} {
        set stamp [string map {"dirty no" "dirty yes"} $before]
    }
    set f [open $bit rb]
    set crc [format %08x [zlib crc32 [read $f]]]
    close $f
    append stamp "\nbit [file tail $bit] crc32 $crc"
    set f [open $name w]
    puts $f $stamp
    close $f
    puts "source stamp $name: [string map {"\n" "; "} $stamp]"
}
