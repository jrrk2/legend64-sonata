// SPDX-License-Identifier: Apache-2.0
// sd_model: an SD memory card (SDHC: block addresses, CSD version 2) in native SD mode, for the simulation of
// the Sonata's SD host (fpga/tb/tb_sonata.sv). Written for this testbench; it does what the monitor's and
// Linux's (mmc core + litex_mmc) sequences need and counts what it does not understand:
//   CMD0, 8, 55, ACMD41 (ready at the second try that asks for a voltage), 2, 3, 9, 10, 13, 7, 6 (the switch
//   status, and the switch to high speed), 16, 17, 18, 12, 23, 24, 25, 32, 33, 38; ACMD6, 13, 22, 23, 42, 51
// The command line: a command's framing and CRC7 are checked (one that fails is counted and not answered),
// every response carries its CRC7. The data lines: 1 bit until ACMD6 says 4; blocks are sent with a CRC16
// per line and received blocks are checked against theirs (CRC status 010 or 101 on DAT0, then busy);
// multiple-block transfers end with CMD12 or after the count CMD23 gave. R1b is busy on DAT0.
// Outputs change TOD after the falling edge of the clock (after the rising edge once switched to high
// speed) and are taken at the rising edge: nothing depends on the clock running, so the host may stop it.
//
// The card's contents are mem[] (BLOCKS x 512 bytes): load() reads a file into it, save() writes it out.
// The lines are split (the testbench resolves them with the host's and the pull-ups): *_oe says the card drives.
`timescale 1ns/1ps
module sd_model #(
    parameter int unsigned BLOCKS = 32768,     // 16 MiB; a multiple of 1024
    parameter bit          CMD23  = 1'b1,      // the SCR says CMD23 is supported
    parameter real         TOD    = 3.0        // output delay, ns
) (
    input  wire        clk,
    input  wire        cmd_i,
    output logic       cmd_o,
    output logic       cmd_oe,
    input  wire  [3:0] dat_i,
    output logic [3:0] dat_o,
    output logic [3:0] dat_oe
);
  logic [7:0] mem [0:BLOCKS * 512 - 1];
  bit log_on;
  int n_cmd = 0, n_cmd_crc = 0, n_unknown = 0, n_rd_blocks = 0, n_wr_blocks = 0, n_dat_crc = 0, n_acmd41 = 0,
      n_rd_cmds = 0, n_wr_cmds = 0, n_stop = 0, n_cmd23 = 0, n_wide_rd = 0, n_narrow_rd = 0, n_range = 0;
  initial begin
    cmd_o = 1; cmd_oe = 0; dat_o = 4'hf; dat_oe = 4'h0;
    log_on = $test$plusargs("sdlog");
    for (int i = 0; i < BLOCKS * 512; i++) mem[i] = 8'h00;
  end
  function automatic int load(input string name);
    int fd, n;
    fd = $fopen(name, "rb");
    if (fd == 0) return -1;
    n = $fread(mem, fd);
    $fclose(fd);
    return n;
  endfunction
  task automatic save(input string name);
    int fd;
    fd = $fopen(name, "wb");
    for (int i = 0; i < BLOCKS * 512; i += 4) $fwrite(fd, "%u", {mem[i + 3], mem[i + 2], mem[i + 1], mem[i]});
    $fclose(fd);
  endtask

  function automatic logic [6:0] crc7(input logic [127:0] d, input int n);      // of the n low bits, the highest first
    logic [6:0] c = 0;
    for (int i = n - 1; i >= 0; i--) begin
      logic x = d[i] ^ c[6];
      c = {c[5:3], c[2] ^ x, c[1:0], x};
    end
    return c;
  endfunction
  function automatic logic [15:0] crc16(input logic [15:0] c, input logic b);
    logic x = b ^ c[15];
    return {c[14:12], c[11] ^ x, c[10:5], c[4] ^ x, c[3:0], x};
  endfunction

  // ---- card state
  logic [3:0]  state = 0;              // 0 idle, 1 ready, 2 ident, 3 stby, 4 tran, 5 data, 6 rcv, 7 prg
  logic [15:0] rca = 0;
  bit          app = 0, wide = 0, hs = 0, hs_next = 0, cnt_valid = 0, illegal = 0;
  logic [31:0] cnt_set = 0, erase_a = 0, erase_b = 0;
  logic        rsp_q [$];
  logic [7:0]  dq [$];                 // {driven[3:0], value[3:0]} for each clock; 00 is a clock of nothing
  int          rsp_wait = 0;
  // sending blocks
  bit          rd_on = 0, rd_open = 0;
  logic [31:0] rd_addr = 0, rd_left = 0;
  logic [7:0]  blk [512];
  // receiving blocks
  typedef enum {W_IDLE, W_START, W_DATA, W_CRC, W_END} wstate_e;
  wstate_e     ws = W_IDLE;
  bit          w_open = 0;
  logic [31:0] w_addr = 0, w_left = 0, w_done = 0;
  logic [7:0]  wbuf [512];
  logic [15:0] wcrc [4], wrx [4];
  int          wn = 0;

  wire [119:0] cid_v = {8'h01, "LG", "SDSIM", 8'h10, 32'h1234_5678, 4'h0, 12'h1ab};
  wire [21:0]  c_size = 22'(BLOCKS / 1024 - 1);
  wire [119:0] csd_v = {2'b01, 6'h0, 8'h0e, 8'h00, 8'h32, 12'h5b5, 4'h9, 4'h0, 6'h0, c_size, 1'b0, 1'b1, 7'h7f, 7'h00,
                        1'b0, 2'b00, 3'b010, 4'h9, 1'b0, 5'h0, 8'h00};

  task automatic push_rsp(input logic [135:0] r, input int n);
    for (int i = n - 1; i >= 0; i--) rsp_q.push_back(r[i]);
    rsp_wait = 4;
  endtask
  task automatic r1(input logic [5:0] idx, input logic [31:0] extra);
    logic [39:0] b = {2'b00, idx, extra | {9'h0, illegal, 9'h0, state, 1'b1, 2'b00, app, 5'h0}};
    push_rsp({88'h0, b, crc7({88'h0, b}, 40), 1'b1}, 48);
    illegal = 0;
  endtask
  task automatic r2(input logic [119:0] v);
    push_rsp({2'b00, 6'h3f, v, crc7({8'h0, v}, 120), 1'b1}, 136);
  endtask
  task automatic busy(input int n);       // DAT0 low from two clocks after the command, then released high
    dq.push_back(8'h00); dq.push_back(8'h00);
    for (int i = 0; i < n; i++) dq.push_back(8'h10);
    dq.push_back(8'h11);
  endtask
  // n bytes of blk[] as a data block on the lines
  task automatic push_block(input int n, input int gap);
    logic [15:0] c [4];
    logic [3:0]  nib;
    for (int i = 0; i < gap; i++) dq.push_back(8'h00);
    for (int l = 0; l < 4; l++) c[l] = 0;
    dq.push_back(wide ? 8'hf0 : 8'h10);
    for (int i = 0; i < n; i++) begin
      if (wide) begin
        for (int h = 1; h >= 0; h--) begin
          nib = blk[i][4 * h +: 4];
          for (int l = 0; l < 4; l++) c[l] = crc16(c[l], nib[l]);
          dq.push_back({4'hf, nib});
        end
      end else begin
        for (int k = 7; k >= 0; k--) begin
          c[0] = crc16(c[0], blk[i][k]);
          dq.push_back({4'h1, 3'b111, blk[i][k]});
        end
      end
    end
    for (int k = 15; k >= 0; k--) dq.push_back(wide ? {4'hf, c[3][k], c[2][k], c[1][k], c[0][k]} : {4'h1, 3'b111, c[0][k]});
    dq.push_back(wide ? 8'hff : 8'h11);
    if (wide) n_wide_rd++; else n_narrow_rd++;
  endtask
  task automatic small_data(input logic [511:0] v, input int n);     // the n high bytes of v
    for (int i = 0; i < n; i++) blk[i] = v[511 - 8 * i -: 8];
    push_block(n, 56);
  endtask

  task automatic do_command(input logic [47:0] c);
    logic [5:0]  idx = c[45:40];
    logic [31:0] arg = c[39:8];
    bit          was_app = app, had_cnt = cnt_valid;
    n_cmd++;
    if (c[47:46] != 2'b01 || !c[0] || crc7({88'h0, c[47:8]}, 40) != c[7:1]) begin
      n_cmd_crc++;
      $display("@@ sd_model: a command with bad framing or CRC (%h)", c);
      return;
    end
    if (log_on) $display("@@ sd_model: %sCMD%0d %h (state %0d)", was_app ? "A" : "", idx, arg, state);
    app = 0; cnt_valid = 0;
    if (was_app) begin
      case (idx)
        6'd41: begin
          logic [31:0] ocr = 32'h00ff_8000;
          if (arg[23:0] != 0) begin
            n_acmd41++;
            if (n_acmd41 >= 2) begin ocr = {1'b1, arg[30], 30'h00ff_8000}; state = 1; end
          end
          push_rsp({88'h0, 2'b00, 6'h3f, ocr, 7'h7f, 1'b1}, 48);
        end
        6'd6:  begin r1(idx, 0); wide = arg[1:0] == 2'b10; end
        6'd51: begin r1(idx, 0); small_data({8'h02, 8'h35, 8'h80, CMD23 ? 8'h02 : 8'h00, 32'h0, 448'h0}, 8); end
        6'd13: begin r1(idx, 0); small_data({wide ? 8'h80 : 8'h00, 8'h00, 16'h0, 32'h0, 8'h04, 8'h00, 8'h10, 16'h0001, 8'h04, 400'h0}, 64); end
        6'd22: begin r1(idx, 0); small_data({w_done, 480'h0}, 4); end
        6'd23, 6'd42: r1(idx, 0);
        default: begin n_unknown++; illegal = 1; $display("@@ sd_model: ACMD%0d is not known to the model", idx); end
      endcase
      return;
    end
    case (idx)
      6'd0:  begin state = 0; rca = 0; wide = 0; hs = 0; hs_next = 0; n_acmd41 = 0; rd_on = 0; ws = W_IDLE; dq.delete(); end
      6'd8:  push_rsp({88'h0, 2'b00, 6'd8, 20'h0, arg[11:0], crc7({88'h0, 2'b00, 6'd8, 20'h0, arg[11:0]}, 40), 1'b1}, 48);
      6'd55: begin app = 1; r1(idx, 0); end
      6'd2:  begin r2(cid_v); state = 2; end
      6'd3:  begin
        logic [39:0] b;
        rca = 16'h5a01;
        b = {2'b00, 6'd3, rca, 3'b000, state, 1'b1, 8'h00};
        push_rsp({88'h0, b, crc7({88'h0, b}, 40), 1'b1}, 48);
        state = 3;
      end
      6'd9:  r2(csd_v);
      6'd10: r2(cid_v);
      6'd13: r1(idx, 0);
      6'd7:  if (arg[31:16] == rca && rca != 0) begin r1(idx, 0); state = 4; busy(60); end else state = 3;
      6'd16: r1(idx, 0);
      6'd6:  begin          // the switch status: high speed is function 1 of group 1
        logic [3:0] f1 = arg[3:0] == 4'hf ? {3'b000, hs} : arg[3:0] == 4'h1 ? 4'h1 : 4'h0;
        r1(idx, 0);
        small_data({16'h0064, {5{16'h8001}}, 16'h8003, 20'h0, f1, 376'h0}, 64);
        if (arg[31] && arg[3:0] == 4'h1) hs_next = 1;
      end
      6'd17, 6'd18: begin
        n_rd_cmds++;
        if (arg >= BLOCKS) begin n_range++; r1(idx, 32'h8000_0000); end
        else begin
          r1(idx, 0);
          rd_on = 1; rd_addr = arg; rd_open = idx == 6'd18 && !had_cnt; rd_left = idx == 6'd17 ? 1 : cnt_set;
          for (int i = 0; i < 56; i++) dq.push_back(8'h00);
        end
      end
      6'd12: begin n_stop++; rd_on = 0; ws = W_IDLE; dq.delete(); r1(idx, 0); state = 4; busy(60); end
      6'd23: begin n_cmd23++; cnt_set = {16'h0, arg[15:0]}; cnt_valid = 1; r1(idx, 0); end
      6'd24, 6'd25: begin
        n_wr_cmds++;
        if (arg >= BLOCKS) begin n_range++; r1(idx, 32'h8000_0000); end
        else begin
          r1(idx, 0);
          ws = W_START; w_addr = arg; w_open = idx == 6'd25 && !had_cnt; w_left = idx == 6'd24 ? 1 : cnt_set; w_done = 0;
        end
      end
      6'd32: begin erase_a = arg; r1(idx, 0); end
      6'd33: begin erase_b = arg; r1(idx, 0); end
      6'd38: begin
        r1(idx, 0);
        for (longint a = erase_a; a <= erase_b && a < BLOCKS; a++) for (int i = 0; i < 512; i++) mem[a * 512 + i] = 8'h00;
        busy(120);
      end
      default: begin n_unknown++; illegal = 1; $display("@@ sd_model: CMD%0d is not known to the model", idx); end
    endcase
  endtask

  // ---- what the card takes, at the rising edge
  bit          rx_on = 0;
  int          rx_n = 0;
  logic [47:0] rx_sr = 0;
  always @(posedge clk) begin
    if (rsp_wait == 0 && rsp_q.size() == 0 && !cmd_oe) begin
      if (!rx_on) begin
        if (!cmd_i) begin rx_on = 1; rx_sr = 48'h0; rx_n = 1; end
      end else begin
        rx_sr = {rx_sr[46:0], cmd_i}; rx_n++;
        if (rx_n == 48) begin rx_on = 0; do_command(rx_sr); end
      end
    end
    case (ws)
      W_START: if (dq.size() == 0 && dat_oe == 4'h0 && rsp_q.size() == 0 && (wide ? dat_i == 4'h0 : !dat_i[0])) begin
        ws = W_DATA; wn = 0; state = 6;
        for (int l = 0; l < 4; l++) begin wcrc[l] = 0; wrx[l] = 0; end
      end
      W_DATA: begin
        if (wide) begin
          wbuf[wn >> 1] = {wbuf[wn >> 1][3:0], dat_i};
          for (int l = 0; l < 4; l++) wcrc[l] = crc16(wcrc[l], dat_i[l]);
          wn++;
          if (wn == 1024) begin ws = W_CRC; wn = 0; end
        end else begin
          wbuf[wn >> 3] = {wbuf[wn >> 3][6:0], dat_i[0]};
          wcrc[0] = crc16(wcrc[0], dat_i[0]);
          wn++;
          if (wn == 4096) begin ws = W_CRC; wn = 0; end
        end
      end
      W_CRC: begin
        for (int l = 0; l < 4; l++) wrx[l] = {wrx[l][14:0], dat_i[l]};
        wn++;
        if (wn == 16) ws = W_END;
      end
      W_END: begin
        automatic bit ok = wrx[0] == wcrc[0] && (!wide || (wrx[1] == wcrc[1] && wrx[2] == wcrc[2] && wrx[3] == wcrc[3]));
        if (w_addr >= BLOCKS) begin ok = 0; n_range++; end
        dq.push_back(8'h00); dq.push_back(8'h00);
        if (ok) begin
          for (int i = 0; i < 512; i++) mem[w_addr * 512 + i] = wbuf[i];
          n_wr_blocks++; w_done++; w_addr++;
          dq.push_back(8'h10); dq.push_back(8'h10); dq.push_back(8'h11); dq.push_back(8'h10); dq.push_back(8'h11);
        end else begin
          n_dat_crc++;
          $display("@@ sd_model: a data block with a bad CRC (block %0d)", w_addr);
          dq.push_back(8'h10); dq.push_back(8'h11); dq.push_back(8'h10); dq.push_back(8'h11); dq.push_back(8'h11);
        end
        for (int i = 0; i < 40; i++) dq.push_back(8'h10);
        dq.push_back(8'h11);
        if (ok && (w_open || w_left > 1)) begin ws = W_START; w_left--; end
        else begin ws = W_IDLE; state = 4; end
      end
      default: ;
    endcase
  end

  // ---- what the card drives
  always @(clk) if (clk == hs) begin
    if (rsp_wait != 0) rsp_wait--;
    else if (rsp_q.size() != 0) begin cmd_oe <= #(TOD) 1'b1; cmd_o <= #(TOD) rsp_q.pop_front(); end
    else begin cmd_oe <= #(TOD) 1'b0; cmd_o <= #(TOD) 1'b1; end
    if (dq.size() == 0 && rd_on && (rd_open || rd_left != 0)) begin
      if (rd_addr >= BLOCKS) begin rd_on = 0; n_range++; end
      else begin
        for (int i = 0; i < 512; i++) blk[i] = mem[rd_addr * 512 + i];
        push_block(512, 2);
        rd_addr++; n_rd_blocks++; state = 5;
        if (!rd_open) rd_left--;
      end
    end
    if (dq.size() != 0) begin
      automatic logic [7:0] e = dq.pop_front();
      dat_oe <= #(TOD) e[7:4]; dat_o <= #(TOD) e[3:0];
      if (dq.size() == 0) begin
        if (rd_on && !rd_open && rd_left == 0) begin rd_on = 0; state = 4; end
        if (hs_next) begin hs = 1; hs_next = 0; end
      end
    end else begin dat_oe <= #(TOD) 4'h0; dat_o <= #(TOD) 4'hf; end
  end
endmodule
