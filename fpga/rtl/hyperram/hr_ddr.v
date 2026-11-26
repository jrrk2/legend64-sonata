// Double-data-rate HyperRAM controller for one 64-byte line per transaction (W956D8MBYA on the
// lowRISC Sonata board; any HyperRAM with the same protocol).
//
// The HyperRAM clock equals the fabric clock: one 16-bit word per `clk` cycle.
//
//   clk      fabric clock.  All outputs to the device leave through ODDRs on this clock: CS#, and
//            DQ with byte A in the first half of the cycle and byte B in the second.
//   clk270   the same clock 270 degrees late, for the ODDR that makes CK (D1 = 0, D2 = enable).
//            That ODDR takes the enable from a `clk` flip-flop three quarters of a period after it
//            was launched, and CK is then high from 90 to 270 degrees of the following cycle: its
//            rising edge is in the middle of byte A and its falling edge in the middle of byte B
//            (centre aligned, a quarter period of setup and of hold at the device, whatever the
//            frequency).  CK# is the same ODDR with the data inverted.
//   clk_rd   capture clock for the IDDRs on DQ and RWDS.  Same frequency, ANY phase: this phase
//            is the one thing to tune on the board (see README).  Everything that depends on it
//            is in the clk_rd domain, and only quasi-static signals cross to `clk` and back, so
//            no phase makes a timing path between the two clocks matter.
//
// Reads align themselves on RWDS: the capture logic waits for RWDS to be low, then takes the first
// sample at which it is high as the first byte, in whichever half of the clk_rd cycle that is.  So
// neither the device's latency (N or 2N clocks), nor the round-trip delay in whole half-cycles,
// nor which edge of clk_rd sees byte A has to be known or set: the capture phase only has to put
// both sampling edges inside the data eye.  The host clocks the device until the capture logic
// reports a full line (or one word, for a register) and then ends the transaction.
//
// Writes need to know the latency before the data: RWDS is high during the command/address when
// the device wants 2N clocks.  That level is static for several cycles, and is taken from the
// RWDS IDDR at the fifth clock edge after chip select (valid for a clock period of 7.5 ns or more).
//
// Per transaction, in `clk` cycles (CS# low; N = LATENCY, L = N or 2N as the device decides):
//   write line   1 + 3 + (L - 1) + 32 + 1          = L + 36     (40 / 44 for N = 4)
//   read line    the same up to the last word, plus the way back through the IDDR and two
//                synchronisers: `done` is 7..8 cycles after the last word left the device
// The device's 4 us limit on CS# low is 52 cycles at worst here, 1.04 us at 50 MHz.
//
// Byte order: byte 0 of the line is wdata[7:0] / rdata[7:0] and is the first byte on the bus
// (byte A of word 0).  Line address: word address = line * 32.
//
// Register access (`regsp`): line[1:0] = 0 ID0, 1 ID1, 2 CR0, 3 CR1; a read returns the register
// in rreg, a write sends wdata[15:0].  After reset the controller pulses RESET#, waits, writes CR0
// and raises `ready`.
module hr_ddr #(
    parameter integer LATENCY = 4,            // clocks, must match CR0[7:4] (3: <= 83 MHz, 4: <= 100 MHz, ...)
    parameter [15:0] CR0 = 16'h8FF7,          // variable latency, 4 clocks
    parameter integer RST_CYCLES = 64,        // RESET# low (>= 200 ns)
    parameter integer POR_CYCLES = 32768,     // then this long before the first access (>= 150 us)
    parameter integer GAP = 6,                // cycles CS# stays high between transactions (>= 4)
    parameter integer TIMEOUT = 120           // cycles a read may take
) (
    input wire clk,
    input wire clk270,
    input wire clk_rd,
    input wire rst,

    output reg ready,                         // CR0 written, idle
    input wire start,                         // taken when ready
    input wire we,
    input wire regsp,
    input wire [23:0] line,
    input wire [511:0] wdata,
    output reg done,                          // one cycle; rdata / rreg valid from here on
    output reg err,                           // with done: the read timed out
    output reg lat2x,                         // with done: the device took 2N latency (writes only)
    output reg [511:0] rdata,
    output reg [15:0] rreg,

    output wire hr_rst_n,
    output wire hr_cs_n,
    output wire hr_ck_p,
    output wire hr_ck_n,
    output wire [7:0] hr_dq_o,
    output wire hr_dq_t,                      // 1 = high impedance
    input wire [7:0] hr_dq_i,
    output wire hr_rwds_o,
    output wire hr_rwds_t,
    input wire hr_rwds_i
);
    // ------------------------------------------------------------------ pads
    reg rst_n_q = 1'b0;
    reg cs_d = 1'b1;                          // CS# for the next cycle
    reg cken = 1'b0;                          // a CK pulse in the next cycle
    reg [7:0] d1 = 8'h00, d2 = 8'h00;         // byte A, byte B of the next cycle
    reg dq_t_q = 1'b1, rwds_t_q = 1'b1;
    wire [7:0] q1, q2;                        // DQ at the rising / the following falling edge of clk_rd
    wire r1, r2;                              // RWDS likewise

    assign hr_rst_n = rst_n_q;
    assign hr_dq_t = dq_t_q;
    assign hr_rwds_t = rwds_t_q;
    assign hr_rwds_o = 1'b0;                  // the host only ever writes whole lines: mask low

    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) oddr_cs
        (.Q(hr_cs_n), .C(clk), .CE(1'b1), .D1(cs_d), .D2(cs_d), .R(1'b0), .S(1'b0));
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) oddr_ckp
        (.Q(hr_ck_p), .C(clk270), .CE(1'b1), .D1(1'b0), .D2(cken), .R(1'b0), .S(1'b0));
    ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b1), .SRTYPE("SYNC")) oddr_ckn
        (.Q(hr_ck_n), .C(clk270), .CE(1'b1), .D1(1'b1), .D2(!cken), .R(1'b0), .S(1'b0));
    genvar i;
    generate
        for (i = 0; i < 8; i = i + 1) begin : dq
            ODDR #(.DDR_CLK_EDGE("SAME_EDGE"), .INIT(1'b0), .SRTYPE("SYNC")) o
                (.Q(hr_dq_o[i]), .C(clk), .CE(1'b1), .D1(d1[i]), .D2(d2[i]), .R(1'b0), .S(1'b0));
            IDDR #(.DDR_CLK_EDGE("SAME_EDGE_PIPELINED"), .INIT_Q1(1'b0), .INIT_Q2(1'b0), .SRTYPE("SYNC")) in
                (.Q1(q1[i]), .Q2(q2[i]), .C(clk_rd), .CE(1'b1), .D(hr_dq_i[i]), .R(1'b0), .S(1'b0));
        end
    endgenerate
    IDDR #(.DDR_CLK_EDGE("SAME_EDGE_PIPELINED"), .INIT_Q1(1'b0), .INIT_Q2(1'b0), .SRTYPE("SYNC")) iddr_rwds
        (.Q1(r1), .Q2(r2), .C(clk_rd), .CE(1'b1), .D(hr_rwds_i), .R(1'b0), .S(1'b0));

    // ------------------------------------------------------------------ capture, in clk_rd
    reg arm = 1'b0;                           // clk: a read is in its latency or data
    reg one = 1'b0;                           // clk: one word (register), static while armed
    (* ASYNC_REG = "TRUE" *) reg arm_s1 = 1'b0, arm_s2 = 1'b0;
    localparam [2:0] C_LOW = 3'd0, C_HIGH = 3'd1, C_A = 3'd2, C_S = 3'd3, C_DONE = 3'd4;
    reg [2:0] cst = C_LOW;
    reg [5:0] ccnt = 6'd0;
    reg [7:0] q2_d = 8'h00;
    reg [511:0] cap = 512'h0;                 // byte 0 of the line ends up in cap[7:0]
    reg cap_done = 1'b0;
    always @(posedge clk_rd) begin
        arm_s1 <= arm;
        arm_s2 <= arm_s1;
        if (!arm_s2) begin
            cst <= C_LOW;
            cap_done <= 1'b0;
            ccnt <= 6'd0;
        end else case (cst)
            C_LOW: if (!r1 && !r2) cst <= C_HIGH;       // RWDS low: the latency indication is over
            C_HIGH: begin
                ccnt <= one ? 6'd1 : 6'd32;
                if (r1) begin                           // byte A at the rising edge, B at the falling
                    ccnt <= one ? 6'd0 : 6'd31;
                    cst <= one ? C_DONE : C_A;
                end else if (r2) cst <= C_S;            // byte A at the falling edge: B comes next cycle
            end
            C_A, C_S: begin
                ccnt <= ccnt - 6'd1;
                if (ccnt == 6'd1) cst <= C_DONE;
            end
            default: cap_done <= 1'b1;
        endcase
    end
    // the data registers of the capture: no reset (see the note in the sequencer)
    wire cap_a = arm_s2 && ((cst == C_HIGH && r1) || cst == C_A);
    wire cap_s = arm_s2 && cst == C_S;
    always @(posedge clk_rd) begin
        q2_d <= q2;
        if (cap_a) cap <= {q2, q1, cap[511:16]};
        else if (cap_s) cap <= {q1, q2_d, cap[511:16]};
    end

    // ------------------------------------------------------------------ sequencer, in clk
    (* ASYNC_REG = "TRUE" *) reg cd_s1 = 1'b0, cd_s2 = 1'b0;
    always @(posedge clk) begin
        cd_s1 <= cap_done;
        cd_s2 <= cd_s1;
    end

    localparam [3:0] S_RESET = 4'd0, S_POR = 4'd1, S_IDLE = 4'd2, S_CA = 4'd3, S_REGW = 4'd4,
                     S_LAT = 4'd5, S_WDATA = 4'd6, S_RD = 4'd7, S_END1 = 4'd8, S_END2 = 4'd9,
                     S_GAP = 4'd10;
    reg [3:0] st = S_RESET;
    reg [19:0] cnt = 20'd0;                   // reset / power-up delay, gap
    reg [7:0] k = 8'd0;                       // the cycle of the transaction being set up
    reg [47:0] ca = 48'h0;
    reg [511:0] wsh = 512'h0;
    reg [5:0] wcnt = 6'd0;
    reg op_we = 1'b0, op_reg = 1'b0, init = 1'b1, x2 = 1'b0, rd_err = 1'b0;
    localparam [7:0] FIRST_1X = 3 + LATENCY, FIRST_2X = 3 + 2 * LATENCY;
    wire [7:0] first_data = x2 ? FIRST_2X : FIRST_1X;
    // word address: 32 words to a line; registers ID0 0, ID1 1, CR0 0x800, CR1 0x801
    wire [31:0] a_mem = {3'b000, line, 5'b00000};
    wire [31:0] a_reg = {20'h0, line[1], 10'h0, line[0]};

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            st <= S_RESET;
            cnt <= 20'd0;
            rst_n_q <= 1'b0;
            cs_d <= 1'b1;
            cken <= 1'b0;
            dq_t_q <= 1'b1;
            rwds_t_q <= 1'b1;
            arm <= 1'b0;
            ready <= 1'b0;
            init <= 1'b1;
            err <= 1'b0;
            // Every register of this block is given a value under reset, and the wide data
            // registers are in a block of their own below, with no reset at all.  Reason: the
            // open flow's mapper (build of 2026-11-19, timing-driven fanout splitting) wired
            // copies of the reset register straight to the clock enables of registers that were
            // "not assigned under reset, so they hold", without the inverter: k, x2 and rd_err
            // then only moved WHILE reset was high and the netlist hung in the first transaction
            // (found by sim/run_gate.sh; open/repro_ce reproduces it in 25 lines).
            k <= 8'd0;
            x2 <= 1'b0;
            rd_err <= 1'b0;
            lat2x <= 1'b0;
            op_we <= 1'b0;
            op_reg <= 1'b0;
            one <= 1'b0;
            wcnt <= 6'd0;
        end else begin
            k <= k + 8'd1;
            if (k == 8'd5) x2 <= r1;          // RWDS during the command/address: additional latency
            case (st)
                S_RESET: begin
                    rst_n_q <= 1'b0;
                    cnt <= cnt + 20'd1;
                    if (cnt == RST_CYCLES) begin
                        rst_n_q <= 1'b1;
                        cnt <= 20'd0;
                        st <= S_POR;
                    end
                end
                S_POR: begin
                    cnt <= cnt + 20'd1;
                    if (cnt == POR_CYCLES) st <= S_IDLE;
                end
                S_IDLE: begin
                    x2 <= 1'b0;
                    k <= 8'd1;
                    if (init) begin           // write CR0
                        op_we <= 1'b1;
                        op_reg <= 1'b1;
                        cs_d <= 1'b0;
                        st <= S_CA;
                    end else if (start) begin
                        ready <= 1'b0;
                        op_we <= we;
                        op_reg <= regsp;
                        one <= regsp;
                        cs_d <= 1'b0;
                        st <= S_CA;
                    end else ready <= 1'b1;
                end
                S_CA: begin                   // k = 1, 2, 3
                    cken <= 1'b1;
                    dq_t_q <= 1'b0;
                    if (k == 8'd3) st <= !op_we ? S_RD : op_reg ? S_REGW : S_LAT;
                end
                S_REGW: st <= S_END1;         // k = 4: register data straight after the address
                S_LAT: begin                  // k = 4 ..: clock on, DQ still driven
                    if (k == first_data) begin
                        wcnt <= 6'd31;
                        rwds_t_q <= 1'b0;     // RWDS low from here: a cycle of preamble, then the mask
                        st <= S_WDATA;
                    end
                end
                S_WDATA: begin
                    wcnt <= wcnt - 6'd1;
                    if (wcnt == 6'd1) st <= S_END1;
                end
                S_RD: begin                   // k = 4 ..: clock on until the capture side has it all
                    arm <= 1'b1;
                    if (k >= 8'd5) dq_t_q <= 1'b1;        // the last CA byte is on the pins in cycle 4
                    rd_err <= 1'b0;
                    if (cd_s2 || k == TIMEOUT) begin
                        rd_err <= !cd_s2;
                        cken <= 1'b0;
                        cs_d <= 1'b1;
                        st <= S_END2;
                    end
                end
                S_END1: begin                 // the last data is on the pins in this cycle
                    cken <= 1'b0;
                    cs_d <= 1'b1;
                    rd_err <= 1'b0;
                    st <= S_END2;
                end
                S_END2: begin
                    dq_t_q <= 1'b1;
                    rwds_t_q <= 1'b1;
                    arm <= 1'b0;
                    if (!init) begin
                        done <= 1'b1;
                        err <= rd_err;
                        lat2x <= x2;
                    end
                    init <= 1'b0;
                    cnt <= 20'd0;
                    st <= S_GAP;
                end
                S_GAP: begin                  // CS# high; the capture side has let go
                    cnt <= cnt + 20'd1;
                    if (cnt >= GAP - 2 && !cd_s2) st <= S_IDLE;
                end
                default: st <= S_RESET;
            endcase
        end
    end

    // ---- the data path of the sequencer: no reset (what these hold under reset goes nowhere:
    // CS# is high and the clock off)
    always @(posedge clk) begin
        case (st)
            S_IDLE: if (init) begin
                ca <= {3'b011, 29'h100, 16'h0000};          // write CR0
                wsh[15:0] <= {CR0[7:0], CR0[15:8]};
            end else if (start) begin
                ca <= regsp ? {!we, 2'b11, a_reg[31:3], 13'h0, a_reg[2:0]}
                            : {!we, 2'b01, a_mem[31:3], 13'h0, a_mem[2:0]};
                wsh <= regsp ? {496'h0, wdata[7:0], wdata[15:8]} : wdata;
            end
            S_CA: begin
                d1 <= ca[47:40];
                d2 <= ca[39:32];
                ca <= {ca[31:0], 16'h0};
            end
            S_REGW: begin
                d1 <= wsh[7:0];
                d2 <= wsh[15:8];
            end
            S_LAT: if (k == first_data) begin
                d1 <= wsh[7:0];
                d2 <= wsh[15:8];
                wsh <= {16'h0, wsh[511:16]};
            end else begin
                d1 <= 8'h00;
                d2 <= 8'h00;
            end
            S_WDATA: begin
                d1 <= wsh[7:0];
                d2 <= wsh[15:8];
                wsh <= {16'h0, wsh[511:16]};
            end
            S_END2: if (!op_we) begin
                rdata <= cap;
                rreg <= {cap[503:496], cap[511:504]};
            end
            default: ;
        endcase
    end
endmodule
