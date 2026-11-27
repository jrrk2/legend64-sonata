#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The image that tries the Sonata's LCD under Linux WITHOUT the flash: the kernel with the frame buffer driver and
# the busybox initramfs (FB=1 ./build-kernel-sonata.sh -> out/Image-sonata-fb; FBCON=1 for the text console as
# well -> out/Image-sonata-fbcon), all in RAM: OpenSBI at 0, the device tree (with the frame buffer, -DSONATA_FB)
# at 0x1f0000, the kernel at 0x200000. It goes through the monitor's serial loader ('L', then 'g';
# fpga/scripts/sonata_boot.sh) and needs a bitstream that has the frame buffer. The init script draws eight
# colour bands across the LCD through /dev/fb0 (initramfs/fbtest), or with FBCON=1 the LCD shows the console.
# Result: out/sonata-fb-boot.img or out/sonata-fbcon-boot.img (and the .dtb of the same name).
#   FBCON=1: the kernel and the device tree with the text console
#   FLASH=1: instead, the boot image ('W') of the system that lives in the flash -- the kernel that executes in
#            place with the cramfs root and the network (XIP=1 ROOT=cramfs NET=1 FB=1 ./build-kernel-sonata.sh ->
#            out/xipImage-sonata-cramfs-net-fb.flash, written with 'K'): OpenSBI (OPENSBI default
#            out/fw_jump-sonata-xip.bin) and the device tree (-DSONATA_NET -DSONATA_FB) at the top of memory, as
#            scripts/mkboot.py lays them out. Result: out/sonata-cramfs-net-fb-boot.img (or -fbcon-). The root
#            filesystem in the flash need not be written again: without fbtest in it, see the end of this file.
#   OPENSBI: fw_jump built for the Sonata's RAM kernel (FW_JUMP_FDT_OFFSET=0x1f0000); default out/fw_jump-sonata.bin
#   BOOTARGS: the kernel command line (default: the device tree's)
#   DTS_DEFS: more -D for the device tree (the simulation and QEMU: -DTIMEBASE_HZ=...)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=${TOOLS_ROOT:-}; dtc=dtc; [ -n "$T" ] && [ -x "$T/usr/bin/dtc" ] && dtc="env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc"   # (TOOLS_ROOT's, else the one in PATH)
sbi=${OPENSBI:-$here/out/fw_jump-sonata.bin}
v=fb; args=(-DSONATA_FB); [ -n "${FBCON:-}" ] && { v=fbcon; args+=(-DSONATA_FBCON); }
if [ -n "${FLASH:-}" ]; then
    con=; [ $v = fbcon ] && con="console=tty0 "
    args+=(-DSONATA_NET -DBOOTARGS="\"${BOOTARGS:-${con}console=ttyS0,115200 earlycon root=mtd:rootfs rootfstype=cramfs ro init=/init}\"")
    cpp -nostdinc -undef -x assembler-with-cpp -P "${args[@]}" ${DTS_DEFS:-} "$here/dts/legend64-sonata.dts" \
      | $dtc -I dts -O dtb -o "$here/out/legend64-sonata-cramfs-net-$v.dtb" -
    exec python3 "$here/../scripts/mkboot.py" "$here/out/sonata-cramfs-net-$v-boot.img" 80770000 80780000 80770000 \
        "$here/out/legend64-sonata-cramfs-net-$v.dtb@0" "${OPENSBI:-$here/out/fw_jump-sonata-xip.bin}@10000"
fi
[ -n "${BOOTARGS:-}" ] && args+=(-DBOOTARGS="\"$BOOTARGS\"")
cpp -nostdinc -undef -x assembler-with-cpp -P "${args[@]}" ${DTS_DEFS:-} "$here/dts/legend64-sonata.dts" \
  | $dtc -I dts -O dtb -o "$here/out/legend64-sonata-$v.dtb" -
python3 - "$sbi" "$here/out/legend64-sonata-$v.dtb" "$here/out/Image-sonata-$v" "$here/out/sonata-$v-boot.img" <<'PY'
import sys
sbi, dtb, img = (open(f, 'rb').read() for f in sys.argv[1:4])
assert len(sbi) <= 0x1f0000 and len(dtb) <= 0x10000
out = sbi + bytes(0x1f0000 - len(sbi)) + dtb + bytes(0x10000 - len(dtb)) + img
open(sys.argv[4], 'wb').write(out)
print("%s: %d bytes (kernel %d)" % (sys.argv[4], len(out), len(img)))
PY
# Without fbtest in the root filesystem, at the shell (bash): all red, then noise
#   r=; for ((i=0;i<160;i++)); do r+='\000\370'; done; for ((i=0;i<128;i++)); do printf "$r"; done > /dev/fb0
#   cat /dev/urandom > /dev/fb0        (ends with "No space left on device" when the 40,960 bytes are written)
#   cat /sys/class/graphics/fb0/virtual_size /sys/class/graphics/fb0/bits_per_pixel
# NEVER start a kernel with the frame buffer in its device tree on a bitstream without it: there the frame
# buffer's addresses are further copies of the flash's SPI registers, and writing pixels sends bytes to the flash.
