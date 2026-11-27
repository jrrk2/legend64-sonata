#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The Sonata's boot monitor over the network: stop its autoboot, have it fetch files from the TFTP server
(192.168.1.176, directory legend64/) straight into the flash, or into memory to be started.

usage: sonata_net.py [--ip 192.168.1.240] [--tftp-dir /srv/tftp] <step> ...
  stop                      keep asking until the monitor answers (start this, then reset the board: the monitor
                            listens for two seconds before it starts what is in the flash) and hold it at its prompt
  kernel <file>             the kernel that executes in place, to the flash at 0x200000
  root <file>               the root filesystem, to the flash at 0x800000
  flash <file>@<hex>        any file to a flash address (a multiple of 64 KiB, not below 0x200000)
  bootimg <file>            the boot image (OpenSBI and the device tree, as scripts/mkboot.py makes it); write it last
  run <file>                a boot image to memory, and start it (nothing is written)
  erase                     erase the whole flash, as a new board has it (about two minutes)
  status                    what the monitor says of its last job
Each file is copied to <tftp-dir>/legend64/ first (unless it is already there) and the monitor fetches it from there,
64 KiB at a time, each piece erased for, programmed, read back and compared before the next is asked for.
Protocol: fpga/sw/monitor.c, udp_loader (port 6464): command 8 names the file; command 6 reports the job.
"""
import os, shutil, socket, struct, sys, time

args = sys.argv[1:]
ip, tftp_dir = "192.168.1.240", "/srv/tftp"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(0.25)
seq = 0

def call(cmd, addr=0, payload=b"", length=None, tries=40):
    global seq
    seq += 1
    pkt = struct.pack("<4sB3xIQI", b"FBL1", cmd, seq, addr, len(payload) if length is None else length) + payload
    for _ in range(tries):
        s.sendto(pkt, (ip, 6464))
        try:
            while True:
                r, _ = s.recvfrom(2048)
                if len(r) >= 24 and r[:4] == b"FBL1" and r[4] == (cmd | 0x80) and struct.unpack_from("<I", r, 8)[0] == seq:
                    return r[24:]
        except (socket.timeout, OSError):
            pass
    return None

def need(r, what):
    if r is None: sys.exit(f"no answer from the monitor at {ip} ({what}); is it at its prompt? ('stop', then reset the board)")
    return r

def job(path, addr, flags, what):
    if path is None: name, size = "-", 32 << 20          # (erase: no file)
    else:
        name = "legend64/" + os.path.basename(path)
        dst = os.path.join(tftp_dir, name)
        if os.path.abspath(path) != os.path.abspath(dst): shutil.copyfile(path, dst)
        os.chmod(dst, 0o644)
        size = os.path.getsize(dst)
    need(call(8, addr, name.encode() + b"\0", length=flags), what)
    t0 = time.time()
    while True:
        time.sleep(0.5)
        r = need(call(6, tries=240), what)
        state, done, _, _ = struct.unpack("<4I", r[:16])
        print(f"\r{what}: {done} of {size} bytes, {time.time() - t0:.0f} s ", end="", flush=True)
        if state != 1: break
    print()
    if state != 2: sys.exit(f"{what}: FAILED (the serial console says why)")
    dt = time.time() - t0
    if path is None: print(f"{what}: done in {dt:.0f} s"); return
    print(f"{what}: {os.path.basename(path)}, {size} bytes in {dt:.0f} s ({size / dt / 1024:.0f} KiB/s)" +
          ("" if flags & 2 else ", read back and compared"))

while args:
    a = args.pop(0)
    if a == "--ip": ip = args.pop(0)
    elif a == "--tftp-dir": tftp_dir = args.pop(0)
    elif a == "stop":
        print(f"asking {ip} to stay at its prompt (reset the board now if it is running something) ...", flush=True)
        t0 = time.time()
        while call(1, 0x80000000, tries=1) is None:          # (a load of no bytes: it cancels the autoboot)
            if time.time() - t0 > 120: sys.exit("no answer in two minutes")
        print("the monitor is at its prompt")
    elif a == "kernel": job(args.pop(0), 0x200000, 0, "kernel to the flash at 0x200000")
    elif a == "root": job(args.pop(0), 0x800000, 0, "root filesystem to the flash at 0x800000")
    elif a == "flash":
        f, at = args.pop(0).rsplit("@", 1)
        job(f, int(at, 16), 0, f"to the flash at {int(at, 16):#x}")
    elif a == "bootimg": job(args.pop(0), 0, 1, "boot image to the flash")
    elif a == "run": job(args.pop(0), 0, 2, "to memory and started")
    elif a == "erase": job(None, 0, 4, "the whole flash erased")
    elif a == "status":
        state, done, total, _ = struct.unpack("<4I", need(call(6), "status")[:16])
        print(f"last job: {['none', 'running', 'done', 'FAILED'][state]}, {done} bytes")
    else: sys.exit(__doc__)
