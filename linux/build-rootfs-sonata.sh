#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The Sonata's root filesystem: programs and libraries taken as they are from the Debian trixie riscv64 root
# that the VC707 boots over NFS (DEBROOT, default /srv/nfs/fable64), with the shared libraries they need, to be
# stored uncompressed in a cramfs in the flash and executed in place. Result: the tree out/rootfs-sonata.
#   PROGS: the programs wanted (paths in the Debian root); default below.  NET=1 adds ip and ping.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
deb=${DEBROOT:-/srv/nfs/fable64}
main=${LINUX_MAIN:-$here}       # (its tools/root has riscv64-linux-gnu-readelf; else the one in PATH)
[ -d "$main/tools/root" ] && export PATH=$main/tools/root/usr/bin:$PATH LD_LIBRARY_PATH=$main/tools/root/usr/lib/x86_64-linux-gnu
PROGS=${PROGS:-usr/bin/bash usr/bin/dash usr/bin/ls usr/bin/cat usr/bin/cp usr/bin/mv usr/bin/rm usr/bin/mkdir usr/bin/ln
  usr/bin/echo usr/bin/sleep usr/bin/uname usr/bin/df usr/bin/free usr/bin/ps usr/bin/top usr/bin/dmesg usr/bin/mount
  usr/bin/umount usr/bin/grep usr/bin/sed usr/bin/head usr/bin/tail usr/bin/wc usr/bin/sort usr/bin/date usr/bin/stty
  usr/bin/setsid usr/bin/less usr/bin/nano usr/bin/hostname usr/bin/env usr/bin/true usr/bin/false usr/bin/test
  usr/bin/md5sum usr/bin/od usr/bin/dd usr/bin/sync usr/bin/kill usr/bin/id usr/bin/pwd usr/bin/touch usr/bin/chmod}
# NET=1: what configures an address and pings (iproute2's ip, ping), for a kernel built with NET=1
[ -n "${NET:-}" ] && PROGS="$PROGS usr/bin/ip usr/bin/ping"
# SSH=1: an SSH server, started by init: Dropbear (./build-dropbear-sonata.sh first), with Debian's sftp-server so
# that scp and sftp work. Root logs in with a key of AUTHKEYS (default: this user's public keys and any authkey-*.pub in
# out/sonata-hostkeys); there are no passwords. The host key is made once on this machine and kept in
# out/sonata-hostkeys (not in the repository), so the board is the same host after every rewrite of the flash.
# (Debian's OpenSSH server ran here too, but a login held about 3 MiB of the 8 and was killed for lack of memory.)
# Debian's own dropbear (package dropbear-bin in the Debian root) is used if it is there -- built for this machine's
# instruction set, with passwords -- else the one build-dropbear-sonata.sh makes (keys only).
debdb=; [ -n "${SSH:-}" ] && [ -x "$deb/usr/sbin/dropbear" ] && debdb=1
[ -n "${SSH:-}" ] && PROGS="$PROGS usr/lib/openssh/sftp-server usr/lib/sftp-server"
[ -n "$debdb" ] && PROGS="$PROGS usr/sbin/dropbear"
# SD=1: for a kernel built with SD=1 -- cmp, to compare what was written with what is read (mount, umount, dd,
# md5sum are there already). No mkfs, fsck or fdisk: a card is partitioned and formatted where there is memory
# for it (e2fsck needs more than this system has; the Debian root has no dosfstools). /etc/motd says how to use it.
# and the tools for a swap partition, for looking at the card and for making a filesystem on it: mkswap, swapon,
# swapoff, blkid, fdisk, mkfs.ext4 (e2fsck does not fit beside them in the 24 MiB: run it from NFS or on another machine)
[ -n "${SD:-}" ] && PROGS="$PROGS usr/bin/cmp usr/sbin/mkswap usr/sbin/swapon usr/sbin/swapoff usr/sbin/blkid usr/sbin/fdisk usr/sbin/mkfs.ext4"
root=$here/out/rootfs-sonata; rm -rf "$root"
mkdir -p "$root"/{usr/bin,usr/sbin,usr/lib/riscv64-linux-gnu,etc,proc,sys,dev,tmp,run,root,mnt,var}
ln -s usr/bin "$root/bin"; ln -s usr/sbin "$root/sbin"; ln -s usr/lib "$root/lib"
declare -A seen
need() {                                   # a file of the Debian root, and the libraries it names, recursively
  local f=$1 real; [ -n "${seen[$f]:-}" ] && return; seen[$f]=1
  [ -e "$deb/$f" ] || { echo "missing in the Debian root: $f" >&2; return; }
  real=$(realpath --relative-to="$deb" "$deb/$f"); mkdir -p "$root/$(dirname "$real")"
  cp -a --no-preserve=ownership "$deb/$real" "$root/$real"
  [ "$real" != "$f" ] && { mkdir -p "$root/$(dirname "$f")"; ln -sf "$(realpath --relative-to="$(dirname "$deb/$f")" "$deb/$real")" "$root/$f"; }
  riscv64-linux-gnu-readelf -d "$deb/$real" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | while read -r l; do echo "$l"; done > /tmp/.need.$$ || true
  local l; for l in $(cat /tmp/.need.$$); do
    for d in usr/lib/riscv64-linux-gnu usr/lib; do [ -e "$deb/$d/$l" ] && { need "$d/$l"; break; }; done
  done
  local interp; interp=$(riscv64-linux-gnu-readelf -l "$deb/$real" 2>/dev/null | sed -n 's/.*interpreter: \(.*\)\]/\1/p'); [ -n "$interp" ] && need "${interp#/}" || true
}
for p in $PROGS; do need "$p"; done
rm -f /tmp/.need.$$
# the benchmarks the VC707 runs, if they are there (BENCH: which)
for b in ${BENCH-coremark dhrystone whetstone}; do [ -e "$deb/home/jonathan/bench/$b" ] && { cp "$deb/home/jonathan/bench/$b" "$root/usr/bin/$b"; for l in $(riscv64-linux-gnu-readelf -d "$root/usr/bin/$b" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do need "usr/lib/riscv64-linux-gnu/$l"; done; }; done
install -m 755 "$here/initramfs/init-sonata-cramfs" "$root/init"
sed "1s|.*|#!/bin/bash|" "$here/initramfs/fbtest" > "$root/usr/bin/fbtest"; chmod 755 "$root/usr/bin/fbtest"   # (this root has no /bin/sh)
echo sonata > "$root/etc/hostname"
printf 'root::0:0:root:/root:/bin/bash\n' > "$root/etc/passwd"; printf 'root:x:0:\nnogroup:x:65534:\n' > "$root/etc/group"
if [ -n "${SSH:-}" ]; then
  keys=$here/out/sonata-hostkeys; mkdir -p "$keys" "$root/etc/dropbear" "$root/root/.ssh"
  [ -f "$keys/dropbear_ed25519_host_key" ] || python3 "$here/../scripts/mkdropbearkey.py" "$keys/dropbear_ed25519_host_key"
  install -m 600 "$keys/dropbear_ed25519_host_key" "$root/etc/dropbear/"
  if [ -z "$debdb" ]; then
    install -m 755 "$here/out/dropbear/dropbearmulti" "$root/usr/sbin/dropbearmulti"
    ln -s dropbearmulti "$root/usr/sbin/dropbear"; ln -s ../sbin/dropbearmulti "$root/usr/bin/scp"
  fi
  cat ${AUTHKEYS:-$HOME/.ssh/id_ed25519.pub $HOME/.ssh/id_rsa.pub "$keys"/authkey-*.pub} > "$root/root/.ssh/authorized_keys" 2>/dev/null || true
  chmod 755 "$root/root"; chmod 700 "$root/root/.ssh"; chmod 600 "$root/root/.ssh/authorized_keys"   # (Dropbear looks)
  echo /bin/bash > "$root/etc/shells"                    # (and wants the login shell listed)
fi
printf 'export PATH=/usr/bin:/usr/sbin\nexport HOME=/root TERM=vt100 PS1="sonata:\\w# "\n' > "$root/etc/profile"
[ -n "${SD:-}" ] && install -m 644 "$here/initramfs/motd-sonata-sd" "$root/etc/motd"
echo "rootfs: $(du -sh "$root" | cut -f1), $(find "$root" -type f | wc -l) files; largest:"; find "$root" -type f -printf '%s %P\n' | sort -rn | head -6
