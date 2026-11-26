#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# hrload.py <image> <out.hex>: a boot image as the HyperRAM model's memory ($readmemh, 16-bit words, byte 0 first on the bus)
import sys
d = open(sys.argv[1], 'rb').read()
if len(d) & 1: d += b'\0'
open(sys.argv[2], 'w').write(''.join('%02x%02x\n' % (d[i], d[i + 1]) for i in range(0, len(d), 2)))
