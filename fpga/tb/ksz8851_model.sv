// SPDX-License-Identifier: Apache-2.0
// The SPI side of a KSZ8851SNL, as far as checking a host's framing needs: mode 0, most significant bit first.
//   byte 0: opcode [7:6] (00 read a register, 01 write one, 10 read the receive queue, 11 write the transmit
//           queue), byte enables [5:2], address bits 7:6 in [1:0];  byte 1: address bits 5:2 in [7:4]
//   then, for a register access, the enabled bytes of that 32-bit word, lowest first.
// Registers are a plain 256-byte store with the chip ID (0x8872) at 0xC0, except: ISR (0x92) is cleared by
// writing ones, and has "link changed" (bit 15) set when the reset pin is released; INTRN is low while
// ISR & IER (0x90) is not zero. Queue accesses are only counted. Out of reset the chip ignores nothing; in
// reset (rst_n low) it does not answer. This is a reading of the data sheet for simulation; the board is the proof.
module ksz8851_model (
    input  logic rst_n, input logic cs_n, input logic sck, input logic mosi, output logic miso, output logic int_n
);
  logic [7:0] r [256];
  logic [7:0] sh, b0, out;
  int   nbit, nbyte, k;
  int   reg_reads = 0, reg_writes = 0, q_bytes = 0, bad = 0, resets = 0;
  logic [7:0] aw;                      // address of the 32-bit word
  logic [3:0] be;
  function automatic int nth_enabled(input int n);   // the offset of the n-th enabled byte, -1 if there is none
    int c = 0;
    for (int i = 0; i < 4; i++) if (be[i]) begin if (c == n) return i; c++; end
    return -1;
  endfunction
  task automatic init;
    for (int i = 0; i < 256; i++) r[i] = 8'h00;
    r[8'hC0] = 8'h72; r[8'hC1] = 8'h88;                // CIDER
    r[8'h08] = 8'h01; r[8'h09] = 8'h00;                // CCR: no EEPROM, 32-pin package bit as the SNL reads
    r[8'h10] = 8'h63; r[8'h11] = 8'h89; r[8'h12] = 8'hA1; r[8'h13] = 8'h10; r[8'h14] = 8'h10; r[8'h15] = 8'h00;  // MAC
  endtask
  initial begin init(); miso = 1'b1; nbit = 0; nbyte = 0; out = 8'hff; end
  always @(negedge rst_n) begin init(); resets++; end
  always @(posedge rst_n) r[8'h93] = r[8'h93] | 8'h80;  // link changed
  assign int_n = !(rst_n && (({r[8'h93], r[8'h92]} & {r[8'h91], r[8'h90]}) != 16'h0));
  always @(negedge cs_n) begin nbit = 0; nbyte = 0; out = 8'hff; miso = 1'b1; end
  always @(posedge sck) if (!cs_n && rst_n) begin
    sh = {sh[6:0], mosi}; nbit++;
    if (nbit == 8) begin
      nbit = 0; out = 8'hff;
      if (nbyte == 0) begin
        b0 = sh;
        if (sh[7]) out = 8'h5a;                       // a queue access has a one-byte command
      end else if (b0[7]) begin
        q_bytes++; out = 8'(8'h5a + nbyte);
      end else if (nbyte == 1) begin
        aw = {b0[1:0], sh[7:4], 2'b00}; be = b0[5:2];
        if (be == 4'h0) begin bad++; $display("@@ ksz8851 model: no byte enabled"); end
        if (!b0[6]) begin reg_reads++; k = nth_enabled(0); if (k >= 0) out = r[aw + 8'(k)]; end
        else reg_writes++;
      end else begin
        k = nth_enabled(nbyte - 2);
        if (b0[6]) begin                              // write
          if (k < 0) begin bad++; $display("@@ ksz8851 model: more bytes written than enabled"); end
          else if (aw + 8'(k) == 8'h92 || aw + 8'(k) == 8'h93) r[aw + 8'(k)] = r[aw + 8'(k)] & ~sh;
          else if (aw != 8'hC0) r[aw + 8'(k)] = sh;
        end else begin
          k = nth_enabled(nbyte - 1);
          if (k >= 0) out = r[aw + 8'(k)];
        end
      end
      nbyte++;
    end
  end
  always @(negedge sck) if (!cs_n) miso = rst_n ? out[7 - nbit] : 1'b1;
  always @(posedge cs_n) if (rst_n) begin
    if (nbit != 0) begin bad++; $display("@@ ksz8851 model: chip select released inside a byte (%0d bits)", nbit); end
    else if (nbyte != 0 && !b0[7] && nbyte != 2 + $countones(be)) begin
      bad++; $display("@@ ksz8851 model: register access of %0d bytes with enables %b", nbyte, be);
    end
  end
endmodule
