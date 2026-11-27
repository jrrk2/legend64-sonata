# SPDX-License-Identifier: Apache-2.0
# Boot monitor image for the VC707 build: build/fpga/boot.hex (64-bit words for $readmemh).
ROOT := $(abspath ../..)
P    := $(ROOT)/tools/root/usr/bin/riscv64-unknown-elf-
OUT  ?= $(ROOT)/build/fpga
# The DDR3 initialisation and levelling for LiteDRAM builds is LiteX's own liblitedram, compiled
# from the LiteX submodule against the headers generated with the core (fpga/litedram).
# (LD: the generated core's directory, for a core generated for another clock, with OUT set to match)
LD     ?= $(ROOT)/fpga/litedram/build
LXSW   := $(ROOT)/third_party/litex/litex/soc/software
GCCINC := $(shell $(P)gcc -print-file-name=include)
DDR_CFLAGS := -march=rv64gc -mabi=lp64d -mcmodel=medany -Os -ffreestanding -fno-builtin -nostdinc -isystem $(GCCINC) \
	-ffunction-sections -fdata-sections -Iddr/shim -I$(LD)/software/include -I$(LXSW)/include \
	-Iddr/cpu -I$(LXSW) -DCONFIG_CPU_NOP='"nop"' -DCSR_BASE=0x40000000L \
	-DMAIN_RAM_BASE=0x80000000UL -DMAIN_RAM_BASE_VA=0x80000000UL -DMAIN_RAM_SIZE=0x40000000UL
DDR_OBJS := $(OUT)/ddr/sdram.o $(OUT)/ddr/accessors.o $(OUT)/ddr/glue.o
$(OUT)/ddr/sdram.o: $(LXSW)/liblitedram/sdram.c $(LD)/software/include/generated/sdram_phy.h
	@mkdir -p $(OUT)/ddr
	$(P)gcc $(DDR_CFLAGS) -c $< -o $@
$(OUT)/ddr/accessors.o: $(LXSW)/liblitedram/accessors.c
	@mkdir -p $(OUT)/ddr
	$(P)gcc $(DDR_CFLAGS) -c $< -o $@
$(OUT)/ddr/glue.o: ddr/glue.c
	@mkdir -p $(OUT)/ddr
	$(P)gcc $(DDR_CFLAGS) -c $< -o $@

CFLAGS := -march=rv64gc -mabi=lp64d -mcmodel=medany -O2 -static -nostdlib -nostartfiles -ffreestanding -fno-builtin-memcpy -fno-math-errno -Wall
$(OUT)/boot.hex: crt0.S monitor.c ../../sw/common/libmin.c link.ld $(DDR_OBJS)
	@mkdir -p $(OUT)
	$(P)gcc $(CFLAGS) -T link.ld -Wl,--no-warn-rwx-segments -Wl,--gc-sections -o $(OUT)/boot.elf crt0.S monitor.c ../../sw/common/libmin.c $(DDR_OBJS)
	$(P)objcopy -O binary $(OUT)/boot.elf $(OUT)/boot.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot.bin $@ 8
	$(P)objdump -d $(OUT)/boot.elf > $(OUT)/boot.dis
	@$(P)size $(OUT)/boot.elf

# the same monitor without the power-on self-test, for simulation
$(OUT)/boot_quick.hex: crt0.S monitor.c ../../sw/common/libmin.c link.ld
	$(P)gcc $(CFLAGS) -DQUICK -T link.ld -Wl,--no-warn-rwx-segments -o $(OUT)/boot_quick.elf crt0.S monitor.c ../../sw/common/libmin.c
	$(P)objcopy -O binary $(OUT)/boot_quick.elf $(OUT)/boot_quick.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot_quick.bin $@ 8

# The monitor for the Sonata board (fpga/rtl/legend64_sonata.sv): 8 MiB of HyperRAM, no network,
# no flash, no DDR3 code.  boot_sonata_sim.hex is the same with a short dense memory test, for
# simulation only (fpga/tb/tb_sonata.sv); the board image tests all 8 MiB.
SONATA_SIM_DENSE ?= (256UL << 10)
# SONATA_DEFS=-DSONATA_NO_FLASH_WRITE: the board monitor without the commands that write the serial flash (W, K, A)
SONATA_DEFS ?=
$(OUT)/boot_sonata.hex: crt0.S monitor.c sdcard.h ../../sw/common/libmin.c link.ld
	@mkdir -p $(OUT)
	$(P)gcc $(CFLAGS) -DSONATA $(SONATA_DEFS) -T link.ld -Wl,--no-warn-rwx-segments -Wl,--gc-sections -o $(OUT)/boot_sonata.elf crt0.S monitor.c ../../sw/common/libmin.c
	$(P)objcopy -O binary $(OUT)/boot_sonata.elf $(OUT)/boot_sonata.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot_sonata.bin $@ 8
	$(P)objdump -d $(OUT)/boot_sonata.elf > $(OUT)/boot_sonata.dis
	@$(P)size $(OUT)/boot_sonata.elf
$(OUT)/boot_sonata_sim.hex: crt0.S monitor.c sdcard.h ../../sw/common/libmin.c link.ld
	@mkdir -p $(OUT)
	$(P)gcc $(CFLAGS) -DSONATA '-DMEMTEST_DENSE=$(SONATA_SIM_DENSE)' -DETH_RESET_MS=1 -DNET_LINK_MS=60 -DSD_WRITE_TEST -T link.ld -Wl,--no-warn-rwx-segments -Wl,--gc-sections -o $(OUT)/boot_sonata_sim.elf crt0.S monitor.c ../../sw/common/libmin.c
	$(P)objcopy -O binary $(OUT)/boot_sonata_sim.elf $(OUT)/boot_sonata_sim.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot_sonata_sim.bin $@ 8
sonata: $(OUT)/boot_sonata.hex $(OUT)/boot_sonata_sim.hex
.DEFAULT_GOAL := all
all: $(OUT)/boot.hex $(OUT)/boot_quick.hex

# reset stub for the Linux boot simulation (fpga/tb/tb_linux.sv)
DTB_ADDR ?= 0x86000000
$(OUT)/boot_linuxsim.hex: simboot.S
	$(P)gcc -march=rv64gc -mabi=lp64d -nostdlib -nostartfiles -DDTB_ADDR=$(DTB_ADDR) -Ttext=0x10000 -Wl,--no-warn-rwx-segments -o $(OUT)/boot_linuxsim.elf simboot.S
	$(P)objcopy -O binary $(OUT)/boot_linuxsim.elf $(OUT)/boot_linuxsim.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot_linuxsim.bin $@ 8

# sonata-ethtest: the Sonata's Ethernet controller without Linux, a program for the monitor's serial loader (see ethtest.c)
sonata-ethtest: $(OUT)/ethtest.bin
$(OUT)/ethtest.bin: ethtest.c ethtest.ld ../../sw/common/libmin.c
	@mkdir -p $(OUT)
	$(P)gcc -march=rv64gc -mabi=lp64d -mcmodel=medany -O2 -static -nostdlib -nostartfiles -ffreestanding -Wall $(ETHTEST_DEFS) -T ethtest.ld -Wl,--no-warn-rwx-segments -o $(OUT)/ethtest.elf ethtest.c ../../sw/common/libmin.c
	$(P)objcopy -O binary $(OUT)/ethtest.elf $@

# The Sonata monitor without the power-on tests (which write the memory) and waits, for a simulation that finds
# its image already in the HyperRAM (tb_sonata +hrload=... +go, -GBOOT_HEX=...): a Linux boot on the RTL.
$(OUT)/boot_sonata_quick.hex: crt0.S monitor.c sdcard.h ../../sw/common/libmin.c link.ld
	@mkdir -p $(OUT)
	$(P)gcc $(CFLAGS) -DSONATA -DQUICK -DETH_RESET_MS=1 -DNET_LINK_MS=1 -T link.ld -Wl,--no-warn-rwx-segments -Wl,--gc-sections -o $(OUT)/boot_sonata_quick.elf crt0.S monitor.c ../../sw/common/libmin.c
	$(P)objcopy -O binary $(OUT)/boot_sonata_quick.elf $(OUT)/boot_sonata_quick.bin
	python3 ../../sw/common/bin2hex.py $(OUT)/boot_sonata_quick.bin $@ 8
