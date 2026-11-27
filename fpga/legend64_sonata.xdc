# lowRISC Sonata (Artix-7 XC7A50T-1 CSG324): pins of legend64_sonata (from sonata-system's
# pins_sonata.xdc, as used by the HyperRAM test and the earlier Sonata designs here)
set_property -dict { PACKAGE_PIN P15 IOSTANDARD LVCMOS33 } [get_ports mainClk]
create_clock -period 40.000 -name mainClk [get_ports mainClk]

# reset button; PCB revision 0.3 and above (R11 on 0.2 and below)
set_property -dict { PACKAGE_PIN T5 IOSTANDARD LVCMOS33 } [get_ports nrst]

set_property -dict { PACKAGE_PIN B13 IOSTANDARD LVCMOS33 } [get_ports {usrLed[0]}]
set_property -dict { PACKAGE_PIN B14 IOSTANDARD LVCMOS33 } [get_ports {usrLed[1]}]
set_property -dict { PACKAGE_PIN C12 IOSTANDARD LVCMOS33 } [get_ports {usrLed[2]}]
set_property -dict { PACKAGE_PIN B12 IOSTANDARD LVCMOS33 } [get_ports {usrLed[3]}]
set_property -dict { PACKAGE_PIN B11 IOSTANDARD LVCMOS33 } [get_ports {usrLed[4]}]
set_property -dict { PACKAGE_PIN A11 IOSTANDARD LVCMOS33 } [get_ports {usrLed[5]}]
set_property -dict { PACKAGE_PIN F13 IOSTANDARD LVCMOS33 } [get_ports {usrLed[6]}]
set_property -dict { PACKAGE_PIN F14 IOSTANDARD LVCMOS33 } [get_ports {usrLed[7]}]

# the FTDI's serial channel (ser0): the FPGA's transmit and receive
set_property -dict { PACKAGE_PIN C17 IOSTANDARD LVCMOS33 } [get_ports ser0_tx]
set_property -dict { PACKAGE_PIN D18 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports ser0_rx]

# HyperRAM (W956D8MBYA, 1.8 V)
set_property -dict { PACKAGE_PIN B1 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[0]}]
set_property -dict { PACKAGE_PIN E2 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[1]}]
set_property -dict { PACKAGE_PIN H1 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[2]}]
set_property -dict { PACKAGE_PIN A1 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[3]}]
set_property -dict { PACKAGE_PIN E1 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[4]}]
set_property -dict { PACKAGE_PIN B2 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[5]}]
set_property -dict { PACKAGE_PIN C1 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[6]}]
set_property -dict { PACKAGE_PIN D2 IOSTANDARD LVCMOS18 } [get_ports {hyperram_dq[7]}]
set_property -dict { PACKAGE_PIN F1 IOSTANDARD LVCMOS18 } [get_ports hyperram_rwds]
set_property -dict { PACKAGE_PIN H2 IOSTANDARD LVCMOS18 } [get_ports hyperram_ckp]
set_property -dict { PACKAGE_PIN G2 IOSTANDARD LVCMOS18 } [get_ports hyperram_ckn]
set_property -dict { PACKAGE_PIN C2 IOSTANDARD LVCMOS18 } [get_ports hyperram_nrst]
set_property -dict { PACKAGE_PIN J2 IOSTANDARD LVCMOS18 } [get_ports hyperram_cs]

# fast edges on everything the HyperRAM receives (the default is SLOW)
set_property SLEW FAST [get_ports {hyperram_dq[*]}]
set_property SLEW FAST [get_ports hyperram_ckp]
set_property SLEW FAST [get_ports hyperram_ckn]
set_property SLEW FAST [get_ports hyperram_cs]

set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]

## the application flash (W25Q256), as data/pins_sonata.xdc of sonata-system gives it
set_property -dict { PACKAGE_PIN A8  IOSTANDARD LVCMOS33 } [get_ports appspi_clk]
set_property -dict { PACKAGE_PIN C11 IOSTANDARD LVCMOS33 } [get_ports appspi_d0]
set_property -dict { PACKAGE_PIN C10 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports appspi_d1]
set_property -dict { PACKAGE_PIN A10 IOSTANDARD LVCMOS33 } [get_ports appspi_d2]
set_property -dict { PACKAGE_PIN A9  IOSTANDARD LVCMOS33 } [get_ports appspi_d3]
set_property -dict { PACKAGE_PIN D10 IOSTANDARD LVCMOS33 } [get_ports appspi_cs]

## the Ethernet controller (KSZ8851SNL) on SPI, 1.8 V, as data/pins_sonata.xdc of sonata-system gives it
set_property -dict { PACKAGE_PIN J5  IOSTANDARD LVCMOS18 } [get_ports ethmac_rst]
set_property -dict { PACKAGE_PIN D5  IOSTANDARD LVCMOS18 } [get_ports ethmac_copi]
set_property -dict { PACKAGE_PIN E3  IOSTANDARD LVCMOS18 } [get_ports ethmac_sclk]
set_property -dict { PACKAGE_PIN D4  IOSTANDARD LVCMOS18 } [get_ports ethmac_cipo]
set_property -dict { PACKAGE_PIN H6  IOSTANDARD LVCMOS18 } [get_ports ethmac_intr]
set_property PULLTYPE PULLUP [get_ports ethmac_intr]
set_property -dict { PACKAGE_PIN H5  IOSTANDARD LVCMOS18 } [get_ports ethmac_cs]

## the LCD (ST7735, 160x128), as data/pins_sonata.xdc of sonata-system gives it
set_property -dict { PACKAGE_PIN R6  IOSTANDARD LVCMOS33 } [get_ports lcd_rst]
set_property -dict { PACKAGE_PIN U4  IOSTANDARD LVCMOS33 } [get_ports lcd_dc]
set_property -dict { PACKAGE_PIN R3  IOSTANDARD LVCMOS33 } [get_ports lcd_copi]
set_property -dict { PACKAGE_PIN R5  IOSTANDARD LVCMOS33 } [get_ports lcd_clk]
set_property -dict { PACKAGE_PIN P5  IOSTANDARD LVCMOS33 } [get_ports lcd_cs]
set_property -dict { PACKAGE_PIN N5  IOSTANDARD LVCMOS33 } [get_ports lcd_backlight]

## the microSD slot (pins_sonata.xdc of sonata-system; the data sheet's pull-ups on the command and data lines
## are added here to whatever the board has; card detect is in the 1.8 V bank, low with a card in the slot)
set_property -dict { PACKAGE_PIN U6  IOSTANDARD LVCMOS33 } [get_ports microsd_clk]
set_property -dict { PACKAGE_PIN V4  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports microsd_dat0]
set_property -dict { PACKAGE_PIN R7  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports microsd_dat1]
set_property -dict { PACKAGE_PIN V5  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports microsd_dat2]
set_property -dict { PACKAGE_PIN T8  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports microsd_dat3]
set_property -dict { PACKAGE_PIN R8  IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports microsd_cmd]
set_property -dict { PACKAGE_PIN B3  IOSTANDARD LVCMOS18 PULLUP TRUE } [get_ports microsd_det]
## the registers on the card's lines in the pads (as LiteX's own I/O for this core does): the clock, the data
## out and the data in then have the same, shortest, delays
set_property IOB TRUE [get_ports {microsd_clk microsd_cmd microsd_dat0 microsd_dat1 microsd_dat2 microsd_dat3}]
