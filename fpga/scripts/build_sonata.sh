#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# One Vivado build of legend64 for the Sonata board, in build/sonata/<name>/:
#   build_sonata.sh <name> <MHz> <mult> <div> <rd_phase> <latency> <cr0> <build_id_hex> [cache_lines_log2] [threads]
#   build_sonata.sh s50 50 32 16 98.4375 3 8FE7 50a70050
# Then checks the synthesis log for the warnings that have meant broken hardware here before:
# an identifier used before its declaration (Synth 8-6901: Vivado makes a new undriven wire of it
# and only warns) and undriven or multiply driven nets.
root=$(cd "$(dirname "$0")/../.." && pwd)
name=$1; shift
out=$root/build/sonata/$name
mkdir -p $out && cd $out || exit 1
nice ${VIVADO:-/opt/Xilinx/Vivado/2020.2/bin/vivado} -mode batch -nojournal -log vivado.log -source $root/fpga/scripts/build_sonata.tcl \
    -tclargs $root $out "$@" > stdout.txt 2>&1
grep -E "^ERROR|INPUT TIMING|^STAGE" vivado.log | head -20
echo "Synth 8-6901 (used before declaration): $(grep -c 'Synth 8-6901' vivado.log)"
echo "undriven / multi-driven warnings:       $(grep -cE 'Synth 8-3848|Synth 8-6859|Synth 8-3352|multi-driven|Synth 8-3295|Synth 8-3936.*undriven' vivado.log)"
grep -E 'Synth 8-6901|Synth 8-3848|Synth 8-6859|Synth 8-3352|multi-driven|Synth 8-3295' vivado.log | head -20
cat summary.txt 2>/dev/null
