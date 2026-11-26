// SPDX-License-Identifier: Apache-2.0
// legend_freq: the frequency of clk in hertz, measured against a reference clock of known
// frequency: a gate that turns over every eighth of a second of the reference is counted in clk.
// The result reads zero until the first whole gate has passed, and is good to +-8 Hz. Software
// reads it (the SoC's register 0x2000_0014), so nothing has to be told what the core clock is:
// a bitstream whose MMCM is reprogrammed still reports, and gives Linux, its true clock.
module legend_freq #(
    parameter int unsigned REF_HZ = 100_000_000
) (
    input  wire        ref_clk,
    input  wire        ref_rst,
    input  wire        clk,
    input  wire        rst,
    output reg  [31:0] hz
);
  reg [27:0] r_cnt;
  reg        gate;
  always @(posedge ref_clk) begin
    if (ref_rst) begin
      r_cnt <= 28'd0; gate <= 1'b0;
    end else if (r_cnt == REF_HZ / 8 - 1) begin
      r_cnt <= 28'd0; gate <= !gate;
    end else r_cnt <= r_cnt + 28'd1;
  end
  (* ASYNC_REG = "TRUE" *) reg [2:0] g_s;
  reg [28:0] cnt;
  reg        seen;
  always @(posedge clk) begin
    g_s <= {g_s[1:0], gate};
    if (rst) begin
      g_s <= 3'b000; cnt <= 29'd0; seen <= 1'b0; hz <= 32'd0;
    end else if (g_s[2] != g_s[1]) begin
      if (seen) hz <= {cnt, 3'b000};
      seen <= 1'b1;
      cnt  <= 29'd1;
    end else cnt <= cnt + 29'd1;
  end
endmodule
