#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Dropbear, the small SSH server, for the Sonata's root filesystem (SSH=1 ./build-rootfs-sonata.sh installs it):
# OpenSSH's server works there but each login holds about 3 MiB of the 8 and is killed for lack of memory.
# The source is not in the repository: tools-src/dropbear-dl/dropbear-$VER.tar.bz2, from
# https://matt.ucc.asn.au/dropbear/releases, checked here against the SHA-256 buildroot records for it.
# Results: out/dropbear/dropbearmulti (the server and scp in one program, for the board: dynamic, libc only;
#          logins by key only: the cross compiler has no crypt() for passwords)
#          out/dropbear/dropbearkey-host (makes the host key on this machine)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
VER=2026.94; SHA=e098034a843699200c8c977a991fff73159735bf795d5f72ef672c41a6b1ae81
tar=$here/tools-src/dropbear-dl/dropbear-$VER.tar.bz2
echo "$SHA  $tar" | sha256sum -c - > /dev/null
T=${LINUX_MAIN:-/home/jonathan/riscv/linux}/tools/root
export PATH=$T/usr/bin:$PATH LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu
b=$here/kernel/build-dropbear; rm -rf "$b"; mkdir -p "$b/target" "$b/host" "$here/out/dropbear"
opts=(--disable-zlib --disable-wtmp --disable-lastlog --disable-utmp --disable-utmpx --disable-wtmpx --disable-pututline
      --disable-pututxline --disable-syslog --disable-pam)
for w in target host; do tar -xjf "$tar" -C "$b/$w" --strip-components=1; done
# files go by sftp with Debian's own sftp-server (a present-day scp speaks sftp); nothing forwarded; the tools' path
cat > "$b/target/localoptions.h" <<'H'
#define SFTPSERVER_PATH "/usr/lib/openssh/sftp-server"
#define DEFAULT_PATH "/usr/bin:/usr/sbin"
#define DEFAULT_ROOT_PATH "/usr/bin:/usr/sbin"
#define DROPBEAR_X11FWD 0
#define DROPBEAR_SVR_AGENTFWD 0
#define DROPBEAR_SVR_LOCALTCPFWD 0
#define DROPBEAR_SVR_REMOTETCPFWD 0
#define DROPBEAR_SVR_LOCALSTREAMFWD 0
#define DROPBEAR_SMALL_CODE 1
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define MAX_UNAUTH_CLIENTS 2
H
# the byte swaps GCC leaves as calls: this compiler's libgcc has them as rev8 (Zbb). Ours are linked first; at -O0,
# or GCC sees a byte swap in them and makes them call themselves.
cat > "$b/bswap.c" <<'C'
unsigned int __bswapsi2(unsigned int x) { unsigned int r = 0; for (int i = 0; i < 4; i++) { r = r << 8 | (x & 255); x >>= 8; } return r; }
unsigned long __bswapdi2(unsigned long x) { unsigned long r = 0; for (int i = 0; i < 8; i++) { r = r << 8 | (x & 255); x >>= 8; } return r; }
/* 128 by 128 bits, unsigned (the big-number code's digit division): libgcc's has Zba and Zcb in it. Bit by bit,
   in 64-bit halves so that nothing here calls libgcc in its turn. */
typedef unsigned long u64;
unsigned __int128 __udivti3(unsigned __int128 n, unsigned __int128 d) {
  u64 nh = (u64)(n >> 64), nl = (u64)n, dh = (u64)(d >> 64), dl = (u64)d, qh = 0, ql = 0, rh = 0, rl = 0;
  for (int i = 127; i >= 0; i--) {
    u64 bit = i >= 64 ? (nh >> (i - 64)) & 1 : (nl >> i) & 1;
    rh = rh << 1 | rl >> 63; rl = rl << 1 | bit;
    if (rh > dh || (rh == dh && rl >= dl)) {
      u64 t = rl - dl; rh = rh - dh - (rl < dl); rl = t;
      if (i >= 64) qh |= 1UL << (i - 64); else ql |= 1UL << i;
    }
  }
  return (unsigned __int128)qh << 64 | ql;
}
C
riscv64-linux-gnu-gcc --sysroot=$T -march=rv64gc -mabi=lp64d -O0 -fPIE -c -o "$b/bswap.o" "$b/bswap.c"
(cd "$b/target" && ./configure --host=riscv64-linux-gnu "${opts[@]}" CC="riscv64-linux-gnu-gcc --sysroot=$T -march=rv64gc -mabi=lp64d" LIBS="$b/bswap.o" \
    CFLAGS="-O2 -march=rv64gc -mabi=lp64d" > configure.log 2>&1 && make -j8 PROGRAMS="dropbear scp" MULTI=1 > make.log 2>&1)
riscv64-linux-gnu-strip -o "$here/out/dropbear/dropbearmulti" "$b/target/dropbearmulti"
(cd "$b/host" && env -u LD_LIBRARY_PATH PATH=/usr/bin:/bin ./configure "${opts[@]}" > configure.log 2>&1 && env -u LD_LIBRARY_PATH PATH=/usr/bin:/bin make -j8 PROGRAMS=dropbearkey > make.log 2>&1)
cp "$b/host/dropbearkey" "$here/out/dropbear/dropbearkey-host"
ls -l "$here/out/dropbear/"; riscv64-linux-gnu-readelf -d "$here/out/dropbear/dropbearmulti" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/  needs \1/p'
# This compiler's default is RVA23 (Zba, Zbb, vectors...), which the legend64 core does not have: -march is in CC
# above so that every part gets it, and nothing of those extensions may be in the result (an illegal instruction
# on the board otherwise). Its static libc and its libgcc are RVA23 too: never link statically with it for this
# machine, and -O2 not -Os here, because at -Os the byte swaps become calls to libgcc (rev8 inside).
bad=$(riscv64-linux-gnu-objdump -d -M no-aliases "$here/out/dropbear/dropbearmulti" | awk 'NF >= 3 {print $3}' | grep -cE '^(.*\.uw|bseti?|bclri?|bexti?|binvi?|c\.lbu|c\.lhu?|c\.s[bh]|c\.[sz]ext\..*|c\.not|c\.mul|cbo\..*|czero\..*|fli\..*|fround.*|fminm.*|fmaxm.*|rev8|clzw?|ctzw?|cpopw?|sext\.[bh]|zext\.h|andn|orn|xnor|minu?|maxu?|rolw?|rorw?|roriw?|orc\.b|sh[123]add|v[a-z0-9.]+|\.insn|\.word|\.2byte|\.4byte)$' || true)
[ "$bad" = 0 ] || { echo "dropbearmulti has $bad instructions outside rv64gc" >&2; exit 1; }
echo "dropbearmulti: rv64gc only"
