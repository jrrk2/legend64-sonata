# SPDX-License-Identifier: Apache-2.0
# The Sonata system from a clone of this repository:
#   make sonata         everything that goes onto the board: the boot monitor, the bitstream, OpenSBI, the kernel
#                       that executes in place, the boot image and the root filesystem
#   make sonata-flash   onto a board whose flash may be empty: the bitstream over JTAG, then kernel, root filesystem
#                       and boot image over Ethernet (the monitor fetches them by TFTP), a reset, and a wait until
#                       the system answers on its SSH port
#   make sonata-erase   the board's whole flash erased (to try sonata-flash as on a new board)
# What is not in the repository. By default: Vivado and the two GCCs (riscv64-unknown-elf- for the monitor,
# riscv64-linux-gnu- for Linux) and dtc are those in PATH; the kernel source is fetched from kernel.org into linux/;
# the programs of the root filesystem come from a Debian trixie riscv64 root at DEBROOT (with the dropbear-bin
# package installed in it). A file local.mk beside this one, if there is one, sets them for a machine: VIVADO, ELF,
# TOOLS_ROOT (a directory with usr/bin/dtc), LINUX_MAIN (a linux/ directory that has kernel/src and tools/root),
# DEBROOT, and the board's variables below.
-include local.mk
VIVADO      ?= $(shell command -v vivado || ls -d /opt/Xilinx/Vivado/*/bin/vivado 2>/dev/null | tail -1)
ELF         ?= riscv64-unknown-elf-
TOOLS_ROOT  ?=
LINUX_MAIN  ?= $(CURDIR)/linux
DEBROOT     ?= /srv/nfs/fable64
# the build: name and identifier of the bitstream, and the HyperRAM settings that this board runs with
SONATA_NAME ?= sonata50
SONATA_ID   ?= 50a75d08
SONATA_ARGS ?= 50 32 16 98.4375 3 8FE7 $(SONATA_ID) 11
SONATA_BAUD ?= 1000000
# the SD card's clock: the hardware can make 25 MHz; 12.5 MHz is what has been tested on the board (287 MB written and verified)
SONATA_SD_HZ ?= 12500000
# the board: the machine its JTAG is on ("local" for this one), its address, where the TFTP server's files are
SONATA_HOST ?= 192.168.1.106
SONATA_IP   ?= 192.168.1.240
TFTP_DIR    ?= /srv/tftp

O := linux/out
BIT    := build/sonata/$(SONATA_NAME)/legend64_sonata.bit
KERNEL := $(O)/xipImage-sonata-cramfs-net-le-fb-sd-nfs.flash
BOOT   := $(O)/sonata-cramfs-net-fb-sd-boot.img
ROOT   := $(O)/rootfs-sonata.cramfs
NET    := python3 fpga/scripts/sonata_net.py --ip $(SONATA_IP) --tftp-dir $(TFTP_DIR)
export LINUX_MAIN TOOLS_ROOT DEBROOT VIVADO SONATA_HOST
# the kernel says when and by whom it was built: the commit's date and fixed names, so that a rebuild is the same image
export KBUILD_BUILD_TIMESTAMP := $(shell git log -1 --format=%cd --date=format:'%a %b %e %H:%M:%S UTC %Y' 2>/dev/null)
export KBUILD_BUILD_USER := legend64
export KBUILD_BUILD_HOST := sonata

.PHONY: sonata sonata-monitor sonata-bitstream sonata-linux sonata-flash sonata-erase sonata-check
sonata: sonata-check sonata-monitor sonata-bitstream sonata-linux
	@ls -l $(BIT) $(KERNEL) $(BOOT) $(ROOT)

sonata-check:
	@[ -x "$(VIVADO)" ] || { echo "no Vivado: set VIVADO (local.mk)"; exit 1; }
	@command -v $(ELF)gcc > /dev/null || { echo "no $(ELF)gcc: set ELF (local.mk)"; exit 1; }
	@[ -x "$(TOOLS_ROOT)/usr/bin/dtc" ] || command -v dtc > /dev/null || { echo "no dtc: install it or set TOOLS_ROOT (local.mk)"; exit 1; }
	@[ -x $(LINUX_MAIN)/tools/root/usr/bin/riscv64-linux-gnu-gcc ] || command -v riscv64-linux-gnu-gcc > /dev/null || { echo "no riscv64-linux-gnu-gcc: install it or set LINUX_MAIN (local.mk)"; exit 1; }
	@[ -x $(DEBROOT)/usr/bin/bash ] && [ -x $(DEBROOT)/usr/sbin/dropbear ] || { echo "no Debian riscv64 root with dropbear-bin at $(DEBROOT): set DEBROOT (local.mk)"; exit 1; }
	@[ -f third_party/opensbi/Makefile ] || git submodule update --init third_party/opensbi

sonata-monitor:
	$(MAKE) -s -C fpga/sw sonata P=$(ELF) OUT=$(CURDIR)/build/fpga

sonata-bitstream: sonata-monitor
	LEGEND_BAUD=$(SONATA_BAUD) bash fpga/scripts/build_sonata.sh $(SONATA_NAME) $(SONATA_ARGS)
	@grep -q "STAGE bitstream done" build/sonata/$(SONATA_NAME)/vivado.log
	@awk '/WNS\(all\)/ { if ($$2 < 0) { print "timing NOT met: " $$0; exit 1 } else print "timing met: " $$0 }' build/sonata/$(SONATA_NAME)/summary.txt

sonata-linux: sonata-check
	cd linux && ./build-opensbi-sonata.sh
	cd linux && XIP=1 ROOT=cramfs NET=1 LEGEND_ETH=1 FB=1 SD=1 NFS=1 ./build-kernel-sonata.sh
	cd linux && DTS_DEFS="-DSONATA_SD_HZ=$(SONATA_SD_HZ) -DSONATA_LEGEND_ETH" FLASH=1 ./build-sonata-sd-image.sh
	cd linux && NET=1 SSH=1 SD=1 ./build-rootfs-sonata.sh
	python3 scripts/mkcramfs_xip.py $(O)/rootfs-sonata $(ROOT)

# The monitor starts what is in the flash two seconds after a reset unless it is told to stay ("stop", asked for
# before the bitstream is loaded and answered when the monitor is up); with an empty flash it stays by itself.
sonata-flash:
	@ls -l $(BIT) $(KERNEL) $(BOOT) $(ROOT)
	$(NET) stop & bash fpga/scripts/sonata_load.sh $(BIT); wait
	$(NET) kernel $(KERNEL) flash $(ROOT)@800000 bootimg $(BOOT)
	bash fpga/scripts/sonata_load.sh $(BIT)
	@echo "waiting for the system on $(SONATA_IP) port 22 ..."; \
	 for i in $$(seq 1 60); do timeout 3 bash -c 'exec 3<>/dev/tcp/$(SONATA_IP)/22' 2>/dev/null && { echo "the Sonata is up: ssh root@$(SONATA_IP)"; exit 0; }; sleep 2; done; \
	 echo "no answer on port 22"; exit 1

sonata-erase:
	$(NET) stop & bash fpga/scripts/sonata_load.sh $(BIT); wait
	$(NET) erase
