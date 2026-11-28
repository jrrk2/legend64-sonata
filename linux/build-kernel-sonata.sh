#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The kernel for legend64 on the Sonata (8 MiB): mainline source as build-kernel.sh uses it (read from the main
# checkout's linux/kernel/src, never written), config = allnoconfig + kernel/sonata.fragment, the busybox initramfs
# built into the image. Out of tree in kernel/build-sonata; result out/Image-sonata.
#   NET=1: with Ethernet (the KSZ8851 on SPI); see below
#   LINUX_MAIN: the linux/ directory that holds kernel/src, and tools/root and initramfs/root if there are such
#               (default: this one). The kernel source is fetched from kernel.org into it if it is not there; the
#               compiler is tools/root's if that exists, else the riscv64-linux-gnu-gcc in PATH.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
main=${LINUX_MAIN:-$here}
KVER=6.18.64; JOBS=${JOBS:-8}
if [ ! -d "$main/kernel/src/linux-$KVER" ]; then      # as build-kernel.sh fetches it
    KSHA=020d45510c539972e6f14c5c71566878d3b7ef56fb082b3e09134f2ebaade562   # from kernel.org sha256sums.asc
    mkdir -p "$main/dl" "$main/kernel/src"; tarball=$main/dl/linux-$KVER.tar.xz
    [ -f "$tarball" ] || curl -fL -o "$tarball" "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$KVER.tar.xz"
    echo "$KSHA  $tarball" | sha256sum -c -
    tar -C "$main/kernel/src" -xf "$tarball"
fi
# XIP=1: the execute-in-place kernel (kernel/sonata-xip.fragment added; result out/xipImage-sonata)
x=${XIP:+-xip}; [ "${ROOT:-}" = cramfs ] && x=$x-cramfs
# NET=1: Ethernet (kernel/sonata-net.fragment, kernel/patches/sonata-net.patch and the drivers in drivers/sonata-net/);
# results and build directory carry -net
n=${NET:+-net}
# FB=1: the LCD as /dev/fb0 (kernel/sonata-fb.fragment: simple-framebuffer on the frame buffer the hardware shows);
# FBCON=1 (implies FB=1): a text console on it as well (kernel/sonata-fbcon.fragment). Results and build directory
# carry -fb or -fbcon; nothing is patched
fb=${FB:+-fb}; [ -n "${FBCON:-}" ] && fb=-fbcon
# NFS=1 (with NET=1): the NFS client, version 3 (kernel/sonata-nfs.fragment); results and build directory carry -nfs
nf=${NFS:+-nfs}
# SYSTEMD=1: what systemd needs to start from a root on the SD card (kernel/sonata-systemd.fragment: cgroups, inotify,
# file handles, autofs ...); results and build directory carry -systemd
sy=${SYSTEMD:+-systemd}; nf=$nf$sy
# LEGEND_ETH=1 (with NET=1): also the driver of the SoC's own Ethernet front end, legend_eth (kernel/patches/
# legend-eth.patch, as the VC707's kernel has it), which on the Sonata has the KSZ8851 as its MAC through
# legend_ksz8851; the device tree says which of the two drivers gets the chip. Results and build directory carry -le
le=${LEGEND_ETH:+-le}; n=$n$le
# DEVMEM=1: /dev/mem (to look at device registers from the shell with dd); results and build directory carry -devmem
dm=${DEVMEM:+-devmem}; nf=$nf$dm
# SD=1: the microSD slot (kernel/sonata-sd.fragment: LiteX's SD host, mmcblk0) with the filesystems SDFS names
# (default "ext4 vfat": kernel/sonata-sd-ext4.fragment, kernel/sonata-sd-vfat.fragment; SDFS=none: neither).
# Results and build directory carry -sd, and the filesystems when they are not the default; nothing is patched
sd=${SD:+-sd}; sdfs=${SDFS-ext4 vfat}; [ "$sdfs" = none ] && sdfs=
[ -n "$sd" ] && [ "$sdfs" != "ext4 vfat" ] && sd=$sd$(printf -- '-%s' ${sdfs:-nofs})
fb=$fb$sd
src=$main/kernel/src/linux-$KVER; build=$here/kernel/build-sonata$x$n$fb$nf
patches=(); [ -n "$x" ] && patches+=("$here/kernel/patches/sonata-xip.patch"); [ -n "$n" ] && patches+=("$here/kernel/patches/sonata-net.patch")
# legend_eth: kernel/patches/legend-eth.patch on a pristine source; a source that has it already (the VC707's
# build-kernel.sh applies it to the shared tree) gets only this checkout's driver/legend_eth.c in the copy
le_src=$here/drivers/legend_eth.c; le_dst=drivers/net/ethernet/legend/legend_eth.c
[ -n "$le" ] && { [ -f "$src/$le_dst" ] || patches+=("$here/kernel/patches/legend-eth.patch"); }
if [ ${#patches[@]} -gt 0 ]; then
    # mainline does not run in place in 8 MiB as it is (kernel/patches/sonata-xip.patch), and has no driver for the
    # Ethernet's SPI host: the patches are applied to, and the drivers copied into, a copy of the source made of
    # hard links (every changed file is written anew, so the shared tree is not touched)
    psrc=$here/kernel/src-sonata$n/linux-$KVER; stamp=$build.src-stamp; mkdir -p "$(dirname "$build")"
    { cat "${patches[@]}"; [ -n "$n" ] && (cd "$here/drivers/sonata-net" && find . -type f | LC_ALL=C sort | xargs sha256sum); [ -n "$le" ] && sha256sum "$le_src"; true; } > "$stamp.new"
    if [ ! -f "$psrc/.sonata.applied" ] || ! cmp -s "$stamp.new" "$psrc/.sonata.applied"; then
        rm -rf "$psrc"; mkdir -p "$(dirname "$psrc")"; cp -al "$src" "$psrc"
        for pf in "${patches[@]}"; do
            # (the path is the first word after "+++ b/"; a file the patch creates is not in the source)
            for f in $(grep '^+++ b/' "$pf" | awk '{print substr($2, 3)}'); do
                [ -e "$src/$f" ] && cp --remove-destination "$src/$f" "$psrc/$f"
            done
            patch -d "$psrc" -p1 --no-backup-if-mismatch < "$pf"
        done
        if [ -n "$n" ]; then
            (cd "$here/drivers/sonata-net" && find . -type f) | while read -r f; do
                mkdir -p "$psrc/$(dirname "$f")"; cp --remove-destination "$here/drivers/sonata-net/$f" "$psrc/$f"
            done
        fi
        [ -n "$le" ] && cp --remove-destination "$le_src" "$psrc/$le_dst"
        cp "$stamp.new" "$psrc/.sonata.applied"
    fi
    rm -f "$stamp.new"
    src=$psrc
fi
if [ -d "$main/tools/root" ]; then
  export PATH=$main/tools/root/usr/bin:$PATH
  export LD_LIBRARY_PATH=$main/tools/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
fi
mkdir -p "$build" "$here/out"
# the initramfs: the bring-up one, with an init that does not try the network
# (not with ROOT=cramfs, where the root is in the flash; it needs initramfs/root, which build-initramfs.sh makes)
if [ "${ROOT:-}" != cramfs ]; then
root=$build/initramfs-root; rm -rf "$root"; cp -a "$main/initramfs/root" "$root"
install -m 755 "$here/initramfs/init-sonata" "$root/init"; echo sonata > "$root/etc/hostname"
install -m 755 "$here/initramfs/fbtest" "$root/bin/fbtest"
(cd "$root" && find . | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0) > "$build/initramfs.cpio"
fi
sed "s|@INITRAMFS@|$build/initramfs.cpio|" "$here/kernel/sonata.fragment" > "$build/fragment"
[ -n "${XIP:-}" ] && cat "$here/kernel/sonata-xip.fragment" >> "$build/fragment"
# ROOT=cramfs (with XIP=1): no initramfs; the root is a cramfs in the flash (kernel/sonata-cramfs.fragment)
if [ "${ROOT:-}" = cramfs ]; then
    grep -v "INITRAMFS\|BLK_DEV_INITRD\|RD_GZIP" "$build/fragment" > "$build/fragment.n" && mv "$build/fragment.n" "$build/fragment"
    cat "$here/kernel/sonata-cramfs.fragment" >> "$build/fragment"
fi
[ -n "$n" ] && cat "$here/kernel/sonata-net.fragment" >> "$build/fragment"
[ -n "$le" ] && echo "CONFIG_LEGEND_ETH=y" >> "$build/fragment"
[ -n "$dm" ] && printf 'CONFIG_DEVMEM=y\n# CONFIG_STRICT_DEVMEM is not set\n' >> "$build/fragment"
[ -n "${FB:-}${FBCON:-}" ] && cat "$here/kernel/sonata-fb.fragment" >> "$build/fragment"
[ -n "${FBCON:-}" ] && cat "$here/kernel/sonata-fbcon.fragment" >> "$build/fragment"
if [ -n "$sd" ]; then
    cat "$here/kernel/sonata-sd.fragment" >> "$build/fragment"
    for f in $sdfs; do cat "$here/kernel/sonata-sd-$f.fragment" >> "$build/fragment"; done
fi
[ -n "${NFS:-}" ] && cat "$here/kernel/sonata-nfs.fragment" >> "$build/fragment"
[ -n "$sy" ] && cat "$here/kernel/sonata-systemd.fragment" >> "$build/fragment"
# The kernel in place with the network in it does not link with this binutils (2.46) as it is: "relocation truncated
# to fit: R_RISCV_RVC_JUMP" -- a tail call the linker had shortened to a two-byte jump ends up out of its reach.
# Compiled without linker relaxation it links (the text, which is in the flash, grows by a few per cent).
norelax=(); [ -n "$x" ] && [ -n "$n" ] && norelax=(KCFLAGS=-mno-relax KAFLAGS=-mno-relax)
mk() { make -C "$src" O="$build" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- "${norelax[@]}" "$@"; }
mk KCONFIG_ALLCONFIG="$build/fragment" allnoconfig > /dev/null
img=Image; [ -n "${XIP:-}" ] && img=xipImage
mk -j"$JOBS" $img
v=${x#-xip}$n$fb$nf; cp "$build/arch/riscv/boot/$img" "$here/out/$img-sonata$v"; cp "$build/.config" "$here/out/kernel-sonata$x$n$fb$nf.config"
# What goes into the flash for the kernel that runs in place: the image, and a second copy of its initialised data
# where the data is LINKED (the image's start plus the distance from _start to _sdata). Before the MMU is on the
# kernel reads some variables at their linked distance from the code it is running in the flash (not all are
# wrapped in XIP_FIXUP: pgtable_l4_enabled is not) -- erased flash there reads as all ones and it stops in setup_vm.
if [ -n "$x" ]; then
    python3 - "$build/vmlinux" "$here/out/$img-sonata$v" "$here/out/$img-sonata$v.flash" <<'PY'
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
echo "kernel: $(strings "$here/out/$img-sonata$v" | grep -m1 '^Linux version')"
ls -l "$here/out/$img-sonata$v"
riscv64-linux-gnu-size "$build/vmlinux"
echo "in memory from 0x80200000: $(riscv64-linux-gnu-nm "$build/vmlinux" | awk '/ _start$/{s=$1} / _end$/{e=$1} END{printf "%d KiB", (strtonum("0x" e)-strtonum("0x" s))/1024}')"
