// SPDX-License-Identifier: Apache-2.0
// A KSZ8851SNL for the unit test of legend_ksz8851: the SPI framing of ksz8851_model.sv plus the two queues,
// with the transmit side looped back to the receive side (a cable to a switch that sends every frame back).
//   transmit  0xC0 with RXQCR.SDA set: control word, byte count, the frame, padded to whole 32-bit words; held
//             until TXQCR.METFE is written, then "sent" TX_TIME later: padded to 60 bytes (TXCR.TXPE), with
//             4 bytes of CRC, into the receive queue; TXMIR is 6144 less what the queued frames take
//   receive   RXFCTR[15:8] the frames waiting when RXI was last cleared in ISR (as the chip: the count is
//             updated then, not as frames come and go; a host that trusts it otherwise reads frames that are not there); RXFHSR / RXFHBCR describe the first (valid; a frame whose byte 13 is
//             0xEE is marked as a CRC error, to see the host drop it); 0x80 with SDA set reads 4 dummy bytes,
//             the status and count, then the frame; writing RXQCR with RRXEF releases the first frame
//   ISR       RXI (bit 13) when a frame enters the receive queue, LCI (bit 15) when reset is released
//   GRR bit 1 empties both queues.
// Errors in the host's use (a queue access without SDA, a transmit burst of the wrong length, a write of
// METFE with nothing written) are counted in `bad` and printed.
module ksz8851_qmodel #(
    parameter realtime TX_TIME = 20us
) (
    input  logic rst_n, input logic cs_n, input logic sck, input logic mosi, output logic miso, output logic int_n
);
  logic [7:0] r [256];
  logic [7:0] sh, b0, out;
  int   nbit, nbyte, k;
  int   reg_reads = 0, reg_writes = 0, bad = 0, tx_frames = 0, rx_frames = 0, rx_released = 0, rx_bad_marked = 0;
  logic [7:0] aw;
  logic [3:0] be;
  logic [7:0] txq_bytes[$];                 // the burst being written
  logic [7:0] pend[$][];                    // written, not yet enqueued
  logic [7:0] sending[$][];                 // enqueued, not yet sent
  logic [7:0] rxq[$][];                     // received, with CRC
  int   tx_used = 0, rx_count = 0;
  function automatic int nth_enabled(input int n);
    int c = 0;
    for (int i = 0; i < 4; i++) if (be[i]) begin if (c == n) return i; c++; end
    return -1;
  endfunction
  function automatic int align4(input int n); return (n + 3) & ~3; endfunction
  function automatic logic [7:0] rd(input logic [7:0] a);   // a register byte as the chip shows it
    logic [15:0] st, n;
    if (rxq.size() != 0) begin
      st = 16'h8000 | ((rxq[0].size() > 13 && rxq[0][13] == 8'hEE) ? 16'h0001 : 16'h0000);
      n = 16'(rxq[0].size());
    end else begin st = 16'h0; n = 16'h0; end
    case (a)
      8'h78: return 8'(6144 - tx_used);          8'h79: return 8'((6144 - tx_used) >> 8);
      8'h7C: return st[7:0];                      8'h7D: return st[15:8];
      8'h7E: return n[7:0];                       8'h7F: return n[15:8];
      8'h9D: return 8'(rx_count > 255 ? 255 : rx_count);
      default: return r[a];
    endcase
  endfunction
  task automatic init;
    for (int i = 0; i < 256; i++) r[i] = 8'h00;
    r[8'hC0] = 8'h72; r[8'hC1] = 8'h88;
    r[8'hF8] = 8'h20;                                   // P1SR: link good
    pend.delete(); sending.delete(); rxq.delete(); tx_used = 0; rx_count = 0;
  endtask
  task automatic send_later(input logic [7:0] f[]);
    fork begin
      automatic logic [7:0] g[] = f;
      automatic int n = g.size() < 60 ? 60 : g.size();
      automatic logic [7:0] w[] = new[n + 4];
      #(TX_TIME);
      for (int i = 0; i < n + 4; i++) w[i] = i < g.size() ? g[i] : i < n ? 8'h00 : 8'hC5;   // CRC: not checked
      tx_used -= align4(g.size() + 4);
      rxq.push_back(w); rx_frames++;
      if (g.size() > 13 && g[13] == 8'hEE) rx_bad_marked++;
      r[8'h93] = r[8'h93] | 8'h20;                      // RXI
    end join_none
  endtask
  initial begin init(); miso = 1'b1; nbit = 0; nbyte = 0; out = 8'hff; end
  always @(negedge rst_n) init();
  always @(posedge rst_n) r[8'h93] = r[8'h93] | 8'h80;
  assign int_n = !(rst_n && (({r[8'h93], r[8'h92]} & {r[8'h91], r[8'h90]}) != 16'h0));
  wire sda = r[8'h82][3];
  always @(negedge cs_n) begin nbit = 0; nbyte = 0; out = 8'hff; miso = 1'b1; txq_bytes.delete(); end
  always @(posedge sck) if (!cs_n && rst_n) begin
    sh = {sh[6:0], mosi}; nbit++;
    if (nbit == 8) begin
      nbit = 0; out = 8'hff;
      if (nbyte == 0) begin
        b0 = sh;
        if (sh[7] && !sda) begin bad++; $display("@@ ksz8851 qmodel: queue access without SDA"); end
        if (sh[7:6] == 2'b10) out = 8'h00;              // first dummy byte
      end else if (b0[7:6] == 2'b11) txq_bytes.push_back(sh);
      else if (b0[7:6] == 2'b10) begin                  // byte nbyte + 1 of the receive queue read
        automatic int j = nbyte;                        // 1..4 dummy, 5..6 status, 7..8 count, 9.. frame
        automatic logic [15:0] st = {rd(8'h7D), rd(8'h7C)}, n = {rd(8'h7F), rd(8'h7E)};
        if (j < 4) out = 8'h00;
        else if (j == 4) out = st[7:0];
        else if (j == 5) out = st[15:8];
        else if (j == 6) out = n[7:0];
        else if (j == 7) out = n[15:8];
        else if (rxq.size() != 0 && j - 8 < rxq[0].size()) out = rxq[0][j - 8];
        else out = 8'h00;
      end else if (nbyte == 1) begin
        aw = {b0[1:0], sh[7:4], 2'b00}; be = b0[5:2];
        if (be == 4'h0) begin bad++; $display("@@ ksz8851 qmodel: no byte enabled"); end
        if (!b0[6]) begin reg_reads++; k = nth_enabled(0); if (k >= 0) out = rd(aw + 8'(k)); end
        else reg_writes++;
      end else begin
        k = nth_enabled(nbyte - 2);
        if (b0[6]) begin
          if (k < 0) begin bad++; $display("@@ ksz8851 qmodel: more bytes written than enabled"); end
          else begin
            automatic logic [7:0] a = aw + 8'(k);
            if (a == 8'h92 || a == 8'h93) begin
              if (a == 8'h93 && sh[5]) rx_count = rxq.size();        // RXI cleared: the count is taken
              r[a] = r[a] & ~sh;
            end
            else if (a == 8'h26 && sh[1]) begin pend.delete(); sending.delete(); rxq.delete(); tx_used = 0; end
            else if (a == 8'h82 && sh[0]) begin                       // RRXEF: release the first frame
              if (rxq.size() == 0) begin bad++; $display("@@ ksz8851 qmodel: frame released with none waiting"); end
              else begin void'(rxq.pop_front()); rx_released++; end
              r[a] = sh & 8'hFE;
            end else if (a == 8'h80 && sh[0]) begin                   // METFE: enqueue what was written
              if (pend.size() == 0) begin bad++; $display("@@ ksz8851 qmodel: METFE with no frame written"); end
              while (pend.size() != 0) begin send_later(pend.pop_front()); tx_frames++; end
            end else if (a != 8'hC0 && a != 8'hF8) r[a] = sh;
          end
        end else begin
          k = nth_enabled(nbyte - 1);
          if (k >= 0) out = rd(aw + 8'(k));
        end
      end
      nbyte++;
    end
  end
  always @(negedge sck) if (!cs_n) miso = rst_n ? out[7 - nbit] : 1'b1;
  always @(posedge cs_n) if (rst_n) begin
    if (nbit != 0) begin bad++; $display("@@ ksz8851 qmodel: chip select released inside a byte (%0d bits)", nbit); end
    else if (nbyte != 0 && !b0[7] && nbyte != 2 + $countones(be)) begin
      bad++; $display("@@ ksz8851 qmodel: register access of %0d bytes with enables %b", nbyte, be);
    end else if (nbyte != 0 && b0[7:6] == 2'b11) begin
      automatic int n = txq_bytes.size() >= 4 ? {txq_bytes[3], txq_bytes[2]} & 16'h0fff : -1;
      if (n < 0 || txq_bytes.size() != 4 + align4(n)) begin
        bad++; $display("@@ ksz8851 qmodel: transmit burst of %0d bytes for a frame of %0d", txq_bytes.size(), n);
      end else begin
        automatic logic [7:0] f[] = new[n];
        for (int i = 0; i < n; i++) f[i] = txq_bytes[4 + i];
        pend.push_back(f); tx_used += align4(n + 4);
        if (tx_used > 6144) begin bad++; $display("@@ ksz8851 qmodel: transmit memory overfilled"); end
      end
    end
  end
endmodule
