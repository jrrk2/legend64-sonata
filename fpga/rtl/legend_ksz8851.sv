// SPDX-License-Identifier: Apache-2.0
// legend_ksz8851: the Sonata's KSZ8851SNL (a MAC and PHY behind an SPI port) as the byte-stream MAC under
// legend_eth, which then moves the frames by DMA with its descriptor rings and checksum offloads as on the VC707.
//
// While `enable` is set (legend_eth is switched on) this module has the chip's SPI pins (`active`); otherwise
// they are the other SPI host's (the monitor's). What it does with the chip is, step for step, what the boot
// monitor's code for it does (fpga/sw/monitor.c: eth_init, eth_poll, eth_send), which works with this chip on
// this board -- the same registers, values and order; only the waiting and the choice of what to do next are
// the hardware's:
//   start     (the monitor leaves the chip just reset by its pin) chip select pulsed 10 times, the global soft
//             reset, the MAC address (legend_eth's), the transmit and receive set-up, auto-negotiation started
//             again, the flow-control watermarks, interrupts cleared and enabled, then transmit and receive on
//   receive   when the chip's interrupt line is low, or every POLL_LOG2 clocks: the interrupt status is read and
//             written back if not zero; "receive process stopped" switches receive on again; on "frame
//             received", the frame count is read and each frame read in one burst (all its bytes, CRC
//             included) and passed on without the CRC (rx_t*); a frame the chip marks bad is let go unread
//             (rx_bad), and one with this MAC address as its source (the chip's own) is passed on marked bad,
//             so legend_eth drops it, as the monitor ignores them
//   transmit  a frame from legend_eth (tx_t*) is collected whole in a 2 KiB buffer (the chip is told the length
//             first), and sent when the chip's transmit memory has room for it
//   link      the PHY's status register, read when the chip says the link changed and every 64 polls:
//             status[0] is "link good", status[15:1] the rest of that register
// SCK is clk / (2 * (div + 1)); mode 0, most significant bit first; MISO is sampled as SCK falls, a whole
// SCK period after the chip changed it.
module legend_ksz8851 #(
    parameter int POLL_LOG2 = 16,       // 2^16 clocks: 1.3 ms at 50 MHz
    parameter int MS = 50_000           // clocks in a millisecond (the waits of the start)
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        enable,
    input  logic [7:0]  div,
    input  logic [47:0] mac,          // legend_eth's address (byte 0 in bits 7:0)
    output logic        active,

    output logic [7:0]  rx_tdata,
    output logic        rx_tvalid,
    output logic        rx_tlast,
    output logic        rx_tuser,     // with rx_tlast: drop this frame
    input  logic [7:0]  tx_tdata,
    input  logic        tx_tvalid,
    input  logic        tx_tlast,
    output logic        tx_tready,

    output logic [15:0] status,
    output logic [15:0] rx_frames,
    output logic [15:0] rx_bad,
    output logic [15:0] tx_frames,
    output logic [7:0]  state_o,
    // a register of the chip for software (served between frames): mb_go with mb_we, mb_addr (even), mb_wd;
    // mb_busy until done, then mb_rd (what a read returned)
    input  logic        mb_go,
    input  logic        mb_we,
    input  logic [7:0]  mb_addr,
    input  logic [15:0] mb_wd,
    output logic        mb_busy,
    output logic [15:0] mb_rd,
    // the last frame the chip offered: its status and byte count, and its first 8 bytes (byte 0 in bits 7:0)
    output logic [31:0] last_hdr,
    output logic [63:0] last_head,

    output logic        sck,
    output logic        cs_n,
    output logic        mosi,
    input  logic        miso,
    input  logic        int_n
);
  // ------------------------------------------------------------------ chip registers used
  localparam logic [7:0] MARL = 8'h10, MARM = 8'h12, MARH = 8'h14, GRR = 8'h26, TXCR = 8'h70, RXCR1 = 8'h74,
                         RXCR2 = 8'h76, TXMIR = 8'h78, RXFHSR = 8'h7C, RXFHBCR = 8'h7E, TXQCR = 8'h80, RXQCR = 8'h82,
                         TXFDPR = 8'h84, RXFDPR = 8'h86, IER = 8'h90, ISR = 8'h92, RXFCTR = 8'h9C, FCLWR = 8'hB0,
                         FCHWR = 8'hB2, P1CR = 8'hF6, P1SR = 8'hF8;
  localparam logic [15:0] K_RXQ = 16'h0020;
  // the start, as eth_init: {kind, register, value}; kind 0 write, 1 set bits (read, or, write), 2 wait value ms,
  // 3 pulse chip select (1 ms low, 1 ms high) value times
  localparam int NINIT = 25;
  function automatic logic [25:0] init_op(input int i, input logic [47:0] m);
    case (i)
      0:  return {2'd3, 8'h00, 16'd10};
      1:  return {2'd2, 8'h00, 16'd10};             // ETH_RESET_MS / 2
      2:  return {2'd0, GRR,   16'h0001};           // global soft reset
      3:  return {2'd2, 8'h00, 16'd100};            // 5 * ETH_RESET_MS
      4:  return {2'd0, GRR,   16'h0000};
      5:  return {2'd2, 8'h00, 16'd100};
      6:  return {2'd0, MARH,  m[7:0],   m[15:8]};
      7:  return {2'd0, MARM,  m[23:16], m[31:24]};
      8:  return {2'd0, MARL,  m[39:32], m[47:40]};
      9:  return {2'd0, TXFDPR, 16'h4000};
      10: return {2'd0, TXCR,   16'h00ee};
      11: return {2'd0, RXFDPR, 16'h4000};
      12: return {2'd0, RXFCTR, 16'h0001};
      13: return {2'd0, RXCR1,  16'h7ce0};
      14: return {2'd0, RXCR2,  16'h009c};
      15: return {2'd0, RXQCR,  K_RXQ};
      16: return {2'd1, P1CR,   16'h2000};          // auto-negotiation again
      17: return {2'd0, FCLWR,  16'h0600};
      18: return {2'd0, FCHWR,  16'h0400};
      19: return {2'd0, ISR,    16'hffff};
      20: return {2'd0, IER,    16'he000};
      21: return {2'd1, TXCR,   16'h0001};
      22: return {2'd1, RXCR1,  16'h0001};
      default: return {2'd2, 8'h00, 16'd0};
    endcase
  endfunction

  // ------------------------------------------------------------------ one SPI byte
  logic       sp_go, sp_busy, sp_done, sp_ph;
  logic [7:0] sp_tx, sp_rx, sp_sh;
  logic [2:0] sp_bit;
  logic [7:0] sp_cnt;
  (* IOB = "TRUE" *) logic miso_q;
  always_ff @(posedge clk) begin
    miso_q  <= miso;
    sp_done <= 1'b0;
    if (rst || !active) begin
      sp_busy <= 1'b0; sck <= 1'b0; mosi <= 1'b0; sp_ph <= 1'b0;
    end else if (!sp_busy) begin
      if (sp_go) begin
        sp_busy <= 1'b1; sp_sh <= sp_tx; mosi <= sp_tx[7]; sp_bit <= '0; sp_cnt <= div; sp_ph <= 1'b0;
      end
    end else if (sp_cnt != 0) sp_cnt <= sp_cnt - 8'd1;
    else begin
      sp_cnt <= div;
      if (!sp_ph) begin sck <= 1'b1; sp_ph <= 1'b1; end                // the chip takes MOSI
      else begin
        sck <= 1'b0; sp_ph <= 1'b0;
        sp_rx <= {sp_rx[6:0], miso_q};                                // as it has been for this half period
        if (sp_bit == 3'd7) begin sp_busy <= 1'b0; sp_done <= 1'b1; end
        else begin sp_bit <= sp_bit + 3'd1; sp_sh <= {sp_sh[6:0], 1'b0}; mosi <= sp_sh[6]; end
      end
    end
  end

  // ------------------------------------------------------------------ the transmit frame buffer
  logic [7:0]  txb [2048];
  logic [10:0] txb_wp, txb_ra;
  logic [11:0] tx_len;
  logic        txb_full;
  logic [7:0]  txb_q;
  assign tx_tready = active && !txb_full;
  always_ff @(posedge clk) begin
    if (tx_tvalid && tx_tready) txb[txb_wp] <= tx_tdata;
    txb_q <= txb[txb_ra];
  end

  // ------------------------------------------------------------------ the sequencer
  typedef enum logic [5:0] {
    S_OFF, S_INIT, S_INIT_SET, S_INIT_N, S_RWAIT, S_PULSE, S_IDLE,
    S_ISR, S_ISR_W, S_RXPS, S_RXPS_W, S_LINK_Q, S_LINK, S_RXC, S_RXC_N, S_RXF, S_RXF_L, S_RXF_C, S_RXF_D, S_RXF_Q, S_RX_REL, S_RX_NEXT,
    S_TX_ROOM, S_TX_PTR, S_TX_SDA, S_TX_Q, S_TX_END, S_TX_ENQ, S_TX_ENQ_W, S_TX_DONE, S_MB,
    // a register access, and a queue burst, each returning to `ret`
    S_R_CS, S_R_BYTE, S_R_WAIT, S_R_END,
    S_Q_CS, S_Q_ADDR, S_Q_BYTE, S_Q_WAIT, S_Q_END
  } st_t;
  st_t        st, ret;
  logic [4:0] init_i;
  logic [4:0] pulses;
  logic       own;                      // the frame being read has this MAC address as its source
  logic [31:0] wait_n;
  logic [2:0] cs_wait;
  // register access
  logic       r_we;
  logic [7:0] r_addr;
  logic [15:0] r_wd, r_rd;
  logic [1:0] r_i;
  // queue burst
  logic       q_tx;                     // a transmit-queue write (else a receive-queue read)
  logic [11:0] q_n, q_i;               // bytes in the burst (command byte included), the current one
  logic [11:0] rx_len;                  // bytes of frame to pass on (without CRC)
  logic [7:0] rx_n;                     // frames left in the receive queue
  logic [15:0] isr_v;
  logic [POLL_LOG2-1:0] poll_t;
  logic [5:0] polls;
  logic       poll_due, link_due, tx_wait;
  logic [25:0] iop;
  always_comb iop = init_op(int'(init_i), mac);
  (* ASYNC_REG = "TRUE" *) logic [1:0] int_s;
  wire        irq = !int_s[1];

  task automatic reg_op(input logic we, input logic [7:0] a, input logic [15:0] d, input st_t back);
    r_we <= we; r_addr <= a; r_wd <= d; ret <= back; st <= S_R_CS;
  endtask

  // the byte to send next in a register access or a queue burst
  logic [7:0] r_byte, q_byte;
  always_comb begin
    unique case (r_i)
      2'd0: r_byte = {1'b0, r_we, r_addr[1] ? 4'b1100 : 4'b0011, r_addr[7:6]};
      2'd1: r_byte = {r_addr[5:2], 4'b0000};
      2'd2: r_byte = r_we ? r_wd[7:0] : 8'h00;
      default: r_byte = r_we ? r_wd[15:8] : 8'h00;
    endcase
    if (!q_tx) q_byte = q_i == 0 ? 8'h80 : 8'h00;
    else unique case (q_i)
      12'd0: q_byte = 8'hC0;
      12'd1: q_byte = 8'h00;                      // control word 0x8000, as eth_send
      12'd2: q_byte = 8'h80;
      12'd3: q_byte = tx_len[7:0];
      12'd4: q_byte = {4'h0, tx_len[11:8]};
      default: q_byte = q_i - 12'd5 < tx_len ? txb_q : 8'h00;
    endcase
  end

  assign state_o = {2'b0, st};
  always_ff @(posedge clk) begin
    int_s     <= {int_s[0], int_n};
    sp_go     <= 1'b0;
    rx_tvalid <= 1'b0;
    if (rst || !enable) begin
      st <= S_OFF; active <= 1'b0; cs_n <= 1'b1; txb_full <= 1'b0; txb_wp <= '0;
      status <= '0; poll_t <= '0; polls <= '0; poll_due <= 1'b0; link_due <= 1'b1; tx_wait <= 1'b0;
      mb_busy <= 1'b0;
      if (rst) begin rx_frames <= '0; rx_bad <= '0; tx_frames <= '0; mb_rd <= '0; last_hdr <= '0; last_head <= '0; end
    end else begin
      // collect a frame to send
      if (tx_tvalid && tx_tready) begin
        if (tx_tlast) begin txb_full <= 1'b1; tx_len <= 12'(txb_wp) + 12'd1; txb_wp <= '0; end
        else if (txb_wp != 11'h7ff) txb_wp <= txb_wp + 11'd1;
      end
      if (mb_go) mb_busy <= 1'b1;
      poll_t <= poll_t + 1'b1;
      if (poll_t == '1) begin poll_due <= 1'b1; tx_wait <= 1'b0; polls <= polls + 6'd1; if (polls == '1) link_due <= 1'b1; end
      unique case (st)
        S_OFF: begin active <= 1'b1; init_i <= '0; st <= S_INIT; end
        // ---- eth_init
        S_INIT:
          unique case (iop[25:24])
            2'd0: reg_op(1'b1, iop[23:16], iop[15:0], S_INIT_N);
            2'd1: reg_op(1'b0, iop[23:16], 16'h0, S_INIT_SET);
            2'd2: begin wait_n <= 32'(iop[15:0]) * 32'(MS); st <= S_RWAIT; end
            default: begin pulses <= 5'(iop[15:0]); wait_n <= 32'(MS); cs_n <= 1'b0; st <= S_PULSE; end
          endcase
        S_INIT_SET: reg_op(1'b1, iop[23:16], r_rd | iop[15:0], S_INIT_N);
        S_RWAIT: if (wait_n != 0) wait_n <= wait_n - 32'd1; else st <= S_INIT_N;
        S_PULSE: if (wait_n != 0) wait_n <= wait_n - 32'd1; else begin
          wait_n <= 32'(MS);
          if (!cs_n) cs_n <= 1'b1;
          else if (pulses == 5'd1) st <= S_INIT_N;
          else begin pulses <= pulses - 5'd1; cs_n <= 1'b0; end
        end
        S_INIT_N: begin init_i <= init_i + 5'd1; st <= int'(init_i) == NINIT - 1 ? S_IDLE : S_INIT; end
        S_IDLE:
          if (mb_busy) reg_op(mb_we, mb_addr, mb_wd, S_MB);
          else if (txb_full && !tx_wait) reg_op(1'b0, TXMIR, 16'h0, S_TX_ROOM);
          else if (irq || poll_due || link_due) begin
            poll_due <= 1'b0;
            reg_op(1'b0, ISR, 16'h0, S_ISR);
          end
        // ---- eth_poll
        S_ISR: begin
          isr_v <= r_rd;
          if (r_rd != 0) reg_op(1'b1, ISR, r_rd, S_ISR_W); else st <= S_ISR_W;
        end
        S_ISR_W: if (isr_v[8]) reg_op(1'b0, RXCR1, 16'h0, S_RXPS); else st <= S_LINK_Q;   // receive stopped
        S_RXPS: if (!r_rd[0]) reg_op(1'b1, RXCR1, r_rd | 16'h0001, S_LINK_Q); else st <= S_LINK_Q;
        S_LINK_Q: if (isr_v[15] || link_due) begin link_due <= 1'b0; reg_op(1'b0, P1SR, 16'h0, S_LINK); end
                  else st <= S_RXC;
        S_LINK: begin status <= {r_rd[15:1], r_rd[5]}; st <= S_RXC; end
        S_RXC: if (isr_v[13]) reg_op(1'b0, RXFCTR, 16'h0, S_RXC_N); else st <= S_IDLE;
        S_RXC_N: begin rx_n <= r_rd[15:8]; st <= r_rd[15:8] == 0 ? S_IDLE : S_RXF; end
        S_RXF: reg_op(1'b0, RXFHSR, 16'h0, S_RXF_L);
        S_RXF_L: begin isr_v <= r_rd; reg_op(1'b0, RXFHBCR, 16'h0, S_RXF_C); end
        S_RXF_C: begin
          last_hdr <= {isr_v, r_rd};
          if (!isr_v[15] || (isr_v & 16'h0017) != 0 || r_rd[11:0] <= 12'd4 || r_rd[11:0] > 12'd1536) begin
            rx_bad <= rx_bad + 16'd1;
            reg_op(1'b1, RXQCR, K_RXQ | 16'h0001, S_RX_NEXT);                // let go of it
          end else begin
            rx_len <= r_rd[11:0];                                            // with the CRC
            reg_op(1'b1, RXFDPR, 16'h4000, S_RXF_D);
          end
        end
        S_RXF_D: reg_op(1'b1, RXQCR, K_RXQ | 16'h0008, S_RXF_Q);             // the chip's data transfer mode
        S_RXF_Q: begin
          // the command, 8 bytes before the frame, the frame (CRC included) in whole 32-bit words
          q_tx <= 1'b0; q_n <= 12'd9 + ((rx_len + 12'd3) & ~12'd3); ret <= S_RX_REL; st <= S_Q_CS; own <= 1'b1;
          rx_frames <= rx_frames + 16'd1;
        end
        S_RX_REL: reg_op(1'b1, RXQCR, K_RXQ | 16'h0001, S_RX_NEXT);
        S_RX_NEXT: begin
          rx_n <= rx_n - 8'd1;
          st <= rx_n == 8'd1 ? S_IDLE : S_RXF;
        end
        // ---- eth_send
        S_TX_ROOM:
          if ({4'b0, r_rd[11:0]} < 16'(tx_len) + 16'd4) begin tx_wait <= 1'b1; st <= S_IDLE; end  // no room: at the next poll
          else reg_op(1'b1, TXFDPR, 16'h4000, S_TX_SDA);
        S_TX_SDA: reg_op(1'b1, RXQCR, K_RXQ | 16'h0008, S_TX_Q);
        S_TX_Q: begin q_tx <= 1'b1; q_n <= 12'd5 + ((tx_len + 12'd3) & ~12'd3); ret <= S_TX_END; st <= S_Q_CS; end
        S_TX_END: reg_op(1'b1, RXQCR, K_RXQ, S_TX_ENQ);
        S_TX_ENQ: reg_op(1'b0, TXQCR, 16'h0, S_TX_ENQ_W);
        S_TX_ENQ_W: reg_op(1'b1, TXQCR, r_rd | 16'h0001, S_TX_DONE);          // into the queue
        S_MB: begin mb_rd <= r_rd; mb_busy <= 1'b0; st <= S_IDLE; end
        S_TX_DONE: begin txb_full <= 1'b0; tx_frames <= tx_frames + 16'd1; st <= S_IDLE; end
        // ---- a register access: four bytes
        S_R_CS: begin cs_n <= 1'b0; cs_wait <= '1; r_i <= '0; st <= S_R_BYTE; end
        S_R_BYTE: if (cs_wait != 0) cs_wait <= cs_wait - 3'd1; else begin sp_tx <= r_byte; sp_go <= 1'b1; st <= S_R_WAIT; end
        S_R_WAIT: if (sp_done) begin
          if (r_i == 2'd2) r_rd[7:0] <= sp_rx;
          if (r_i == 2'd3) begin r_rd[15:8] <= sp_rx; st <= S_R_END; cs_wait <= '1; end
          else begin r_i <= r_i + 2'd1; st <= S_R_BYTE; end
        end
        S_R_END: if (cs_wait != 0) cs_wait <= cs_wait - 3'd1; else begin
          if (!cs_n) begin cs_n <= 1'b1; cs_wait <= '1; end else st <= ret;
        end
        // ---- a queue burst
        S_Q_CS: begin cs_n <= 1'b0; cs_wait <= '1; q_i <= '0; txb_ra <= '0; st <= S_Q_ADDR; end
        S_Q_ADDR: st <= S_Q_BYTE;                                         // txb_q follows txb_ra
        S_Q_BYTE: if (cs_wait != 0) cs_wait <= cs_wait - 3'd1; else begin sp_tx <= q_byte; sp_go <= 1'b1; st <= S_Q_WAIT; end
        S_Q_WAIT: if (sp_done) begin
          if (!q_tx && q_i >= 12'd15 && q_i < 12'd21 && sp_rx != mac[8 * (q_i - 12'd15) +: 8]) own <= 1'b0;
          if (!q_tx && q_i >= 12'd9 && q_i - 12'd9 < rx_len - 12'd4) begin
            rx_tdata <= sp_rx; rx_tvalid <= 1'b1; rx_tlast <= q_i - 12'd9 == rx_len - 12'd5;
            // the chip's own frame (its source is this address: bytes 6..11 all matched by the last byte)
            rx_tuser <= own && !(q_i >= 12'd15 && q_i < 12'd21 && sp_rx != mac[8 * (q_i - 12'd15) +: 8]);
          end
          if (!q_tx && q_i >= 12'd9 && q_i < 12'd17) last_head[8 * (q_i - 12'd9) +: 8] <= sp_rx;
          q_i <= q_i + 12'd1;
          txb_ra <= 11'(q_i - 12'd4);                                     // for the next byte (index q_i + 1)
          if (q_i == q_n - 12'd1) begin st <= S_Q_END; cs_wait <= '1; end else st <= S_Q_ADDR;
        end
        S_Q_END: if (cs_wait != 0) cs_wait <= cs_wait - 3'd1; else begin
          if (!cs_n) begin cs_n <= 1'b1; cs_wait <= '1; end else st <= ret;
        end
        default: st <= S_OFF;
      endcase
    end
  end
endmodule
