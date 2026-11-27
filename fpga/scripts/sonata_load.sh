#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Load a bitstream into the Sonata over JTAG (never the flash, never the serial port).
#   sonata_load.sh <bitstream>
# SONATA_HOST: the machine the board's USB is on (reached by ssh; default 192.168.1.106), or "local".
# OPENFPGALOADER: the loader on that machine (default ~/synthgui/build-deps/prefix/bin/openFPGALoader if it is
# there, else the openFPGALoader in its PATH).
bit=$1; host=${SONATA_HOST:-192.168.1.106}
run="l=\${OPENFPGALOADER:-\$HOME/synthgui/build-deps/prefix/bin/openFPGALoader}; [ -x \"\$l\" ] || l=openFPGALoader; \"\$l\" -c ft4232"
if [ "$host" = local ]; then
  bash -c "$run '$bit'" 2>&1 | tail -1
else
  ssh "$host" 'mkdir -p ~/legend64-sonata' && scp -q "$bit" "$host:legend64-sonata/legend64_sonata.bit" || exit 1
  ssh "$host" "OPENFPGALOADER=${OPENFPGALOADER:-}; [ -n \"\$OPENFPGALOADER\" ] || unset OPENFPGALOADER; $run ~/legend64-sonata/legend64_sonata.bit" 2>&1 | tail -1
fi
