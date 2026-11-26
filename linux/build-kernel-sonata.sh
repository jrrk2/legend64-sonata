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
# XIP=1: the execute-in-place kernel (kernel/sonata-xip.fragment added; result out/xipImage-sonata)
x=${XIP:+-xip}
src=$main/kernel/src/linux-$KVER; build=$here/kernel/build-sonata$x
if [ -n "$x" ]; then
    # mainline does not run in place in 8 MiB as it is: kernel/patches/sonata-xip.patch, applied to a copy of the
    # source made of hard links (the patched files are written anew, so the shared tree is not touched)
    psrc=$here/kernel/src-sonata/linux-$KVER
    if [ ! -f "$psrc/.sonata-xip.applied" ] || ! cmp -s "$here/kernel/patches/sonata-xip.patch" "$psrc/.sonata-xip.applied"; then
        rm -rf "$psrc"; mkdir -p "$here/kernel/src-sonata"; cp -al "$src" "$psrc"
        for f in $(grep '^+++ b/' "$here/kernel/patches/sonata-xip.patch" | cut -c7-); do cp --remove-destination "$src/$f" "$psrc/$f"; done
        patch -d "$psrc" -p1 --no-backup-if-mismatch < "$here/kernel/patches/sonata-xip.patch"
        cp "$here/kernel/patches/sonata-xip.patch" "$psrc/.sonata-xip.applied"
    fi
    src=$psrc
fi
export PATH=$main/tools/root/usr/bin:$PATH
export LD_LIBRARY_PATH=$main/tools/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
mkdir -p "$build" "$here/out"
# the initramfs: the bring-up one, with an init that does not try the network
root=$build/initramfs-root; rm -rf "$root"; cp -a "$main/initramfs/root" "$root"
install -m 755 "$here/initramfs/init-sonata" "$root/init"; echo sonata > "$root/etc/hostname"
(cd "$root" && find . | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0) > "$build/initramfs.cpio"
sed "s|@INITRAMFS@|$build/initramfs.cpio|" "$here/kernel/sonata.fragment" > "$build/fragment"
[ -n "$x" ] && cat "$here/kernel/sonata-xip.fragment" >> "$build/fragment"
mk() { make -C "$src" O="$build" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- "$@"; }
mk KCONFIG_ALLCONFIG="$build/fragment" allnoconfig > /dev/null
img=Image; [ -n "$x" ] && img=xipImage
mk -j"$JOBS" $img
cp "$build/arch/riscv/boot/$img" "$here/out/$img-sonata"; cp "$build/.config" "$here/out/kernel-sonata$x.config"
# What goes into the flash for the kernel that runs in place: the image, and a second copy of its initialised data
# where the data is LINKED (the image's start plus the distance from _start to _sdata). Before the MMU is on the
# kernel reads some variables at their linked distance from the code it is running in the flash (not all are
# wrapped in XIP_FIXUP: pgtable_l4_enabled is not) -- erased flash there reads as all ones and it stops in setup_vm.
if [ -n "$x" ]; then
    python3 - "$build/vmlinux" "$here/out/$img-sonata" "$here/out/$img-sonata.flash" <<'PY'
import sys, subprocess
nm = dict((l.split()[2], int(l.split()[0], 16)) for l in subprocess.check_output(['riscv64-linux-gnu-nm', sys.argv[1]], text=True).splitlines() if len(l.split()) == 3)
img = open(sys.argv[2], 'rb').read()
data_off = nm['__data_loc'] - nm['_start']          # where the data lies in the image
linked   = nm['_sdata'] - nm['_start']              # where it is linked, from the start
data = img[data_off:]
assert linked >= len(img), (hex(linked), hex(len(img)))
out = bytearray(img) + bytes(linked - len(img)) + data
open(sys.argv[3], 'wb').write(out)
print("flash image: %d bytes (kernel %d, data copy %d at +0x%x)" % (len(out), len(img), len(data), linked))
PY
fi
echo "kernel: $(strings "$here/out/$img-sonata" | grep -m1 '^Linux version')"
ls -l "$here/out/$img-sonata"
riscv64-linux-gnu-size "$build/vmlinux"
echo "in memory from 0x80200000: $(riscv64-linux-gnu-nm "$build/vmlinux" | awk '/ _start$/{s=$1} / _end$/{e=$1} END{printf "%d KiB", (strtonum("0x" e)-strtonum("0x" s))/1024}')"
