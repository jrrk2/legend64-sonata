#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# mkboot.py <out> <load address> <entry> <a1> <file>@<offset> ...: an image for the Sonata monitor that begins
# with a descriptor ("L64B", where the payload goes, where to enter, a1; hex) -- the payload is the files at
# their offsets from the load address.
import sys, struct
out, load, entry, a1 = sys.argv[1], int(sys.argv[2], 16), int(sys.argv[3], 16), int(sys.argv[4], 16)
p = bytearray()
for spec in sys.argv[5:]:
    f, off = spec.rsplit('@', 1); off = int(off, 16); d = open(f, 'rb').read()
    if len(p) < off + len(d): p.extend(bytes(off + len(d) - len(p)))
    p[off:off + len(d)] = d
open(out, 'wb').write(b'L64B' + struct.pack('<III', load, entry, a1) + p)
print(out, 16 + len(p), 'bytes')
