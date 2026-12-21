#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
#
# Runs the Rollin' Llama tests. CONTRIBUTING.md says which tests a change
# needs.
#
# Usage: tools/test.sh [options] [TIER|TEST ...]
#
#   TIER is one of:
#     quick   the tests that need no ROMs, the mt32-hdl and sc55-hdl suites
#             included. About 4 minutes. The default.
#     roms    the card tops running the original firmware. About an hour. A
#             test whose ROMs are missing from roms/ is skipped. A ROM whose
#             SHA-1 differs from the table in BUILDING.md stops the script
#             with status 2.
#     long    the sweeps, the long renders and the gate-level sims. Hours.
#     fpga    the six bitstreams, built with Vivado. See "fpga" below.
#     all     quick, roms and long.
#   TEST is a test name from --list, or a shell pattern such as 'sim-*'.
#
#   -j N      run N tests at a time (default: the number of CPUs)
#   -l, --list
#             list the tests, their tiers, and what each needs that is
#             missing here
#   -h, --help
#             print this text
#
# Each test writes build/test/logs/<test>.log. The script prints one line per
# test, PASS, FAIL or SKIP with its time, and exits with status 1 if a test
# fails. A test is skipped when a tool, a ROM or another input it needs is
# missing; the line says which.
#
# Environment:
#   MT32_RTL, SC55_RTL
#             the rtl/ directory of another mt32-hdl or sc55-hdl checkout, to
#             test a change there. The sims use it, and the suite of that
#             checkout runs instead of the one in ext/.
#   PICO_SDK_PATH, PICO_TOOLCHAIN_PATH
#             pico-sdk 2.1.1 and the bin/ directory of the xPack
#             arm-none-eabi-gcc, for the firmware tests and the flasher
#             stubs (BUILDING.md)
#
# fpga: builds the bitstreams in build/test/fpga/run/<persona>, copies each
# .bit and .src to build/test/fpga/bits, and fails a persona whose build
# fails or misses a timing constraint: setup, hold or pulse width. `make uf2
# BITS=build/test/fpga/bits` takes the bitstreams from there.
#   VIVADO_HOST      build over ssh on this host, given as user@host or an
#                    ssh alias. The host needs Vivado 2025.2, git, tar and
#                    bash. Without VIVADO_HOST the build runs here.
#   VIVADO_DIR       the work directory on VIVADO_HOST (default:
#                    rollin-llama-test in the remote home). The script
#                    creates it, marks it, and refuses a directory it did not
#                    create.
#   VIVADO_SETTINGS  Vivado's settings64.sh, sourced before the build (on
#                    VIVADO_HOST when that is set). Not needed when vivado is
#                    on the PATH.
#   FPGA_PERSONAS    the bitstreams to build (default: mt32 cm32l sc55mk1
#                    sc55mk2 gs2k bb)
#   FPGA_JOBS        builds to run at a time (default 2). A build peaks at
#                    about 4 GB of RAM.
#   FPGA_RECORD=1    rewrite build/fpga-baseline.txt with this run's numbers
#                    when every build passes
# Each persona's slack and utilization is compared with its row in
# build/fpga-baseline.txt. A WARN line, which does not fail the run, marks a
# setup slack that fell by more than 0.2 ns, and LUTs, registers or block RAM
# that grew by more than 2%.

set -u
cd "$(dirname "$0")/.."
REPO=$(pwd)
OUT=$REPO/build/test
LOGS=$OUT/logs
VERILATOR_VERSION=5.048

usage() {
    sed -n '/^# Usage/,/^[^#]/p' "$0" | sed '$d' | cut -c3- >&2
    exit "${1:-2}"
}

# ------------------------------------------------------------------ settings
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
LIST=0
SELECT=()
while [ $# -gt 0 ]; do
    case $1 in
        -j) [ $# -ge 2 ] || usage; JOBS=$2; shift ;;
        -j*) JOBS=${1#-j} ;;
        -l|--list) LIST=1 ;;
        -h|--help) usage 0 ;;
        -*) usage ;;
        *) SELECT+=("$1") ;;
    esac
    shift
done
[ ${#SELECT[@]} -gt 0 ] || SELECT=(quick)
case $JOBS in ''|*[!0-9]*|0) usage ;; esac

# The RTL overrides: absolute paths, exported for the sim Makefiles.
for v in MT32_RTL SC55_RTL; do
    p=${!v:-}
    [ -n "$p" ] || continue
    if [ ! -d "$p" ]; then
        echo "test.sh: $v is not a directory: $p" >&2
        exit 2
    fi
    export "$v=$(cd "$p" && pwd)"
done
MT32_ROOT=$(dirname "${MT32_RTL:-$REPO/ext/mt32-hdl/rtl}")
SC55_ROOT=$(dirname "${SC55_RTL:-$REPO/ext/sc55-hdl/rtl}")

# The xPack toolchain, if given, goes first on the PATH, for the flasher
# stubs. The firmware build finds it through PICO_TOOLCHAIN_PATH.
if [ -n "${PICO_TOOLCHAIN_PATH:-}" ]; then
    PATH=$PICO_TOOLCHAIN_PATH:$PATH
fi
# The Python packages from `make venv`.
if [ -x "$REPO/.venv/bin/python3" ]; then
    PATH=$REPO/.venv/bin:$PATH
fi

# --------------------------------------------------------------------- ROMs
ROMS_mt32="roms/mt32/MT32_CONTROL.ROM roms/mt32/MT32_PCM.ROM"
ROMS_cm32l="roms/cm32l/CM32L_CONTROL.ROM roms/cm32l/CM32L_PCM.ROM"
ROMS_sc55mk1="roms/sc55-mk1/sc55mk1_rom1.bin roms/sc55-mk1/sc55mk1_rom2.bin
    roms/sc55-mk1/sc55mk1_waverom1.bin roms/sc55-mk1/sc55mk1_waverom2.bin
    roms/sc55-mk1/sc55mk1_waverom3.bin"
ROMS_sc55mk2="roms/sc55-mk2/sc55mk2_rom1.bin roms/sc55-mk2/sc55mk2_rom2.bin
    roms/sc55-mk2/sc55mk2_rom_sm.bin roms/sc55-mk2/sc55mk2_waverom1.bin
    roms/sc55-mk2/sc55mk2_waverom2.bin"
ROMS_mu2000="roms/mu2000/mu2000-v2.01-h.bin roms/mu2000/mu2000-v2.01-l.bin
    roms/mu2000/xv364a0.ic49 roms/mu2000/xv365a0.ic50
    roms/mu2000/xw848a0.ic53 roms/mu2000/xw849a0.ic54"

# -------------------------------------------------------------------- tests
# T <name> <tier> <needs> <prep> <command> <description>
#
# needs: space-separated items, all required:
#   cmd:X      the command X on the PATH
#   py:M       the Python module M
#   env:V      the environment variable V set
#   file:P     the file P, relative to the repository
#   roms:S     every ROM of set S (mt32 cm32l sc55mk1 sc55mk2 mu2000)
#   anyroms:S,S
#              every ROM of at least one of the sets
# prep: a command that runs before the parallel phase, one prep at a time,
#   for steps that write files other tests read. Empty for none.
# command: runs from the repository root under bash. It passes when it exits
#   with status 0.
NAMES=() TIERS=() NEEDS=() PREPS=() CMDS=() DESCS=() GROUPS_=()
T() {
    NAMES+=("$1") TIERS+=("$2") NEEDS+=("$3") PREPS+=("$4") CMDS+=("$5") DESCS+=("$6")
    GROUPS_+=("$1")
}

# G <group> <test> ...: the tests build in the same directory, so they run
# one after the other.
G() {
    local g=$1 i n
    shift
    for n in "$@"; do
        for i in "${!NAMES[@]}"; do
            [ "${NAMES[$i]}" = "$n" ] && GROUPS_[$i]=$g
        done
    done
}

VL="cmd:verilator cmd:make cmd:c++"
FW="cmd:cmake cmd:arm-none-eabi-gcc env:PICO_SDK_PATH"

# quick
T sim-audio_stream quick "$VL" "" "make -C sim/audio_stream run" "the audio capture stream"
T sim-bulk quick "$VL" "" "make -C sim/bulk run" "the bulk link from the RP2040"
T sim-dac_gain quick "$VL" "" "make -C sim/dac_gain run" "the DAC gain stage"
T sim-disp_stream quick "$VL" "" "make -C sim/disp_stream run" "the display stream"
T sim-mt32_outbuf quick "$VL" "" "make -C sim/mt32_outbuf run" "the buffer behind the LA32 chip: late samples"
T sim-midi_ovf quick "$VL" "" "make -C sim/midi_ovf run" "MIDI overflow in the CPU, the UART FIFO and the MIDI queue"
T sim-psram quick "$VL" "" "make -C sim/psram run" "the PSRAM controller against a PSRAM model"
T sim-sm_romfill quick "$VL" "" "make -C sim/sm_romfill run" "the sub-MCU ROM fill"
T sim-uart quick "$VL" "" "make -C sim/uart run" "the MIDI UART"
T sim-wcache quick "$VL" "" "make -C sim/wcache run" "the wave cache"
T sim-i2s quick "$VL" "" "make -C sim/wav i2s" "the I2S transmitter, looped back through the WAV recorder"
T sim-mcs96-pacer quick "$VL" "" "make -C sim/mcs96/pacer run" "the 8095 cycle pacer"
T sim-mcs96-sfr quick "$VL" "" "make -C sim/mcs96/sfr run" "the 8095 special function registers"
T sim-analog_stage quick "$VL cmd:python3 py:numpy" "" "make -C sim/analog_stage run" "the vintage output stage"
T bb-core quick "$VL cmd:python3 py:numpy py:scipy py:mido" "" "make -C sim/bb core" \
    "the BeepBlaster core in both modes against its audio model, bit for bit"
T bbtop quick "$VL" "" "make -C sim/bbtop run" "the BeepBlaster / OPL3 / FB-01 card top in all modes: boot, MIDI over the UART, OPL3 register writes, I2S, telemetry"
T fb01 quick "$VL cmd:python3" "" "make -C sim/fb01 core" "the FB-01 with a test program of our own: RAM, USART, LCD, YM2164, resampler"
T bb-datasector quick "cmd:python3 py:numpy" "" "python3 tools/rl_ds_check.py" \
    "the BeepBlaster and OPL3 entries of the data sector against rl_mkflash.py"
T bb-lockstep long "$VL cmd:python3 py:mido env:SIMAVR" "" "make -C sim/bb lockstep" \
    "the BeepBlaster MCU against simavr, one instruction at a time"
T mcs96-isa quick "cmd:python3" "" "python3 sim/mcs96/isa/check_isa.py" "the 8095 instruction table"
T fw-unit quick "cmd:make cmd:cc" "" \
    "make -C sim/rp2040 unit unitstatus unitpsel unitlink unitsettings unitresample unitvol unitfwcrc unitopl3 unitopl3set unitdisplay" \
    "the firmware modules, compiled for the host"
T fw-build quick "$FW" "" \
    "cmake -S fw/rp2040/tierb -B build/test/fw-build -DCMAKE_BUILD_TYPE=Release && cmake --build build/test/fw-build -j 8" \
    "the RP2040 firmware builds"
T fw-rp2040js quick "$FW cmd:node cmd:npm" "" \
    "cmake -S fw/rp2040/tierb -B build/test/fw-rp2040js -DCMAKE_BUILD_TYPE=Release && cmake --build build/test/fw-rp2040js -j 8 && cd sim/rp2040js && { [ -d node_modules ] || npm ci --no-audit --no-fund; } && node bulk_smoke.mjs ../../build/test/fw-rp2040js/rl_bulk_test.uf2" \
    "the bulk-link test firmware in the rp2040js emulator"
T flasher-settings quick "cmd:make cmd:cc cmd:node" "" "make -C sim/rp2040 unitsettingsjs" \
    "the web flasher's settings decoder on the firmware's settings-log sector images"
T flasher-i18n quick "cmd:node" "" "node tools/flasher_i18n_check.mjs" \
    "every text of the web flasher has its German translation"
T flasher-stubs quick "cmd:make cmd:arm-none-eabi-gcc cmd:cc cmd:xxd" "" "make -C docs/stub check" \
    "the web flasher's RP2040 stubs link, and the hash stub matches its formula"
T mt32-hdl quick "$VL cmd:python3" "" \
    "env -u ROM_DIR -u MT32_PCM -u CM32L_PCM sh '$MT32_ROOT/tools/test.sh'" \
    "the mt32-hdl suite without ROMs: the LA32 and reverb vectors"
T sc55-hdl quick "$VL" "" \
    "env -u ROM_DIR -u PCM_MK1_DIR -u PCM_MK2_DIR -u SM_ROM -u MK1_ROM1 -u MK1_ROM2 -u MK2_ROM1 -u MK2_ROM2 sh '$SC55_ROOT/tools/test.sh'" \
    "the sc55-hdl suite without ROMs: the PCM, sub-MCU and H8/532 vectors"

# roms
T mt32top roms "$VL cmd:python3 roms:mt32" "make -C sim/mt32top data" \
    "make -C sim/mt32top build gate live" "the MT-32 card top: boot, piece 4 against its hash, live MIDI"
T cm32ltop roms "$VL cmd:python3 roms:cm32l" "make -C sim/cm32ltop data" \
    "make -C sim/cm32ltop build gate live" "the CM-32L card top: boot, piece 4 against its hash, live MIDI"
T sc55mk1 roms "$VL roms:sc55mk1" "" "make -C sim/sc55mk1 -j5 run" \
    "the SC-55 mk1 core, the five short pieces against their hashes"
T sc55mk1top roms "$VL cmd:python3 roms:sc55mk1" "make -C sim/sc55mk1top data" \
    "make -C sim/sc55mk1top run" "the SC-55 mk1 card top"
T sc55mk2 roms "$VL cmd:python3 roms:sc55mk2" "make -C sim/sc55mk2 data" \
    "make -C sim/sc55mk2 run run_card" "the SC-55 mk2 core with the multi piece, then the mk2 card top"
T fw-sim roms "$VL cmd:cc cmd:python3 roms:sc55mk1" "make -C sim/sc55mk1top data && make -C sim/rp2040 data" \
    "make -C sim/rp2040 -j4 run" "the firmware against the Verilated SC-55 mk1 card top"
T gs2ktop roms "$VL cmd:python3 cmd:node cmd:cc roms:mu2000" "make gs2k-pack && make -C sim/gs2ktop data" \
    "make -C sim/gs2ktop run run-base" "the GS2K card top playing song.sched at both pack bases, and the retrigger check"
T mt32-hdl-roms roms "$VL cmd:python3 roms:mt32 roms:cm32l" "" \
    "MT32_PCM='$REPO/roms/mt32/MT32_PCM.ROM' CM32L_PCM='$REPO/roms/cm32l/CM32L_PCM.ROM' sh '$MT32_ROOT/tools/test.sh' la32" \
    "the LA32 vectors with the PCM ROMs, the 26 session cases included"
T sc55-hdl-roms roms "$VL anyroms:sc55mk1,sc55mk2" "" \
    "env -u PCM_MK1_DIR -u PCM_MK2_DIR -u SM_ROM -u MK1_ROM1 -u MK1_ROM2 -u MK2_ROM1 -u MK2_ROM2 ROM_DIR='$REPO/roms' sh '$SC55_ROOT/tools/test.sh'" \
    "the sc55-hdl suite with the ROMs in roms/"

# long
T mt32top-sweep long "$VL cmd:python3 roms:mt32" "make -C sim/mt32top data" \
    "make -C sim/mt32top build sweep twice" "MT-32: five boot phases give one hash, two runs give the same hash"
T cm32ltop-sweep long "$VL cmd:python3 roms:cm32l" "make -C sim/cm32ltop data" \
    "make -C sim/cm32ltop build sweep twice" "CM-32L: five boot phases give one hash, two runs give the same hash"
T sc55mk1-suite long "$VL roms:sc55mk1" "" "make -C sim/sc55mk1 run-suite" \
    "the SC-55 mk1 core with the suite piece, about 8 min"
T sc55mk1-live long "$VL cmd:python3 roms:sc55mk1" "make -C sim/live data" "make -C sim/live run" \
    "the SC-55 mk1 card top in live mode, 10 s of WAV off the I2S pins, about 35 min"
T sc55mk1-wav long "$VL cmd:python3 roms:sc55mk1" "make -C sim/wav data" "make -C sim/wav run" \
    "the SC-55 mk1 card top in demo mode, 10 s of the suite piece, about 90 min"
T funcsim-mt32 long "$VL cmd:python3 roms:mt32 file:sim/funcsim/mt32_card_funcsim.v file:sim/funcsim/RAMB36E1.v" \
    "make -C sim/mt32top data && make -C sim/funcsim ctl_mt32.mem ctl_mt32_bytes.txt ctl_mt32_src.txt sdram_mt32_init.mem" \
    "make -C sim/funcsim mt32" "the MT-32 netlist plays piece 4 to the RTL hash, about 35 min"
T funcsim-cm32l long "$VL cmd:python3 roms:cm32l file:sim/funcsim/cm32l_card_funcsim.v file:sim/funcsim/RAMB36E1.v" \
    "make -C sim/cm32ltop data && make -C sim/funcsim ctl_cm32l.mem ctl_cm32l_bytes.txt ctl_cm32l_src.txt sdram_cm32l_init.mem" \
    "make -C sim/funcsim cm32l" "the CM-32L netlist plays piece 4 to the RTL hash, about 45 min"
T funcsim-sc55mk1 long "$VL cmd:python3 roms:sc55mk1 file:sim/funcsim/sc55mk1_card_funcsim.v file:sim/funcsim/RAMB36E1.v" \
    "make -C sim/sc55mk1top data && make -C sim/funcsim rom1.hex sdram_init.mem midi_chord.mem midi_bytes.txt" \
    "make -C sim/funcsim boot-sc55mk1" "the SC-55 mk1 netlist boots and streams audio, about 2 min"

G mt32top mt32top mt32top-sweep
G cm32ltop cm32ltop cm32ltop-sweep
G sc55mk1 sc55mk1 sc55mk1-suite
G rp2040 fw-unit fw-sim
G mt32-hdl mt32-hdl mt32-hdl-roms
G sc55-hdl sc55-hdl sc55-hdl-roms

# ------------------------------------------------------------- the checks
# Prints the first missing item of a needs list, or nothing.
missing() {
    local item set f v l s ok
    for item in $1; do
        case $item in
            cmd:*) command -v "${item#cmd:}" >/dev/null 2>&1 || { echo "${item#cmd:} not found"; return; } ;;
            py:*) python3 -c "import ${item#py:}" >/dev/null 2>&1 || { echo "Python module ${item#py:} not found: run make venv"; return; } ;;
            env:*)
                v=${item#env:}
                [ -n "${!v:-}" ] || { echo "$v not set"; return; } ;;
            file:*) [ -e "${item#file:}" ] || { echo "no ${item#file:}"; return; } ;;
            roms:*)
                set=ROMS_${item#roms:}
                for f in ${!set}; do
                    [ -f "$f" ] || { echo "no $f"; return; }
                done ;;
            anyroms:*)
                ok=0 l=${item#anyroms:}
                for s in ${l//,/ }; do
                    [ -n "$(missing "roms:$s")" ] || ok=1
                done
                [ $ok = 1 ] || { echo "no complete ROM set of ${item#anyroms:}"; return; } ;;
        esac
    done
}

# Is test i selected? Tiers select their tests, `all` the three sim tiers.
selected() {
    local s name=${NAMES[$1]} tier=${TIERS[$1]}
    for s in "${SELECT[@]}"; do
        case $s in
            all) [ "$tier" != fpga ] && return 0 ;;
            "$tier") return 0 ;;
        esac
        # shellcheck disable=SC2254
        case $name in $s) return 0 ;; esac
    done
    return 1
}

# ------------------------------------------------------------------- --list
if [ $LIST = 1 ]; then
    printf '%-17s %-6s %s\n' TEST TIER DESCRIPTION
    for i in "${!NAMES[@]}"; do
        printf '%-17s %-6s %s\n' "${NAMES[$i]}" "${TIERS[$i]}" "${DESCS[$i]}"
        m=$(missing "${NEEDS[$i]}")
        [ -z "$m" ] || printf '%-24s skipped here: %s\n' "" "$m"
    done
    printf '%-17s %-6s %s\n' "(fpga)" fpga "the six bitstreams with Vivado; see tools/test.sh --help"
    exit 0
fi

# Every argument must name a tier or match a test.
for s in "${SELECT[@]}"; do
    case $s in quick|roms|long|fpga|all) continue ;; esac
    hit=0
    for n in "${NAMES[@]}"; do
        # shellcheck disable=SC2254
        case $n in $s) hit=1 ;; esac
    done
    [ $hit = 1 ] || { echo "test.sh: no tier or test named '$s' (see --list)" >&2; exit 2; }
done
RUN_FPGA=0
for s in "${SELECT[@]}"; do [ "$s" = fpga ] && RUN_FPGA=1; done

# ------------------------------------------------------------ preflight
preflight() {
    if command -v verilator >/dev/null 2>&1; then
        local v
        v=$(verilator --version | awk '{print $2}')
        [ "$v" = "$VERILATOR_VERSION" ] ||
            echo "note: Verilator $v; the recorded results are from $VERILATOR_VERSION"
    fi
    local flag path
    while read -r flag path; do
        case $flag in
            -) echo "test.sh: $path is not checked out: run git submodule update --init" >&2
               exit 2 ;;
            +) echo "note: $path is not at the commit HEAD records for it" ;;
        esac
    done < <(git submodule status 2>/dev/null | awk '{print substr($0, 1, 1), $2}')
    [ -n "${MT32_RTL:-}" ] && echo "note: mt32-hdl from $MT32_ROOT"
    [ -n "${SC55_RTL:-}" ] && echo "note: sc55-hdl from $SC55_ROOT"
    check_roms
}

# Checks every ROM the selected tests read against its SHA-1 in BUILDING.md.
# The recorded hashes hold only for those dumps, so another file would fail
# them for a reason unrelated to the change under test.
check_roms() {
    local i item l s sets="" set f want got bad=0
    for i in "${!NAMES[@]}"; do
        selected "$i" || continue
        for item in ${NEEDS[$i]}; do
            case $item in
                roms:*) sets="$sets ${item#roms:}" ;;
                anyroms:*) l=${item#anyroms:}; sets="$sets ${l//,/ }" ;;
            esac
        done
    done
    for s in $(printf '%s\n' $sets | sort -u); do
        set=ROMS_$s
        for f in ${!set}; do
            [ -f "$f" ] || continue
            want=$(awk -F'`' -v f="$f" '$2 == f {print $4}' BUILDING.md)
            if command -v sha1sum >/dev/null 2>&1; then
                got=$(sha1sum "$f" | awk '{print $1}')
            else
                got=$(shasum -a 1 "$f" | awk '{print $1}')
            fi
            if [ "$got" != "$want" ]; then
                echo "test.sh: $f is not the dump in BUILDING.md: its SHA-1 should be $want" >&2
                bad=1
            fi
        done
    done
    [ $bad = 0 ] || exit 2
}

# --------------------------------------------------------- the sim tiers
RESULTS=$OUT/results
FAILS=0 PASSES=0 SKIPS=0

# Runs the prep and the command of test i, writes its log, and writes
# "<PASS|FAIL> <seconds>" to $RESULTS/<name>.
run_test() {
    local i=$1 name=${NAMES[$1]} t0 rc
    local log=$LOGS/$name.log
    t0=$(date +%s)
    (cd "$REPO" && bash -c "${CMDS[$i]}") >>"$log" 2>&1
    rc=$?
    local secs=$(($(date +%s) - t0))
    if [ $rc = 0 ]; then
        printf 'PASS %-17s %6ss\n' "$name" "$secs"
        echo "PASS $secs" >"$RESULTS/$name"
    else
        printf 'FAIL %-17s %6ss  build/test/logs/%s.log\n' "$name" "$secs" "$name"
        echo "FAIL $secs" >"$RESULTS/$name"
    fi
}

run_sims() {
    local i m todo=()
    mkdir -p "$LOGS"
    rm -rf "$RESULTS"
    mkdir -p "$RESULTS"
    for i in "${!NAMES[@]}"; do
        selected "$i" || continue
        [ "${TIERS[$i]}" = fpga ] && continue
        rm -f "$LOGS/${NAMES[$i]}.log"
        m=$(missing "${NEEDS[$i]}")
        if [ -n "$m" ]; then
            printf 'SKIP %-17s          %s\n' "${NAMES[$i]}" "$m"
            echo "SKIP 0 $m" >"$RESULTS/${NAMES[$i]}"
            continue
        fi
        todo+=("$i")
    done
    [ ${#todo[@]} -gt 0 ] || return 0

    # The preps, one at a time.
    local run=() started=() j k busy n
    for i in "${todo[@]}"; do
        if [ -n "${PREPS[$i]}" ]; then
            if ! (cd "$REPO" && bash -c "${PREPS[$i]}") >>"$LOGS/${NAMES[$i]}.log" 2>&1; then
                printf 'FAIL %-17s          the data step failed: build/test/logs/%s.log\n' "${NAMES[$i]}" "${NAMES[$i]}"
                echo "FAIL 0" >"$RESULTS/${NAMES[$i]}"
                continue
            fi
        fi
        run+=("$i")
    done

    # The tests, JOBS at a time. A test waits while another test of its
    # group runs, that is, has started and has no result yet.
    while [ ${#run[@]} -gt 0 ]; do
        n=0
        for j in "${!run[@]}"; do
            [ "$(jobs -rp | wc -l)" -lt "$JOBS" ] || break
            i=${run[$j]}
            busy=0
            for k in ${started[@]+"${started[@]}"}; do
                if [ "${GROUPS_[$k]}" = "${GROUPS_[$i]}" ] && [ ! -f "$RESULTS/${NAMES[$k]}" ]; then
                    busy=1
                fi
            done
            [ $busy = 0 ] || continue
            run_test "$i" &
            started+=("$i")
            unset "run[$j]"
            n=1
        done
        [ ${#run[@]} -gt 0 ] || break
        run=(${run[@]+"${run[@]}"})
        [ $n = 1 ] || sleep 1
    done
    wait
}

# ------------------------------------------------------------------- fpga
FPGA_DIR=$OUT/fpga
FPGA_PERSONAS=${FPGA_PERSONAS:-mt32 cm32l sc55mk1 sc55mk2 gs2k bb}
FPGA_JOBS=${FPGA_JOBS:-2}
FPGA_BASELINE=$REPO/build/fpga-baseline.txt
MARKER=.rollin-llama-test

# The build script, run with bash on the build machine from the work
# directory that holds src/. Arguments: settings file or "", jobs, personas.
# It calls itself with "one" to build one persona.
FPGA_JOB='
if [ "$1" = one ]; then
    top=$2 p=$3
    mkdir -p "$top/run/$p" && cd "$top/run/$p" &&
        vivado -mode batch -nojournal -source "$top/src/build/$p/build_$p.tcl" >build.log 2>&1
    echo "$p exit $?" >>"$top/run/status.txt"
    exit 0
fi
settings=$1 jobs=$2
shift 2
if [ -n "$settings" ]; then source "$settings" || exit 1; fi
command -v vivado >/dev/null 2>&1 || { echo "vivado not found"; exit 1; }
rm -rf run
mkdir run
printf "%s\n" "$@" | xargs -n 1 -P "$jobs" bash "$0" one "$(pwd)"
echo ALLDONE >>run/status.txt
'

# Lists the files to send to the build host: the tracked and untracked files
# of the repository and its submodules (git's ignore rules apply), and .git.
fpga_files() {
    local subs s
    subs=$(git config --file .gitmodules --get-regexp '\.path$' | awk '{print $2}')
    {
        git ls-files -co --exclude-standard | grep -vxF -f <(echo "$subs")
        for s in $subs; do
            echo "$s/.git"
            git -C "$s" ls-files -co --exclude-standard | sed "s|^|$s/|"
        done
        echo .git
    } | while read -r f; do [ -e "$f" ] && echo "$f"; done
}

# Checks one persona's results in $FPGA_DIR/run/<persona>. The design timing
# summary in <persona>_timing.rpt gives the worst setup, hold and pulse width
# slack, and Vivado's own verdict on all the constraints. Writes the numbers
# the baseline holds to numbers.txt in the run directory.
fpga_check() {
    local p=$1 dir=$FPGA_DIR/run/$1 rc rpt slack util
    rpt=$dir/${p}_timing.rpt
    rc=$(awk -v p="$p" '$1 == p && $2 == "exit" {print $3}' "$FPGA_DIR/run/status.txt" 2>/dev/null)
    if [ "$rc" != 0 ] || [ ! -f "$dir/${p}_card.bit" ] || [ ! -f "$rpt" ]; then
        printf 'FAIL %-17s          Vivado failed: build/test/fpga/run/%s/build.log\n' "fpga-$p" "$p"
        return 1
    fi
    cp "$dir/${p}_card.bit" "$dir/${p}_card.src" "$FPGA_DIR/bits/"
    # The row under the "WNS(ns) ... WHS(ns) ... WPWS(ns)" header and its
    # dashes: fields 1, 5 and 9.
    slack=$(awk '/^ *WNS\(ns\) +TNS\(ns\)/ {getline; getline; print $1, $5, $9; exit}' "$rpt")
    # The first "Slice LUTs", "Slice Registers" and "Block RAM Tile" rows of
    # the utilization report are the totals.
    util=$(awk -F'|' '
        function cell(name) { gsub(/^ +| +$/, "", $2); return $2 == name }
        cell("Slice LUTs") && !l { l = $3 + 0 }
        cell("Slice Registers") && !f { f = $3 + 0 }
        cell("Block RAM Tile") && !b { b = $3 + 0 }
        END { if (l && f) print l, f, b }' "$dir/${p}_util.rpt" 2>/dev/null)
    set -- $slack
    if [ $# != 3 ]; then
        printf 'FAIL %-17s          no timing summary in build/test/fpga/run/%s/%s_timing.rpt\n' "fpga-$p" "$p" "$p"
        return 1
    fi
    if ! grep -q 'All user specified timing constraints are met' "$rpt"; then
        printf 'FAIL %-17s          timing not met: setup %s, hold %s, pulse width %s ns\n' "fpga-$p" "$1" "$2" "$3"
        return 1
    fi
    printf 'PASS %-17s          slack: setup %s, hold %s, pulse width %s ns\n' "fpga-$p" "$1" "$2" "$3"
    [ -n "$util" ] && echo "$p $slack $util" >"$dir/numbers.txt"
    return 0
}

# Compares one persona's numbers with its row in the baseline. Prints the
# changes, and a WARN line when the setup slack fell by more than 0.2 ns or
# the LUTs, registers or block RAM grew by more than 2%. A warning does not
# fail the run.
fpga_compare() {
    local p=$1 cur base
    cur=$FPGA_DIR/run/$p/numbers.txt
    [ -f "$cur" ] || return 0
    base=$(awk -v p="$p" '$1 == p' "$FPGA_BASELINE" 2>/dev/null)
    if [ -z "$base" ]; then
        printf '%32sno baseline for %s in %s\n' "" "$p" "${FPGA_BASELINE#$REPO/}"
        return 0
    fi
    echo "$base" | awk -v pad="$(printf '%32s' '')" '
        NR == FNR { for (i = 2; i <= 7; i++) b[i] = $i; next }
        {
            same = 1
            for (i = 2; i <= 7; i++) if ($i != b[i]) same = 0
            if (same)
                printf "%sno change from the baseline\n", pad
            else
                printf "%schange: setup %+.3f, hold %+.3f, pulse width %+.3f ns; LUT %+d, FF %+d, BRAM %+g\n",
                    pad, $2 - b[2], $3 - b[3], $4 - b[4], $5 - b[5], $6 - b[6], $7 - b[7]
            if (b[2] - $2 > 0.2)
                printf "WARN %-17s          setup slack fell from %s to %s ns\n", "fpga-" $1, b[2], $2
            split("LUT FF BRAM", n, " ")
            for (i = 5; i <= 7; i++)
                if (b[i] > 0 && ($i - b[i]) / b[i] > 0.02)
                    printf "WARN %-17s          %s grew from %s to %s\n", "fpga-" $1, n[i - 4], b[i], $i
        }' - "$cur"
}

# Rewrites the baseline with this run's numbers. Keeps the rows of the
# personas this run did not build.
fpga_record() {
    local p tmp=$FPGA_BASELINE.tmp stamp vivado
    stamp=$(git rev-parse --short HEAD)
    [ -n "$(git status --porcelain --untracked-files=no)" ] && stamp="$stamp with uncommitted changes"
    vivado=$(grep -h -m1 -o 'Vivado v[0-9.]*' "$FPGA_DIR"/run/*/build.log 2>/dev/null | head -1)
    {
        echo "# The fpga tier of tools/test.sh compares each build with these numbers."
        echo "# FPGA_RECORD=1 tools/test.sh fpga rewrites this file."
        echo "# Recorded $(date +%Y-%m-%d) from $stamp, ${vivado:-Vivado}."
        echo "# Slack in ns; LUT, FF and BRAM are the totals of <persona>_util.rpt."
        printf '%-9s %7s %7s %7s %6s %6s %5s\n' "# persona" setup hold pulse LUT FF BRAM
        for p in mt32 cm32l sc55mk1 sc55mk2 gs2k bb; do
            if [ -f "$FPGA_DIR/run/$p/numbers.txt" ]; then
                cat "$FPGA_DIR/run/$p/numbers.txt"
            else
                awk -v p="$p" '$1 == p' "$FPGA_BASELINE" 2>/dev/null
            fi
        done | awk '{printf "%-9s %7s %7s %7s %6s %6s %5s\n", $1, $2, $3, $4, $5, $6, $7}'
    } >"$tmp" && mv "$tmp" "$FPGA_BASELINE"
    echo "fpga: recorded the baseline in ${FPGA_BASELINE#$REPO/}"
}

run_fpga() {
    local p t0 settings=${VIVADO_SETTINGS:-} ok=1
    for p in $FPGA_PERSONAS; do
        [ -f "build/$p/build_$p.tcl" ] || { echo "test.sh: no persona $p" >&2; return 1; }
    done
    rm -rf "$FPGA_DIR"
    mkdir -p "$FPGA_DIR/bits"
    t0=$(date +%s)
    if [ -z "${VIVADO_HOST:-}" ]; then
        if [ -z "$settings" ] && ! command -v vivado >/dev/null 2>&1; then
            printf 'SKIP %-17s          vivado not found; set VIVADO_SETTINGS or VIVADO_HOST\n' fpga
            SKIPS=$((SKIPS + 1))
            return 0
        fi
        echo "fpga: building $FPGA_PERSONAS here, $FPGA_JOBS at a time"
        [ -n "${MT32_RTL:-}" ] && export RL_MT32_RTL=$MT32_ROOT
        [ -n "${SC55_RTL:-}" ] && export RL_SC55_RTL=$SC55_ROOT
        mkdir -p "$FPGA_DIR/work"
        ln -s "$REPO" "$FPGA_DIR/work/src"
        printf '%s' "$FPGA_JOB" >"$FPGA_DIR/work/job.sh"
        (cd "$FPGA_DIR/work" && bash job.sh "$settings" "$FPGA_JOBS" $FPGA_PERSONAS) \
            >"$FPGA_DIR/fpga.log" 2>&1
        mv "$FPGA_DIR/work/run" "$FPGA_DIR/run"
        rm -rf "$FPGA_DIR/work"
    else
        if [ -n "${MT32_RTL:-}${SC55_RTL:-}" ]; then
            echo "test.sh: fpga on VIVADO_HOST builds from ext/; unset MT32_RTL and SC55_RTL" >&2
            return 1
        fi
        local host=$VIVADO_HOST dir=${VIVADO_DIR:-rollin-llama-test}
        echo "fpga: building $FPGA_PERSONAS on $host:$dir, $FPGA_JOBS at a time"
        # Refuse a work directory this script did not create: it deletes
        # src/ and run/ in it.
        if ! ssh "$host" "if [ -e '$dir' ] && [ ! -e '$dir/$MARKER' ]; then exit 3; fi;
                          mkdir -p '$dir' && touch '$dir/$MARKER'"; then
            echo "test.sh: $host:$dir exists and was not made by this script; set VIVADO_DIR" >&2
            return 1
        fi
        fpga_files | COPYFILE_DISABLE=1 tar -c --no-xattrs -T - -f - 2>/dev/null |
            ssh "$host" "cd '$dir' && rm -rf src && mkdir src && tar -x -f - -C src 2>/dev/null" || {
            echo "test.sh: could not copy the source to $host:$dir" >&2
            return 1
        }
        printf '%s' "$FPGA_JOB" | ssh "$host" "cat >'$dir/job.sh'"
        ssh "$host" "cd '$dir' && rm -rf run && mkdir run &&
            { nohup bash job.sh '$settings' '$FPGA_JOBS' $FPGA_PERSONAS >fpga.log 2>&1 </dev/null & echo \$! >job.pid; }" ||
            return 1
        echo "fpga: the build runs under nohup; a dropped connection does not stop it"
        local seen="" st
        while :; do
            sleep 30
            st=$(ssh "$host" "cat '$dir/run/status.txt' 2>/dev/null") || continue
            for p in $FPGA_PERSONAS; do
                case " $seen " in *" $p "*) continue ;; esac
                if echo "$st" | grep -q "^$p exit"; then
                    echo "fpga: $p done after $(( ($(date +%s) - t0) / 60 )) min"
                    seen="$seen $p"
                fi
            done
            echo "$st" | grep -q ALLDONE && break
            if ! ssh "$host" "kill -0 \$(cat '$dir/job.pid') 2>/dev/null"; then
                echo "fpga: the build on $host stopped without finishing; see $dir/fpga.log there" >&2
                break
            fi
        done
        mkdir -p "$FPGA_DIR/run"
        ssh "$host" "cd '$dir/run' && tar -c -f - --exclude='*.dcp' --exclude='.Xil' ." |
            tar -x -f - -C "$FPGA_DIR/run"
        ssh "$host" "cat '$dir/fpga.log'" >"$FPGA_DIR/fpga.log" 2>/dev/null
    fi
    echo "fpga: $(( ($(date +%s) - t0) / 60 )) min"
    for p in $FPGA_PERSONAS; do
        if fpga_check "$p"; then
            PASSES=$((PASSES + 1))
            fpga_compare "$p"
        else
            FAILS=$((FAILS + 1)) ok=0
        fi
    done
    [ $ok = 1 ] && echo "fpga: bitstreams in build/test/fpga/bits"
    if [ "${FPGA_RECORD:-}" = 1 ]; then
        if [ $ok = 1 ]; then fpga_record; else echo "fpga: a build failed; the baseline is unchanged"; fi
    fi
    return 0
}

# -------------------------------------------------------------------- main
trap 'echo; echo "interrupted"; kill $(jobs -p) 2>/dev/null; exit 130' INT TERM
preflight
T0=$(date +%s)
run_sims
if [ $RUN_FPGA = 1 ]; then
    run_fpga || FAILS=$((FAILS + 1))
fi
for f in "$RESULTS"/*; do
    [ -f "$f" ] || continue
    case $(cut -d' ' -f1 "$f") in
        PASS) PASSES=$((PASSES + 1)) ;;
        FAIL) FAILS=$((FAILS + 1)) ;;
        SKIP) SKIPS=$((SKIPS + 1)) ;;
    esac
done
echo "$PASSES passed, $FAILS failed, $SKIPS skipped in $(( $(date +%s) - T0 ))s"
[ $FAILS = 0 ]
