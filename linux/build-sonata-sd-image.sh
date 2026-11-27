#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Boot images for the Sonata with the microSD slot (SD=1 kernels; a bitstream with the SD host: legend_sd.sv).
#   default:  the image for the monitor's serial loader and for the simulation (+hrload) -- the RAM kernel with
#             the busybox initramfs (SD=1 ./build-kernel-sonata.sh -> out/Image-sonata-sd): OpenSBI at 0, the
#             device tree (-DSONATA_SD) at 0x1f0000, the kernel at 0x200000. Result: out/sonata-sd-boot.img
#   FLASH=1:  the boot image ('W', or sonata_net.py) of the system that lives in the flash -- the kernel that
#             executes in place with the cramfs root, the network, the LCD and the card
#             (XIP=1 ROOT=cramfs NET=1 FB=1 SD=1 ./build-kernel-sonata.sh -> out/xipImage-sonata-cramfs-net-fb-sd.flash):
#             OpenSBI and the device tree (-DSONATA_NET -DSONATA_FB -DSONATA_SD) at the top of memory.
#             Result: out/sonata-cramfs-net-fb-sd-boot.img
#   OPENSBI:  fw_jump for the RAM kernel (default out/fw_jump-sonata.bin) or, with FLASH=1, for the kernel in
#             place (default out/fw_jump-sonata-xip.bin)
#   BOOTARGS: the kernel command line (default: the device tree's; the initramfs's init takes sdtest=<block>,<n>
#             and sdfs=1 from it: see initramfs/init-sonata -- they WRITE the card)
#   DTS_DEFS: more -D for the device tree (the simulation: -DTIMEBASE_HZ=...)
# NEVER start a kernel with the SD host in its device tree on a bitstream without it: there its addresses are the
# LCD's register, and before the LCD was added they were further copies of the flash's SPI registers.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=${TOOLS_ROOT:-}; dtc=dtc; [ -n "$T" ] && [ -x "$T/usr/bin/dtc" ] && dtc="env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc"   # (TOOLS_ROOT's, else the one in PATH)
dtb() { cpp -nostdinc -undef -x assembler-with-cpp -P "${args[@]}" ${DTS_DEFS:-} "$here/dts/legend64-sonata.dts" \
          | $dtc -I dts -O dtb -o "$1" -; }
args=(-DSONATA_SD)
if [ -n "${FLASH:-}" ]; then
    args+=(-DSONATA_NET -DSONATA_FB -DBOOTARGS="\"${BOOTARGS:-console=ttyS0,115200 earlycon root=mtd:rootfs rootfstype=cramfs ro init=/init}\"")
    dtb "$here/out/legend64-sonata-cramfs-net-fb-sd.dtb"
    exec python3 "$here/../scripts/mkboot.py" "$here/out/sonata-cramfs-net-fb-sd-boot.img" 80770000 80780000 80770000 \
        "$here/out/legend64-sonata-cramfs-net-fb-sd.dtb@0" "${OPENSBI:-$here/out/fw_jump-sonata-xip.bin}@10000"
fi
[ -n "${BOOTARGS:-}" ] && args+=(-DBOOTARGS="\"$BOOTARGS\"")
dtb "$here/out/legend64-sonata-sd.dtb"
python3 - "${OPENSBI:-$here/out/fw_jump-sonata.bin}" "$here/out/legend64-sonata-sd.dtb" "${KERNEL:-$here/out/Image-sonata-sd}" "$here/out/sonata-sd-boot.img" <<'PY'
import sys
sbi, dtb, img = (open(f, 'rb').read() for f in sys.argv[1:4])
assert len(sbi) <= 0x1f0000 and len(dtb) <= 0x10000
out = sbi + bytes(0x1f0000 - len(sbi)) + dtb + bytes(0x10000 - len(dtb)) + img
open(sys.argv[4], 'wb').write(out)
print("%s: %d bytes (kernel %d)" % (sys.argv[4], len(out), len(img)))
PY
