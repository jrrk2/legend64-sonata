# legend64

An RV64GC processor core with supervisor mode and Sv39 virtual memory, a system-on-chip around
it for the Xilinx VC707 board (DDR3, gigabit Ethernet, UART), and the software to boot Debian on
it from an NFS root. A second system, for the lowRISC Sonata board, runs Linux from SPI flash in
8 MiB of RAM: see [On the lowRISC Sonata board](#on-the-lowrisc-sonata-board).

    git clone --recurse-submodules <this repository>
    # or, in an existing clone:
    git submodule update --init --recursive

| Directory | |
|---|---|
| `rtl/` | the core: `legend64.sv`, its FPU and compressed-instruction decoder |
| `tb/`, `scripts/`, `sw/` | core testbenches, ISA-test and QEMU-lockstep scripts, benchmarks |
| `fpga/` | the SoC (`rtl/`), constraints, Vivado build script, boot monitor (`sw/`), testbenches, board scripts, the LiteDRAM configuration and generated core, and a corrected copy of the MAC's transmit side (`third_party/`) |
| `synthgui/` | the same design as a project for synthgui's open flow (its Verilator-based mapper, nextpnr, prjxray), and patches for that mapper |
| `linux/` | kernel configuration and build script, the Ethernet driver, device tree, initramfs and Debian NFS-root scripts; see `linux/README.md` |
| `third_party/` | dependencies as submodules, below |
| `ref/` | `riscv-tests` (the ISA tests) and `picorv32` (comparison core for the benchmarks), as submodules |

## On the lowRISC Sonata board

The same core (single issue) on the Sonata: an XC7A50T, 8 MiB of HyperRAM, a 32 MiB SPI flash, a KSZ8851
Ethernet controller on SPI and a 160 x 128 LCD. Linux 6.18 runs with its kernel and every program **executing
in place from the flash**, so that the 8 MiB hold only data: about 4.2 MiB are free at the shell prompt.

| | |
|---|---|
| Clock | 50 MHz, timing met with Vivado 2020.2 |
| Area | about 20,800 LUT (64 %), 69 of 75 block RAM tiles |
| Memory | HyperRAM through a DDR controller (`fpga/rtl/hyperram/`), behind a 128 KiB direct-mapped cache |
| Flash | read by the cache a line at a time, four data lines (command 6Ch, 352 clocks a line); mapped at `0x6000_0000` |
| Ethernet | the KSZ8851 as the MAC under the SoC's own Ethernet front end (`legend_eth`, the VC707's: DMA rings, checksum offloads) through `fpga/rtl/legend_ksz8851.sv`, which does what the monitor's code for the chip does; the monitor uses the chip through the SPI host of the earlier Sonata Linux design (`fpga/rtl/sonata_spi/`). Over SSH 155 to 176 kB/s and ping 4.5 ms, against 107 to 111 kB/s and 15 ms with that design's ks8851 driver (still built in: `NET=1` without `LEGEND_ETH=1`, device tree without `-DSONATA_LEGEND_ETH`) |
| LCD | a frame buffer in block RAM streamed to the panel 36 times a second (`fpga/rtl/legend_lcdfb.sv`); `/dev/fb0` by mainline's `simple-framebuffer` |
| CoreMark | 97 to 99 (1.95 per MHz; the VC707 gives 2.38 per MHz from RAM) |

The flash: boot image (OpenSBI and the device tree) from 0, kernel at 2 MiB, root filesystem at 8 MiB to the
end. The root is a cramfs with nothing compressed (`scripts/mkcramfs_xip.py`), its programs and libraries
taken as they are from a Debian trixie riscv64 root; the kernel maps their text straight from the flash.

### Building

What is needed: Vivado 2020.2, Verilator (simulation), a `riscv64-unknown-elf` GCC for the monitor, the
`riscv64-linux-gnu` GCC of `linux/tools/root` for the kernel, the kernel source the VC707 build uses
(`linux/README.md`), and a Debian riscv64 root to take the programs from (`DEBROOT`, default
`/srv/nfs/fable64`, the root the VC707 boots over NFS; with the `dropbear-bin` package in it for SSH).

    make sonata          # everything below, in one go
    make sonata-flash    # onto the board: bitstream over JTAG, then kernel, root and boot image over Ethernet
    make sonata-erase    # the whole flash erased, as on a new board

The compilers and `dtc` are taken from `PATH`, the kernel source is fetched from kernel.org into `linux/` the
first time, and what a machine keeps elsewhere (Vivado, a Debian root, the board's addresses) is set in a file
`local.mk` beside the Makefile: its variables are listed at the top of the Makefile. Two clones of one commit
give the same kernel, root filesystem, boot image and monitor byte for byte; a bitstream is a Vivado run.
The steps themselves:

    # 1. the boot monitor (goes into the bitstream) and the bitstream: build/sonata/<name>/legend64_sonata.bit
    make -C fpga/sw sonata P=<path>/riscv64-unknown-elf- OUT=$PWD/build/fpga
    LEGEND_BAUD=1000000 bash fpga/scripts/build_sonata.sh sonata50 50 32 16 98.4375 3 8FE7 50a75d08 11
    #   <name> <MHz> <PLL mult> <PLL div> <HyperRAM read phase> <latency> <CR0> <build id> <log2 of cache lines>
    #   the script fails the build on the synthesis warnings that have meant broken hardware here

    # 2. OpenSBI, the kernel that executes in place, the device tree and the boot image (in linux/out/)
    cd linux
    ./build-opensbi-sonata.sh                                   # fw_jump-sonata-xip.bin
    XIP=1 ROOT=cramfs NET=1 LEGEND_ETH=1 FB=1 SD=1 NFS=1 ./build-kernel-sonata.sh
                                                                # xipImage-sonata-cramfs-net-le-fb-sd-nfs.flash
    DTS_DEFS="-DSONATA_SD_HZ=12500000 -DSONATA_LEGEND_ETH" FLASH=1 ./build-sonata-sd-image.sh
                                                                # sonata-cramfs-net-fb-sd-boot.img

    # 3. the root filesystem
    NET=1 SSH=1 SD=1 ./build-rootfs-sonata.sh                   # the tree out/rootfs-sonata
    python3 ../scripts/mkcramfs_xip.py out/rootfs-sonata out/rootfs-sonata.cramfs

Kernel variants are environment variables of `build-kernel-sonata.sh`, each a fragment in `linux/kernel/` on
top of `allnoconfig`: `XIP=1` (execute in place; `kernel/patches/sonata-xip.patch` is what mainline needs for
8 MiB), `ROOT=cramfs`, `NET=1` (`LEGEND_ETH=1`: the legend_eth driver as well), `FB=1` (`FBCON=1` for a text
console on the LCD as well), `SD=1`, `NFS=1`, and for experiments `DEVMEM=1` (`/dev/mem`) and `SYSTEMD=1`. The shared
kernel source is never modified: patches go onto a copy made of hard links.

Compiling programs for it: `riscv64-linux-gnu-gcc -O2 -march=rv64gc -mabi=lp64d --sysroot=linux/tools/root`,
dynamically linked. Ubuntu's cross compiler defaults to RVA23, and its static libc and libgcc contain
instructions this core does not have: always give `-march`, and do not link statically with it.

### Loading and flashing

The board has two flashes. The **bitstream flash** holds three bitstreams ("slots"; which one starts is
selected on the board) and is written by the board's own USB programmer (the `SONATA` drive). The **user flash**
(32 MiB, read by the FPGA) holds the boot image at 0, the kernel at 0x200000 and the root at 0x800000; the
boot monitor in the bitstream writes it, over Ethernet (or the serial line as the reserve). A bitstream and
the user flash must agree: the device tree in the boot image names the hardware the bitstream has (here the
SD host, the frame buffer and legend_ksz8851), and a kernel given hardware its bitstream lacks fails.

**A bitstream, to try it** (lost at power-off; the user flash is not touched): over JTAG, from the machine the
board's USB is on (`fpga/scripts/sonata_load.sh` does this through `ssh`, `SONATA_HOST=local` on that machine):

    openFPGALoader -c ft4232 build/sonata/sonata50/legend64_sonata.bit

**A bitstream, to keep: into a slot.** Make a UF2 for the slot, then copy it to the `SONATA` drive (the board's
USB mass-storage device; mount it if the desktop has not: `udisksctl mount -b /dev/sdX` from a desktop session).
The family is the Sonata's; the base address picks the slot:

    uf2conv -b 0x20000000 -f 0x6ce29e6b -c -o legend64_sonata.slot3.uf2 build/sonata/sonata50/legend64_sonata.bit
    #        slot 1: -b 0x00000000    slot 2: -b 0x10000000    slot 3: -b 0x20000000
    cp legend64_sonata.slot3.uf2 /media/$USER/SONATA/ && sync
    tail -3 /media/$USER/SONATA/LOG.TXT      # "Bitstream in flash @ 1400000 ..." then "Bitstream prog success"
                                             # (slot 1 is at 0, slot 2 at A00000, slot 3 at 1400000)

Select that slot on the board and reset it (or power-cycle) to start it.

**The user flash, over Ethernet.** The monitor comes up on the serial port (1,000,000 baud with `LEGEND_BAUD`
as above) and on the network at 192.168.1.240, and starts what is in the flash after two seconds unless it is
told to stay. `fpga/scripts/sonata_net.py` (on a machine on the board's network) copies each file into the TFTP
server's directory (`--tftp-dir`, default `/srv/tftp`, under `legend64/`; the server is 192.168.1.176, a
constant in `fpga/sw/monitor.c`) and has the monitor fetch it 64 KiB at a time, each piece erased for,
programmed, read back and compared before the next is asked for; the LCD shows a progress bar. The sequence:

    # 1. hold the monitor at its prompt: start "stop", then reset the board while it asks (the reset
    #    button, or loading the bitstream again over JTAG, which is what make sonata-flash does)
    fpga/scripts/sonata_net.py stop
    # 2. the kernel, the root, then the boot image last
    fpga/scripts/sonata_net.py kernel  linux/out/xipImage-sonata-cramfs-net-le-fb-sd-nfs.flash   # 36 s
    fpga/scripts/sonata_net.py root    linux/out/rootfs-sonata.cramfs                            # 3.5 minutes
    fpga/scripts/sonata_net.py bootimg linux/out/sonata-cramfs-net-fb-sd-boot.img                # 3 s
    # 3. reset the board: the monitor starts what is now in the flash; ssh root@192.168.1.240 after ~40 s

Each step prints "read back and compared" when it is done; a step that fails leaves the parts already
written as they are, and can simply be repeated. Several steps can be given to one call. `make sonata-flash`
does 1 to 3 with the files `make sonata` built, loading the bitstream over JTAG for both resets, and waits
until SSH answers; `make sonata-erase` erases the whole user flash (`sonata_net.py erase`, about two
minutes), after which the monitor stays at its prompt by itself. Also `sonata_net.py flash <file>@<hex>` (any
file to an address that is a multiple of 64 KiB, not below 0x200000), `run <boot image>` (to memory and
started; nothing is written), `status`.

The serial line is the reserve: `L` loads an image (`fpga/scripts/sonata_boot.sh`), `W`, `K` and `A<address>`
write it to the flash as boot image, kernel, or at an address; `i` status, `F` flash ID, `e` Ethernet check,
`l` and `P` the LCD's picture and test pattern, `b` boot from the flash.

A kernel whose device tree has the frame buffer must only be started on a bitstream that has it: on an older
one those addresses are the flash's SPI registers.

### Running

`ssh root@192.168.1.240` (Dropbear, by key only: the public keys are put into the root when it is built, from
`~/.ssh` and `linux/out/sonata-hostkeys/authkey-*.pub`, and the host key is made once and kept there too) and
`scp`. The NFS client has no helper programs in the root:

    mount -t nfs -o nolock,vers=3,addr=192.168.1.176 192.168.1.176:/srv/nfs/fable64 /mnt

Programs run from the flash execute in place; programs copied to `/tmp` or run from NFS have their text in RAM.

### Simulation

`scripts/build_sonata_sim.sh <name>` builds the whole system with models of the HyperRAM, the flash, the
Ethernet controller and the LCD (`fpga/tb/tb_sonata.sv`); `+flashtest`, `+ethtest` and `+lcdtest` are its
self-tests, and `+flload=<hex>` boots a flash image made by `scripts/flimage.py`. `scripts/build_ksz_tb.sh`
runs `legend_eth` over `legend_ksz8851` against a model of the chip with its queues that sends every frame back
(`fpga/tb/tb_ksz.sv`, `fpga/tb/ksz8851_qmodel.sv`).

## Measured against Rocket and CVA6

Three systems on the same VC707 (xc7vx485t-2), each built with Vivado 2020.1, each booting the
same Debian NFS root and running the same binaries (GCC 15.2 `-O2 -march=rv64gc`), one core
each:

* **legend64**, this repository at 100 MHz (build `0000200e`), with one 1 MiB direct-mapped
  cache shared by instructions, data and the Ethernet MAC.
* **Rocket**, `rocket64b1` from vivado-risc-v at 100 MHz, 16 KiB caches.
* **CVA6**, at 50 MHz, the frequency its FPGA build is given.

Speed, on the board under Linux:

| | legend64, 100 MHz | Rocket, 100 MHz | CVA6, 50 MHz |
|---|---|---|---|
| CoreMark, iterations/s | **237.0** | 220.6 | 76.7 |
| CoreMark per MHz | 2.37 | 2.21 | 1.53 |
| Dhrystone 2.1, per second | 237,154 | **313,808** | 83,426 |
| Whetstone, double precision, MIPS | 120.0 | **214.3** | 130.4 |
| iperf3 TCP, board sends, Mbit/s | **135** | 50.5 | 14.1 |
| iperf3 TCP, board receives, Mbit/s | **114** | 22.5 | 17.9 |
| Cold read of 35 MB over NFS, MB/s | **8.6** | 2.2 | 1.4 |

Area, the whole system on chip after place and route:

| | legend64 | Rocket | CVA6 |
|---|---|---|---|
| LUTs | **23,801** | 58,308 | 78,813 |
| Flip-flops | **14,519** | 37,623 | 52,002 |
| Block RAM tiles | 314.5 | **15** | 78.5 |
| DSP48 | 25 | 15 | 27 |
| of which the DDR3 controller, LUTs | 4,571 (LiteDRAM) | 13,930 (MIG and AXI) | 15,141 (MIG) |
| of which the core and its bus, LUTs | 18,632 (SoC, flattened) | 37,204 | 47,277 |

How to read these:

* legend64 is the smallest in logic by more than a factor of two and the largest in block RAM.
  Nearly all of its 314 block RAMs are the 1 MiB cache, against 16 KiB caches in this Rocket;
  the cache size is a build parameter (64 KiB by default), and the figures above are for 1 MiB.
* Rocket is faster on Dhrystone and much faster in floating point; legend64's FPU takes
  several cycles per operation. legend64 is ahead on CoreMark and well ahead wherever the
  network and memory system count.
* The network and NFS rows measure each system's own Ethernet MAC, driver and memory
  controller as much as its core.
* The legend64 and Rocket figures were taken with the board otherwise idle. The CVA6 run was
  taken with a load average between 1 and 2.5, and its figures may be a few percent low.
* Timing: legend64 meets 100 MHz with +0.001 ns of setup slack, Rocket with +0.177 ns.

## Dependencies

Submodules, each pinned to the commit the design was built and tested with:

| Submodule | Used for |
|---|---|
| `third_party/synthgui` | the Ethernet MAC (`eth_mac_1g`, from verilog-ethernet) and the generated LiteEth SGMII PHY, in `projects/vc707_ethmin-src`; read by `fpga/scripts/build.tcl` |
| `third_party/litex`, `litedram`, `migen` | the DDR3 controller generator (`fpga/litedram/gen.sh`) and `liblitedram`, the memory initialisation code compiled into the boot monitor |
| `third_party/opensbi` | the machine-mode firmware; `linux/build-opensbi.sh` builds `linux/out/fw_jump.bin` |
| `ref/riscv-tests` | `scripts/isa_legend64.sh` |
| `ref/picorv32` | the PicoRV32 comparison in `scripts/*pico*` |

Not submodules:

* The Linux kernel: `linux/build-kernel.sh` downloads the release tarball of the version it
  names and checks its SHA-256.
* Tools, installed or built separately and expected under `tools/` or on the path: Vivado
  2020.1, Verilator (5.032 as packaged faults on some of the testbenches; a current release
  built into `tools/verilator` is used if present), RISC-V GCC (bare-metal and Linux), QEMU,
  the Python packages LiteX needs, and a static BusyBox for the initramfs.

## Licence

Apache-2.0; the kernel driver is GPL-2.0. See `LICENSE` and `NOTICE`.
