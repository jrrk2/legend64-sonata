#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""mkcramfs_xip.py <directory> <image>: a cramfs image with nothing compressed.

Every file's blocks are stored as they are, page-aligned, and named by "direct, uncompressed" block pointers
(CRAMFS_FLAG_EXT_BLOCK_POINTERS; include/uapi/linux/cramfs_fs.h and fs/cramfs/inode.c of the kernel are the
format's definition). Mounted from a memory-mapped flash (CONFIG_CRAMFS_MTD), such files are mapped straight
from the flash when a program is run or a library loaded: their text is executed in place, and only what a
process writes is in RAM. Owner and group are root for everything; no device nodes (devtmpfs makes them).
"""
import os, stat, struct, sys, zlib

PAGE = 4096
UNCOMPRESSED, DIRECT = 1 << 31, 1 << 30
FLAGS = 0x1 | 0x2 | 0x800                 # fsid version 2, sorted directories, block pointer extensions

class Node:
    def __init__(self, path, name):
        st = os.lstat(path)
        self.name, self.mode, self.children, self.data = name.encode(), st.st_mode, [], b''
        if stat.S_ISDIR(st.st_mode):
            self.children = [Node(os.path.join(path, n), n) for n in sorted(os.listdir(path), key=lambda n: n.encode())]
        elif stat.S_ISLNK(st.st_mode):
            self.data = os.readlink(path).encode()
        elif stat.S_ISREG(st.st_mode):
            self.data = open(path, 'rb').read()
        else:
            raise SystemExit("not a file, directory or link: " + path)
        if len(self.data) >= 1 << 24: raise SystemExit("too large for cramfs (16 MiB): " + path)
        if len(self.name) > 252: raise SystemExit("name too long: " + path)
        self.offset = 0                   # of the children's inodes, or of the block pointers
    def namelen(self): return (len(self.name) + 3) // 4
    def inode_size(self): return 12 + 4 * self.namelen()
    def size(self): return sum(c.inode_size() for c in self.children) if self.children else len(self.data)
    def inode(self):
        assert self.offset % 4 == 0 and self.offset >> 2 < 1 << 26
        return struct.pack('<III', (self.mode & 0xffff), self.size(), self.namelen() | (self.offset >> 2) << 6) \
               + self.name.ljust(4 * self.namelen(), b'\0')

def build(top):
    root = Node(top, '')
    # the inodes: each directory's entries together, the root's straight after the superblock
    pos, queue, dirs = 76, [root], []
    while queue:
        d = queue.pop(0)
        if d.children:
            d.offset = pos; dirs.append(d)
            pos += sum(c.inode_size() for c in d.children)
            queue += [c for c in d.children if stat.S_ISDIR(c.mode)]
    # the data: each file's block pointers, then (page-aligned) its blocks
    files, nfiles = [], 1
    def walk(d):
        nonlocal nfiles
        for c in d.children:
            nfiles += 1
            if stat.S_ISDIR(c.mode): walk(c)
            elif c.data: files.append(c)
    walk(root)
    ptrs = pos
    for f in files:
        f.offset = ptrs; ptrs += 4 * ((len(f.data) + PAGE - 1) // PAGE)
    data = (ptrs + PAGE - 1) // PAGE * PAGE
    for f in files:
        f.data_at = data; data += (len(f.data) + PAGE - 1) // PAGE * PAGE
    img = bytearray(data)
    for d in dirs:
        p = d.offset
        for c in d.children:
            b = c.inode(); img[p:p + len(b)] = b; p += len(b)
    for f in files:
        n = (len(f.data) + PAGE - 1) // PAGE
        img[f.offset:f.offset + 4 * n] = b''.join(struct.pack('<I', (f.data_at + i * PAGE) >> 2 | UNCOMPRESSED | DIRECT) for i in range(n))
        img[f.data_at:f.data_at + len(f.data)] = f.data
    def superblock(crc):
        return struct.pack('<IIII16sIIII16s', 0x28cd3d45, len(img), FLAGS, 0, b'Compressed ROMFS', crc, 0, len(img) // PAGE, nfiles,
                           b'legend64-sonata'.ljust(16, b'\0')) + root.inode()
    img[0:76] = superblock(0)
    img[0:76] = superblock(zlib.crc32(bytes(img)) & 0xffffffff)
    return img, nfiles, len(files)

if __name__ == '__main__':
    img, n, nf = build(sys.argv[1])
    open(sys.argv[2], 'wb').write(img)
    print("%s: %d bytes, %d entries, %d files with data, nothing compressed" % (sys.argv[2], len(img), n, nf))
