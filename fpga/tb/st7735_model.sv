// SPDX-License-Identifier: Apache-2.0
// The Sonata's LCD as the simulation sees it: an ST7735 on its write-only SPI (mode 0, most significant bit
// first, the DC pin read with the last bit of a byte: 0 a command, 1 a parameter or pixel data).
// Everything that is not pixel data is kept, with its time, in log[] ({dc, byte}) for the testbench to compare
// with the reference sequence. Pixels (after RAMWR, two bytes each, 16 bits per pixel as COLMOD 05 sets) go
// through the window CASET/RASET set into work[]; when the window is full the frame is copied to frame[] and
// counted. frame[] is what the panel SHOWS, as RGB565 with red in bits 15:11: with MADCTL's BGR bit set the
// panel takes bits 15:11 of what it is sent as blue, so the two are exchanged here. Counted as errors (bad): a
// chip select released within a byte, pixels while asleep or before COLMOD 05, a window that is not within
// 160 x 128 in the landscape orientation (MADCTL MV), an SPI clock faster than the 66 ns the data sheet allows.
`timescale 1ns/1ps
module st7735_model (
    input wire rst_n,
    input wire cs_n,
    input wire sck,
    input wire mosi,
    input wire dc
);
  localparam int W = 160, H = 128, LOGN = 4096;
  logic [15:0] frame [W * H];
  logic [15:0] work [W * H];
  logic [8:0]  log [LOGN];
  realtime     log_t [LOGN];
  int          nlog = 0, frames = 0, resets = 0, bad = 0, npix = 0;
  realtime     t_rst_low = 0, t_rst_high = 0, t_frame = 0, frame_period = 0, t_sck = 0, min_sck = 1.0e9;
  logic [7:0]  sh = 0, cmd = 0, madctl = 0, colmod = 0, hi = 0;
  int          nbit = 0, npar = 0, xs = 0, xe = 0, ys = 0, ye = 0, x = 0, y = 0;
  bit          asleep = 1, on = 0, second = 0;

  always @(negedge rst_n) begin resets++; t_rst_low = $realtime; asleep = 1; on = 0; madctl = 0; colmod = 0; cmd = 0; nlog = 0; end
  always @(posedge rst_n) t_rst_high = $realtime;
  always @(posedge cs_n) begin if (nbit != 0) bad++; nbit = 0; end

  task automatic pixel(input logic [15:0] p);
    if (asleep || colmod != 8'h05 || !madctl[5] || x >= W || y >= H) bad++;
    else work[y * W + x] = madctl[3] ? {p[4:0], p[10:5], p[15:11]} : p;
    npix++;
    if (x == xe) begin
      x = xs;
      if (y == ye) begin
        y = ys;
        for (int i = 0; i < W * H; i++) frame[i] = work[i];
        frames++;
        frame_period = $realtime - t_frame; t_frame = $realtime;
      end else y++;
    end else x++;
  endtask

  always @(posedge sck) if (!cs_n) begin
    if (t_sck != 0 && $realtime - t_sck < min_sck) min_sck = $realtime - t_sck;
    t_sck = $realtime;
    sh = {sh[6:0], mosi};
    nbit++;
    if (nbit == 8) begin
      nbit = 0;
      if (!rst_n) bad++;
      else if (!dc) begin
        cmd = sh; npar = 0; second = 0;
        if (nlog < LOGN) begin log[nlog] = {1'b0, sh}; log_t[nlog] = $realtime; nlog++; end
        case (sh)
          8'h01: begin asleep = 1; on = 0; madctl = 0; colmod = 0; end
          8'h11: asleep = 0;
          8'h29: on = 1;
          8'h2c: begin x = xs; y = ys; end
          default: ;
        endcase
      end else if (cmd == 8'h2c) begin
        if (second) pixel({hi, sh}); else hi = sh;
        second = !second;
      end else begin
        if (nlog < LOGN) begin log[nlog] = {1'b1, sh}; log_t[nlog] = $realtime; nlog++; end
        case (cmd)
          8'h36: madctl = sh;
          8'h3a: colmod = sh;
          8'h2a: begin if (npar == 1) xs = sh; if (npar == 3) xe = sh; end
          8'h2b: begin if (npar == 1) ys = sh; if (npar == 3) ye = sh; end
          default: ;
        endcase
        npar++;
      end
    end
  end
  always @(sck) if (min_sck < 66.0 && min_sck > 0) begin bad++; min_sck = 1.0e9; end

  // the frame as a picture (binary PPM)
  task automatic ppm(input string name);
    int f = $fopen(name, "wb");
    $fwrite(f, "P6\n%0d %0d\n255\n", W, H);
    for (int i = 0; i < W * H; i++)
      $fwrite(f, "%c%c%c", {frame[i][15:11], frame[i][15:13]}, {frame[i][10:5], frame[i][10:9]}, {frame[i][4:0], frame[i][4:2]});
    $fclose(f);
  endtask
endmodule
