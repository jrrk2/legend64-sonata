#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the simulator of the Sonata system (fpga/tb/tb_sonata.sv): build_sonata_sim.sh <output name> [-G... verilator args]
# The monitor image it runs is build/fpga/boot_sonata_sim.hex (make -C fpga/sw sonata); run it from the repository root.
set -e
cd "$(dirname "$0")/.."
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
# (in a git worktree, which has no tools/: the main checkout's)
m=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd) && [ "$V" = verilator ] && [ -x "$m/tools/verilator/bin/verilator" ] && V=$m/tools/verilator/bin/verilator
[ -n "$VERILATOR" ] && V=$VERILATOR
name=$1; shift
mkdir -p build/sim
W="-Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-PINMISSING -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-GENUNNAMED -Wno-INITIALDLY -Wno-VARHIDDEN -Wno-IMPORTSTAR -Wno-UNSIGNED -Wno-CMPCONST -Wno-MULTIDRIVEN -Wno-BLKANDNBLK -Wno-STMTDLY -Wno-INFINITELOOP -Wno-SELRANGE"
$V --binary --timing -O3 --x-assign 0 --x-initial 0 -j 4 $W --top-module tb -Mdir build/sim/${name}_obj -o ../$name "$@" fpga/tb/tb_sonata.sv \
  fpga/tb/hyperram/w956_model.v fpga/tb/spiflash_model.sv fpga/tb/ksz8851_model.sv fpga/tb/st7735_model.sv fpga/tb/hyperram/sim_prims.v fpga/rtl/hyperram/hr_ddr.v fpga/rtl/hyperram/hr_line_adapter.v \
  fpga/rtl/legend64_sonata.sv fpga/rtl/legend_freq.sv fpga/rtl/legend_spi.sv fpga/rtl/legend_spirom.sv fpga/rtl/sonata_spi/spi_core.sv fpga/rtl/sonata_spi/spi_buf_ram.sv fpga/rtl/sonata_spi/spi_wb.sv fpga/rtl/legend_lcdfb.sv fpga/rtl/sonata_lcd/lcd_init_rom.v fpga/rtl/legend_sd.sv fpga/litesdcard/litesdcard_core.v fpga/tb/sd_model.sv \
  fpga/rtl/legend64_soc.sv fpga/rtl/legend_cache.sv fpga/rtl/legend_ram.sv fpga/rtl/legend_uart16550.sv fpga/rtl/legend_plic.sv \
  fpga/rtl/legend_eth.sv fpga/rtl/legend_ksz8851.sv fpga/rtl/legend_flash.sv rtl/legend64.sv rtl/legend64_rvc.sv rtl/legend64_fpu.sv > build/sim/$name.log 2>&1 || { grep -A6 "%Error" build/sim/$name.log | head -40; exit 1; }
