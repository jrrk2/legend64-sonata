#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Load a bitstream into the Sonata over JTAG (never the flash), send an image to the monitor's serial loader
# ('L': length, bytes, sum; lands at 0x8000_0000), start it ('g') and print what the UART says.
#   sonata_boot.sh <bitstream> <image> [seconds to listen after the start (60)] [text to type afterwards]
# A space is typed two seconds after the load, so that an image already in the flash is not started.
# The board is on $SONATA_HOST (192.168.1.106), its serial channel on $SONATA_TTY (/dev/ttyUSB2) at $SONATA_BAUD.
host=${SONATA_HOST:-192.168.1.106}; tty=${SONATA_TTY:-/dev/ttyUSB2}; baud=${SONATA_BAUD:-1000000}
bit=$1; img=$2; secs=${3:-60}; typed=$4
tmp=$(mktemp); python3 - "$img" "$tmp" <<'PY'
import sys, struct
d = open(sys.argv[1], 'rb').read()
open(sys.argv[2], 'wb').write(b'L' + struct.pack('<I', len(d)) + d + bytes([sum(d) & 255]))
PY
ssh $host 'mkdir -p ~/legend64-sonata' && scp -q "$bit" $host:legend64-sonata/$(basename "$bit") && scp -q "$tmp" $host:legend64-sonata/payload.bin || exit 1
rm -f "$tmp"
ssh $host "stty -F $tty $baud raw -echo
  ~/synthgui/build-deps/prefix/bin/openFPGALoader -c ft4232 ~/legend64-sonata/$(basename "$bit") 2>&1 | grep -av '^Load SRAM' | tail -2
  stty -F $tty $baud raw -echo; (timeout $((secs + 200)) cat $tty > ~/legend64-sonata/console.log 2>/dev/null < /dev/null &) ; sleep 1; for i in 1 2 3 4 5 6; do printf ' ' > $tty; sleep 0.5; done; sleep 2
  t0=\$(date +%s); cat ~/legend64-sonata/payload.bin > $tty; echo \"image sent in \$((\$(date +%s) - t0)) s\"; sleep 2
  printf %s "${SONATA_KEYS:-g}" > $tty; sleep $secs
  if [ -n '$typed' ]; then printf '%b' '$typed' > $tty; sleep 8; fi
  tr -d '\r' < ~/legend64-sonata/console.log"
