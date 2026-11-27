# Timing constraints of legend64_sonata for Vivado.  Read (unmanaged) after legend64_sonata.xdc,
# with the Tcl variables T (clock period, ns), tIS, tIH, tCSS (HyperRAM data sheet, ns), SKEW,
# IN_MIN, IN_MAX, N_SAME and N_CROSS set by fpga/scripts/build_sonata.tcl.  The HyperRAM part is
# sonata_hyperram_ddr/vivado/timing_ad.xdc with this design's instance names.
set clk    [get_clocks -of_objects [get_pins u_mmcm/CLKOUT1]]
set clk270 [get_clocks -of_objects [get_pins u_mmcm/CLKOUT2]]
set clkrd  [get_clocks -of_objects [get_pins u_mmcm/CLKOUT3]]

# the clock the HyperRAM sees: the ODDR on clk270 with D1 = 0, D2 = 1 is high in the second half
# of the clk270 cycle, i.e. clk270 inverted
create_generated_clock -name hr_ck -source [get_pins u_sys/u_adapter/core/oddr_ckp/C] -divide_by 1 -invert \
    [get_ports hyperram_ckp]

# DQ to the device (command/address, write data): tIS before and tIH after BOTH edges of CK
set dq [get_ports {hyperram_dq[*]}]
set_output_delay -clock hr_ck -max [expr {$tIS + $SKEW}] $dq
set_output_delay -clock hr_ck -min [expr {-$tIH - $SKEW}] $dq
set_output_delay -clock hr_ck -max [expr {$tIS + $SKEW}] -clock_fall -add_delay $dq
set_output_delay -clock hr_ck -min [expr {-$tIH - $SKEW}] -clock_fall -add_delay $dq

# the output enables of DQ and RWDS are raised a cycle before the data and dropped a cycle after
set oe [get_cells -hier -filter {NAME =~ u_sys/u_adapter/core/dq_t_q_reg* || NAME =~ u_sys/u_adapter/core/rwds_t_q_reg*}]
set_false_path -from $oe -to [get_ports {hyperram_dq[*] hyperram_rwds}]

# CS#: low one cycle before the cycle of the first CK pulse, so tCSS has a period and a quarter
set_output_delay -clock hr_ck -max [expr {$tCSS + $SKEW}] [get_ports hyperram_cs]
set_multicycle_path 2 -setup -to [get_ports hyperram_cs]
set_false_path -hold -to [get_ports hyperram_cs]

# between clk and clk_rd only quasi-static signals cross (see hr_ddr.v); keep them short
set_max_delay -datapath_only -from $clk -to $clkrd $T
set_max_delay -datapath_only -from $clkrd -to $clk $T

# the oscillator itself clocks only legend_freq's gate, which the core clock takes through a
# synchroniser, and the reset synchronisers
set_false_path -from [get_clocks mainClk] -to $clk
set_false_path -from $clk -to [get_clocks mainClk]

# slow or static pins
set_false_path -to [get_ports {hyperram_nrst usrLed[*] ser0_tx appspi_clk appspi_cs appspi_d0 appspi_d2 appspi_d3 ethmac_sclk ethmac_cs ethmac_copi ethmac_rst}]
set_false_path -from [get_ports {nrst ser0_rx appspi_d0 appspi_d1 appspi_d2 appspi_d3 ethmac_cipo ethmac_intr}]

# ---- read data and RWDS from the device, for a capture phase that is to hold for EVERY device and
# temperature the data sheet allows (which is more than one board needs).  The device changes DQ
# between tCKDI(min) and tCKD(max) after each edge of CK.  hr_ddr.v aligns itself on RWDS to the
# half cycle, so which clk_rd edge takes which byte is free: the edge meant to take the byte
# launched at a CK edge is the one nearest DSTAR after it (the build script works DSTAR out from
# the phase), and the multicycles below make Vivado check exactly that edge for setup and the same
# edge against the NEXT byte for hold.
set din [get_ports {hyperram_dq[*] hyperram_rwds}]
set_input_delay -clock hr_ck -max $IN_MAX $din
set_input_delay -clock hr_ck -min $IN_MIN $din
set_input_delay -clock hr_ck -max $IN_MAX -clock_fall -add_delay $din
set_input_delay -clock hr_ck -min $IN_MIN -clock_fall -add_delay $din
if {$N_SAME > 1} {
    set_multicycle_path $N_SAME -setup -rise_from [get_clocks hr_ck] -rise_to $clkrd
    set_multicycle_path $N_SAME -setup -fall_from [get_clocks hr_ck] -fall_to $clkrd
}
if {$N_CROSS > 1} {
    set_multicycle_path $N_CROSS -setup -rise_from [get_clocks hr_ck] -fall_to $clkrd
    set_multicycle_path $N_CROSS -setup -fall_from [get_clocks hr_ck] -rise_to $clkrd
}

# the LCD: SPI at a quarter of the core clock at most (12.5 MHz), data changed half an SPI period from the edge that takes it
set_false_path -to [get_ports {lcd_rst lcd_dc lcd_copi lcd_clk lcd_cs lcd_backlight}]

# the SD card: registers in the pads, the card's clock 25 MHz at most, data changed half a card clock from the edge that takes it;
# card detect goes through a synchroniser
set_false_path -to [get_ports {microsd_clk microsd_cmd microsd_dat0 microsd_dat1 microsd_dat2 microsd_dat3}]
set_false_path -from [get_ports {microsd_cmd microsd_dat0 microsd_dat1 microsd_dat2 microsd_dat3 microsd_det}]
