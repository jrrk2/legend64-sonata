#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# flimage.py <boot image> <out.hex>: the serial flash as the monitor's 'W' leaves it (header in the first page,
# the image from 0x1000), one byte a line, for the flash model ($readmemh).
import sys, struct
d = open(sys.argv[1], 'rb').read()
f = bytearray(b'\xff' * (0x1000 + len(d)))
f[0:12] = struct.pack('<III', 0x5334364c, len(d), sum(d) & 0xffffffff)
f[0x1000:] = d
open(sys.argv[2], 'w').write(''.join('%02x\n' % b for b in f))
