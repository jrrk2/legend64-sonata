// SPDX-License-Identifier: Apache-2.0
// legend64_sonata: legend64 on the lowRISC Sonata board (XC7A50T-1 CSG324): the SoC with its
// boot monitor, a small cache, and the board's 8 MiB HyperRAM (W956D8MBYA) as main memory behind
// the double-data-rate line adapter (hyperram/hr_line_adapter.v, hr_ddr.v).  UART on the FTDI's
// serial channel, the serial flash, and the board's KSZ8851SNL Ethernet controller: behind the SPI host of
// the earlier Sonata Linux design, or, while the SoC's Ethernet front end (legend_eth) is switched on, as the MAC
// under it (legend_ksz8851: the chip is its own MAC and PHY, on SPI).
//
//   25 MHz oscillator -> MMCM -> clk     the core, the cache, the adapter (25 MHz x MULT / DIV)
//                             -> clk270  the adapter's CK output register
//                             -> clk_rd  the adapter's capture clock: RD_PHASE is found on the board
//                     -> BUFG -> the reference legend_freq measures clk against, so the monitor
//                                reports, and the UART divides, the clock the MMCM really makes
//
// legend64_sonata_sys is everything but the clock generator and the pad buffers; the simulation
// (fpga/tb/tb_sonata.sv) instantiates it with the HyperRAM model on its pads.
//
// The adapter's status is read where the VC707's memory controller has its registers
// (0x4000_0000, 32-bit words): 0 ID0, 1 ID1, 2 CR0 (as read back from the device after reset),
// 3 reads the device did not answer, 4 writes with the additional latency, 5 reads answered from
// the write buffer, 6 {controller cycles of the last line write, of the last line read}.
module legend64_sonata_sys #(
    parameter int unsigned CLK_HZ   = 50_000_000,
    parameter int unsigned REF_HZ   = 25_000_000,
    parameter int unsigned BAUD     = 115_200,
    parameter logic [31:0] BUILD_ID = 32'h0,
    parameter              BOOT_HEX = "boot_sonata.hex",
    parameter int          CACHE_LINES_LOG2 = 10,
    parameter int          TLB_ENTRIES      = 8,
    parameter int          HR_LATENCY       = 3,
    parameter logic [15:0] HR_CR0           = 16'h8FE7,
    parameter int unsigned LCD_MS_CYCLES    = CLK_HZ / 1000   // the LCD's delays, clocks in a millisecond (simulation: fewer)
) (
    input  wire        clk,
    input  wire        clk270,
    input  wire        clk_rd,
    input  wire        rst,          // synchronous to clk
    input  wire        ref_clk,      // REF_HZ
    input  wire        ref_rst,

    output wire        uart_tx,
    input  wire        uart_rx,
    output wire [7:0]  led,
    output wire        hr_ready,
    output wire        hr_fault,     // a read was not answered

    output wire        hr_rst_n,
    output wire        hr_cs_n,
    output wire        hr_ck_p,
    output wire        hr_ck_n,
    output wire [7:0]  hr_dq_o,
    output wire        hr_dq_t,
    input  wire [7:0]  hr_dq_i,
    output wire        hr_rwds_o,
    output wire        hr_rwds_t,
    input  wire        hr_rwds_i,
    // the serial flash (W25Q256, 32 MB): single-bit SPI
    output wire        spi_sck,
    output wire        spi_cs_n,
    output wire [3:0]  spi_dq_o,     // dq[0] the data out; dq[2], dq[3] held high (write protect, hold) ...
    output wire        spi_dq_oe,    // ... while this is set; clear: all four are the flash's (a quad read's data)
    input  wire [3:0]  spi_dq_i,
    // the Ethernet controller (KSZ8851SNL): SPI mode 0, its reset and its interrupt line (both active low)
    output wire        eth_sck,
    output wire        eth_cs_n,
    output wire        eth_mosi,
    input  wire        eth_miso,
    output wire        eth_rst_n,
    input  wire        eth_int_n,
    // the LCD (ST7735, 160x128): write-only SPI, data/command, reset (active low), backlight
    output wire        lcd_rst,
    output wire        lcd_dc,
    output wire        lcd_copi,
    output wire        lcd_clk,
    output wire        lcd_cs,
    output wire        lcd_backlight,
    // the microSD slot (LiteSDCard, legend_sd.sv): native SD mode; card detect is low with a card in the slot
    output wire        sd_clk,
    output wire        sd_cmd_o,
    output wire        sd_cmd_oe,
    input  wire        sd_cmd_i,
    output wire [3:0]  sd_dat_o,
    output wire        sd_dat_oe,
    input  wire [3:0]  sd_dat_i,
    input  wire        sd_cd_n
);
  localparam int MEM_ADDR_BITS = 23;     // 8 MiB
  localparam int          ROM_BITS = 25;             // the serial flash, 32 MiB, read-only at ROM_BASE
  localparam logic [63:0] ROM_BASE = 64'h0000_0000_6000_0000;

  wire         mem_req, mem_we, mem_ack;
  wire [23:0]  mem_addr;
  wire [511:0] mem_wdata, mem_rdata;
  wire         ad_ready;
  wire [15:0]  id0, id1, cr0, touts, lat2x;
  wire [31:0]  buf_hits;
  wire [7:0]   dev_rd_cyc, dev_wr_cyc;

  // The cache's line requests go to the HyperRAM, or -- line numbers with the top bit set (the SoC's ROM
  // region) -- to the serial flash, read a line at a time and never written. A request reaches the HyperRAM
  // adapter one clock after the cache makes it; each side answers with a toggle of its own and the cache sees
  // the two together.
  localparam int RLB = ROM_BITS > MEM_ADDR_BITS ? ROM_BITS - 6 : MEM_ADDR_BITS - 6;   // the bit that says ROM
  reg          hr_req = 1'b0, rom_ack = 1'b0, req_seen = 1'b0, last_rom = 1'b0;
  wire         hr_ack;
  wire [511:0] hr_rdata, rom_data;
  wire         rom_busy, rom_done, rom_sck, rom_cs_n, rom_mosi, rom_dq_oe;
  reg          rom_quad = 1'b0;      // line reads use the quad-output command (the monitor sets it: +0x44 bit 1)
  wire         new_req  = mem_req != req_seen;
  wire         to_rom   = ROM_BITS != 0 && mem_addr[RLB];
  wire         rom_start = new_req && to_rom && !mem_we && !rom_busy;
  always @(posedge clk) begin
    if (rst) begin hr_req <= 1'b0; rom_ack <= 1'b0; req_seen <= mem_req; last_rom <= 1'b0; end
    else begin
      if (new_req && !(to_rom && !mem_we && rom_busy)) begin
        req_seen <= mem_req; last_rom <= to_rom;
        if (!to_rom) hr_req <= !hr_req;
        else if (mem_we) rom_ack <= !rom_ack;         // a write to the ROM: answered, not done
      end
      if (rom_done) rom_ack <= !rom_ack;
    end
  end
  assign mem_ack   = hr_ack ^ rom_ack;
  assign mem_rdata = last_rom ? rom_data : hr_rdata;
  legend_spirom #(.LINE_BITS(ROM_BITS == 0 ? 19 : ROM_BITS - 6)) u_rom (
      .clk(clk), .rst(rst), .start(rom_start), .line(mem_addr[(ROM_BITS == 0 ? 19 : ROM_BITS - 6) - 1:0]),
      .busy(rom_busy), .done(rom_done), .data(rom_data),
      .sck(rom_sck), .cs_n(rom_cs_n), .mosi(rom_mosi), .dq_oe(rom_dq_oe), .dq_i(spi_dq_i), .quad(rom_quad));

  hr_line_adapter #(.LINE_BITS(MEM_ADDR_BITS - 6), .LATENCY(HR_LATENCY), .CR0(HR_CR0)) u_adapter (
      .clk(clk), .clk270(clk270), .clk_rd(clk_rd), .rst(rst),
      .req(hr_req), .we(mem_we), .line(mem_addr[MEM_ADDR_BITS-7:0]), .wdata(mem_wdata),
      .ack(hr_ack), .rdata(hr_rdata),
      .ready(ad_ready), .id0(id0), .id1(id1), .cr0(cr0),
      .stat_rd_count(), .stat_rd_cycles(), .stat_rd_max(),
      .stat_wr_count(), .stat_wr_cycles(), .stat_wr_max(),
      .stat_buf_hits(buf_hits), .stat_touts(touts), .stat_lat2x(lat2x),
      .dev_rd_cyc(dev_rd_cyc), .dev_wr_cyc(dev_wr_cyc),
      .hr_rst_n(hr_rst_n), .hr_cs_n(hr_cs_n), .hr_ck_p(hr_ck_p), .hr_ck_n(hr_ck_n),
      .hr_dq_o(hr_dq_o), .hr_dq_t(hr_dq_t), .hr_dq_i(hr_dq_i),
      .hr_rwds_o(hr_rwds_o), .hr_rwds_t(hr_rwds_t), .hr_rwds_i(hr_rwds_i)
  );
  assign hr_ready = ad_ready;
  assign hr_fault = touts != 16'h0;

  // the adapter's status on the memory controller's register port (same clock: answered at once)
  wire         dcsr_req, dcsr_we;
  wire [13:0]  dcsr_addr;
  wire [31:0]  dcsr_wdata;
  reg  [31:0]  dcsr_rdata;
  // ---- the LCD's frame buffer (legend_lcdfb.sv): memory on this port from 0x4000_4000, 40,960 bytes of pixels
  // (160 x 128, RGB565, what Linux's simple-framebuffer wants) and at 0x4000_e000 its register. The SoC's
  // request is soc_dcsr_req; everything else on this port sees dcsr_req, which is that without the frame
  // buffer's accesses (the registers below decode five address bits and would answer all over its range).
  // The frame buffer takes the access as the core makes it (byte enables, 64 bits) and answers at once.
  wire         soc_dcsr_req, fb_ack;
  wire [7:0]   dcsr_be;
  wire [63:0]  dcsr_wdata64, fb_q;
  wire         fb_sel = dcsr_addr[13:12] != 2'b00;
  // ---- the SD card host (legend_sd.sv): 0x4000_f000..0x4000_ffff, the last 4 KiB of what is the frame buffer's
  // here (fb_sel covers it, so the registers below do not see it; the frame buffer is kept out by fb_ack).
  // Its interrupt is PLIC source 4; its DMA is the SoC's device port into the cache.
  wire         sd_sel = dcsr_addr[13:10] == 4'b1111;
  wire         sd_ack, sd_irq, sd_x_req, sd_x_we, sd_x_gnt, sd_x_rvalid;
  wire [63:0]  sd_q, sd_x_wdata, sd_x_rdata;
  wire [29:0]  sd_x_addr;
  wire [7:0]   sd_x_be;
  legend_sd u_sd (
      .clk(clk), .rst(rst),
      .req(soc_dcsr_req && sd_sel), .we(dcsr_we), .addr(dcsr_addr[9:1]), .be(dcsr_be), .wdata(dcsr_wdata64),
      .ack(sd_ack), .rdata(sd_q), .irq(sd_irq),
      .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
      .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
      .sd_clk(sd_clk), .sd_cmd_o(sd_cmd_o), .sd_cmd_oe(sd_cmd_oe), .sd_cmd_i(sd_cmd_i),
      .sd_dat_o(sd_dat_o), .sd_dat_oe(sd_dat_oe), .sd_dat_i(sd_dat_i), .sd_cd_n(sd_cd_n));
  // ---- (end of the SD card host)
  assign dcsr_req = soc_dcsr_req && !fb_sel;
  assign fb_ack   = soc_dcsr_req && fb_sel && !sd_sel;
  legend_lcdfb #(.CLK_HZ(CLK_HZ), .MS_CYCLES(LCD_MS_CYCLES)) u_lcdfb (
      .clk(clk), .rst(rst),
      .addr({dcsr_addr[13:12] - 2'b01, dcsr_addr[11:1]}), .we(fb_ack && dcsr_we ? dcsr_be : 8'h00),
      .wdata(dcsr_wdata64), .rdata(fb_q),
      .lcd_rst(lcd_rst), .lcd_dc(lcd_dc), .lcd_copi(lcd_copi), .lcd_clk(lcd_clk), .lcd_cs(lcd_cs),
      .lcd_backlight(lcd_backlight));
  // ---- (end of the frame buffer)
  // ... and the serial flash, one byte at a time: +0x40 write a byte to send (the access is answered when its
  // eight bits are done), read the byte that came back; +0x44 bit 0 the chip select (1 = not selected),
  // bits 15:8 the clock divider (sck = clk / (2 * (div + 1))).
  wire        spi_busy, mon_sck, mon_mosi;
  wire [7:0]  spi_rx;
  reg         spi_cs_q = 1'b1, spi_once;
  reg  [7:0]  spi_div = 8'd1;
  wire        spi_data  = dcsr_req && dcsr_addr[13:11] != 3'b001 && dcsr_addr[4:0] == 5'd16;
  wire        spi_start = spi_data && dcsr_we && !spi_busy && !spi_once;
  legend_spi u_spi (.clk(clk), .rst(rst), .start(spi_start), .tx(dcsr_wdata[7:0]), .div(spi_div),
                    .busy(spi_busy), .rx(spi_rx), .sck(mon_sck), .mosi(mon_mosi), .miso(spi_dq_i[1]));
  // The Ethernet controller's SPI host is the one of the earlier Sonata Linux design, as it is: spi_wb (with
  // spi_core and spi_buf_ram, fpga/rtl/sonata_spi/, unchanged) and the register map Linux's spi-opentitan driver
  // expects, an 8 KiB window at 0x4000_2000 (registers, +0x1000 the transmit buffer, +0x1800 the receive buffer).
  // Its Wishbone port is driven from this register port: one strobe per access, the answer held until the SoC
  // has taken it. As in that design the chip's reset pin is a register of its own (+0x4c bit 0: 1 = the chip is
  // held in reset; 0 after reset), pulsed by the monitor. Bit 1 there (read only) is the chip's interrupt line,
  // which also goes to the PLIC (source 3) -- the earlier design did not connect it, and its driver polls.
  wire        eth_sel  = dcsr_addr[13:11] == 3'b001;
  wire        eth_wb_ack, eth_irq_nc;
  wire [31:0] eth_wb_rdata;
  reg         eth_done = 1'b0, eth_rst_q = 1'b0, eth_mb_once = 1'b0;
  reg  [31:0] eth_rdata_q;
  (* ASYNC_REG = "TRUE" *) reg [1:0] eth_int_s = 2'b11;
  wire        eth_irq  = !eth_int_s[1];
  wire        eth_stb  = dcsr_req && eth_sel && !eth_done;
  spi_wb #(.CSWidth(1), .BufDepth(2048)) u_ethspi (
      .clk_i(clk), .rst_i(rst),
      .wb_adr_i({dcsr_addr[10:0], 2'b00}), .wb_dat_i(dcsr_wdata), .wb_dat_o(eth_wb_rdata), .wb_sel_i(4'hf),
      .wb_we_i(dcsr_we), .wb_cyc_i(eth_stb), .wb_stb_i(eth_stb), .wb_ack_o(eth_wb_ack),
      .irq_o(eth_irq_nc),
      .spi_clk_o(wb_sck), .spi_copi_o(wb_mosi), .spi_cipo_i(eth_miso), .spi_cs_o(wb_cs_n));
  assign eth_rst_n = !eth_rst_q;
  // The same chip as the MAC under the SoC's Ethernet front end (legend_eth, at 0x3000_0000, with its DMA rings):
  // legend_ksz8851 has the pins while that is switched on, spi_wb otherwise (so the monitor, and a kernel with
  // the ks8851 driver, use the chip as before). Registers here: +0x50 bits 7:0 the SCK divider (SCK = clk /
  // (2 (n + 1)); 1 after reset: 12.5 MHz), read: received frames (31:16) and sent (15:0); +0x54 (read) frames
  // dropped as bad (31:16), the sequencer's state (15:8), bit 1 link good, bit 0 the pins are the bridge's.
  // +0x58 a register of the chip, through the bridge (while it has the pins): write {bit 24 write, 23:16 the
  // register, 15:0 the value} to start; read {bit 31 busy, 15:0 what a read returned}. +0x5c the last frame the
  // chip offered: status (31:16) and byte count (15:0); +0x60, +0x64 its first 8 bytes (byte 0 in bits 7:0).
  wire        wb_sck, wb_mosi, wb_cs_n, br_sck, br_mosi, br_cs_n, br_active, eth_on;
  wire [7:0]  br_rx_tdata, br_tx_tdata, br_state;
  wire        br_rx_tvalid, br_rx_tlast, br_rx_tuser, br_tx_tvalid, br_tx_tlast, br_tx_tready;
  wire [47:0] eth_mac;
  wire [15:0] br_status, br_rx_frames, br_rx_bad, br_tx_frames;
  reg  [7:0]  br_div = 8'd1;
  reg         br_mb_go = 1'b0, br_mb_we = 1'b0;
  reg  [7:0]  br_mb_addr = 8'h0;
  reg  [15:0] br_mb_wd = 16'h0;
  wire        br_mb_busy;
  wire [15:0] br_mb_rd;
  wire [31:0] br_last_hdr;
  wire [63:0] br_last_head;
  legend_ksz8851 u_ksz (
      .clk(clk), .rst(rst), .enable(eth_on), .div(br_div), .mac(eth_mac), .active(br_active),
      .rx_tdata(br_rx_tdata), .rx_tvalid(br_rx_tvalid), .rx_tlast(br_rx_tlast), .rx_tuser(br_rx_tuser),
      .tx_tdata(br_tx_tdata), .tx_tvalid(br_tx_tvalid), .tx_tlast(br_tx_tlast), .tx_tready(br_tx_tready),
      .status(br_status), .rx_frames(br_rx_frames), .rx_bad(br_rx_bad), .tx_frames(br_tx_frames), .state_o(br_state),
      .mb_go(br_mb_go), .mb_we(br_mb_we), .mb_addr(br_mb_addr), .mb_wd(br_mb_wd), .mb_busy(br_mb_busy), .mb_rd(br_mb_rd),
      .last_hdr(br_last_hdr), .last_head(br_last_head),
      .sck(br_sck), .cs_n(br_cs_n), .mosi(br_mosi), .miso(eth_miso), .int_n(eth_int_n));
  assign eth_sck  = br_active ? br_sck  : wb_sck;
  assign eth_mosi = br_active ? br_mosi : wb_mosi;
  assign eth_cs_n = br_active ? br_cs_n : wb_cs_n;
  always @(posedge clk) begin
    eth_int_s <= {eth_int_s[0], eth_int_n};
    if (eth_wb_ack) eth_rdata_q <= eth_wb_rdata;
    if (rst) begin eth_done <= 1'b0; eth_rst_q <= 1'b0; br_div <= 8'd1; end
    else begin
      if (!dcsr_req) eth_done <= 1'b0; else if (eth_wb_ack) eth_done <= 1'b1;
      if (dcsr_req && dcsr_we && !eth_sel && dcsr_addr[4:0] == 5'd19) eth_rst_q <= dcsr_wdata[0];
      if (dcsr_req && dcsr_we && !eth_sel && dcsr_addr[4:0] == 5'd20) br_div <= dcsr_wdata[7:0];
      br_mb_go <= 1'b0;
      if (dcsr_req && dcsr_we && !eth_sel && dcsr_addr[4:0] == 5'd22 && !eth_mb_once) begin
        br_mb_go <= 1'b1; br_mb_we <= dcsr_wdata[24]; br_mb_addr <= dcsr_wdata[23:16]; br_mb_wd <= dcsr_wdata[15:0];
      end
      if (!dcsr_req) eth_mb_once <= 1'b0; else if (dcsr_we && dcsr_addr[4:0] == 5'd22) eth_mb_once <= 1'b1;
    end
  end
  wire        dcsr_ack  = eth_sel ? eth_done : dcsr_req && !(spi_data && dcsr_we && (spi_busy || !spi_once));
  // the pins are the line reader's while it reads a line, the monitor's otherwise
  assign spi_sck  = rom_busy ? rom_sck  : mon_sck;
  assign spi_dq_o  = {2'b11, 1'b0, rom_busy ? rom_mosi : mon_mosi};
  assign spi_dq_oe = !rom_busy || rom_dq_oe;
  assign spi_cs_n = rom_busy ? rom_cs_n : spi_cs_q;
  always @(posedge clk) begin
    if (!dcsr_req) spi_once <= 1'b0; else if (spi_start) spi_once <= 1'b1;
    if (rst) begin spi_cs_q <= 1'b1; spi_div <= 8'd1; spi_once <= 1'b0; rom_quad <= 1'b0; end
    else if (dcsr_req && dcsr_we && dcsr_addr[13:11] != 3'b001 && dcsr_addr[4:0] == 5'd17) begin spi_cs_q <= dcsr_wdata[0]; rom_quad <= dcsr_wdata[1]; spi_div <= dcsr_wdata[15:8]; end
  end
  always @(posedge clk) begin
    case (dcsr_addr[4:0])
      5'd16:   dcsr_rdata <= {spi_busy, 23'h0, spi_rx};
      5'd17:   dcsr_rdata <= {16'h0, spi_div, 6'h0, rom_quad, spi_cs_q};
      5'd19:   dcsr_rdata <= {30'h0, eth_irq, eth_rst_q};
      5'd20:   dcsr_rdata <= {br_rx_frames, br_tx_frames};
      5'd21:   dcsr_rdata <= {br_rx_bad, br_state, 6'h0, br_status[0], br_active};
      5'd22:   dcsr_rdata <= {br_mb_busy || br_mb_go, 15'h0, br_mb_rd};
      5'd23:   dcsr_rdata <= br_last_hdr;
      5'd24:   dcsr_rdata <= br_last_head[31:0];
      5'd25:   dcsr_rdata <= br_last_head[63:32];
      5'd0:    dcsr_rdata <= {16'h0, id0};
      5'd1:    dcsr_rdata <= {16'h0, id1};
      5'd2:    dcsr_rdata <= {16'h0, cr0};
      5'd3:    dcsr_rdata <= {16'h0, touts};
      5'd4:    dcsr_rdata <= {16'h0, lat2x};
      5'd5:    dcsr_rdata <= buf_hits;
      5'd6:    dcsr_rdata <= {16'h0, dev_wr_cyc, dev_rd_cyc};
      default: dcsr_rdata <= 32'h0;
    endcase
    if (eth_sel) dcsr_rdata <= eth_rdata_q;
  end

  wire [31:0] clk_meas_hz;
  legend_freq #(.REF_HZ(REF_HZ)) u_freq (
      .ref_clk(ref_clk), .ref_rst(ref_rst), .clk(clk), .rst(rst), .hz(clk_meas_hz));

  wire       reconfig_nc;
  legend64_soc #(.CLK_HZ(CLK_HZ), .BAUD(BAUD), .BUILD_ID(BUILD_ID), .BOOT_HEX(BOOT_HEX),
                .CACHE_LINES_LOG2(CACHE_LINES_LOG2), .TLB_ENTRIES(TLB_ENTRIES),
                .UART_WAIT_MEASURED(1'b1), .MEM_SYNC(1'b1), .MEM_ADDR_BITS(MEM_ADDR_BITS),
                .ROM_BASE(ROM_BASE), .ROM_BITS(ROM_BITS), .ETH_RX_FIFO_AW(10)) u_soc (
      .clk(clk), .rst(rst), .ddr_ready(ad_ready), .ddr_soft(1'b0),
      .clk_meas_hz(clk_meas_hz),
      .mem_req(mem_req), .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata),
      .mem_ack(mem_ack), .mem_rdata(mem_rdata),
      .dcsr_req(soc_dcsr_req), .dcsr_we(dcsr_we), .dcsr_addr(dcsr_addr), .dcsr_wdata(dcsr_wdata),
      .dcsr_ack(dcsr_ack || fb_ack || sd_ack), .dcsr_rdata(sd_sel ? sd_q[31:0] : fb_sel ? fb_q[31:0] : dcsr_rdata),
      .dcsr_be(dcsr_be), .dcsr_wdata64(dcsr_wdata64), .dcsr_wide(fb_sel), .dcsr_rdata_hi(sd_sel ? sd_q[63:32] : fb_q[63:32]),
      .ext_irq2(sd_irq),
      .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
      .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
      .uart_tx(uart_tx), .uart_rx(uart_rx), .led(led), .dip(8'h00), .btn(5'h00),
      .ext_irq(eth_irq),
      // the Ethernet front end's MAC is the KSZ8851 through legend_ksz8851, on this clock
      .mac_clk(clk), .mac_rst(rst), .mac_tx_clk(clk), .mac_tx_rst(rst), .tx_pcs_frames(br_tx_frames),
      .rx_tdata(br_rx_tdata), .rx_tvalid(br_rx_tvalid), .rx_tlast(br_rx_tlast), .rx_tuser(br_rx_tuser),
      .tx_tdata(br_tx_tdata), .tx_tvalid(br_tx_tvalid), .tx_tlast(br_tx_tlast), .tx_tready(br_tx_tready),
      .pcs_status(br_status), .eth_on(eth_on), .eth_mac(eth_mac),
      // no flash
      .fl_addr(), .fl_dq_i(16'hffff), .fl_dq_o(), .fl_dq_t(), .fl_ce_n(), .fl_oe_n(), .fl_we_n(), .fl_adv_n(),
      .reconfig(reconfig_nc)
  );
endmodule

module legend64_sonata #(
    // clk = 25 MHz x MMCM_MULT / MMCM_DIV; the VCO (25 MHz x MMCM_MULT) must be 600..1200 MHz
    parameter int          MMCM_MULT = 32,
    parameter int          MMCM_DIV  = 16,
    parameter real         RD_PHASE  = 98.4375,   // clk_rd after clk, degrees (steps of 45 / MMCM_DIV)
    parameter int          HR_LATENCY = 3,
    parameter logic [15:0] HR_CR0     = 16'h8FE7,
    parameter int unsigned CLK_HZ   = 50_000_000,
    parameter int unsigned BAUD     = 115_200,
    parameter logic [31:0] BUILD_ID = 32'h0,
    parameter              BOOT_HEX = "boot_sonata.hex",
    parameter int          CACHE_LINES_LOG2 = 10,
    parameter int          TLB_ENTRIES      = 8
) (
    input  wire        mainClk,        // 25 MHz
    input  wire        nrst,           // reset button, active low
    output wire [7:0]  usrLed,
    output wire        ser0_tx,
    input  wire        ser0_rx,
    // the application flash; d2 and d3 (write protect, hold) are held high
    output wire        appspi_clk,
    output wire        appspi_cs,
    inout  wire        appspi_d0,
    input  wire        appspi_d1,
    inout  wire        appspi_d2,
    inout  wire        appspi_d3,
    // the Ethernet controller (KSZ8851SNL), 1.8 V
    output wire        ethmac_sclk,
    output wire        ethmac_cs,
    output wire        ethmac_copi,
    input  wire        ethmac_cipo,
    output wire        ethmac_rst,
    input  wire        ethmac_intr,
    // the LCD
    output wire        lcd_rst,
    output wire        lcd_dc,
    output wire        lcd_copi,
    output wire        lcd_clk,
    output wire        lcd_cs,
    output wire        lcd_backlight,
    // the microSD slot
    output wire        microsd_clk,
    inout  wire        microsd_cmd,
    inout  wire        microsd_dat0,
    inout  wire        microsd_dat1,
    inout  wire        microsd_dat2,
    inout  wire        microsd_dat3,
    input  wire        microsd_det,
    inout  wire [7:0]  hyperram_dq,
    inout  wire        hyperram_rwds,
    output wire        hyperram_ckp,
    output wire        hyperram_ckn,
    output wire        hyperram_nrst,
    output wire        hyperram_cs
);
  // ------------------------------------------------------------------ clocks
  // CLKOUT0 is not used: its divider is the fractional one, and the three HyperRAM clocks should
  // come from identical counters (as clkgen_sonata.v of the HyperRAM test).
  wire clk_in, clk_ref, nrst_buf, locked, clk_fb, c0, c270, crd, clk, clk270, clk_rd;
  IBUF u_ibuf_clk (.I(mainClk), .O(clk_in));
  IBUF u_ibuf_rst (.I(nrst), .O(nrst_buf));
  BUFG u_bufg_ref (.I(clk_in), .O(clk_ref));
  MMCME2_ADV #(
      .BANDWIDTH("OPTIMIZED"), .COMPENSATION("ZHOLD"), .STARTUP_WAIT("FALSE"),
      .DIVCLK_DIVIDE(1), .CLKFBOUT_MULT_F(real'(MMCM_MULT)), .CLKFBOUT_PHASE(0.000),
      .CLKOUT0_DIVIDE_F(8.000),
      .CLKOUT1_DIVIDE(MMCM_DIV), .CLKOUT1_PHASE(0.000), .CLKOUT1_DUTY_CYCLE(0.500),
      .CLKOUT2_DIVIDE(MMCM_DIV), .CLKOUT2_PHASE(270.000), .CLKOUT2_DUTY_CYCLE(0.500),
      .CLKOUT3_DIVIDE(MMCM_DIV), .CLKOUT3_PHASE(RD_PHASE), .CLKOUT3_DUTY_CYCLE(0.500),
      .CLKIN1_PERIOD(40.000)
  ) u_mmcm (
      .CLKFBOUT(clk_fb), .CLKFBOUTB(),
      .CLKOUT0(), .CLKOUT0B(), .CLKOUT1(c0), .CLKOUT1B(),
      .CLKOUT2(c270), .CLKOUT2B(), .CLKOUT3(crd), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
      .CLKFBIN(clk_fb),
      .CLKIN1(clk_in), .CLKIN2(1'b0), .CLKINSEL(1'b1),
      .DADDR(7'h0), .DCLK(1'b0), .DEN(1'b0), .DI(16'h0), .DO(), .DRDY(), .DWE(1'b0),
      .PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0), .PSDONE(),
      .CLKINSTOPPED(), .CLKFBSTOPPED(),
      .LOCKED(locked), .PWRDWN(1'b0), .RST(!nrst_buf)
  );
  BUFG u_bufg_clk (.I(c0), .O(clk));
  BUFG u_bufg_270 (.I(c270), .O(clk270));
  BUFG u_bufg_rd (.I(crd), .O(clk_rd));

  (* ASYNC_REG = "TRUE" *) reg [3:0] rst_q = 4'hf;
  (* ASYNC_REG = "TRUE" *) reg [3:0] ref_rst_q = 4'hf;
  always @(posedge clk or negedge locked)
    if (!locked) rst_q <= 4'hf;
    else         rst_q <= {rst_q[2:0], 1'b0};
  always @(posedge clk_ref or negedge locked)
    if (!locked) ref_rst_q <= 4'hf;
    else         ref_rst_q <= {ref_rst_q[2:0], 1'b0};
  wire rst = rst_q[3];
  wire ref_rst = ref_rst_q[3];

  // ------------------------------------------------------------------ HyperRAM pads
  // (the ODDRs and IDDRs are in hr_ddr.v, next to these buffers)
  wire       hr_rst_n, hr_cs_n, hr_ck_p, hr_ck_n, hr_dq_t, hr_rwds_o, hr_rwds_t, hr_rwds_i;
  wire [7:0] hr_dq_o, hr_dq_i;
  genvar gi;
  generate
    for (gi = 0; gi < 8; gi = gi + 1) begin : g_dq
      IOBUF u_iobuf (.IO(hyperram_dq[gi]), .I(hr_dq_o[gi]), .T(hr_dq_t), .O(hr_dq_i[gi]));
    end
  endgenerate
  IOBUF u_iobuf_rwds (.IO(hyperram_rwds), .I(hr_rwds_o), .T(hr_rwds_t), .O(hr_rwds_i));
  OBUF u_obuf_ckp (.I(hr_ck_p), .O(hyperram_ckp));
  OBUF u_obuf_ckn (.I(hr_ck_n), .O(hyperram_ckn));
  OBUF u_obuf_nrst (.I(hr_rst_n), .O(hyperram_nrst));
  OBUF u_obuf_cs (.I(hr_cs_n), .O(hyperram_cs));

  // ------------------------------------------------------------------ the system
  wire [3:0] fl_dq_o, fl_dq_i;
  wire       fl_dq_oe;
  wire [3:0] sd_dat_o, sd_dat_i;
  wire       sd_cmd_o, sd_cmd_oe, sd_cmd_i, sd_dat_oe;
  wire [7:0] soc_led;
  wire       hr_ready, hr_fault;
  legend64_sonata_sys #(.CLK_HZ(CLK_HZ), .REF_HZ(25_000_000), .BAUD(BAUD), .BUILD_ID(BUILD_ID),
                        .BOOT_HEX(BOOT_HEX), .CACHE_LINES_LOG2(CACHE_LINES_LOG2), .TLB_ENTRIES(TLB_ENTRIES),
                        .HR_LATENCY(HR_LATENCY), .HR_CR0(HR_CR0)) u_sys (
      .clk(clk), .clk270(clk270), .clk_rd(clk_rd), .rst(rst), .ref_clk(clk_ref), .ref_rst(ref_rst),
      .uart_tx(ser0_tx), .uart_rx(ser0_rx), .led(soc_led), .hr_ready(hr_ready), .hr_fault(hr_fault),
      .hr_rst_n(hr_rst_n), .hr_cs_n(hr_cs_n), .hr_ck_p(hr_ck_p), .hr_ck_n(hr_ck_n),
      .hr_dq_o(hr_dq_o), .hr_dq_t(hr_dq_t), .hr_dq_i(hr_dq_i),
      .hr_rwds_o(hr_rwds_o), .hr_rwds_t(hr_rwds_t), .hr_rwds_i(hr_rwds_i),
      .spi_sck(appspi_clk), .spi_cs_n(appspi_cs), .spi_dq_o(fl_dq_o), .spi_dq_oe(fl_dq_oe), .spi_dq_i(fl_dq_i),
      .eth_sck(ethmac_sclk), .eth_cs_n(ethmac_cs), .eth_mosi(ethmac_copi), .eth_miso(ethmac_cipo),
      .eth_rst_n(ethmac_rst), .eth_int_n(ethmac_intr),
      .lcd_rst(lcd_rst), .lcd_dc(lcd_dc), .lcd_copi(lcd_copi), .lcd_clk(lcd_clk), .lcd_cs(lcd_cs),
      .lcd_backlight(lcd_backlight),
      .sd_clk(microsd_clk), .sd_cmd_o(sd_cmd_o), .sd_cmd_oe(sd_cmd_oe), .sd_cmd_i(sd_cmd_i),
      .sd_dat_o(sd_dat_o), .sd_dat_oe(sd_dat_oe), .sd_dat_i(sd_dat_i), .sd_cd_n(microsd_det)
  );
  IOBUF u_iobuf_sdcmd (.IO(microsd_cmd),  .I(sd_cmd_o),    .T(!sd_cmd_oe), .O(sd_cmd_i));
  IOBUF u_iobuf_sdd0  (.IO(microsd_dat0), .I(sd_dat_o[0]), .T(!sd_dat_oe), .O(sd_dat_i[0]));
  IOBUF u_iobuf_sdd1  (.IO(microsd_dat1), .I(sd_dat_o[1]), .T(!sd_dat_oe), .O(sd_dat_i[1]));
  IOBUF u_iobuf_sdd2  (.IO(microsd_dat2), .I(sd_dat_o[2]), .T(!sd_dat_oe), .O(sd_dat_i[2]));
  IOBUF u_iobuf_sdd3  (.IO(microsd_dat3), .I(sd_dat_o[3]), .T(!sd_dat_oe), .O(sd_dat_i[3]));
  IOBUF u_iobuf_fl0 (.IO(appspi_d0), .I(fl_dq_o[0]), .T(!fl_dq_oe), .O(fl_dq_i[0]));
  IOBUF u_iobuf_fl2 (.IO(appspi_d2), .I(fl_dq_o[2]), .T(!fl_dq_oe), .O(fl_dq_i[2]));
  IOBUF u_iobuf_fl3 (.IO(appspi_d3), .I(fl_dq_o[3]), .T(!fl_dq_oe), .O(fl_dq_i[3]));
  assign fl_dq_i[1] = appspi_d1;

  // LED7 heartbeat on the core clock (held at zero until the MMCM has locked), LED6 HyperRAM
  // identified, LED5 a HyperRAM read was not answered, 4:0 software (the monitor: 1 started,
  // 3 self-test passed, all five self-test failed)
  reg [24:0] hb;
  always @(posedge clk or negedge locked)
    if (!locked) hb <= 25'd0;
    else         hb <= hb + 1'b1;
  assign usrLed = {hb[24], hr_ready, hr_fault, soc_led[4:0]};
endmodule
