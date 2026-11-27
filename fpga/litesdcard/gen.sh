#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Regenerate LiteSDCard for the Sonata: fpga/litesdcard/litesdcard_core.v and csr.csv (see gen.py).
#   LITESDCARD: a checkout of https://github.com/enjoy-digital/litesdcard (the committed core is from commit
#   227d61b); it is only read (no bytecode is written into it).
set -e
cd "$(dirname "$0")"
main=$(cd "$(git rev-parse --git-common-dir)/.." && pwd)
[ -f "$main/tools/litex/venv/bin/activate" ] && . "$main/tools/litex/venv/bin/activate"
tp=$main/third_party
sd=${LITESDCARD:-/home/jonathan/xc7-bitstream-tools/litex-deps/litesdcard}
[ -d "$sd/litesdcard" ] || { echo "no LiteSDCard at $sd (set LITESDCARD)"; exit 1; }
out=${OUT:-$(git rev-parse --show-toplevel)/build/litesdcard}
export PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=$tp/migen:$tp/litex:$sd
python3 gen.py --output-dir "$out" "$@"
cp "$out/gateware/litesdcard_core.v" litesdcard_core.v
cp "$out/csr.csv" csr.csv
echo "litesdcard $(git -C "$sd" rev-parse --short HEAD), litex $(git -C "$tp/litex" rev-parse --short HEAD), migen $(git -C "$tp/migen" rev-parse --short HEAD)"
