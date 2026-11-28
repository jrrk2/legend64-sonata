# SPDX-License-Identifier: Apache-2.0
# legend64 on the lowRISC Sonata (fpga/rtl/legend64_sonata.sv), Vivado 2020.2, project-less.
# usage: vivado -mode batch -source build_sonata.tcl -tclargs <riscv_root> <out_dir> <MHz> <mult> <div> <rd_phase> <latency> <cr0>
#        <build_id_hex> [cache_lines_log2 (10)] [threads (4)] [boot_hex (<root>/build/fpga/boot_sonata.hex)]
# The core clock is 25 MHz x mult / div; rd_phase, latency and cr0 are the HyperRAM controller's
# settings for that clock (see fpga/rtl/hyperram/hr_ddr.v):  50 32 16 98.4375 3 8FE7
lassign $argv root out mhz mult div phase lat cr0 build_id cache_log2 threads boot_hex
if {$cache_log2 eq ""} {set cache_log2 10}
if {$threads eq ""} {set threads 4}
if {$boot_hex eq ""} {set boot_hex $root/build/fpga/boot_sonata.hex}
set_param general.maxThreads $threads
file mkdir $out
set T [expr {40.0 * $div / $mult}]
set clk_hz [expr {int(round(25000000.0 * $mult / $div))}]

# ---- HyperRAM I/O timing (sonata_hyperram_ddr/vivado/build_ad.tcl): data sheet W956D8MBYA, 1.8 V
if {$mhz <= 100} { set tIS 1.0 } elseif {$mhz <= 133} { set tIS 0.8 } elseif {$mhz <= 166} { set tIS 0.6 } else { set tIS 0.5 }
set tIH $tIS
set tCSS [expr {$mhz > 166 ? 4.0 : 3.0}]
set SKEW 0.1
# read side: tCKD max 5.5 ns, tCKDI min 0; the board's round trip (CK out, DQ back) is assumed 0.3 ns, +- SKEW
set IN_MAX [expr {5.5 + 0.3 + $SKEW}]
set IN_MIN [expr {0.0 + 0.3 - $SKEW}]
# Which clk_rd edge takes the byte launched at a CK edge?  Ideal edges: CK rises at T/4, clk_rd at
# p = phase/360 T (rising) and p + T/2 (falling).  The data is valid, at worst, from XLO to XHI
# after the CK edge (FPGA out and in about 3.4 ns, assumed here only to choose the edge; the
# check itself uses Vivado's own delays): take the edge nearest the middle.
proc fmodp {a b} { set r [expr {fmod($a, $b)}]; if {$r <= 1e-6} { set r [expr {$r + $b}] }; return $r }
set p [expr {$phase / 360.0 * $T}]
set Ds [fmodp [expr {$p - 0.25 * $T}] $T]
set Dc [fmodp [expr {$p + 0.5 * $T - 0.25 * $T}] $T]
set X [expr {3.4 + ($IN_MAX + $IN_MIN + 0.5 * $T) / 2.0}]
set best 1e9
foreach {kind D0} [list same $Ds cross $Dc] {
    for {set m 0} {$m < 4} {incr m} {
        set d [expr {$D0 + $m * $T}]
        if {abs($d - $X) < $best} { set best [expr {abs($d - $X)}]; set DSTAR $d; set KIND $kind }
    }
}
if {$KIND eq "same"} {
    set N_SAME [expr {round(($DSTAR - $Ds) / $T) + 1}]
    set N_CROSS [expr {round(($DSTAR + 0.5 * $T - $Dc) / $T) + 1}]
} else {
    set N_CROSS [expr {round(($DSTAR - $Dc) / $T) + 1}]
    set N_SAME [expr {round(($DSTAR + 0.5 * $T - $Ds) / $T) + 1}]
}
puts "INPUT TIMING: phase $phase p $p ns, capture $DSTAR ns after the CK edge ($KIND polarity), wanted middle $X; multicycle same $N_SAME cross $N_CROSS"

read_verilog -sv [list \
    $root/rtl/legend64.sv $root/rtl/legend64_rvc.sv $root/rtl/legend64_fpu.sv \
    $root/fpga/rtl/legend_uart16550.sv $root/fpga/rtl/legend_plic.sv $root/fpga/rtl/legend_eth.sv \
    $root/fpga/rtl/legend_ram.sv $root/fpga/rtl/legend_cache.sv $root/fpga/rtl/legend_flash.sv \
    $root/fpga/rtl/legend_freq.sv $root/fpga/rtl/legend_spi.sv $root/fpga/rtl/legend_spirom.sv \
    $root/fpga/rtl/sonata_spi/spi_core.sv $root/fpga/rtl/sonata_spi/spi_buf_ram.sv $root/fpga/rtl/sonata_spi/spi_wb.sv \
    $root/fpga/rtl/legend_lcdfb.sv $root/fpga/rtl/legend_sd.sv $root/fpga/rtl/legend_ksz8851.sv \
    $root/fpga/rtl/legend64_soc.sv $root/fpga/rtl/legend64_sonata.sv]
read_verilog [list $root/fpga/litesdcard/litesdcard_core.v $root/fpga/rtl/sonata_lcd/lcd_init_rom.v $root/fpga/rtl/hyperram/hr_ddr.v $root/fpga/rtl/hyperram/hr_line_adapter.v]
read_xdc $root/fpga/legend64_sonata.xdc
read_xdc -unmanaged $root/fpga/legend64_sonata_timing.xdc

# -max_bram (counted in RAMB18s: the device has 150): synthesis shares out the device's block RAMs BEFORE it
# removes what nothing uses, and the SoC's Ethernet MAC for the VC707 (its FIFOs: 73 of the 150; the Sonata does
# not connect it and it is removed afterwards) is counted. With the device's own limit the memories that come last
# -- four tenths of the LCD's frame buffer and the cache's tags here; with a 128 KiB cache its tags and the
# buffers of the Ethernet's SPI host -- are built of LUTs (256 RAM128X1D for 4 KiB), with no warning. What is
# really used must fit the device, or placement stops.
synth_design -top legend64_sonata -part xc7a50tcsg324-1 -verilog_define SYNTHESIS -max_bram 300 \
    -generic MMCM_MULT=$mult -generic MMCM_DIV=$div -generic RD_PHASE=[format %.4f $phase] \
    -generic HR_LATENCY=$lat -generic HR_CR0=16'h$cr0 -generic CLK_HZ=$clk_hz -generic BUILD_ID=32'h$build_id \
    -generic BOOT_HEX=$boot_hex -generic CACHE_LINES_LOG2=$cache_log2 -generic BAUD=[expr {[info exists ::env(LEGEND_BAUD)] ? $::env(LEGEND_BAUD) : 115200}]
write_checkpoint -force $out/synth.dcp
report_utilization -file $out/util_synth.rpt
puts "STAGE synth done"

opt_design -directive Explore
place_design -directive ExtraTimingOpt
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
phys_opt_design -directive AggressiveExplore
write_checkpoint -force $out/route.dcp
report_utilization -file $out/util.rpt
report_utilization -hierarchical -hierarchical_depth 4 -file $out/util_hier.rpt
report_timing_summary -file $out/timing.rpt -max_paths 10
report_clocks -file $out/clocks.rpt
report_cdc -file $out/cdc.rpt
report_io -file $out/io.rpt
report_timing -from [get_ports {hyperram_dq[*] hyperram_rwds}] -delay_type max -max_paths 4 -file $out/io_in_setup.rpt
report_timing -from [get_ports {hyperram_dq[*] hyperram_rwds}] -delay_type min -max_paths 4 -file $out/io_in_hold.rpt
set f [open $out/summary.txt w]
puts $f "legend64_sonata: $mhz MHz ($clk_hz Hz), T $T ns, rd phase $phase, latency $lat, CR0 $cr0, cache 2^$cache_log2 lines, build $build_id"
foreach c [get_clocks] {
    set tp [get_timing_paths -setup -group $c -max_paths 1]
    if {[llength $tp]} {
        puts $f [format "  %-22s period %7.3f  WNS %7.3f" $c [get_property PERIOD $c] [get_property SLACK $tp]]
    }
}
puts $f "  WNS(all) [get_property SLACK [get_timing_paths -setup -max_paths 1]]  WHS(all) [get_property SLACK [get_timing_paths -hold -max_paths 1]]"
puts $f "  DQ out setup slack [get_property SLACK [get_timing_paths -setup -to [get_ports {hyperram_dq[*]}] -max_paths 1]]"
puts $f "  DQ out hold  slack [get_property SLACK [get_timing_paths -hold -to [get_ports {hyperram_dq[*]}] -max_paths 1]]"
puts $f "  DQ/RWDS in setup slack [get_property SLACK [get_timing_paths -setup -from [get_ports {hyperram_dq[*] hyperram_rwds}] -max_paths 1]]  (capture $DSTAR ns after the CK edge, input delay $IN_MIN .. $IN_MAX)"
puts $f "  DQ/RWDS in hold  slack [get_property SLACK [get_timing_paths -hold -from [get_ports {hyperram_dq[*] hyperram_rwds}] -max_paths 1]]"
puts $f "  CS# setup slack [get_property SLACK [get_timing_paths -setup -to [get_ports hyperram_cs] -max_paths 1]]"
close $f
puts "STAGE route done WNS=[get_property SLACK [get_timing_paths -max_paths 1 -setup]] WHS=[get_property SLACK [get_timing_paths -max_paths 1 -hold]]"
write_bitstream -force $out/legend64_sonata.bit
puts "STAGE bitstream done"
