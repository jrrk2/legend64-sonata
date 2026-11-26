// SPDX-License-Identifier: Apache-2.0
// A serial NOR flash as the monitor uses the board's W25Q256: SPI mode 0, single bit; 9F identify, 05 status,
// 06 write enable, 13 read (4-byte address), 12 page program (4-byte address, within one 256-byte page),
// DC erase 64 KiB (4-byte address). Erase and program take BUSY_NS of busy time. Programming only clears bits.
// This is a reading of the data sheet for simulation; the board is the proof.
module spiflash_model #(parameter int AW = 23, parameter int BUSY_NS = 20000) (
    input  logic cs_n, input logic sck, input logic mosi, output logic miso,
    output logic [3:0] q, output logic q_oe          // the four lines while a quad read's data is going out
);
  logic [7:0] mem [0:(1 << AW) - 1];
  initial for (int i = 0; i < (1 << AW); i++) mem[i] = 8'hff;
  logic [7:0] sh, cmd, out;
  int   nbit, nbyte;
  logic [31:0] addr;
  bit   wel = 0;
  bit   qe  = 0;             // status register 2 bit 1 (non-volatile in the part); +flash_qe starts with it set
  int   nclk;
  initial begin q_oe = 0; q = 4'hf; if ($test$plusargs("flash_qe")) qe = 1; end
  realtime busy_until = 0;
  int   programmed = 0, erased = 0, bad = 0;
  wire  busy = $realtime < busy_until;
  logic [7:0] page [256]; int pn; logic [31:0] paddr;
  function automatic logic [7:0] reply(input int k);     // the byte sent while byte k (0 = the command) is received
    if (cmd == 8'h9f) return k == 0 ? 8'hef : k == 1 ? 8'h40 : 8'h19;
    if (cmd == 8'h05) return {6'b0, wel, busy};
    if (cmd == 8'h35) return {6'b0, qe, 1'b0};
    if (cmd == 8'h13 && k >= 4) return mem[(addr + 32'(k - 4)) & ((1 << AW) - 1)];
    return 8'hff;
  endfunction
  always @(negedge cs_n) begin nbit = 0; nbyte = 0; cmd = 8'h00; pn = 0; miso = 1'b1; nclk = 0; q_oe = 0; end
  always @(posedge sck) if (!cs_n) begin
    sh = {sh[6:0], mosi}; nbit++; nclk++;
    if (nbit == 8) begin
      nbit = 0;
      if (nbyte == 0) cmd = sh;
      else if (nbyte <= 4 && (cmd == 8'h13 || cmd == 8'h12 || cmd == 8'hdc || cmd == 8'h6c)) addr = {addr[23:0], sh};
      else if (nbyte == 1 && cmd == 8'h31) page[0] = sh;
      else if (cmd == 8'h12 && pn < 256) begin if (pn == 0) paddr = addr; page[pn] = sh; pn++; end
      nbyte++;
      out = reply(nbyte - 1);
    end
  end
  always @(negedge sck) if (!cs_n) begin
    miso = out[7 - nbit];
    if (cmd == 8'h6c && nclk >= 48) begin          // command, address and eight dummy clocks are done: nibbles
      automatic int n = nclk - 48;
      automatic logic [7:0] b = mem[(addr + 32'(n / 2)) & ((1 << AW) - 1)];
      if (!qe) begin bad++; $display("@@ flash model: quad read with QE clear"); end
      q = (n & 1) ? b[3:0] : b[7:4]; q_oe = 1;
    end
  end
  always @(posedge cs_n) q_oe = 0;
  always @(posedge cs_n) begin
    if (busy && cmd != 8'h05 && nbyte != 0) begin bad++; $display("@@ flash model: command %h while busy", cmd); end
    else if (cmd == 8'h06 && nbyte == 1) wel = 1;
    else if (cmd == 8'h31 && nbyte == 2) begin if (!wel) begin bad++; $display("@@ flash model: status write without write enable"); end else begin qe = page[0][1]; wel = 0; busy_until = $realtime + BUSY_NS; end end
    else if (cmd == 8'h12 && nbyte > 5) begin
      if (!wel) begin bad++; $display("@@ flash model: program without write enable"); end
      else begin
        for (int i = 0; i < pn; i++) mem[({paddr[31:8], 8'h0} + ((paddr[7:0] + i) & 255)) & ((1 << AW) - 1)] &= page[i];
        programmed += pn; wel = 0; busy_until = $realtime + BUSY_NS;
      end
    end else if (cmd == 8'hdc && nbyte == 5) begin
      if (!wel) begin bad++; $display("@@ flash model: erase without write enable"); end
      else begin
        for (int i = 0; i < 65536; i++) mem[({addr[31:16], 16'h0} + i) & ((1 << AW) - 1)] = 8'hff;
        erased++; wel = 0; busy_until = $realtime + BUSY_NS;
      end
    end
  end
endmodule
