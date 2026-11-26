// SPDX-License-Identifier: Apache-2.0
// legend_spi: one byte at a time over SPI (mode 0, most significant bit first), for the board's serial flash.
// start with tx: eight clocks of sck, tx out on mosi (changing as sck falls), miso sampled as sck rises;
// busy until the eighth bit is in rx. sck is clk / (2 * (div + 1)). cs_n is the caller's.
module legend_spi (
    input  logic       clk,
    input  logic       rst,
    input  logic       start,
    input  logic [7:0] tx,
    input  logic [7:0] div,
    output logic       busy,
    output logic [7:0] rx,
    output logic       sck,
    output logic       mosi,
    input  logic       miso
);
  logic [7:0] tsh, rsh, dcnt;
  logic [3:0] n;                 // bits still to go
  (* ASYNC_REG = "TRUE" *) logic [1:0] miso_s;
  always_ff @(posedge clk) begin
    miso_s <= {miso_s[0], miso};
    if (rst) begin
      busy <= 1'b0; sck <= 1'b0; mosi <= 1'b0; n <= 4'd0; dcnt <= 8'd0; tsh <= 8'd0; rsh <= 8'd0; rx <= 8'd0;
    end else if (!busy) begin
      if (start) begin busy <= 1'b1; tsh <= {tx[6:0], 1'b0}; mosi <= tx[7]; n <= 4'd8; dcnt <= div; end
    end else if (dcnt != 8'd0) begin
      dcnt <= dcnt - 8'd1;
    end else begin
      dcnt <= div;
      if (!sck) begin              // rising edge: the device takes mosi
        sck <= 1'b1;
        n   <= n - 4'd1;
      end else begin               // falling edge. The device's bit is taken here, at the END of its bit time: it
        sck <= 1'b0;               // was put out as sck last fell, a whole period ago, and the synchroniser's two
        rsh <= {rsh[6:0], miso_s[1]};   // clocks and the device's own delay are well inside that (div >= 1)
        if (n == 4'd0) begin busy <= 1'b0; rx <= {rsh[6:0], miso_s[1]}; end
        else begin mosi <= tsh[7]; tsh <= {tsh[6:0], 1'b0}; end
      end
    end
  end
endmodule
