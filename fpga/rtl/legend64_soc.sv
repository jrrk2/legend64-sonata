// SPDX-License-Identifier: Apache-2.0
// legend64_soc: the legend64 core with its boot memory, DDR cache and peripherals. Everything
// here runs on the system clock except the far side of the Ethernet packet FIFOs.
//
// The layout follows QEMU's `virt` machine where the two overlap, so the same firmware and
// kernel configuration serve both:
//   0x0001_0000  64 KiB boot memory (block RAM, holds the monitor; reset entry)
//   0x0200_0000  CLINT: msip +0x0, mtimecmp +0x4000, mtime +0xbff8 (counts clock cycles)
//   0x0c00_0000  PLIC (source 10: UART, source 2: Ethernet, source 3: ext_irq)
//   0x1000_0000  16550-compatible UART, byte registers
//   0x2000_0000  board: LEDs +0, switches/buttons +4, status +8, clock Hz +0xc, build id +0x10,
//                reconfigure +0x18 (writing 0x4950_5247 reloads the FPGA from its flash)
//   0x3000_0000  Ethernet MAC registers (see legend_eth.sv)
//   0x4000_0000  memory controller registers, 64 KiB (LiteDRAM builds: the monitor runs the
//                DDR3 initialisation and levelling through these before it uses the memory)
//   0x6000_0000  the configuration flash (see legend_flash.sv): the 32 MiB image the board's
//                switch selects, repeated four times to fill the device's 128 MiB, because
//                the kernel's driver touches every part of the device it has identified
//   0x8000_0000  main memory through the cache: 1 GiB of DDR3 on the VC707, 2^MEM_ADDR_BITS bytes in general
module legend64_soc #(
    parameter int unsigned CLK_HZ   = 50_000_000,
    parameter int unsigned BAUD     = 115_200,
    parameter logic [31:0] BUILD_ID = 32'h0,
    parameter              BOOT_HEX = "boot.hex",
    parameter int          CACHE_LINES_LOG2 = 10,   // cache size: 64-byte lines, so 10 is 64 KiB
    parameter int          TLB_ENTRIES      = 8,
    parameter bit          UART_WAIT_MEASURED = 1'b0,  // the UART idles until clk_meas_hz is known (see legend_uart16550)
    parameter bit          MEM_SYNC = 1'b0,            // the memory controller runs on clk (see legend_cache)
    // Main memory is 2^MEM_ADDR_BITS bytes at 0x8000_0000 (30: the VC707's 1 GiB). The decode keeps
    // the whole gigabyte, so a smaller memory repeats through it; mem_addr's upper bits are zero.
    parameter int          MEM_ADDR_BITS = 30,
    // A read-only memory behind the same cache (ROM_BITS = 0: none): 2^ROM_BITS bytes at ROM_BASE, aligned to
    // its size. The cache's address space is then twice the larger of the two memories, the ROM in its upper
    // half: a line of the ROM is asked of the memory port with the top bit of the line number set (bit
    // max(MEM_ADDR_BITS, ROM_BITS) - 6 of mem_addr). Nothing writes it back: the port answers such a write
    // without doing it. (The Sonata's serial flash, for a kernel that executes in place.)
    parameter logic [63:0] ROM_BASE = 64'h0,
    parameter int          ROM_BITS = 0,
    // the Ethernet front end's receive FIFO, in 8-byte words (14: 128 KiB; the Sonata's, behind a 10 Mbit/s SPI MAC, is smaller)
    parameter int          ETH_RX_FIFO_AW = 14
) (
    input  logic         clk,
    input  logic         rst,          // synchronous
    input  logic         ddr_ready,    // the core is held in reset until this is set (synchronised by the caller)
    input  logic         ddr_soft,     // static: the memory needs software initialisation
    input  logic [31:0]  clk_meas_hz,  // this clock's frequency as measured, 0 until known (legend_freq)

    output logic         mem_req,
    output logic         mem_we,
    output logic [23:0]  mem_addr,
    output logic [511:0] mem_wdata,
    input  logic         mem_ack,
    input  logic [511:0] mem_rdata,

    // memory controller registers: a held-steady request/acknowledge handshake into the
    // controller's clock domain, like the line port above
    output logic         dcsr_req,
    output logic         dcsr_we,
    output logic [13:0]  dcsr_addr,    // word index
    output logic [31:0]  dcsr_wdata,
    input  logic         dcsr_ack,     // asynchronous
    input  logic [31:0]  dcsr_rdata,
    // for memory on this port (the Sonata's frame buffer): the access as the core makes it, 1 to 8 bytes of the
    // doubleword at dcsr_addr[13:1] -- its byte enables (zero for a read, which is answered with the whole doubleword) and all 64 bits of write data;
    // dcsr_wide (sampled with the answer) says dcsr_rdata is that doubleword's low word and dcsr_rdata_hi its
    // high word, instead of the one word at dcsr_addr
    output logic [7:0]   dcsr_be,
    output logic [63:0]  dcsr_wdata64,
    input  logic         dcsr_wide,
    input  logic [31:0]  dcsr_rdata_hi,

    output logic         uart_tx,
    input  logic         uart_rx,
    output logic [7:0]   led,
    input  logic [7:0]   dip,
    input  logic [4:0]   btn,
    input  logic         ext_irq,      // a board's own interrupt source (PLIC source 3), level, synchronous to clk
    input  logic         ext_irq2 = 1'b0,   // a second one (PLIC source 4)
    // A board's own DMA master on the cache's device port (see legend_cache), which it shares with the Ethernet
    // MAC here (the MAC first; on a board that does not use the MAC it never asks): a doubleword of main memory
    // at x_addr (the offset from 0x8000_0000; bits 2:0 ignored) with byte enables. x_gnt in the cycle the
    // request is taken; a read's data with x_rvalid, a cycle or more later, and no other read before it.
    input  logic         x_req = 1'b0,
    input  logic         x_we = 1'b0,
    input  logic [29:0]  x_addr = '0,
    input  logic [63:0]  x_wdata = '0,
    input  logic [7:0]   x_be = '0,
    output logic         x_gnt,
    output logic         x_rvalid,
    output logic [63:0]  x_rdata,

    // Ethernet MAC byte streams, on the MAC's clock
    input  logic         mac_clk,      // the MAC's receive side
    input  logic         mac_rst,
    input  logic         mac_tx_clk,   // and its transmit side
    input  logic         mac_tx_rst,
    input  logic [15:0]  tx_pcs_frames,
    input  logic [7:0]   rx_tdata,
    input  logic         rx_tvalid,
    input  logic         rx_tlast,
    input  logic         rx_tuser,
    output logic [7:0]   tx_tdata,
    output logic         tx_tvalid,
    output logic         tx_tlast,
    input  logic         tx_tready,
    input  logic [15:0]  pcs_status,

    // parallel NOR flash, asynchronous bus
    output logic [23:0]  fl_addr,
    input  logic [15:0]  fl_dq_i,
    output logic [15:0]  fl_dq_o,
    output logic         fl_dq_t,
    output logic         fl_ce_n,
    output logic         fl_oe_n,
    output logic         fl_we_n,
    output logic         fl_adv_n,
    output logic         reconfig,     // set, and left set, to reload the FPGA from its flash
    output logic         eth_on,       // the Ethernet front end is switched on (receive or transmit enabled)
    output logic [47:0]  eth_mac       // and its MAC address
);
  logic        imem_req, imem_gnt, imem_rvalid, dmem_req, dmem_we, dmem_gnt, dmem_rvalid;
  logic [63:0] imem_addr, dmem_addr, dmem_wdata, dmem_rdata;
  logic [31:0] imem_rdata;
  logic [7:0]  dmem_be;
  logic        core_rst_n, irq_timer, msip, irq_m_ext, irq_s_ext, uart_irq, eth_irq;
  logic [63:0] mtime, mtimecmp;

  always_ff @(posedge clk) begin
    if (rst) core_rst_n <= 1'b0;
    else     core_rst_n <= ddr_ready;
  end

  legend64 #(.RESET_PC(64'h0000_0000_0001_0000), .TLB_ENTRIES(TLB_ENTRIES)) u_core (
      .clk, .rst_n(core_rst_n),
      .imem_req, .imem_addr, .imem_gnt, .imem_rvalid, .imem_rdata,
      .dmem_req, .dmem_we, .dmem_addr, .dmem_wdata, .dmem_be, .dmem_gnt, .dmem_rvalid, .dmem_rdata,
      .irq_m_ext, .irq_m_timer(irq_timer), .irq_m_soft(msip), .irq_s_ext, .time_i(mtime),
      .tr_valid(), .tr_pc(), .tr_insn(), .tr_wen(), .tr_fwen(), .tr_rd(), .tr_wdata(),
      .tr_trap(), .tr_trap_late(), .tr_cause(), .tr_epc(), .tr_tval()
  );

  // ------------------------------------------------------------------ address decode
  // i_ddr / d_ddr: through the cache -- main memory or the read-only memory
  localparam int RB = ROM_BITS == 0 ? 1 : ROM_BITS;                                    // (a legal slice when there is none)
  localparam int CA = ROM_BITS == 0 ? MEM_ADDR_BITS : (MEM_ADDR_BITS > ROM_BITS ? MEM_ADDR_BITS : ROM_BITS) + 1;
  logic i_boot, i_ddr, d_boot, d_ddr, d_mmio, i_rom, d_rom;
  logic [CA-1:0] i_caddr, d_caddr;
  assign i_rom  = ROM_BITS != 0 && imem_addr[63:RB] == ROM_BASE[63:RB];
  assign d_rom  = ROM_BITS != 0 && dmem_addr[63:RB] == ROM_BASE[63:RB];
  assign i_boot = imem_addr[63:16] == 48'h1;
  assign i_ddr  = imem_addr[63:30] == 34'h2 || i_rom;
  assign d_boot = dmem_addr[63:16] == 48'h1;
  assign d_ddr  = dmem_addr[63:30] == 34'h2 || d_rom;
  assign d_mmio = !d_boot && !d_ddr;
  always_comb begin
    i_caddr = CA'(imem_addr[MEM_ADDR_BITS-1:0]);
    d_caddr = CA'(dmem_addr[MEM_ADDR_BITS-1:0]);
    if (i_rom) begin i_caddr = CA'(imem_addr[RB-1:0]); i_caddr[CA-1] = 1'b1; end
    if (d_rom) begin d_caddr = CA'(dmem_addr[RB-1:0]); d_caddr[CA-1] = 1'b1; end
  end

  // ------------------------------------------------------------------ boot memory
  // The instruction port takes its address from a register: the fetch address comes late out of
  // the execute stage (a redirect) and the memory's block RAMs are spread out, and nothing that
  // matters for speed runs from here. A fetch from the boot memory is accepted at once and
  // occupies the next cycle (bi_v), during which the instruction bus accepts nothing, so its
  // answer cannot meet a later fetch's: the instruction two cycles after the request.
  logic [63:0] boot_iq, boot_dq;
  logic        boot_i_rv, boot_i_hi, boot_d_rv, none_i_rv;
  logic        bi_v, bi_hi, i_req;
  logic [12:0] bi_addr;
  assign i_req = imem_req && !bi_v;
  always_ff @(posedge clk) begin
    bi_v    <= i_req && i_boot && core_rst_n;
    bi_hi   <= imem_addr[2];
    bi_addr <= imem_addr[15:3];
  end
  legend_tdp_be #(.AW(13), .NB(8), .INIT_FILE(BOOT_HEX)) u_boot (
      .clk,
      .a_addr(bi_addr), .a_q(boot_iq),
      .b_addr(dmem_addr[15:3]), .b_we((dmem_req && dmem_we && d_boot) ? dmem_be : 8'h00),
      .b_d(dmem_wdata), .b_q(boot_dq)
  );

  // ------------------------------------------------------------------ DDR cache
  logic        c_i_gnt, c_i_rvalid, c_d_gnt, c_d_rvalid;
  logic [31:0] c_i_rdata;
  logic [63:0] c_d_rdata;
  logic        e_req, e_we, e_gnt, e_rvalid;
  logic [29:0] e_addr;
  logic [63:0] e_wdata, e_rdata;
  logic [7:0]  e_be;
  logic [31:0] st_rd_n, st_rd_cyc, st_wr_n, st_wr_cyc;
  logic [15:0] st_rd_max, st_wr_max;
  logic [CA-7:0] c_mem_addr;
  // the cache's device port: the Ethernet MAC (e_*) or the board's DMA master (x_*); a read's answer goes to
  // the one that asked
  logic        ce_req, ce_we, ce_gnt, ce_rvalid, ce_rd_x;
  logic [29:0] ce_addr;
  logic [63:0] ce_wdata, ce_rdata;
  logic [7:0]  ce_be;
  assign ce_req   = e_req || x_req;
  assign ce_we    = e_req ? e_we    : x_we;
  assign ce_addr  = e_req ? e_addr  : x_addr;
  assign ce_wdata = e_req ? e_wdata : x_wdata;
  assign ce_be    = e_req ? e_be    : x_be;
  assign e_gnt    = ce_gnt && e_req;
  assign x_gnt    = ce_gnt && !e_req;
  assign e_rvalid = ce_rvalid && !ce_rd_x;
  assign x_rvalid = ce_rvalid && ce_rd_x;
  assign e_rdata  = ce_rdata;
  assign x_rdata  = ce_rdata;
  always_ff @(posedge clk) if (ce_req && ce_gnt && !ce_we) ce_rd_x <= !e_req;
  assign mem_addr = 24'(c_mem_addr);
  legend_cache #(.LINES_LOG2(CACHE_LINES_LOG2), .ADDR_BITS(CA), .MEM_SYNC(MEM_SYNC)) u_cache (
      .clk, .rst(!core_rst_n),
      .i_req(i_req && i_ddr), .i_addr(i_caddr), .i_gnt(c_i_gnt), .i_rvalid(c_i_rvalid), .i_rdata(c_i_rdata),
      .d_req(dmem_req && d_ddr), .d_we(dmem_we), .d_addr(d_caddr), .d_wdata(dmem_wdata), .d_be(dmem_be),
      .d_gnt(c_d_gnt), .d_rvalid(c_d_rvalid), .d_rdata(c_d_rdata),
      .e_req(ce_req), .e_we(ce_we), .e_addr(CA'(ce_addr[MEM_ADDR_BITS-1:0])), .e_wdata(ce_wdata), .e_be(ce_be),
      .e_gnt(ce_gnt), .e_rvalid(ce_rvalid), .e_rdata(ce_rdata),
      .mem_req, .mem_we, .mem_addr(c_mem_addr), .mem_wdata, .mem_ack, .mem_rdata,
      .stat_rd_count(st_rd_n), .stat_rd_cycles(st_rd_cyc), .stat_wr_count(st_wr_n), .stat_wr_cycles(st_wr_cyc),
      .stat_rd_max(st_rd_max), .stat_wr_max(st_wr_max)
  );

  // ------------------------------------------------------------------ peripherals
  logic        mmio_wr, mmio_rd, mmio_acc, sel_uart, sel_plic, sel_eth, sel_dcsr, sel_flash, dcsr_gnt, fl_gnt;
  logic [31:0] wr32, plic_q, eth_q;
  logic [7:0]  uart_q;
  logic [63:0] mmio_q;
  logic        mmio_rv;
  logic [2:0]  mmio_src;      // 0: mmio_q, 1: PLIC, 2: Ethernet, 3: memory controller, 4: flash
  logic [63:0] fl_q;

  // The peripherals are behind a register (b_*). The core's request is taken into it in the
  // cycle it is granted, and the peripheral is accessed from it in the next: the data address
  // and the write data come late out of the core's execute stage, and nothing here needs them
  // in that cycle. The memory controller's registers and the flash hold the request in the
  // bridge until they have finished (b_done); everything else finishes in its one cycle. The
  // bridge takes the next request in the cycle the one it holds finishes.
  logic        b_v, b_we, b_done, mmio_gnt;
  logic [31:0] b_addr;
  logic [63:0] b_wdata;
  logic [7:0]  b_be;
  assign sel_uart = b_addr[31:3]  == 29'h1000_0000 >> 3;
  assign sel_plic = b_addr[31:26] == 6'h03;                 // 0x0c00_0000 .. 0x0fff_ffff
  assign sel_eth  = b_addr[31:12] == 20'h30000;
  assign sel_dcsr = b_addr[31:16] == 16'h4000;
  assign sel_flash = b_addr[31:27] == 5'h0c;                // 0x6000_0000 .. 0x67ff_ffff
  assign b_done   = sel_dcsr ? dcsr_gnt : sel_flash ? fl_gnt : 1'b1;
  assign mmio_gnt = !b_v || b_done;
  assign mmio_acc = b_v && b_done;
  assign mmio_wr  = mmio_acc && b_we;
  assign mmio_rd  = mmio_acc && !b_we;
  assign wr32     = b_addr[2] ? b_wdata[63:32] : b_wdata[31:0];
  always_ff @(posedge clk) begin
    if (!core_rst_n) begin
      b_v <= 1'b0; b_we <= 1'b0; b_addr <= '0; b_wdata <= '0; b_be <= '0;
    end else if (dmem_req && d_mmio && mmio_gnt) begin
      b_v <= 1'b1; b_we <= dmem_we; b_addr <= dmem_addr[31:0]; b_wdata <= dmem_wdata; b_be <= dmem_be;
    end else if (b_done) b_v <= 1'b0;
  end

  // An access to the memory controller's registers is granted only when its handshake has
  // completed; the core holds the request steady until then.
  (* ASYNC_REG = "TRUE" *) logic [1:0] dcsr_ack_s;
  logic [31:0] dcsr_q, dcsr_q_hi;
  logic        dcsr_q_wide;
  assign dcsr_be      = b_be;
  assign dcsr_wdata64 = b_wdata;
  assign dcsr_addr  = b_addr[15:2];
  assign dcsr_we    = b_we;
  assign dcsr_wdata = wr32;
  assign dcsr_gnt   = dcsr_req && dcsr_ack_s[1];
  always_ff @(posedge clk) begin
    dcsr_ack_s <= {dcsr_ack_s[0], dcsr_ack};
    if (!core_rst_n) begin dcsr_req <= 1'b0; dcsr_ack_s <= '0; dcsr_q <= '0; dcsr_q_hi <= '0; dcsr_q_wide <= 1'b0; end
    else if (dcsr_gnt) begin dcsr_req <= 1'b0; dcsr_q <= dcsr_rdata; dcsr_q_hi <= dcsr_rdata_hi; dcsr_q_wide <= dcsr_wide; end
    else if (b_v && sel_dcsr && !dcsr_ack_s[1]) dcsr_req <= 1'b1;
  end

  legend_flash #(.CLK_HZ(CLK_HZ)) u_flash (
      .clk, .rst(!core_rst_n),
      .req(b_v && sel_flash && !fl_gnt), .we(b_we), .addr(b_addr[24:1]),
      .be(b_be), .wdata(b_wdata), .gnt(fl_gnt), .rdata(fl_q),
      .fl_addr, .fl_dq_i, .fl_dq_o, .fl_dq_t, .fl_ce_n, .fl_oe_n, .fl_we_n, .fl_adv_n
  );

  legend_uart16550 #(.CLK_HZ(CLK_HZ), .BAUD(BAUD), .WAIT_MEASURED(UART_WAIT_MEASURED)) u_uart (
      .clk, .rst(!core_rst_n), .clk_hz(clk_meas_hz),
      .sel(mmio_acc && sel_uart), .we(b_we), .addr(b_addr[2:0]),
      .wdata(b_wdata[{b_addr[2:0], 3'b000}+:8]), .rdata(uart_q), .irq(uart_irq),
      .rx(uart_rx), .tx(uart_tx)
  );

  logic [31:1] plic_src;
  always_comb begin
    plic_src = '0;
    plic_src[10] = uart_irq;
    plic_src[2]  = eth_irq;
    plic_src[3]  = ext_irq;
    plic_src[4]  = ext_irq2;
  end
  legend_plic u_plic (
      .clk, .rst(!core_rst_n),
      .sel(mmio_acc && sel_plic), .we(b_we), .addr(b_addr[25:0]), .wdata(wr32), .rdata(plic_q),
      .src(plic_src), .irq_m(irq_m_ext), .irq_s(irq_s_ext)
  );

  legend_eth #(.RX_FIFO_AW(ETH_RX_FIFO_AW)) u_eth (
      .clk, .rst(!core_rst_n),
      .reg_sel(mmio_acc && sel_eth), .reg_we(b_we), .reg_addr(b_addr[7:0]), .reg_wdata(wr32),
      .reg_rdata(eth_q), .irq(eth_irq), .on(eth_on), .mac(eth_mac),
      .e_req, .e_we, .e_addr, .e_wdata, .e_be, .e_gnt, .e_rvalid, .e_rdata,
      .mac_clk, .mac_rst, .mac_tx_clk, .mac_tx_rst, .rx_tdata, .rx_tvalid, .rx_tlast, .rx_tuser,
      .tx_tdata, .tx_tvalid, .tx_tlast, .tx_tready, .tx_pcs_frames, .pcs_status
  );

  assign irq_timer = mtime >= mtimecmp;

  always_ff @(posedge clk) begin
    mmio_rv  <= mmio_rd;
    mmio_src <= sel_plic ? 3'd1 : sel_eth ? 3'd2 : sel_dcsr ? 3'd3 : sel_flash ? 3'd4 : 3'd0;
    mtime    <= mtime + 64'd1;
    if (!core_rst_n) begin
      led <= '0; msip <= 1'b0; mtime <= '0; mtimecmp <= '1; mmio_rv <= 1'b0;
      mmio_src <= '0; mmio_q <= '0; reconfig <= 1'b0;
    end else begin
      if (mmio_wr) begin
        case (b_addr)
          32'h0200_0000: msip <= wr32[0];
          32'h0200_4000: mtimecmp <= b_wdata;
          32'h0200_bff8: mtime <= b_wdata;
          32'h2000_0000: led <= wr32[7:0];
          32'h2000_0018: if (wr32 == 32'h4950_5247) reconfig <= 1'b1;
          default: ;
        endcase
      end
      if (mmio_rd) begin
        case ({b_addr[31:3], 3'b000})
          32'h0200_0000: mmio_q <= {63'b0, msip};
          32'h0200_4000: mmio_q <= mtimecmp;
          32'h0200_bff8: mmio_q <= mtime;
          32'h1000_0000: mmio_q <= {8{uart_q}};
          32'h2000_0000: mmio_q <= {19'b0, btn, dip, 24'b0, led};
          32'h2000_0008: mmio_q <= {CLK_HZ, 14'b0, ddr_soft, ddr_ready, pcs_status};
          32'h2000_0010: mmio_q <= {clk_meas_hz, BUILD_ID};
          // the memory behind the cache: reads and writes of a line, and the clock cycles they waited
          32'h2000_0020: mmio_q <= {st_rd_cyc, st_rd_n};
          32'h2000_0028: mmio_q <= {st_wr_cyc, st_wr_n};
          32'h2000_0030: mmio_q <= {32'b0, st_wr_max, st_rd_max};
          default:       mmio_q <= '0;
        endcase
      end
    end
  end

  // ------------------------------------------------------------------ bus responses
  assign imem_gnt = bi_v ? 1'b0 : i_ddr ? c_i_gnt : 1'b1;
  always_ff @(posedge clk) begin
    boot_i_rv <= bi_v;
    none_i_rv <= i_req && imem_gnt && !i_boot && !i_ddr;
    boot_i_hi <= bi_hi;
    boot_d_rv <= dmem_req && dmem_gnt && !dmem_we && d_boot;
    if (!core_rst_n) begin boot_i_rv <= 1'b0; none_i_rv <= 1'b0; boot_d_rv <= 1'b0; boot_i_hi <= 1'b0; end
  end
  assign imem_rvalid = boot_i_rv || none_i_rv || c_i_rvalid;
  assign imem_rdata  = boot_i_rv ? (boot_i_hi ? boot_iq[63:32] : boot_iq[31:0]) : none_i_rv ? 32'h0 : c_i_rdata;

  assign dmem_gnt    = d_ddr ? c_d_gnt : d_mmio ? mmio_gnt : 1'b1;
  assign dmem_rvalid = boot_d_rv || mmio_rv || c_d_rvalid;
  assign dmem_rdata  = boot_d_rv ? boot_dq
                     : mmio_rv ? (mmio_src == 3'd1 ? {2{plic_q}} : mmio_src == 3'd2 ? {2{eth_q}} : mmio_src == 3'd3 ? (dcsr_q_wide ? {dcsr_q_hi, dcsr_q} : {2{dcsr_q}})
                                : mmio_src == 3'd4 ? fl_q : mmio_q)
                     : c_d_rdata;
endmodule
