#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The image that tries the Sonata's Ethernet WITHOUT the flash: the kernel with the network in it and the busybox
# initramfs (NET=1 ./build-kernel-sonata.sh -> out/Image-sonata-net), all in RAM, as the first Sonata boot was:
# OpenSBI at 0, the device tree (with the SPI host and the KSZ8851, -DSONATA_NET) at 0x1f0000, the kernel at
# 0x200000. It goes through the monitor's serial loader ('L', then 'g'; fpga/scripts/sonata_boot.sh) and needs a
# bitstream that has the SPI host. Result: out/sonata-net-boot.img (and out/legend64-sonata-net.dtb).
#   OPENSBI: fw_jump built for the Sonata's RAM kernel (FW_JUMP_FDT_OFFSET=0x1f0000); default out/fw_jump-sonata.bin
#   BOOTARGS: the kernel command line (default: the device tree's)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=${TOOLS_ROOT:-}; dtc=dtc; [ -n "$T" ] && [ -x "$T/usr/bin/dtc" ] && dtc="env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc"   # (TOOLS_ROOT's, else the one in PATH)
sbi=${OPENSBI:-$here/out/fw_jump-sonata.bin}
# NETIP (and NETPING, comma separated): the init script brings eth0 up with that address and pings, by itself
[ -n "${NETIP:-}" ] && BOOTARGS="${BOOTARGS:-console=ttyS0,115200 earlycon rdinit=/init} netip=$NETIP${NETPING:+ netping=$NETPING}"
args=(-DSONATA_NET); [ -n "${BOOTARGS:-}" ] && args+=(-DBOOTARGS="\"$BOOTARGS\"")
cpp -nostdinc -undef -x assembler-with-cpp -P "${args[@]}" "$here/dts/legend64-sonata.dts" \
  | $dtc -I dts -O dtb -o "$here/out/legend64-sonata-net.dtb" -
python3 - "$sbi" "$here/out/legend64-sonata-net.dtb" "$here/out/Image-sonata-net" "$here/out/sonata-net-boot.img" <<'PY'
import sys
sbi, dtb, img = (open(f, 'rb').read() for f in sys.argv[1:4])
assert len(sbi) <= 0x1f0000 and len(dtb) <= 0x10000
out = sbi + bytes(0x1f0000 - len(sbi)) + dtb + bytes(0x10000 - len(dtb)) + img
open(sys.argv[4], 'wb').write(out)
print("%s: %d bytes (kernel %d)" % (sys.argv[4], len(out), len(img)))
PY
