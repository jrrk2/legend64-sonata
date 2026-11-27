#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""mkdropbearkey.py <file>: a new ed25519 host key in Dropbear's format, and <file>.pub in OpenSSH's.

Made with ssh-keygen (which every machine has) and rewritten: Dropbear's own dropbearkey in the Debian root is a
riscv64 program, and its key file is only  string "ssh-ed25519", string <32 bytes private, 32 bytes public>.
"""
import base64, os, struct, subprocess, sys, tempfile
out = sys.argv[1]
with tempfile.TemporaryDirectory() as d:
    k = os.path.join(d, "k")
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "root@sonata", "-f", k], check=True)
    pub = open(k + ".pub").read()
    b = base64.b64decode("".join(l for l in open(k).read().splitlines() if not l.startswith("-----")))
assert b.startswith(b"openssh-key-v1\0")
p = 15
def string():
    global p
    n, = struct.unpack_from(">I", b, p); p += 4 + n
    return b[p - n:p]
assert string() == b"none" and string() == b"none"      # cipher, kdf: not encrypted
string(); p += 4; string()                               # kdf options, number of keys (1), the public key
priv = string(); p = 8; b = priv                         # the private part: two check words, then the key
assert string() == b"ssh-ed25519"
string(); key = string()                                 # public (32), private and public (64)
assert len(key) == 64
with open(os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
    f.write(struct.pack(">I", 11) + b"ssh-ed25519" + struct.pack(">I", 64) + key)
open(out + ".pub", "w").write(pub)
