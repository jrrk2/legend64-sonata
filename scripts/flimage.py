#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# flimage.py <out.hex> <boot image> [<file>@<flash offset> ...]: the serial flash as the monitor leaves it -- the
# boot image under its header ('W': header in the first page, the image from 0x1000) and further files as they
# are at their offsets ('K' puts the kernel at 0x200000) -- one byte a line, for the flash model ($readmemh).
import sys, struct
d = open(sys.argv[2], 'rb').read()
f = bytearray(b'\xff' * (0x1000 + len(d)))
f[0:12] = struct.pack('<III', 0x5334364c, len(d), sum(d) & 0xffffffff)
f[0x1000:] = d
for spec in sys.argv[3:]:
    n, off = spec.rsplit('@', 1); off = int(off, 16); x = open(n, 'rb').read()
    if len(f) < off + len(x): f.extend(b'\xff' * (off + len(x) - len(f)))
    f[off:off + len(x)] = x
open(sys.argv[1], 'w').write(''.join('%02x\n' % b for b in f))
