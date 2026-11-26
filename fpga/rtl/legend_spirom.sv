// SPDX-License-Identifier: Apache-2.0
// legend_spirom: one 64-byte line of a serial NOR flash, for the cache. start with a line number; done for one
// clock with the line in data (byte i of the line in data[8*i +: 8], the flash's bytes in address order).
//   quad = 0: command 13 (read, four address bytes), then 512 bits on dq[1]: 552 clocks of sck.
//   quad = 1: command 6C (fast read quad output, four address bytes), eight dummy clocks, then 128 nibbles on
//             dq[3:0], the high nibble of each byte first: 176 clocks of sck. The flash's QE bit must be set (the
//             monitor checks it before it asks for this), and dq[0], [2], [3] are released for the data.
// sck is clk / 2: it rises in one clock and falls in the next. The flash puts its data out as sck falls and it is
// taken as sck falls again, a whole period later (its own delay, 7 ns, and the pads' are well inside that at
// 50 MHz). dq_oe: this module drives dq[0] (command and address); dq[2] and dq[3] are the caller's to hold high
// while dq_oe is set and to release with it.
module legend_spirom #(
    parameter int LINE_BITS = 19            // 2^LINE_BITS lines: 32 MiB
) (
    input  logic                 clk,
    input  logic                 rst,
    input  logic                 start,
    input  logic                 quad,
    input  logic [LINE_BITS-1:0] line,
    output logic                 busy,
    output logic                 done,
    output logic [511:0]         data,
    output logic                 sck,
    output logic                 cs_n,
    output logic                 mosi,
    output logic                 dq_oe,
    input  logic [3:0]           dq_i
);
  logic [39:0] tx;
  logic [9:0]  k;                 // which clock of sck: 0..39 command and address, then (dummy and) data
  logic        q;                 // this read is a quad one (quad as it was at start)
  logic [9:0]  first, last;       // the first and the last clock whose falling edge takes data
  assign first = q ? 10'd48 : 10'd40;
  assign last  = q ? 10'd175 : 10'd551;
  logic [9:0]  n;                 // which bit (single) or nibble (quad) of the data
  assign n = k - first;
  always_ff @(posedge clk) begin
    done <= 1'b0;
    if (rst) begin
      busy <= 1'b0; sck <= 1'b0; cs_n <= 1'b1; mosi <= 1'b0; k <= 10'd0; tx <= 40'd0; q <= 1'b0; dq_oe <= 1'b1;
    end else if (!busy) begin
      dq_oe <= 1'b1;
      if (start) begin
        busy <= 1'b1; cs_n <= 1'b0; k <= 10'd0; q <= quad;
        tx   <= {quad ? 8'h6c : 8'h13, 32'(line) << 6};
        mosi <= 1'b0;             // the command's first bit (both commands begin with 0)
      end
    end else if (!sck) begin
      sck <= 1'b1;
    end else begin
      sck <= 1'b0;
      if (k >= first) begin
        if (q) data[{6'(n >> 1), !n[0], 2'b00} +: 4] <= dq_i;
        else   data[{6'(n >> 3), 3'd7 - 3'(n)}] <= dq_i[1];
      end
      if (q && k == 10'd39) dq_oe <= 1'b0;      // the address is out: the flash drives all four lines from here
      if (k == last) begin busy <= 1'b0; cs_n <= 1'b1; done <= 1'b1; end
      mosi <= tx[38];
      tx   <= {tx[38:0], 1'b0};
      k    <= k + 10'd1;
    end
  end
endmodule
