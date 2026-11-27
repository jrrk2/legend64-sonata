#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# OpenSBI (third_party/opensbi, the "generic" platform) for the Sonata's kernel that executes in place:
# OpenSBI itself at the top of the 8 MiB of RAM (0x80780000), the device tree just below it (0x80770000), and
# the kernel entered in the flash at 0x60200000. Result: out/fw_jump-sonata-xip.bin.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
main=${LINUX_MAIN:-$here}; src=${OPENSBI_SRC:-$here/../third_party/opensbi}   # (the submodule, checked out)
[ -d "$main/tools/root" ] && export PATH=$main/tools/root/usr/bin:$PATH LD_LIBRARY_PATH=$main/tools/root/usr/lib/x86_64-linux-gnu
rm -rf "$here/opensbi-build-sonata-xip"; mkdir -p "$here/out"   # (a changed address is not noticed by its make)
make -C "$src" O="$here/opensbi-build-sonata-xip" PLATFORM=generic CROSS_COMPILE=riscv64-linux-gnu- \
     FW_PAYLOAD=n FW_DYNAMIC=n FW_TEXT_START=0x80780000 FW_JUMP_ADDR=0x60200000 FW_JUMP_FDT_ADDR=0x80770000 -j"${JOBS:-8}" > /dev/null
cp "$here/opensbi-build-sonata-xip/platform/generic/firmware/fw_jump.bin" "$here/out/fw_jump-sonata-xip.bin"
ls -l "$here/out/fw_jump-sonata-xip.bin"
