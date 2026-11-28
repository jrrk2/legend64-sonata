#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build and run the unit test of legend_ksz8851 under legend_eth against the KSZ8851 model with queues
# (fpga/tb/tb_ksz.sv): build_ksz_tb.sh [+frames=<n>] [+div=<n>] [+verilator+seed+<n>]; run from anywhere.
set -e
cd "$(dirname "$0")/.."
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
m=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd) && [ "$V" = verilator ] && [ -x "$m/tools/verilator/bin/verilator" ] && V=$m/tools/verilator/bin/verilator
[ -n "$VERILATOR" ] && V=$VERILATOR
W="-Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-PINMISSING -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-INITIALDLY -Wno-MULTIDRIVEN -Wno-BLKANDNBLK -Wno-STMTDLY"
mkdir -p build/sim
$V --binary --timing -O2 --x-assign 0 --x-initial 0 -j 4 $W --top-module tb -Mdir build/sim/tb_ksz_obj -o ../tb_ksz \
  fpga/tb/tb_ksz.sv fpga/tb/ksz8851_qmodel.sv fpga/rtl/legend_ksz8851.sv fpga/rtl/legend_eth.sv > build/sim/tb_ksz.log 2>&1 \
  || { grep -B2 -A6 "%Error" build/sim/tb_ksz.log | head -60; exit 1; }
build/sim/tb_ksz "$@" | grep -v "^- "
