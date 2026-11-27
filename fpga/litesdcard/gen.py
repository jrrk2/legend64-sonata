#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""LiteSDCard as one Verilog module for legend64 on the Sonata: litesdcard_core.v.

LiteSDCard (https://github.com/enjoy-digital/litesdcard) is not a submodule here; this script was run with
the copy at /home/jonathan/xc7-bitstream-tools/litex-deps/litesdcard, commit 227d61b (2026-07-10), read-only
on PYTHONPATH, against this repository's third_party/litex and third_party/migen (see gen.sh). The generated
Verilog is committed, so nothing else depends on that copy.

It follows litesdcard/gen.py (the project's own standalone generator) and LiteX's SoC.add_sdcard, which is
what the earlier LiteX design on this board used:  SDPHY + SDCore + SDBlock2MemDMA + SDMem2BlockDMA + the
event manager, in a SoCMini whose CSR bus is reached through a Wishbone slave port (wb_ctrl) and whose two
DMA masters share one Wishbone master port (wb_dma). CSRs are 32 bits wide (what Linux's litex.h expects).
What differs from add_sdcard, and why:

  * the pads. SDPHYIOGen lowers to the vendor's tristate buffers inside the core; here the same registers
    (one on each output, each output enable and each input: the one clock of delay the PHY's sampling
    assumes) are written out and the core has separate _o / _oe / _i ports, so the pad buffers are in the
    board's top level with the others and the simulation needs no vendor models. (SDPHYIOSplit below
    replaces litesdcard.phy.SDPHYIOGen for the duration of the build.)
  * the FIFOs between the card and the DMAs: FIFO_DEPTH bytes instead of 512, so that they are LUT RAM (the
    Sonata design has 6 block RAM tiles left). The PHY stops the card's clock while a FIFO is full or
    empty, which is how LiteSDCard paces a transfer in any case.
  * the DMA port is 32 bits wide whatever the processor's bus is (the earlier design forced 32 too): bases
    and lengths need only be multiples of 4.
"""
import argparse, os

from migen import *
from litex.gen import *
from litex.build.generic_platform import *
from litex.build.xilinx.platform import XilinxPlatform
from litex.soc.interconnect import wishbone
from litex.soc.interconnect.csr_eventmanager import *
from litex.soc.integration.soc import SoCBusHandler, SoCRegion
from litex.soc.integration.soc_core import SoCMini
from litex.soc.integration.builder import Builder

import litesdcard.phy
from litesdcard.core import SDCore
from litesdcard.frontend.dma import SDBlock2MemDMA, SDMem2BlockDMA

_io = [
    ("clk", 0, Pins(1)),
    ("rst", 0, Pins(1)),
    ("irq", 0, Pins(1)),
    ("sdcard", 0,
        Subsignal("clk",     Pins(1)),
        Subsignal("cmd_o",   Pins(1)),
        Subsignal("cmd_oe",  Pins(1)),
        Subsignal("cmd_i",   Pins(1)),
        Subsignal("data_o",  Pins(4)),
        Subsignal("data_oe", Pins(1)),
        Subsignal("data_i",  Pins(4)),
        Subsignal("cd",      Pins(1)),    # 0: a card is in the slot (synchronised by the caller)
    ),
]

class _Pads:
    """What SDPHY looks at: .data for the width, .cd for the card-detect CSR."""
    def __init__(self, p):
        self.p, self.data, self.cd = p, p.data_i, p.cd

class SDPHYIOSplit(litesdcard.phy.SDPHYIO):
    """SDPHYIOGen with the tristate buffers left to the caller (see the head of this file)."""
    def __init__(self, clocker, sdpads, pads):
        p = pads.p
        self.sync += [
            p.clk.eq(~clocker.clk),
            p.cmd_o.eq(sdpads.cmd.o),   p.cmd_oe.eq(sdpads.cmd.oe),   sdpads.cmd.i.eq(p.cmd_i),
            p.data_o.eq(sdpads.data.o), p.data_oe.eq(sdpads.data.oe), sdpads.data.i.eq(p.data_i),
        ]
        self.add_data_i_ce(clocker, sdpads)

class LiteSDCard(LiteXModule):
    """As the class of that name in litex/soc/integration/soc.py (add_sdcard), mode read+write."""
    def __init__(self, soc, pads, fifo_depth):
        self.phy  = phy  = litesdcard.phy.SDPHY(pads, soc.platform.device, soc.sys_clk_freq, cmd_timeout=10e-1, data_timeout=10e-1)
        self.core = core = SDCore(phy)
        def bus(mode):
            return wishbone.Interface(data_width=soc.dma_bus.data_width,
                adr_width=soc.dma_bus.get_address_width(standard="wishbone", addressing="word"), addressing="word", mode=mode)
        self.block2mem = block2mem = SDBlock2MemDMA(bus=bus("w"), endianness="little", fifo_depth=fifo_depth)
        self.comb += core.source.connect(block2mem.sink)
        soc.dma_bus.add_master(name="sdcard_block2mem", master=block2mem.bus)
        self.mem2block = mem2block = SDMem2BlockDMA(bus=bus("r"), endianness="little", fifo_depth=fifo_depth)
        self.comb += mem2block.source.connect(core.sink)
        soc.dma_bus.add_master(name="sdcard_mem2block", master=mem2block.bus)
        self.ev = ev = EventManager()
        ev.card_detect   = EventSourcePulse(description="SDCard has been ejected/inserted.")
        ev.block2mem_dma = EventSourcePulse(description="Block2Mem DMA terminated.")
        ev.mem2block_dma = EventSourcePulse(description="Mem2Block DMA terminated.")
        ev.data_done     = EventSourceLevel(description="Transfer completed  (cmd and data).")
        ev.cmd_done      = EventSourceLevel(description="Command completed.")
        ev.finalize()
        self.comb += [
            ev.block2mem_dma.trigger.eq(block2mem.irq),
            ev.mem2block_dma.trigger.eq(mem2block.irq),
            ev.card_detect.trigger.eq(phy.card_detect_irq),
            ev.data_done.trigger.eq(core.data_event.fields.done),
            ev.cmd_done.trigger.eq(core.cmd_event.fields.done),
        ]

class LiteSDCardCore(SoCMini):
    def __init__(self, platform, clk_freq, fifo_depth):
        self.crg = CRG(platform.request("clk"), platform.request("rst"))
        SoCMini.__init__(self, platform, clk_freq=clk_freq, bus_data_width=32, ident="", ident_version=False)
        wb_ctrl = wishbone.Interface()
        self.bus.add_master(name="wb_ctrl", master=wb_ctrl)
        platform.add_extension(wb_ctrl.get_ios("wb_ctrl"))
        self.comb += wb_ctrl.connect_to_pads(platform.request("wb_ctrl"), mode="slave")
        wb_dma = wishbone.Interface(data_width=32)
        platform.add_extension(wb_dma.get_ios("wb_dma"))
        self.comb += wb_dma.connect_to_pads(platform.request("wb_dma"), mode="master")
        self.dma_bus = SoCBusHandler(name="SoCDMABusHandler", standard="wishbone", data_width=32, address_width=32)
        self.dma_bus.add_slave("dma", slave=wb_dma, region=SoCRegion(origin=0x00000000, size=0x100000000))
        litesdcard.phy.SDPHYIOGen = SDPHYIOSplit
        self.sdcard = LiteSDCard(self, _Pads(platform.request("sdcard")), fifo_depth)
        self.comb += platform.request("irq").eq(self.sdcard.ev.irq)

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--clk-freq",   default="50e6")
    ap.add_argument("--fifo-depth", default=512, type=int)   # with 64 (as before 2026-11-27) long writes failed on the board (cmd 25 errors, card stuck busy)
    ap.add_argument("--output-dir", default="build")
    a = ap.parse_args()
    platform = XilinxPlatform(device="xc7a50t", io=_io)
    core = LiteSDCardCore(platform, clk_freq=int(float(a.clk_freq)), fifo_depth=a.fifo_depth)
    Builder(core, output_dir=a.output_dir, compile_software=False, compile_gateware=False,
            csr_csv=os.path.join(a.output_dir, "csr.csv")).build(build_name="litesdcard_core", run=False)

if __name__ == "__main__":
    main()
