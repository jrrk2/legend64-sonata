// Simulation stand-ins for the Xilinx I/O primitives hr_ddr.v uses.  Functional only (no delays;
// the testbench adds the pad delays).
`timescale 1ns/1ps
module ODDR #(
    parameter DDR_CLK_EDGE = "OPPOSITE_EDGE",
    parameter INIT = 1'b0,
    parameter SRTYPE = "SYNC",
    parameter IS_C_INVERTED = 1'b0, IS_D1_INVERTED = 1'b0, IS_D2_INVERTED = 1'b0,   // must be 0
    parameter MSGON = "TRUE", XON = "TRUE"
) (
    output wire Q,
    input wire C, CE, D1, D2, R, S
);
    // one output register written on both edges (no glitch between the two halves of a cycle)
    reg q = INIT, d2s = INIT;
    always @(posedge C) if (CE) begin
        q <= D1;
        d2s <= D2;                     // SAME_EDGE: D2 is taken with D1 on the rising edge
    end
    always @(negedge C) q <= (DDR_CLK_EDGE == "SAME_EDGE") ? d2s : D2;
    assign Q = q;
endmodule

module IDDR #(
    parameter DDR_CLK_EDGE = "OPPOSITE_EDGE",
    parameter INIT_Q1 = 1'b0,
    parameter INIT_Q2 = 1'b0,
    parameter SRTYPE = "SYNC",
    parameter IS_C_INVERTED = 1'b0, IS_D_INVERTED = 1'b0,                           // must be 0
    parameter MSGON = "TRUE", XON = "TRUE"
) (
    output wire Q1, Q2,
    input wire C, CE, D, R, S
);
    // SAME_EDGE_PIPELINED only: both outputs change on the rising edge; Q1 is the sample of the
    // rising edge before, Q2 that of the falling edge between
    reg r = 1'b0, f = 1'b0, q1 = INIT_Q1, q2 = INIT_Q2;
    always @(posedge C) begin
        r <= D;
        q1 <= r;
        q2 <= f;
    end
    always @(negedge C) f <= D;
    assign Q1 = q1;
    assign Q2 = q2;
    initial if (DDR_CLK_EDGE != "SAME_EDGE_PIPELINED") begin
        $display("IDDR model: only SAME_EDGE_PIPELINED");
        $finish;
    end
endmodule
