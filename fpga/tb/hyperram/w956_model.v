// Behavioural model of the Winbond W956D8MBYA HyperRAM (64 Mbit), written for this project from
// the data sheet (rev. A01-003, 2020-07-24).  It is NOT Winbond's and NOT lowRISC's model.
//
// What it does
//   * command/address decode, memory space (linear bursts) and register space (ID0, ID1, CR0, CR1)
//   * latency from CR0[7:4] (3..7 clocks) counted from the rising edge of the third clock, so the
//     first data byte is at the rising edge of clock 3+N, or 3+2N when the device asks for the
//     additional latency.  CR0[3]=1 (fixed, the power-up state): always 2N.  CR0[3]=0 (variable):
//     2N on a pseudo-random quarter of the transactions (P2X_256/256), standing in for a refresh
//     collision; RWDS is driven high through the command/address in that case, low otherwise
//   * RWDS: undriven until tDSV after CS# falls; released tDSZ after the last CA edge of a write;
//     in a read it goes low and then toggles with the data
//   * read data and RWDS leave the device late: the new byte is valid TCKD after the clock edge,
//     the old one is held for TCKDI and between the two the bus carries noise (random bits), so a
//     host that samples in the wrong place reads wrong data.  RWDS moves TCKDS after the edge.
//   * a write byte is taken only where RWDS is low at the clock edge (the data mask)
// What it checks (each counted in `violations` and printed):
//   CK low when CS# falls and rises (tCSH = 0), tCSS, tCSHI, tCSM (4 us), CK high/low time against TCKHP_MIN,
//   tIS/tIH of DQ (CA, register and write data) and of RWDS (write data) round every clock edge,
//   a host driving DQ or RWDS while the device does, wrapped bursts (not modelled),
//   an access during reset or before the power-up time, the clock running faster than the latency
//   code allows.
// What it does not do: wrapped/hybrid bursts, deep power down and hybrid sleep, the mid-burst RWDS
// pauses at a row boundary (a 64-byte line never crosses one: a row is 1 KB), drive strength,
// analogue behaviour of any kind.
`timescale 1ns/1ps
module w956_model #(
    parameter real TCKD = 5.0,        // CK edge to new data valid (data sheet 1 .. 5.0/5.5 ns)
    parameter real TCKDI = 4.2,       // CK edge to old data invalid (0 .. 4.2/4.6 ns)
    parameter real TCKDS = 5.0,       // CK edge to RWDS (tracks TCKD within tDSS = +-0.4 ns)
    parameter real TDSV = 12.0,       // CS# low to RWDS valid, max
    parameter real TDSZ = 6.0,        // release of RWDS
    parameter real TIS = 0.6,
    parameter real TIH = 0.6,
    parameter real TCSS = 3.0,
    parameter real TCSHI = 6.0,
    parameter real TCSM = 4000.0,
    parameter real TCKHP_MIN = 2.25,
    parameter real TVCS = 150000.0,   // power-up to first access
    parameter integer P2X_256 = 64,   // additional latency on this many transactions in 256
    parameter integer AW = 22,        // word address bits modelled (22 = all 8 MB)
    parameter VERBOSE = 0
) (
    input wire rstn,
    input wire ck,                    // CK (CK# is not used: the device defaults to single-ended, CR1[6]=1)
    input wire csn,
    input wire [7:0] dq_i,            // the bus as the device sees it
    input wire host_dq_drv,           // testbench: the host is driving DQ (for the contention check)
    output reg [7:0] dq_o,
    output reg dq_oe,
    input wire rwds_i,
    input wire host_rwds_drv,
    output reg rwds_o,
    output reg rwds_oe,
    output reg [31:0] violations,
    output reg [31:0] n_x2,           // transactions that had the additional latency
    output reg [31:0] n_trans
);
    reg [15:0] mem [0:(1<<AW)-1];
    reg [15:0] cr0, cr1;
    reg [47:0] ca;
    integer edges;                    // clock edges seen in this transaction
    integer first_data;               // edge number (1-based) of the first data byte
    reg x2;
    reg [31:0] addr;
    reg [7:0] hi;
    reg hi_masked;
    reg [15:0] rword;
    reg [31:0] lfsr;
    realtime t_cs_fall, t_cs_rise, t_ck, t_dq, t_rwds, t_rst_rise;
    reg seen_reset;
    reg [7:0] dq_next;
    reg dq_drive_internal, rwds_drive_internal;
    // the output delays, as variables so that a testbench can change them at run time
    real tckd, tckdi, tckds;
    initial begin tckd = TCKD; tckdi = TCKDI; tckds = TCKDS; end

    initial begin
        violations = 0; n_x2 = 0; n_trans = 0;
        cr0 = 16'h8F2F; cr1 = 16'hFFC1;
        dq_o = 8'h00; dq_oe = 1'b0; rwds_o = 1'b0; rwds_oe = 1'b0;
        lfsr = 32'hC0FFEE11; edges = 0; first_data = 0; x2 = 0;
        t_cs_fall = 0; t_cs_rise = 0; t_ck = 0; t_dq = 0; t_rwds = 0; t_rst_rise = 0; seen_reset = 0;
        dq_drive_internal = 0; rwds_drive_internal = 0;
    end

    task viol(input [8*40-1:0] what);
        begin
            violations = violations + 1;
            if (violations < 40) $display("%0t W956 VIOLATION: %0s", $realtime, what);
        end
    endtask

    wire rd = ca[47], regsp = ca[46], linear = ca[45];
    function integer latency_clocks(input [3:0] code);
        case (code)
            4'b0000: latency_clocks = 5;
            4'b0001: latency_clocks = 6;
            4'b0010: latency_clocks = 7;
            4'b1110: latency_clocks = 3;
            4'b1111: latency_clocks = 4;
            default: latency_clocks = 7;
        endcase
    endfunction
    function real min_period(input [3:0] code);
        case (code)
            4'b1110: min_period = 12.0;   // 83 MHz
            4'b1111: min_period = 10.0;   // 100 MHz
            4'b0000: min_period = 7.5;    // 133 MHz
            4'b0001: min_period = 6.0;    // 166 MHz
            default: min_period = 5.0;    // 200 MHz
        endcase
    endfunction

    always @(dq_i) t_dq = $realtime;
    always @(rwds_i) t_rwds = $realtime;

    // ---- reset
    always @(negedge rstn) begin
        cr0 <= 16'h8F2F;              // 7 clocks, fixed latency, legacy wrap, 32 bytes
        cr1 <= 16'hFFC1;
    end
    always @(posedge rstn) begin
        t_rst_rise = $realtime;
        seen_reset = 1'b1;
    end

    // ---- chip select
    always @(negedge csn) begin
        t_cs_fall = $realtime;
        edges = 0;
        n_trans = n_trans + 1;
        if (ck !== 1'b0) viol("CK not low when CS# falls");
        if (!rstn) viol("access while RESET# is low");
        if (!seen_reset || $realtime - t_rst_rise < TVCS) viol("access before reset / power-up time");
        if ($realtime - t_cs_rise < TCSHI) viol("tCSHI: CS# high too short");
        // additional latency: always when fixed, sometimes when variable
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        x2 = cr0[3] | ({24'h0, lfsr[15:8]} < P2X_256);
        if (x2) n_x2 = n_x2 + 1;
        // RWDS shows it from tDSV on; until then the pin carries noise
        rwds_drive_internal = 1'b1;
        rwds_oe <= #(1.0) 1'b1;
        rwds_o <= #(1.0) ~x2;
        rwds_o <= #(TDSV) x2;
    end
    always @(posedge csn) begin
        t_cs_rise = $realtime;
        if ($realtime - t_cs_fall > TCSM) viol("tCSM: CS# low longer than 4 us");
        if (ck !== 1'b0) viol("CK not low when CS# rises");
        dq_drive_internal = 1'b0;
        rwds_drive_internal = 1'b0;
        dq_oe <= #(1.0) 1'b0;
        rwds_oe <= #(1.0) 1'b0;
    end
    // ---- contention
    always @(host_dq_drv or dq_oe) if (host_dq_drv && dq_oe && !csn) viol("DQ driven by host and device");
    always @(host_rwds_drv or rwds_oe)
        if (host_rwds_drv && rwds_oe && !csn) viol("RWDS driven by host and device");

    // ---- clock edges
    task check_setup;
        begin
            if ($realtime - t_dq < TIS) viol("tIS: DQ changed too close before CK");
        end
    endtask
    reg [7:0] dq_s;
    reg rwds_s;
    always @(ck) if (!csn && rstn) begin
        if ($realtime - t_ck < TCKHP_MIN && edges > 0) viol("CK half period too short");
        if (edges == 0 && $realtime - t_cs_fall < TCSS) viol("tCSS: CS# to first CK too short");
        if (edges > 0 && edges < 6 && ($realtime - t_ck) * 2.0 < min_period(cr0[7:4]) * 0.9)
            viol("clock faster than the latency code allows");
        t_ck = $realtime;
        edges = edges + 1;
        dq_s = dq_i;
        rwds_s = rwds_i;
        if (edges <= 6) begin
            // command / address
            check_setup;
            if (!host_dq_drv) viol("host not driving DQ in CA");
            ca = {ca[39:0], dq_s};
            if (edges == 6) begin
                addr = {ca[44:16], ca[2:0]};
                if (!regsp && !linear) viol("wrapped burst requested (not modelled)");
                if (regsp && !rd) first_data = 7;
                else first_data = 5 + 2 * latency_clocks(cr0[7:4]) * (x2 ? 2 : 1);
                if (VERBOSE) $display("%0t W956 %s %s addr %h x2 %0d", $realtime, rd ? "read" : "write",
                                      regsp ? "reg" : "mem", addr, x2);
                // RWDS after the CA: released for a write, low for a read
                if (rd) rwds_o <= #(tckds) 1'b0;
                else begin
                    rwds_drive_internal = 1'b0;
                    rwds_oe <= #(TDSZ) 1'b0;
                end
            end
        end else if (rd) begin
            if (edges >= first_data) begin
                // read data: byte A (high byte of the word) on the rising edge, B on the falling
                if ((edges - first_data) % 2 == 0) begin
                    if (regsp) begin
                        case (addr[11:0])
                            12'h000: rword = 16'h0C81;
                            12'h001: rword = 16'h0001;
                            12'h800: rword = cr0;
                            12'h801: rword = cr1;
                            default: rword = 16'hFFFF;
                        endcase
                    end else rword = mem[addr[AW-1:0]];
                    dq_next = rword[15:8];
                end else begin
                    dq_next = rword[7:0];
                    addr = addr + 1;
                end
                if (edges == first_data) begin
                    dq_drive_internal = 1'b1;
                    dq_oe <= #(tckdi) 1'b1;
                end
                if (host_dq_drv) viol("host driving DQ in read data");
                dq_o <= #(tckdi) $random;            // the old byte is gone ...
                dq_o <= #(tckd) dq_next;             // ... before the new one is there
                rwds_o <= #(tckds) ((edges - first_data) % 2 == 0);
            end
        end else begin
            if (edges >= first_data) begin
                check_setup;
                if (!host_dq_drv) viol("host not driving DQ in write data");
                if ((edges - first_data) % 2 == 0) begin
                    hi = dq_s;
                    hi_masked = regsp ? 1'b0 : rwds_s;
                    if (!regsp && $realtime - t_rwds < TIS) viol("tIS: RWDS changed too close before CK");
                    if (!regsp && !host_rwds_drv) viol("host not driving RWDS in write data");
                end else begin
                    if (regsp) begin
                        if (edges == first_data + 1) begin
                            if (addr[11:0] == 12'h800) cr0 <= {hi, dq_s};
                            if (addr[11:0] == 12'h801) cr1 <= {hi, dq_s};
                            if (VERBOSE) $display("%0t W956 reg %h <= %h", $realtime, addr[11:0], {hi, dq_s});
                        end
                    end else begin
                        if (!host_rwds_drv) viol("host not driving RWDS in write data");
                        if (!hi_masked) mem[addr[AW-1:0]][15:8] = hi;
                        if (!rwds_s) mem[addr[AW-1:0]][7:0] = dq_s;
                        addr = addr + 1;
                    end
                end
            end
        end
    end
    // hold: DQ must not move for TIH after an edge at which the device sampled it
    always @(dq_i) if (!csn && edges > 0 && $realtime - t_ck < TIH && $realtime != t_ck) begin
        if (edges <= 6 || (!rd && edges >= first_data)) viol("tIH: DQ changed too soon after CK");
    end
endmodule
