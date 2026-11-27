#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The picture the Sonata monitor draws on the LCD after reset (fpga/sw/monitor.c, lcd_screen), made here a second
time from its description, for the simulation to compare with what reaches the panel:
    lcd_expect.py <build id, 8 hex digits> <out.hex> [out.png]
out.hex: 160 x 128 lines of one RGB565 pixel (red in bits 15:11), row by row from the top left."""
import re, sys, pathlib
W, H = 160, 128
root = pathlib.Path(__file__).resolve().parent.parent
font = [[int(v, 16) for v in re.findall(r"0x([0-9a-f]{2})", row)]
        for row in re.findall(r"^\s*\{([^}]*)\}", (root / "fpga/sw/font8x8.h").read_text(), re.M)]
assert len(font) == 96
px = [[0] * W for _ in range(H)]
def text(x, y, s, fg):
    for ch in s:
        g = font[ord(ch) - 32]
        for r in range(8):
            for c in range(8):
                px[y + r][x + c] = fg if g[r] >> c & 1 else 0
        x += 8
build = sys.argv[1].lower()
text(4, 3, "legend64 on Sonata", 0xffff)
text(4, 13, "build " + build, 0x07ff)
bars = [0xffff, 0xffe0, 0x07ff, 0x07e0, 0xf81f, 0xf800, 0x001f, 0x0000]   # white yellow cyan green magenta red blue black
for y in range(24, 72):
    for x in range(W):
        px[y][x] = bars[x // 20]
for x in range(W):
    for y in range(74, 82): px[y][x] = (x * 32 // 160) << 11       # red, 32 steps
    for y in range(82, 90): px[y][x] = (x * 64 // 160) << 5        # green, 64 steps
    for y in range(90, 98): px[y][x] = x * 32 // 160               # blue
text(4, 101, "RED", 0xf800); text(36, 101, "GREEN", 0x07e0); text(84, 101, "BLUE", 0x001f)
text(4, 112, "160x128 RGB565", 0xffff)
for x in range(W): px[0][x] = px[H - 1][x] = 0xffff
for y in range(H): px[y][0] = px[y][W - 1] = 0xffff
pathlib.Path(sys.argv[2]).write_text("".join("%04x\n" % p for row in px for p in row))
if len(sys.argv) > 3:
    from PIL import Image
    im = Image.new("RGB", (W, H))
    im.putdata([((p >> 11) * 255 // 31, (p >> 5 & 63) * 255 // 63, (p & 31) * 255 // 31) for row in px for p in row])
    im.resize((4 * W, 4 * H), Image.NEAREST).save(sys.argv[3])
