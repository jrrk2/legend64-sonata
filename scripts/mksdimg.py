#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# mksdimg.py <out.img> [MiB (16)]: a small SD card image for the simulation (fpga/tb/tb_sonata.sv +sdimg=):
# an MBR; blocks 1..2047 filled with a pattern (what the tests read raw, and where they write); partition 1
# FAT16, 8 MiB, with HELLO.TXT; partition 2 ext4 to the end, with hello.txt. Needs mkfs.vfat and mke2fs
# (no root: the filesystems are made in files and copied in; the FAT file is put in by hand, there being no mtools).
import sys, os, struct, subprocess, tempfile, hashlib
out = sys.argv[1]; mib = int(sys.argv[2]) if len(sys.argv) > 2 else 16
SEC = 512; total = mib * 2048; p1 = (2048, 16384); p2 = (p1[0] + p1[1], total - p1[0] - p1[1])
img = bytearray(total * SEC)
for b in range(1, 2048):
    img[b * SEC:(b + 1) * SEC] = bytes(((i * 5 + b * 29 + 1) ^ (i >> 2)) & 255 for i in range(SEC))
def part(n, typ, start, size):
    img[446 + 16 * n:462 + 16 * n] = struct.pack('<B3sB3sII', 0, b'\xfe\xff\xff', typ, b'\xfe\xff\xff', start, size)
part(0, 0x06, *p1); part(1, 0x83, *p2); img[510:512] = b'\x55\xaa'
hello = b''.join(b'legend64 on Sonata: line %4d of the file on the card\n' % i for i in range(200))
with tempfile.TemporaryDirectory(dir=os.path.dirname(os.path.abspath(out))) as d:
    f = os.path.join(d, 'fat'); open(f, 'wb').write(bytes(p1[1] * SEC))
    subprocess.check_call(['/usr/sbin/mkfs.vfat', '-F', '16', '-s', '2', '-n', 'SONATA', '-i', '50a7cafe', f], stdout=subprocess.DEVNULL)
    fat = bytearray(open(f, 'rb').read())
    bps, spc, rsvd, nfat, nroot = struct.unpack_from('<HBHBH', fat, 11); spf = struct.unpack_from('<H', fat, 22)[0]
    root = (rsvd + nfat * spf) * bps; data = root + nroot * 32; csz = spc * bps
    n = -(-len(hello) // csz)
    for k in range(nfat):                                  # clusters 2 .. n+1, chained
        for c in range(n): struct.pack_into('<H', fat, (rsvd + k * spf) * bps + 2 * (2 + c), 0xffff if c == n - 1 else 3 + c)
    fat[data:data + len(hello)] = hello
    e = root
    while fat[e] not in (0, 0xe5): e += 32                 # (the volume label is the first entry)
    fat[e:e + 32] = struct.pack('<11sB10xHHHI', b'HELLO   TXT', 0x20, 0, 0x5b7b, 2, len(hello))
    img[p1[0] * SEC:(p1[0] + p1[1]) * SEC] = fat
    r = os.path.join(d, 'root'); os.mkdir(r); open(os.path.join(r, 'hello.txt'), 'wb').write(hello)
    f = os.path.join(d, 'ext'); open(f, 'wb').write(bytes(p2[1] * SEC))
    subprocess.check_call(['/usr/sbin/mke2fs', '-q', '-t', 'ext4', '-b', '1024', '-L', 'sonata', '-E', 'root_owner=0:0', '-d', r, f])
    img[p2[0] * SEC:(p2[0] + p2[1]) * SEC] = open(f, 'rb').read()
open(out, 'wb').write(img)
md = lambda a, n: hashlib.md5(img[a * SEC:(a + n) * SEC]).hexdigest()
print('%s: %d blocks; md5 of blocks 0+64 %s, 1000+300 %s, hello %s' % (out, total, md(0, 64), md(1000, 300), hashlib.md5(hello).hexdigest()))
