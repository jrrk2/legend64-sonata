#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The kernel for legend64 on the Sonata (8 MiB): mainline source as build-kernel.sh uses it (read from the main
# checkout's linux/kernel/src, never written), config = allnoconfig + kernel/sonata.fragment, the busybox initramfs
# built into the image. Out of tree in kernel/build-sonata; result out/Image-sonata.
#   LINUX_MAIN: the linux/ directory that holds kernel/src, tools/ and initramfs/root (default /home/jonathan/riscv/linux)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
main=${LINUX_MAIN:-/home/jonathan/riscv/linux}
KVER=6.18.64; JOBS=${JOBS:-8}
src=$main/kernel/src/linux-$KVER; build=$here/kernel/build-sonata
export PATH=$main/tools/root/usr/bin:$PATH
export LD_LIBRARY_PATH=$main/tools/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
mkdir -p "$build" "$here/out"
# the initramfs: the bring-up one, with an init that does not try the network
root=$build/initramfs-root; rm -rf "$root"; cp -a "$main/initramfs/root" "$root"
install -m 755 "$here/initramfs/init-sonata" "$root/init"; echo sonata > "$root/etc/hostname"
(cd "$root" && find . | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0) > "$build/initramfs.cpio"
sed "s|@INITRAMFS@|$build/initramfs.cpio|" "$here/kernel/sonata.fragment" > "$build/fragment"
mk() { make -C "$src" O="$build" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- "$@"; }
mk KCONFIG_ALLCONFIG="$build/fragment" allnoconfig > /dev/null
mk -j"$JOBS" Image
cp "$build/arch/riscv/boot/Image" "$here/out/Image-sonata"; cp "$build/.config" "$here/out/kernel-sonata.config"
echo "kernel: $(strings "$here/out/Image-sonata" | grep -m1 '^Linux version')"
ls -l "$here/out/Image-sonata"
riscv64-linux-gnu-size "$build/vmlinux"
echo "in memory from 0x80200000: $(riscv64-linux-gnu-nm "$build/vmlinux" | awk '/ _start$/{s=$1} / _end$/{e=$1} END{printf "%d KiB", (strtonum("0x" e)-strtonum("0x" s))/1024}')"
