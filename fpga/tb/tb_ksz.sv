// SPDX-License-Identifier: Apache-2.0
// Unit test of legend_eth over legend_ksz8851 and a KSZ8851 model that sends every frame back (ksz8851_qmodel):
// random frames are put in the transmit ring; each must come back into the receive ring, padded to 60 bytes,
// byte for byte, in order, with its checksum -- except those the model marks as CRC errors (byte 13 = 0xEE),
// which the bridge must drop and count.
//   +frames=<n> (default 60)   +div=<n> SCK = clk / (2 (n + 1)) (default 1)   +verilator+seed+<n>
`timescale 1ns / 1ps
module tb;
  logic clk = 0, rst = 1;
  always #10 clk = ~clk;
  logic        reg_sel = 0, reg_we = 0;
  logic [7:0]  reg_addr = 0;
  logic [31:0] reg_wdata = 0, reg_rdata;
  logic        irq, e_req, e_we, e_gnt, e_rvalid = 0, eth_on;
  logic [29:0] e_addr;
  logic [63:0] e_wdata, e_rdata = 0;
  logic [7:0]  e_be, rx_tdata, tx_tdata;
  logic        rx_tvalid, rx_tlast, rx_tuser, tx_tvalid, tx_tlast, tx_tready;
  logic [47:0] mac;
  logic [15:0] status, rx_frames, rx_bad, tx_frames;
  logic        sck, cs_n, mosi, miso, int_n;
  logic [7:0]  div = 8'd1;

  legend_eth #(.RX_FIFO_AW(10)) dut (
      .clk, .rst, .reg_sel, .reg_we, .reg_addr, .reg_wdata, .reg_rdata, .irq, .on(eth_on), .mac,
      .e_req, .e_we, .e_addr, .e_wdata, .e_be, .e_gnt, .e_rvalid, .e_rdata,
      .mac_clk(clk), .mac_rst(rst), .mac_tx_clk(clk), .mac_tx_rst(rst), .tx_pcs_frames(tx_frames),
      .rx_tdata, .rx_tvalid, .rx_tlast, .rx_tuser,
      .tx_tdata, .tx_tvalid, .tx_tlast, .tx_tready, .pcs_status(status));
  legend_ksz8851 #(.POLL_LOG2(12), .MS(50)) u_br (
      .clk, .rst, .enable(eth_on), .div, .mac, .active(),
      .rx_tdata, .rx_tvalid, .rx_tlast, .rx_tuser, .tx_tdata, .tx_tvalid, .tx_tlast, .tx_tready,
      .status, .rx_frames, .rx_bad, .tx_frames, .state_o(),
      .mb_go(1'b0), .mb_we(1'b0), .mb_addr(8'h0), .mb_wd(16'h0), .mb_busy(), .mb_rd(), .last_hdr(), .last_head(),
      .sck, .cs_n, .mosi, .miso, .int_n);
  ksz8851_qmodel chip (.rst_n(!rst), .cs_n, .sck, .mosi, .miso, .int_n);

  int nframes = 60, errors = 0;
  localparam int MEMSZ = 1 << 20;
  logic [7:0] mem[MEMSZ];
  localparam int RX_RING = 32'h1000, TX_RING = 32'h2000, RX_BUF = 32'h10000, TX_AREA = 32'h60000;
  localparam int NRING = 16;
  function automatic logic [63:0] rd64(input int a);
    for (int i = 0; i < 8; i++) rd64[8*i+:8] = mem[a + i];
  endfunction
  task automatic wr64(input int a, input logic [63:0] v);
    for (int i = 0; i < 8; i++) mem[a + i] = v[8*i+:8];
  endtask
  // memory port: granted at random, read data one to three cycles after the grant
  logic gnt_ok = 0;
  int   rd_wait = 0;
  logic [29:0] rd_addr;
  assign e_gnt = e_req && gnt_ok && rd_wait == 0;
  always @(posedge clk) begin
    gnt_ok   <= $urandom_range(0, 3) != 0;
    e_rvalid <= 0;
    if (e_req && e_gnt) begin
      if (e_we) begin for (int i = 0; i < 8; i++) if (e_be[i]) mem[int'(e_addr) + i] = e_wdata[8*i+:8]; end
      else begin rd_addr <= e_addr; rd_wait <= $urandom_range(1, 3); end
    end
    if (rd_wait != 0) begin
      rd_wait <= rd_wait - 1;
      if (rd_wait == 1) begin e_rvalid <= 1; e_rdata <= rd64(int'(rd_addr)); end
    end
  end
  task automatic regw(input logic [7:0] a, input logic [31:0] v);
    @(posedge clk); reg_sel <= 1; reg_we <= 1; reg_addr <= a; reg_wdata <= v;
    @(posedge clk); reg_sel <= 0; reg_we <= 0;
  endtask
  function automatic logic [15:0] sum_le(input logic [7:0] d[], input int from, input int len);
    logic [31:0] s = 0;
    for (int i = from; i < len; i += 2) s += {16'b0, (i + 1 < len) ? d[i + 1] : 8'h00, d[i]};
    while (s[31:16] != 0) s = {16'b0, s[15:0]} + {16'b0, s[31:16]};
    return s[15:0];
  endfunction

  logic [7:0] expq[$][];
  int sent = 0, got = 0, dropped_exp = 0;
  logic up = 0, tx_all = 0;
  logic [15:0] rx_tail_v; logic rx_tail_req = 0, tx_tail_req = 0; logic [15:0] tx_tail_v;
  always begin
    @(posedge clk);
    if (rx_tail_req) begin rx_tail_req = 0; regw(8'h30, 32'(rx_tail_v)); end
    else if (tx_tail_req) begin tx_tail_req = 0; regw(8'h50, 32'(tx_tail_v)); end
  end

  initial begin : main
    void'($value$plusargs("frames=%d", nframes));
    void'($value$plusargs("div=%d", div));
    for (int i = 0; i < MEMSZ; i++) mem[i] = 8'h00;
    for (int i = 0; i < NRING; i++) begin
      wr64(RX_RING + 16 * i, 64'(RX_BUF + 2048 * i)); wr64(RX_RING + 16 * i + 8, 64'h0);
    end
    repeat (10) @(posedge clk); rst <= 0; repeat (10) @(posedge clk);
    regw(8'h20, RX_RING); regw(8'h24, 0); regw(8'h28, NRING);
    regw(8'h40, TX_RING); regw(8'h44, 0); regw(8'h48, NRING);
    regw(8'h30, NRING - 1);
    regw(8'h00, 32'h7);                               // receive, transmit, promiscuous
    up = 1;
  end

  // transmit: a frame at a time when the ring has room
  initial begin : tx
    automatic int head = 0, alloc = TX_AREA;
    wait (up);
    for (int k = 0; k < nframes; k++) begin
      automatic int kind = $urandom_range(0, 9);
      automatic int len = kind < 3 ? $urandom_range(14, 70) : kind < 6 ? $urandom_range(1400, 1514) : $urandom_range(14, 1514);
      automatic logic [7:0] f[] = new[len];
      automatic int a = alloc + $urandom_range(0, 7);
      for (int i = 0; i < len; i++) f[i] = 8'($urandom);
      for (int i = 0; i < 6; i++) f[i] = 8'hff;
      f[6] = 8'(k >> 8); f[7] = 8'(k);
      f[13] = (k % 7 == 3) ? 8'hEE : 8'h00;           // every seventh: the model reports a CRC error
      for (int i = 0; i < len; i++) mem[a + i] = f[i];
      alloc = (a + len + 15) & ~7; if (alloc > MEMSZ - 4096) alloc = TX_AREA;
      if (f[13] == 8'hEE) dropped_exp++;
      else begin
        automatic int n = len < 60 ? 60 : len;
        automatic logic [7:0] e[] = new[n];
        for (int i = 0; i < n; i++) e[i] = i < len ? f[i] : 8'h00;
        expq.push_back(e);
      end
      // wait for room: at most NRING-1 outstanding
      while (((head + 1) % NRING) == int'(dut.tx_head)) @(posedge clk);
      wr64(TX_RING + 16 * head, 64'(a)); wr64(TX_RING + 16 * head + 8, {32'h0, 32'(len)});
      head = (head + 1) % NRING;
      tx_tail_v = 16'(head); tx_tail_req = 1; wait (!tx_tail_req);
      sent++;
      if ($urandom_range(0, 3) == 0) repeat ($urandom_range(0, 20000)) @(posedge clk);
    end
    tx_all = 1;
  end

  // receive: check each frame as it lands
  initial begin : rxc
    automatic int cur = 0, tail = NRING - 1;
    wait (up);
    forever begin
      @(posedge clk);
      if (mem[RX_RING + 16 * cur + 12][0]) begin
        automatic logic [63:0] w = rd64(RX_RING + 16 * cur + 8);
        automatic int len = int'(w[31:0]);
        automatic int a = int'(rd64(RX_RING + 16 * cur)) + 2;
        automatic logic [7:0] e[];
        if (expq.size() == 0) begin $display("ERROR: a frame of %0d bytes nobody sent", len); errors++; end
        else begin
          e = expq.pop_front();
          if (e.size() != len) begin $display("ERROR: rx frame %0d: length %0d, expected %0d", {e[6], e[7]}, len, e.size()); errors++; end
          else begin
            automatic int nb = 0;
            for (int i = 0; i < len; i++) if (mem[a + i] !== e[i]) nb++;
            if (nb != 0) begin $display("ERROR: rx frame %0d: %0d of %0d bytes differ", {e[6], e[7]}, nb, len); errors++; end
            if (w[63:48] !== sum_le(e, 14, len)) begin $display("ERROR: rx frame %0d: checksum %04x, expected %04x", {e[6], e[7]}, w[63:48], sum_le(e, 14, len)); errors++; end
          end
        end
        got++;
        wr64(RX_RING + 16 * cur + 8, 64'h0);
        cur = (cur + 1) % NRING; tail = (tail + 1) % NRING;
        rx_tail_v = 16'(tail); rx_tail_req = 1; wait (!rx_tail_req);
      end
    end
  end

  initial begin : finish
    automatic longint t0;
    wait (up);
    wait (tx_all);
    t0 = $time;
    while (expq.size() != 0 && $time - t0 < 200_000_000) @(posedge clk);
    repeat (20000) @(posedge clk);
    if (expq.size() != 0) begin $display("ERROR: %0d frames never came back", expq.size()); errors++; end
    if (int'(rx_bad) != dropped_exp) begin $display("ERROR: bridge dropped %0d bad frames, expected %0d", rx_bad, dropped_exp); errors++; end
    if (chip.bad != 0) begin $display("ERROR: %0d protocol errors seen by the chip model", chip.bad); errors++; end
    if (!status[0]) begin $display("ERROR: link not reported"); errors++; end
    $display("@@ ksz: %s (%0d sent, %0d received, %0d dropped as bad; bridge rx %0d tx %0d; chip %0d reg reads %0d writes; %0d errors; %0t)",
             errors == 0 ? "PASS" : "FAIL", sent, got, rx_bad, rx_frames, tx_frames, chip.reg_reads, chip.reg_writes, errors, $time);
    $finish;
  end
  initial begin #2s; $display("@@ ksz: FAIL (timeout)"); $finish; end
endmodule
