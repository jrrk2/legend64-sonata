#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Load a bitstream into the Sonata over JTAG (never the flash) and print what its UART says.
#   sonata_run.sh <bitstream> [seconds to listen (20)] [keys to send after that, then 5 s more each]
# The board is on $SONATA_HOST (192.168.1.106), its serial channel on $SONATA_TTY (/dev/ttyUSB2).
host=${SONATA_HOST:-192.168.1.106}
tty=${SONATA_TTY:-/dev/ttyUSB2}
baud=${SONATA_BAUD:-115200}
bit=$1; secs=${2:-20}; keys=$3
ssh $host 'mkdir -p ~/legend64-sonata' && scp -q "$bit" $host:legend64-sonata/$(basename "$bit") || exit 1
ssh $host "stty -F $tty $baud raw -echo && (timeout $((secs + 8 + 5 * ${#keys})) cat $tty &
  ~/synthgui/build-deps/prefix/bin/openFPGALoader -c ft4232 ~/legend64-sonata/$(basename "$bit") 2>&1 | grep -av '^Load SRAM' | tail -3
  stty -F $tty $baud raw -echo; sleep $secs
  for k in \$(echo -n '$keys' | fold -w1); do printf %s \$k > $tty; sleep 5; done; wait)"
