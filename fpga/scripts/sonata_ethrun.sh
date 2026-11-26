#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Try an image on the Sonata WITHOUT its flash being written: load a bitstream whose monitor has no flash-writing
# commands (built with SONATA_NO_FLASH_WRITE) over JTAG, stop the autoboot from the flash, send the image to the
# serial loader ('L'), start it ('g'), run a command on this machine meanwhile (pings), print the console, and
# afterwards load the bitstream that boots the system in the flash and leave it alone.
#   sonata_ethrun.sh <bitstream> <image> <seconds to listen> [command to run here after WAIT seconds]
#   KEYS: typed at the monitor before the image is sent (default none; 'e' is its Ethernet check)
#   RESTORE: the bitstream loaded at the end (default the flash-booting s50y); RESTORE=none leaves ours loaded
host=${SONATA_HOST:-192.168.1.106}; tty=${SONATA_TTY:-/dev/ttyUSB2}; baud=${SONATA_BAUD:-1000000}
bit=$1; img=$2; secs=${3:-60}; here_cmd=$4; wait=${WAIT:-20}
restore=${RESTORE:-/home/jonathan/riscv/build/sonata-port/build/sonata/s50y/legend64_sonata.bit}
L=~/synthgui/build-deps/prefix/bin/openFPGALoader; d=legend64-sonata-eth
if ssh $host "fuser $tty 2>/dev/null | grep -q ."; then echo "the serial port is in use on $host: not touching the board"; exit 2; fi
tmp=$(mktemp); python3 - "$img" "$tmp" <<'PY'
import sys, struct
d = open(sys.argv[1], 'rb').read()
open(sys.argv[2], 'wb').write(b'L' + struct.pack('<I', len(d)) + d + bytes([sum(d) & 255]))
PY
ssh $host "mkdir -p ~/$d" && scp -q "$bit" $host:$d/test.bit && scp -q "$tmp" $host:$d/payload.bin || exit 1; rm -f "$tmp"
[ "$restore" != none ] && { scp -q "$restore" $host:$d/restore.bit || exit 1; }
ssh $host "stty -F $tty $baud raw -echo
  $L -c ft4232 ~/$d/test.bit 2>&1 | grep -av '^Load SRAM' | tail -1
  stty -F $tty $baud raw -echo; (timeout $((secs + 120)) cat $tty > ~/$d/console.log 2>/dev/null < /dev/null &)
  sleep 1; for i in 1 2 3 4 5 6; do printf ' ' > $tty; sleep 0.5; done; sleep 1
  if [ -n '${KEYS:-}' ]; then printf '%s' '${KEYS:-}' > $tty; sleep 4; fi
  cat ~/$d/payload.bin > $tty; sleep 2; printf g > $tty" || exit 1
if [ -n "$here_cmd" ]; then sleep "$wait"; echo "---- here: $here_cmd"; bash -c "$here_cmd" 2>&1; echo "----"; fi
ssh $host "sleep $secs; tr -d '\r' < ~/$d/console.log > ~/$d/console.txt
  if [ '$restore' != none ]; then $L -c ft4232 ~/$d/restore.bit 2>&1 | grep -av '^Load SRAM' | tail -1; echo 'restored: the flash system boots'; fi
  cat ~/$d/console.txt"
