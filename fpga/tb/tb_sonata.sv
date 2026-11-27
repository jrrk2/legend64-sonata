// SPDX-License-Identifier: Apache-2.0
// legend64_sonata_sys (the SoC, the cache, the HyperRAM line adapter and controller: all of the
// Sonata top but the MMCM and the pad buffers) against the W956 HyperRAM model, running the monitor.
// The console is read from the uart_tx PIN at the nominal baud rate, in real time, so the baud
// rate the UART derives from the measured clock is checked too; after the prompt an 'i' is sent
// on uart_rx and the answer awaited.
//   +T=<clk period ns> +RD=<capture phase, degrees> +max_ms=<simulated ms>
// The parameters MULT/DIV say what the clock is to the 25 MHz reference (T = 40 * DIV / MULT).
`timescale 1ns/1ps
module tb;
  parameter int unsigned CLK_HZ = 50_000_000;
  parameter int unsigned BAUD = 115_200;
  parameter int HR_LATENCY = 3;
  parameter logic [15:0] HR_CR0 = 16'h8FE7;
  parameter BOOT_HEX = "build/fpga/boot_sonata_sim.hex";
  parameter int CACHE_LINES_LOG2 = 10;
  parameter int FLASH_AW = 23;                   // the flash model's size (25: all 32 MiB, for the system that lives in it)
  parameter int unsigned LCD_MS_CYCLES = 50;     // a millisecond of the LCD's initialisation delays is this many clocks here
  real T = 20.0, RD = 98.4375, TCO = 3.0, TIN = 1.0, v, max_ms = 2000.0;
  localparam real BIT = 1.0e9 / BAUD;

  reg clk = 0, clk270 = 0, clk_rd = 0, ref_clk = 0, rst = 1, ref_rst = 1;
  initial begin
    if ($value$plusargs("T=%f", v)) T = v;
    if ($value$plusargs("RD=%f", v)) RD = v;
    if ($value$plusargs("max_ms=%f", v)) max_ms = v;
    forever #(T / 2.0) clk = ~clk;
  end
  always @(clk) clk270 <= #(0.75 * T) clk;
  always @(clk) clk_rd <= #(RD / 360.0 * T) clk;
  always #20 ref_clk = ~ref_clk;         // the board's 25 MHz oscillator

  wire l_rst, l_dc, l_copi, l_clk, l_cs, l_bl;        // the LCD
  wire uart_tx, hr_ready, hr_fault;
  wire e_sck, e_cs_n, e_mosi, e_miso, e_rst_n, e_int_n;
  wire f_sck, f_cs_n, f_mosi, f_miso, f_dq_oe, f_q_oe;
  wire [3:0] f_dq_o, f_dq_i, f_q;
  reg  uart_rx = 1;
  wire [7:0] led;
  wire h_rst_n, h_cs_n, h_ck_p, h_ck_n, h_dq_t, h_rwds_o, h_rwds_t;
  wire [7:0] h_dq_o;
  reg  [7:0] i_dq = 0;
  reg  i_rwds = 1;

  legend64_sonata_sys #(.CLK_HZ(CLK_HZ), .REF_HZ(25_000_000), .BAUD(BAUD), .BUILD_ID(32'h50a7_0001),
                        .BOOT_HEX(BOOT_HEX), .CACHE_LINES_LOG2(CACHE_LINES_LOG2),
                        .HR_LATENCY(HR_LATENCY), .HR_CR0(HR_CR0), .LCD_MS_CYCLES(LCD_MS_CYCLES)) dut (
      .clk, .clk270, .clk_rd, .rst, .ref_clk, .ref_rst,
      .uart_tx, .uart_rx, .led, .hr_ready, .hr_fault,
      .lcd_rst(l_rst), .lcd_dc(l_dc), .lcd_copi(l_copi), .lcd_clk(l_clk), .lcd_cs(l_cs), .lcd_backlight(l_bl),
      .hr_rst_n(h_rst_n), .hr_cs_n(h_cs_n), .hr_ck_p(h_ck_p), .hr_ck_n(h_ck_n),
      .hr_dq_o(h_dq_o), .hr_dq_t(h_dq_t), .hr_dq_i(i_dq),
      .hr_rwds_o(h_rwds_o), .hr_rwds_t(h_rwds_t), .hr_rwds_i(i_rwds),
      .spi_sck(f_sck), .spi_cs_n(f_cs_n), .spi_dq_o(f_dq_o), .spi_dq_oe(f_dq_oe), .spi_dq_i(f_dq_i),
      .eth_sck(e_sck), .eth_cs_n(e_cs_n), .eth_mosi(e_mosi), .eth_miso(e_miso), .eth_rst_n(e_rst_n), .eth_int_n(e_int_n),
      .sd_clk(s_clk), .sd_cmd_o(s_cmd_o), .sd_cmd_oe(s_cmd_oe), .sd_cmd_i(s_cmd),
      .sd_dat_o(s_dat_o), .sd_dat_oe(s_dat_oe), .sd_dat_i(s_dat), .sd_cd_n(s_cd_n)
  );

  // ---------------------------------------------------------------- the SD card
  // The card model (sd_model.sv) on the host's lines, each line the host's while it drives, else the card's,
  // else pulled up. +sdimg=<file> is the card's contents (else block b is filled with sd_fill(b, i), block 0
  // ending 55 aa); +sdout=<file> writes them out at the end; +nosd: the slot is empty.
  // +sdtest: the monitor's 'c' (registers, interrupt, initialisation, the SCR on one data line, block 0 on four,
  // by DMA: its checksum is compared with the card's) and 'C' (blocks 100 and 200..203 written from memory and
  // read back, compared here with what the card now holds), with no CRC error or unknown command at the card.
  parameter int unsigned SD_BLOCKS = 32768;
  parameter bit          SD_CMD23  = 1'b1;     // the card says it has CMD23 (0: multiple-block transfers end with CMD12)
  wire       s_clk, s_cmd_o, s_cmd_oe, s_dat_oe, c_cmd_o, c_cmd_oe;
  wire [3:0] s_dat_o, c_dat_o, c_dat_oe;
  wire       s_cmd = s_cmd_oe ? s_cmd_o : c_cmd_oe ? c_cmd_o : 1'b1;
  wire [3:0] s_dat;
  for (genvar gi = 0; gi < 4; gi++) begin : g_sdat
    assign s_dat[gi] = s_dat_oe ? s_dat_o[gi] : c_dat_oe[gi] ? c_dat_o[gi] : 1'b1;
  end
  bit        s_cd_n = 0, sd_nocard = 0, sd_rep_ok = 0, sd_wr_ok = 0, sd_sum_seen = 0;
  int        e_mem = 0, sd_both = 0;              // clocks in which host and card both drove a line
  always @(posedge s_clk) if ((s_cmd_oe && c_cmd_oe) || (s_dat_oe && c_dat_oe != 0)) sd_both++;
  sd_model #(.BLOCKS(SD_BLOCKS), .CMD23(SD_CMD23)) sd (.clk(s_clk), .cmd_i(s_cmd), .cmd_o(c_cmd_o), .cmd_oe(c_cmd_oe),
                                     .dat_i(s_dat), .dat_o(c_dat_o), .dat_oe(c_dat_oe));
  function automatic logic [7:0] sd_fill(input int b, input int i); return 8'((i * 5 + b * 29 + 1) ^ (i >> 2)); endfunction
  function automatic logic [7:0] sd_pat(input int b, input int i); return 8'((i * 7 + b * 13 + 5) ^ (i >> 3)); endfunction
  string sdfile;
  initial begin
    s_cd_n = $test$plusargs("nosd");
    #1;
    if ($value$plusargs("sdimg=%s", sdfile)) $display("@@ sd: %0d bytes of %s", sd.load(sdfile), sdfile);
    else begin
      for (int b = 0; b < 1024; b++) for (int i = 0; i < 512; i++) sd.mem[b * 512 + i] = sd_fill(b, i);
      sd.mem[510] = 8'h55; sd.mem[511] = 8'haa;
    end
  end
  function automatic logic [31:0] sd_sum0();
    logic [31:0] x = 0;
    for (int i = 0; i < 512; i++) x = x * 31 + 32'(sd.mem[i]);
    return x;
  endfunction

  // the Ethernet controller's SPI side; with +ethtest the monitor's 'e' is sent after the prompt and its answer awaited
  ksz8851_model eth (.rst_n(e_rst_n), .cs_n(e_cs_n), .sck(e_sck), .mosi(e_mosi), .miso(e_miso), .int_n(e_int_n));
  // the serial flash; +flload=<hex of bytes> gives it contents (scripts/flimage.py: header and boot image)
  spiflash_model #(.AW(FLASH_AW)) flash (.cs_n(f_cs_n), .sck(f_sck), .mosi(f_mosi), .miso(f_miso), .q(f_q), .q_oe(f_q_oe));
  // the four lines as the FPGA sees them: the flash's nibble during a quad read's data; else its single output on
  // dq[1] and what the FPGA itself drives (or the pull-ups) on the others
  assign f_mosi  = f_dq_oe ? f_dq_o[0] : 1'b1;
  assign f_dq_i  = f_q_oe ? f_q : {f_dq_oe ? f_dq_o[3:2] : 2'b11, f_miso, f_mosi};
  string flfile;
  initial if ($value$plusargs("flload=%s", flfile)) begin #1; $readmemh(flfile, flash.mem); end

  // ---------------------------------------------------------------- the HyperRAM and the board
  // (as sonata_hyperram_ddr/sim/tb_cache.sv: TCO from the FPGA's clock to the pad, TIN back)
  reg d_cs_n = 1, d_ck = 0, d_hdrv = 0, d_hrdrv = 0, d_hrwds = 0;
  reg [7:0] d_hdq = 0;
  always @(h_cs_n) d_cs_n <= #(TCO) h_cs_n;
  always @(h_ck_p) d_ck <= #(TCO) h_ck_p;
  always @(h_dq_o) d_hdq <= #(TCO) h_dq_o;
  always @(h_dq_t) d_hdrv <= #(TCO) ~h_dq_t;
  always @(h_rwds_t) d_hrdrv <= #(TCO) ~h_rwds_t;
  always @(h_rwds_o) d_hrwds <= #(TCO) h_rwds_o;
  wire [7:0] m_dq_o;
  wire m_dq_oe, m_rwds_o, m_rwds_oe;
  wire [7:0] d_dq = d_hdrv ? d_hdq : m_dq_oe ? m_dq_o : 8'hA5;
  wire d_rwds = d_hrdrv ? d_hrwds : m_rwds_oe ? m_rwds_o : 1'b1;
  always @(d_dq) i_dq <= #(TIN) d_dq;
  always @(d_rwds) i_rwds <= #(TIN) d_rwds;
  wire [31:0] violations, n_x2, n_trans;
  w956_model #(.AW(22)) ram (
      .rstn(h_rst_n), .ck(d_ck), .csn(d_cs_n),
      .dq_i(d_dq), .host_dq_drv(d_hdrv), .dq_o(m_dq_o), .dq_oe(m_dq_oe),
      .rwds_i(d_rwds), .host_rwds_drv(d_hrdrv), .rwds_o(m_rwds_o), .rwds_oe(m_rwds_oe),
      .violations(violations), .n_x2(n_x2), .n_trans(n_trans)
  );

  // ---------------------------------------------------------------- the LCD
  // The LCD. +lcdtest: what reaches the panel is compared with
  //   +lcdref=<file>  the initialisation the earlier designs send (their lcd_init_rom.hex: every byte and its DC, the
  //                   reset pulse and every delay, a millisecond being LCD_MS_CYCLES clocks here), and
  //   +lcdexp=<file>  the picture the monitor draws after reset (scripts/lcd_expect.py), pixel for pixel;
  // then the monitor's 'P' turns on the hardware's test pattern and that is compared. +lcdppm=<file>: the picture
  // the panel shows at the end, as a PPM file.
  st7735_model lcd (.rst_n(l_rst), .cs_n(l_cs), .sck(l_clk), .mosi(l_copi), .dc(l_dc));
  logic [10:0] lcd_ref [512];
  logic [15:0] lcd_exp [160 * 128];
  string lcdfile;
  bit lcd_fb_ok = 0, bl_early = 1;
  always @(posedge l_rst) bl_early = l_bl;       // the backlight while the panel is being initialised: to be off
  int lcd_i = 0;
  function automatic int lcd_init_errors();
    int e = 0, n = 0, ms = 0, a = 3;
    real unit = LCD_MS_CYCLES * T;              // a millisecond of the ROM, in ns
    logic [8:0] want;
    if (lcd_ref[0][10:8] != 3'd5 || lcd_ref[1][10:8] != 3'd2 || lcd_ref[2][10:8] != 3'd6) e++;   // reset low, wait, high
    if (lcd.resets != 1 || lcd.t_rst_high - lcd.t_rst_low < lcd_ref[1][7:0] * unit) begin e++; $display("@@ lcd: reset pulse"); end
    while (n < 2 && a < 512) begin              // the initialisation to its end, then the frame header at 256 to its end
      want = {lcd_ref[a][10:8] == 3'd1, lcd_ref[a][7:0]};
      case (lcd_ref[a][10:8])
        3'd2: ms += lcd_ref[a][7:0];
        3'd0, 3'd1, 3'd4: begin
          if (lcd_i >= lcd.nlog || lcd.log[lcd_i] != want) begin
            e++; if (e < 8) $display("@@ lcd: byte %0d is %h, the reference has %h", lcd_i, lcd.log[lcd_i], want);
          end else if (lcd.log_t[lcd_i] - (lcd_i == 0 ? lcd.t_rst_high : lcd.log_t[lcd_i - 1]) < ms * unit) begin
            e++; if (e < 8) $display("@@ lcd: byte %0d comes before its delay of %0d ms", lcd_i, ms);
          end
          lcd_i++; ms = 0;
        end
        3'd3: n++;
        default: e++;
      endcase
      a = (lcd_ref[a][10:8] == 3'd3) ? 256 : a + 1;
    end
    return e;
  endfunction

  // ---------------------------------------------------------------- console, from the pin
  string line = "";
  int frame_errors = 0, chars = 0, prompts = 0, shells = 0;
  string shcmd;
  initial if ($value$plusargs("shell=%s", shcmd)) begin
    wait (shells == 1);
    #(20 * BIT);
    for (int i = 0; i < shcmd.len(); i++) send(shcmd[i]);
    send(8'h0a);
  end
  bit passed = 0, failed = 0, eth_ok = 0, fl_wr_ok = 0, fl_rd_ok = 0, fl_jump = 0;
  realtime t_first = 0;
  reg [7:0] ch;
  always @(negedge uart_tx) begin
    #(1.5 * BIT);
    for (int i = 0; i < 8; i++) begin ch[i] = uart_tx; #(BIT); end
    if (!uart_tx) frame_errors++;
    if (chars == 0) t_first = $realtime;
    chars++;
    $write("%c", ch); $fflush();
    if (ch == 8'h0a) line = ""; else line = {line, string'(ch)};
    if (line == "self-test passed") passed = 1;
    if (line == "SELF-TEST FAILED") failed = 1;
    if (line == "  Ethernet controller: OK") eth_ok = 1;
    if (line == "  LCD frame buffer: OK") lcd_fb_ok = 1;
    if (line == "  SD host registers: OK, interrupt OK, a card is in the slot") sd_rep_ok = 1;
    if (line == "  read back: sum OK") fl_wr_ok = 1;                                    // +flashtest: 'W' ...
    if (line.len() > 26 && line.substr(0, 25) == "  700 bytes from the flash" && line.substr(line.len() - 6, line.len() - 1) == "sum OK") fl_rd_ok = 1;   // ... 'b'
    if (line.len() > 10 && line.substr(0, 9) == "jumping to") fl_jump = 1;
    if (line == $sformatf("  SD block 0: checksum %08x, signature 55aa", sd_sum0())) sd_sum_seen = 1;
    if (line == "  SD write test: OK") sd_wr_ok = 1;
    if (line == "  SD host registers: OK, interrupt OK, no card in the slot") sd_nocard = 1;
    if (line == "> ") prompts++;
    if (line == "sonata:/# ") shells++;          // the flash system's shell (+shell=<command>: typed at its first prompt)
    wait (uart_tx);
  end
  task automatic send(input byte c);
    uart_rx = 0; #(BIT);
    for (int i = 0; i < 8; i++) begin uart_rx = c[i]; #(BIT); end
    uart_rx = 1; #(BIT);
  endtask

  // +hrload=<file>: the HyperRAM model's memory read from a hex file of 16-bit words ({byte 2w, byte 2w+1}),
  // as scripts/hrload.py writes from a boot image; with +go the monitor is told to start it.
  bit go = 0;
  // +pcs=<ms>: where the core is, every so many simulated milliseconds (for a boot that prints nothing)
  real pcs = 0;
  initial if ($value$plusargs("pcs=%f", pcs)) forever begin
    #(pcs * 1.0e6);
    $display("\n@@ %0.0f ms: pc %h priv %0d mcause %h mepc %h mtval %h", $realtime / 1.0e6, dut.u_soc.u_core.ir_pc,
             dut.u_soc.u_core.priv, dut.u_soc.u_core.mcause, dut.u_soc.u_core.mepc, dut.u_soc.u_core.mtval);
    $display("@@    scause %h sepc %h stval %h stvec %h satp %b %h", dut.u_soc.u_core.scause, dut.u_soc.u_core.sepc,
             dut.u_soc.u_core.stval, dut.u_soc.u_core.stvec, dut.u_soc.u_core.satp_sv39, dut.u_soc.u_core.satp_ppn);
  end
  string hrfile;
  initial begin
    go = $test$plusargs("go");
    if ($value$plusargs("hrload=%s", hrfile)) $readmemh(hrfile, ram.mem);
  end
  initial begin
    repeat (20) @(posedge clk);
    rst <= 0; ref_rst <= 0;
    fork
      begin #(max_ms * 1.0e6); $display("\n@@ timeout"); end
      begin
        wait (prompts == 1);
        if ($test$plusargs("flashtest")) begin   // +flashtest: load 700 bytes over the serial line, write them to the
          automatic byte unsigned sum = 0;       // flash ('W'), read them back and start them ('b'); to the time limit
          #(2 * BIT) send("L"); send(8'hbc); send(8'h02); send(8'h00); send(8'h00);
          for (int i = 0; i < 700; i++) begin automatic byte unsigned b = 8'((i * 37 + 11) ^ (i >> 3)); send(b); sum += b; end
          send(sum);
          wait (prompts == 2); #(2 * BIT) send("F");
          wait (prompts == 3); #(2 * BIT) send("W");
          wait (prompts == 4); #(2 * BIT) send("b");
          wait (fl_jump);          // (what was written is not a program: it is entered, traps, and the monitor starts again)
          $display("\n@@ flashtest: %s (written and read back %s, read from the flash to be started %s; at %0.1f ms)",
                   (fl_wr_ok && fl_rd_ok && frame_errors == 0) ? "PASS" : "FAIL", fl_wr_ok ? "OK" : "FAILED", fl_rd_ok ? "OK" : "FAILED", $realtime / 1.0e6);
          #(20 * BIT) $finish;
        end
        if ($test$plusargs("lcdtest")) begin     // +lcdtest: see the LCD model above
          automatic int e_init, e_pix = 0, e_pat = 0, f0;
          if ($value$plusargs("lcdref=%s", lcdfile)) $readmemh(lcdfile, lcd_ref);
          if ($value$plusargs("lcdexp=%s", lcdfile)) $readmemh(lcdfile, lcd_exp);
          f0 = lcd.frames; wait (lcd.frames == f0 + 2);       // a frame that began after the monitor had drawn
          e_init = lcd_init_errors();
          for (int i = 0; i < 160 * 128; i++) if (lcd.frame[i] !== lcd_exp[i]) begin
            if (e_pix < 8) $display("@@ lcd: pixel (%0d, %0d) is %h, expected %h", i % 160, i / 160, lcd.frame[i], lcd_exp[i]);
            e_pix++;
          end
          if ($value$plusargs("lcdppm=%s", lcdfile)) lcd.ppm(lcdfile);
          $display("\n@@ lcd: %0d bytes of initialisation and frame header, %0d differences from the reference; %0d pixels differ from the expected picture",
                   lcd_i, e_init, e_pix);
          $display("@@ lcd: frame every %0.2f ms, SPI clock period %0.1f ns, backlight %0d (%0d during the initialisation), model errors %0d, frame buffer check by the monitor %s",
                   lcd.frame_period / 1.0e6, lcd.min_sck, l_bl, bl_early, lcd.bad, lcd_fb_ok ? "OK" : "not seen");
          #(2 * BIT) send("P");
          wait (prompts == 2);
          f0 = lcd.frames; wait (lcd.frames == f0 + 2);
          for (int i = 0; i < 160 * 128; i++) begin
            automatic logic [2:0] c = ~3'((i % 160) / 16);     // {green, red, blue}
            if (lcd.frame[i] !== {{5{c[1]}}, {6{c[2]}}, {5{c[0]}}}) e_pat++;
          end
          $display("@@ lcdtest: %s (test pattern: %0d pixels differ; frames %0d by the model, %0d by the hardware)",
                   (e_init == 0 && e_pix == 0 && e_pat == 0 && lcd.bad == 0 && lcd_fb_ok && l_bl && !bl_early) ? "PASS" : "FAIL",
                   e_pat, lcd.frames, dut.u_lcdfb.frames);
          $finish;
        end
        if ($test$plusargs("sdtest")) begin      // +sdtest: see the SD card above
          e_mem = 0;
          #(2 * BIT) send("c");
          wait (prompts == 2);
          if (s_cd_n) begin        // (+nosd: the monitor is to say so and leave the lines alone)
            $display("\n@@ sdtest (no card): %s (%0d commands reached the slot)", (sd_nocard && sd.n_cmd == 0 && !sd.rx_on) ? "PASS" : "FAIL", sd.n_cmd);
            #(2 * BIT) $finish;
          end
          $display("\n@@ sd: after 'c': %0d commands, %0d blocks read (%0d data blocks on four lines, %0d on one), %0d written",
                   sd.n_cmd, sd.n_rd_blocks, sd.n_wide_rd, sd.n_narrow_rd, sd.n_wr_blocks);
          sd_rep_ok = sd_rep_ok && sd_sum_seen && sd.n_wr_blocks == 0 && sd.n_wr_cmds == 0 && sd.n_narrow_rd == 1 && sd.n_wide_rd == 1;
          sd_sum_seen = 0;
          #(2 * BIT) send("C");
          wait (prompts == 3);
          for (int i = 0; i < 512; i++) if (sd.mem[100 * 512 + i] !== sd_pat(100, i)) e_mem++;
          for (int b = 200; b < 204; b++) for (int i = 0; i < 512; i++) if (sd.mem[b * 512 + i] !== sd_pat(b, i)) e_mem++;
          for (int b = 99; b < 205; b += (b == 99 ? 2 : b == 101 ? 98 : b == 199 ? 5 : 1))     // the neighbours: 99, 101, 199, 204
            for (int i = 0; i < 512; i++) if (sd.mem[b * 512 + i] !== sd_fill(b, i)) e_mem++;
          $display("\n@@ sdtest: %s (report %s, write test %s, %0d bytes of the card differ from what was written; card: %0d commands, %0d with a bad CRC, %0d unknown, %0d out of range, %0d data blocks with a bad CRC, %0d blocks read, %0d written, %0d CMD12; lines driven by both for %0d clocks; cache coherence checked by the monitor)",
                   (sd_rep_ok && sd_wr_ok && sd_sum_seen && e_mem == 0 && sd.n_cmd_crc == 0 && sd.n_unknown == 0 && sd.n_range == 0 && sd.n_dat_crc == 0
                    && sd.n_wr_blocks == 5 && sd_both == 0) ? "PASS" : "FAIL",
                   sd_rep_ok ? "OK" : "FAILED", sd_wr_ok ? "OK" : "FAILED", e_mem, sd.n_cmd, sd.n_cmd_crc, sd.n_unknown, sd.n_range, sd.n_dat_crc,
                   sd.n_rd_blocks, sd.n_wr_blocks, sd.n_stop, sd_both);
          if ($value$plusargs("sdout=%s", sdfile)) sd.save(sdfile);
          #(2 * BIT) $finish;
        end
        if ($test$plusargs("ethtest")) begin     // +ethtest: the monitor's check of the Ethernet controller
          #(2 * BIT) send("e");
          wait (prompts == 2);
          $display("\n@@ ethtest: %s; model: %0d resets, %0d register reads, %0d writes, %0d framing errors",
                   (eth_ok && eth.bad == 0 && eth.resets == 3 && eth.reg_reads != 0) ? "PASS" : "FAIL",
                   eth.resets, eth.reg_reads, eth.reg_writes, eth.bad);
          #(2 * BIT) $finish;
        end
        if (go) begin               // +go: start what +hrload put in the HyperRAM, and run to the time limit
          #(2 * BIT) send("g");
          wait (0);
        end
        #(2 * BIT) send("i");
        wait (prompts == 2);
        #(2 * BIT);
      end
    join_any
    $display("\n@@ %s: self-test %s, prompts %0d, chars %0d, framing errors %0d, first character at %0.1f ms, end at %0.1f ms",
             (passed && !failed && prompts == 2 && frame_errors == 0 && violations == 0 && !hr_fault) ? "PASS" : "FAIL",
             passed ? "passed" : failed ? "FAILED" : "not seen", prompts, chars, frame_errors, t_first / 1.0e6, $realtime / 1.0e6);
    $display("@@ measured clock %0d Hz; HyperRAM: %0d transactions, %0d with the additional latency, %0d model violations, reads not answered %0d",
             dut.clk_meas_hz, n_trans, n_x2, violations, dut.touts);
    if (!$test$plusargs("lcdtest")) begin        // (with +lcdppm=<file> the picture on the LCD at the end of any run)
      $display("@@ LCD: %0d frames, model errors %0d, backlight %0d", lcd.frames, lcd.bad, l_bl);
      if ($value$plusargs("lcdppm=%s", lcdfile)) lcd.ppm(lcdfile);
    end
    $display("@@ SD card: %0d commands (%0d bad CRC, %0d unknown), %0d blocks read, %0d written (%0d bad CRC), %0d CMD23, %0d CMD12",
             sd.n_cmd, sd.n_cmd_crc, sd.n_unknown, sd.n_rd_blocks, sd.n_wr_blocks, sd.n_dat_crc, sd.n_cmd23, sd.n_stop);
    if ($value$plusargs("sdout=%s", sdfile)) sd.save(sdfile);
    $display("@@ cache: %0d line reads (%0d cycles, longest %0d), %0d line writes (%0d cycles, longest %0d)",
             dut.u_soc.st_rd_n, dut.u_soc.st_rd_cyc, dut.u_soc.st_rd_max, dut.u_soc.st_wr_n, dut.u_soc.st_wr_cyc, dut.u_soc.st_wr_max);
    $finish;
  end
endmodule
