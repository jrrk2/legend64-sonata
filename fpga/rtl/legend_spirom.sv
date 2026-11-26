// SPDX-License-Identifier: Apache-2.0
// legend_spirom: one 64-byte line of a serial NOR flash, for the cache. start with a line number: command 13
// (read, four address bytes), the address, then 512 bits; done for one clock with the line in data (byte i of
// the line in data[8*i +: 8], the flash's bytes in address order). sck is clk / 2: it rises in one clock and
// falls in the next; the flash puts each bit out as sck falls and it is taken as sck falls again, a whole
// period later (its own delay, 7 ns, and the pads' are well inside that at 50 MHz).
module legend_spirom #(
    parameter int LINE_BITS = 19            // 2^LINE_BITS lines: 32 MiB
) (
    input  logic                 clk,
    input  logic                 rst,
    input  logic                 start,
    input  logic [LINE_BITS-1:0] line,
    output logic                 busy,
    output logic                 done,
    output logic [511:0]         data,
    output logic                 sck,
    output logic                 cs_n,
    output logic                 mosi,
    input  logic                 miso
);
  logic [39:0] tx;
  logic [9:0]  k;                 // which bit's clock: 0..39 command and address, 40..551 data
  logic        miso_q;
  always_ff @(posedge clk) begin
    done   <= 1'b0;
    miso_q <= miso;               // (unused but for the pad register; the data is taken straight from miso below)
    if (rst) begin
      busy <= 1'b0; sck <= 1'b0; cs_n <= 1'b1; mosi <= 1'b0; k <= 10'd0; tx <= 40'd0;
    end else if (!busy) begin
      if (start) begin
        busy <= 1'b1; cs_n <= 1'b0; k <= 10'd0;
        tx   <= {8'h13, 32'(line) << 6};
        mosi <= 1'b0;             // the command's first bit (13 = 0001_0011)
      end
    end else if (!sck) begin
      sck <= 1'b1;
    end else begin
      sck <= 1'b0;
      if (k >= 10'd40) data[{6'(k - 10'd40 >> 3), 3'd7 - 3'(k - 10'd40)}] <= miso;
      if (k == 10'd551) begin busy <= 1'b0; cs_n <= 1'b1; done <= 1'b1; end
      mosi <= tx[38];
      tx   <= {tx[38:0], 1'b0};
      k    <= k + 10'd1;
    end
  end
endmodule
