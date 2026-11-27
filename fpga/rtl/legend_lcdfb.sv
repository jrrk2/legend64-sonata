// SPDX-License-Identifier: Apache-2.0
// legend_lcdfb: the Sonata board's LCD (ST7735, 160x128, write-only SPI) as a frame buffer the processor reads
// and writes as memory.  160 x 128 pixels of 16 bits (RGB565: red in bits 15:11, green 10:5, blue 4:0), row by
// row from the top left, two bytes a pixel, low byte first: 40,960 bytes in ten block RAMs.  After reset the
// panel is initialised and then redrawn from the memory for ever.
//
// The display side is lcd_text.v of the earlier Sonata Linux design (synthgui projects/sonata_romlinux-src/rtl,
// itself from sonata-lib/lcd_dbg.v) without its text mode: the same byte engine (SPI mode 0, chip select
// released after every command and parameter byte, held through the pixels of a frame), the same sequencer and
// the same ROM (sonata_lcd/lcd_init_rom.v, sonata-lib's file as it is: the reset pulse, the three ST7735
// scripts of sonata-system's driver, MADCTL A8 = landscape, BGR; from entry 256 the frame header: the window
// 0..159 x 0..127 and RAMWR).  As there, red and blue are exchanged on the way out (the panel is set to BGR),
// and the backlight goes on when the panel has been initialised.  The SPI clock is clk / (2 SPI_DIV), at most
// 12.5 MHz (there clk / 4 at 50 MHz; the ST7735 takes 15 MHz); a pixel takes 34 SPI_DIV clocks, a frame
// 27.9 ms at 50 MHz: 36 frames a second.
//
// Processor side: doubleword index, byte enables, the answer one clock after the address (a write is done in
// every clock in which we is not zero; a read does nothing).  Doublewords 0..5119 are the pixels.  Doubleword
// 5120 is a register: bit 0 (read only) the panel has been initialised; bit 1 show a test pattern made here
// (sixteen-pixel bars: white, yellow, cyan, green, magenta, red, blue, black, white, yellow) instead of the
// memory -- tells the display path from the memory and the bus; bits 63:32 (read only) the frames sent.
module legend_lcdfb #(
    parameter int unsigned CLK_HZ    = 50_000_000,
    parameter int unsigned MS_CYCLES = CLK_HZ / 1000,   // clocks in a millisecond of the ROM's delays (simulation: fewer)
    parameter bit          SWAP_RB   = 1'b1
) (
    input  wire         clk,
    input  wire         rst,
    input  wire  [12:0] addr,
    input  wire  [7:0]  we,
    input  wire  [63:0] wdata,
    output logic [63:0] rdata,
    output logic        lcd_rst,
    output wire         lcd_dc,
    output wire         lcd_copi,
    output logic        lcd_clk,
    output logic        lcd_cs,
    output wire         lcd_backlight
);
  localparam int unsigned SPI_DIV = (CLK_HZ + 24_999_999) / 25_000_000;
  localparam int unsigned NPIX    = 160 * 128;

  // ---- the memory: five pairs of 1024 x 32 (a pair is 1024 doublewords), the processor on the read/write
  // port of each, the display on the read port
  logic [14:0] pa;                       // the pixel the display is at
  logic [31:0] cq [10], dq [10];
  logic [2:0]  cblk_q, dblk_q;
  logic        dlane_q, dhalf_q;
  genvar g;
  generate
    for (g = 0; g < 10; g = g + 1) begin : g_ram
      wire sel = addr[12:10] == 3'(g / 2);
      legend_tdp_be #(.AW(10), .NB(4)) u_ram (
          .clk(clk), .a_addr(pa[11:2]), .a_q(dq[g]),
          .b_addr(addr[9:0]), .b_we(sel ? we[4 * (g % 2) +: 4] : 4'h0), .b_d(wdata[32 * (g % 2) +: 32]), .b_q(cq[g]));
    end
  endgenerate

  logic        test, ready;
  logic [31:0] frames;
  always_ff @(posedge clk) begin
    cblk_q  <= addr[12:10];
    dblk_q  <= pa[14:12];
    dlane_q <= pa[1];
    dhalf_q <= pa[0];
    if (rst) test <= 1'b0;
    else if (addr == 13'd5120 && we[0]) test <= wdata[1];
  end
  always_comb begin
    case (cblk_q)
      3'd0:    rdata = {cq[1], cq[0]};
      3'd1:    rdata = {cq[3], cq[2]};
      3'd2:    rdata = {cq[5], cq[4]};
      3'd3:    rdata = {cq[7], cq[6]};
      3'd4:    rdata = {cq[9], cq[8]};
      default: rdata = {frames, 30'h0, test, ready};
    endcase
  end
  logic [31:0] dword;
  always_comb begin
    case ({dblk_q, dlane_q})
      4'd0:    dword = dq[0];
      4'd1:    dword = dq[1];
      4'd2:    dword = dq[2];
      4'd3:    dword = dq[3];
      4'd4:    dword = dq[4];
      4'd5:    dword = dq[5];
      4'd6:    dword = dq[6];
      4'd7:    dword = dq[7];
      4'd8:    dword = dq[8];
      default: dword = dq[9];
    endcase
  end
  wire [15:0] fq = dhalf_q ? dword[31:16] : dword[15:0];

  // ---- SPI byte engine (lcd_text.v's; a step every SPI_DIV clocks)
  logic        req_t = 1'b0, ack_t = 1'b0, busy = 1'b0, ph = 1'b0, dcr = 1'b0, keepr = 1'b0;
  logic [7:0]  sh = 8'h00;
  logic [3:0]  bc = 4'h0;
  logic [7:0]  tx_byte = 8'h00;
  logic        tx_dc = 1'b0, tx_keep = 1'b0;
  wire         idle = (req_t == ack_t) && !busy;
  assign lcd_copi = sh[7];
  assign lcd_dc   = dcr;

  logic [3:0] cediv = 4'd0;
  wire        ce = cediv == 4'd0;
  always_ff @(posedge clk) cediv <= (rst || cediv == 4'(SPI_DIV - 1)) ? 4'd0 : cediv + 4'd1;

  always_ff @(posedge clk) if (ce || rst) begin
    if (rst) begin
      ack_t   <= req_t;
      busy    <= 1'b0;
      ph      <= 1'b0;
      lcd_clk <= 1'b0;
      lcd_cs  <= 1'b1;
    end else if (!busy) begin
      if (req_t != ack_t) begin
        ack_t  <= req_t;
        sh     <= tx_byte;
        dcr    <= tx_dc;
        keepr  <= tx_keep;
        busy   <= 1'b1;
        lcd_cs <= 1'b0;
        bc     <= 4'h0;
        ph     <= 1'b0;
      end
    end else if (!ph) begin
      lcd_clk <= 1'b1;
      ph      <= 1'b1;
    end else begin
      lcd_clk <= 1'b0;
      ph      <= 1'b0;
      sh      <= {sh[6:0], 1'b0};
      bc      <= bc + 4'h1;
      if (bc == 4'h7) begin
        busy <= 1'b0;
        if (!keepr) lcd_cs <= 1'b1;
      end
    end
  end

  // ---- the ROM: {type[2:0], data[7:0]}: 0 command byte, 1 data byte (chip select released after each),
  // 2 delay of data milliseconds, 3 end of list, 4 command byte with chip select held (RAMWR),
  // 5 lcd_rst low, 6 lcd_rst high
  localparam logic [8:0] FH_BASE = 9'd256;
  logic [8:0]  rom_a = 9'd0;
  wire  [10:0] rom_q;
  lcd_init_rom u_rom (.clk(clk), .a(rom_a), .q(rom_q));
  wire  [2:0]  etype = rom_q[10:8];

  function automatic logic [15:0] col(input logic [15:0] c);
    col = SWAP_RB ? {c[4:0], c[10:5], c[15:11]} : c;
  endfunction

  // ---- sequencer
  typedef enum logic [2:0] { S_ROM, S_ROMQ, S_DELAY, S_P0, S_P1, S_HI, S_LO } st_t;
  st_t         st = S_ROM;
  logic        hdr = 1'b0;
  logic [7:0]  ms_left = 8'h00;
  logic [$clog2(MS_CYCLES + 1):0] tick = '0;
  logic [3:0]  bx;                       // the test pattern: position within a bar, and the bar
  logic [3:0]  bar;
  logic [7:0]  x;
  logic [15:0] pix = 16'h0;
  wire         last_px = pa == 15'(NPIX - 1);
  wire  [2:0]  tc = ~bar[2:0];           // {green, red, blue}
  wire  [15:0] tpix = {{5{tc[1]}}, {6{tc[2]}}, {5{tc[0]}}};

  assign lcd_backlight = hdr;
  assign ready = hdr;

  always_ff @(posedge clk) begin
    if (rst) begin
      st      <= S_ROM;
      rom_a   <= 9'd0;
      hdr     <= 1'b0;
      lcd_rst <= 1'b1;
      frames  <= 32'd0;
    end else case (st)
      S_ROM: st <= S_ROMQ;
      S_ROMQ: case (etype)
        3'd0, 3'd1, 3'd4: if (idle) begin
          tx_byte <= rom_q[7:0];
          tx_dc   <= (etype == 3'd1);
          tx_keep <= (etype == 3'd4);
          req_t   <= ~req_t;
          rom_a   <= rom_a + 9'd1;
          st      <= S_ROM;
        end
        3'd2: begin
          ms_left <= rom_q[7:0];
          tick    <= '0;
          rom_a   <= rom_a + 9'd1;
          st      <= S_DELAY;
        end
        3'd5, 3'd6: begin
          lcd_rst <= (etype == 3'd6);
          rom_a   <= rom_a + 9'd1;
          st      <= S_ROM;
        end
        default: begin  // end of list: after the initialisation, each frame's header, then the pixels
          if (!hdr) begin
            hdr   <= 1'b1;
            rom_a <= FH_BASE;
            st    <= S_ROM;
          end else if (idle) begin
            rom_a <= FH_BASE;
            pa    <= 15'd0;
            x     <= 8'd0;
            bx    <= 4'd0;
            bar   <= 4'd0;
            st    <= S_P0;
          end
        end
      endcase
      S_DELAY:
        if (ms_left == 8'd0) st <= S_ROM;
        else if (tick == MS_CYCLES - 1) begin
          tick    <= '0;
          ms_left <= ms_left - 8'd1;
        end else tick <= tick + 1'b1;
      S_P0: st <= S_P1;                  // the memory reads the pixel at pa
      S_P1: begin
        pix <= col(test ? tpix : fq);
        st  <= S_HI;
      end
      S_HI: if (idle) begin
        tx_byte <= pix[15:8];
        tx_dc   <= 1'b1;
        tx_keep <= 1'b1;
        req_t   <= ~req_t;
        st      <= S_LO;
      end
      S_LO: if (idle) begin
        tx_byte <= pix[7:0];
        tx_dc   <= 1'b1;
        tx_keep <= !last_px;
        req_t   <= ~req_t;
        pa      <= pa + 15'd1;
        if (x == 8'd159) begin x <= 8'd0; bx <= 4'd0; bar <= 4'd0; end
        else begin
          x  <= x + 8'd1;
          bx <= bx + 4'd1;
          if (bx == 4'd15) bar <= bar + 4'd1;
        end
        if (last_px) begin st <= S_ROM; frames <= frames + 32'd1; end
        else st <= S_P0;
      end
      default: st <= S_ROM;
    endcase
  end
endmodule
