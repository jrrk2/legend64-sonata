// hr_line_adapter: the legend64 cache's line handshake onto the double-data-rate HyperRAM
// controller hr_ddr.v (which this module contains, untouched).  One clock for the cache and the
// controller: no crossing.  The cache side has the names and the meaning of the cache side of
// litedram_line_adapter.sv with SYNC = 1.
//
// Cache side (two-phase): every change of level of `req` is a request for the 64-byte line
// `line`; `we`, `line` and `wdata` are steady from that change until the answer.  The answer is a
// change of level of `ack`; `rdata` is steady from the answer to a read until the answer to the
// next read.  Connect to legend_cache with MEM_SYNC = 1.
//
// Write buffer: a write is answered as soon as its line is in the one-line buffer here (the next
// clock edge when the buffer is free) and goes to the HyperRAM behind that.  The buffer is free
// again as soon as the controller has taken the line (the controller keeps its own copy for the
// transaction), so a second write waits only for the first to START.  Requests reach the device
// in the order they were made, so a read after a write of the same line finds it.
// The buffer goes on holding the line last written: a read of that line is answered from the
// buffer at the next clock edge, whether its write is still waiting, on the bus or long done.
//
// Byte order.  Byte i of the line (i = 0 .. 63, byte 0 at the lowest address of the little-endian
// SoC) is wdata[8*i +: 8] / rdata[8*i +: 8], which is how legend_cache numbers its line.  The
// bytes go on the HyperBus in that order, byte 0 first.  A HyperRAM word is 16 bits, high byte
// first on the bus, so the device's word at word address line * 32 + w holds
// {byte 2w, byte 2w + 1}: in the device's own (big-endian word) byte numbering byte i of line L is
// byte L * 64 + i, i.e. memory read as a byte stream from the HyperRAM is in SoC address order.
//
// After reset the controller resets the device and writes CR0; this module then reads ID0, ID1
// and CR0 back (id0, id1, cr0; `ready` when that is done).  Requests made before `ready` wait.
//
// stat_*: as legend_cache's own counters, but measured here: reads and writes answered, the clock
// cycles they took in all from the change of req to the change of ack (as seen by a register on
// this clock: a write into a free buffer or a read from the buffer counts 1), and the longest of
// each.  stat_buf_hits: reads answered from the buffer (they are in stat_rd_count too).
// stat_touts: reads the device did not answer (hr_ddr's time-out; rdata is then rubbish).
// stat_lat2x: writes for which the device asked for the additional latency.
// dev_rd_cyc / dev_wr_cyc: the controller's start to done of the last line read / written.
//
// Written in the style hr_ddr.v describes: every register of a reset block has a value under
// reset, the wide data registers are in blocks without one.
module hr_line_adapter #(
    parameter integer LINE_BITS = 17,         // 2^17 lines of 64 bytes = 8 MB (at most 24)
    parameter integer LATENCY = 4,
    parameter [15:0] CR0 = 16'h8FF7,
    parameter integer RST_CYCLES = 64,
    parameter integer POR_CYCLES = 32768
) (
    input wire clk,
    input wire clk270,                        // hr_ddr's clocks: see hr_ddr.v
    input wire clk_rd,
    input wire rst,

    // cache line port
    input wire req,
    input wire we,
    input wire [LINE_BITS-1:0] line,
    input wire [511:0] wdata,
    output reg ack,
    output reg [511:0] rdata,

    // status
    output reg ready,
    output reg [15:0] id0,
    output reg [15:0] id1,
    output reg [15:0] cr0,
    output reg [31:0] stat_rd_count,
    output reg [31:0] stat_rd_cycles,
    output reg [15:0] stat_rd_max,
    output reg [31:0] stat_wr_count,
    output reg [31:0] stat_wr_cycles,
    output reg [15:0] stat_wr_max,
    output reg [31:0] stat_buf_hits,
    output reg [15:0] stat_touts,
    output reg [15:0] stat_lat2x,
    output reg [7:0] dev_rd_cyc,
    output reg [7:0] dev_wr_cyc,

    // HyperRAM pads (buffers outside, as for hr_ddr)
    output wire hr_rst_n,
    output wire hr_cs_n,
    output wire hr_ck_p,
    output wire hr_ck_n,
    output wire [7:0] hr_dq_o,
    output wire hr_dq_t,
    input wire [7:0] hr_dq_i,
    output wire hr_rwds_o,
    output wire hr_rwds_t,
    input wire hr_rwds_i
);
    // ---- the controller
    reg c_start, c_we, c_regsp;
    reg [23:0] c_line;
    reg [511:0] wb_data;                      // the write buffer's line (no reset)
    wire c_ready, c_done, c_err, c_lat2x;
    wire [511:0] c_rdata;
    wire [15:0] c_rreg;

    hr_ddr #(.LATENCY(LATENCY), .CR0(CR0), .RST_CYCLES(RST_CYCLES), .POR_CYCLES(POR_CYCLES)) core (
        .clk(clk), .clk270(clk270), .clk_rd(clk_rd), .rst(rst),
        .ready(c_ready), .start(c_start), .we(c_we), .regsp(c_regsp), .line(c_line), .wdata(wb_data),
        .done(c_done), .err(c_err), .lat2x(c_lat2x), .rdata(c_rdata), .rreg(c_rreg),
        .hr_rst_n(hr_rst_n), .hr_cs_n(hr_cs_n), .hr_ck_p(hr_ck_p), .hr_ck_n(hr_ck_n),
        .hr_dq_o(hr_dq_o), .hr_dq_t(hr_dq_t), .hr_dq_i(hr_dq_i),
        .hr_rwds_o(hr_rwds_o), .hr_rwds_t(hr_rwds_t), .hr_rwds_i(hr_rwds_i)
    );

    // ---- requests
    reg req_seen;
    reg wb_pend;                              // the buffer's line has still to be given to the controller
    reg wb_have;                              // the buffer holds the line last written
    reg [LINE_BITS-1:0] wb_line;
    reg rd_pend;                              // a read is waiting for the device
    reg rd_issued;                            // ... and the controller has it
    reg [LINE_BITS-1:0] rd_line;
    reg [1:0] ini;                            // register being read back after reset
    reg ini_busy;
    reg op_we;                                // what the controller is doing is a line write
    reg [15:0] wait_t;                        // clock edges the present request has seen
    reg [7:0] oc;                             // cycles of the controller's present transaction

    wire new_req = req != req_seen;
    wire hit = wb_have && wb_line == line;
    wire acc_wr = new_req && we && !wb_pend;              // into the buffer, answered
    wire acc_rd = new_req && !we && !rd_pend;
    wire rd_hit = acc_rd && hit;                          // answered from the buffer
    wire rd_new = acc_rd && !hit;                         // to the device
    wire c_free = c_ready && !c_start && ready;           // the controller takes a start next cycle
    // what the controller is given next: the buffered write before anything later, a write that
    // arrives when nothing waits, or the read
    wire go_wb = c_free && wb_pend;
    wire go_wr = c_free && !wb_pend && acc_wr;
    wire go_rd = c_free && !wb_pend && (rd_new || (rd_pend && !rd_issued));
    wire rd_done = c_done && ready && !op_we;
    wire [15:0] cycles = wait_t + 16'd1;

    function [23:0] ext(input [LINE_BITS-1:0] l);
        ext = {{(24 - LINE_BITS){1'b0}}, l};
    endfunction

    always @(posedge clk) begin
        c_start <= 1'b0;
        if (rst) begin
            req_seen <= req;                  // whatever level the request line is at is not a request
            ack <= 1'b0;
            wb_pend <= 1'b0;
            wb_have <= 1'b0;
            wb_line <= {LINE_BITS{1'b0}};
            rd_pend <= 1'b0;
            rd_issued <= 1'b0;
            rd_line <= {LINE_BITS{1'b0}};
            ini <= 2'd0;
            ini_busy <= 1'b0;
            ready <= 1'b0;
            op_we <= 1'b0;
            wait_t <= 16'd0;
            oc <= 8'd0;
            c_we <= 1'b0;
            c_regsp <= 1'b1;
            c_line <= 24'h0;
            id0 <= 16'h0;
            id1 <= 16'h0;
            cr0 <= 16'h0;
            stat_rd_count <= 32'd0;
            stat_rd_cycles <= 32'd0;
            stat_rd_max <= 16'd0;
            stat_wr_count <= 32'd0;
            stat_wr_cycles <= 32'd0;
            stat_wr_max <= 16'd0;
            stat_buf_hits <= 32'd0;
            stat_touts <= 16'd0;
            stat_lat2x <= 16'd0;
            dev_rd_cyc <= 8'd0;
            dev_wr_cyc <= 8'd0;
        end else begin
            oc <= oc + 8'd1;
            wait_t <= (acc_wr || rd_hit || rd_done) ? 16'd0 : (new_req || rd_pend) ? wait_t + 16'd1 : 16'd0;

            // ---- after reset: ID0, ID1, CR0
            if (!ready) begin
                if (c_ready && !c_start && !ini_busy) begin
                    c_start <= 1'b1;
                    c_we <= 1'b0;
                    c_regsp <= 1'b1;
                    c_line <= {22'h0, ini};
                    ini_busy <= 1'b1;
                end
                if (c_done) begin
                    ini_busy <= 1'b0;
                    if (c_err) stat_touts <= stat_touts + 16'd1;
                    case (ini)
                        2'd0: id0 <= c_rreg;
                        2'd1: id1 <= c_rreg;
                        default: cr0 <= c_rreg;
                    endcase
                    ini <= ini + 2'd1;
                    if (ini == 2'd2) begin
                        ready <= 1'b1;
                        c_regsp <= 1'b0;
                    end
                end
            end

            // ---- the cache's request
            if (acc_wr) begin
                req_seen <= req;
                wb_line <= line;
                wb_have <= 1'b1;
                wb_pend <= !go_wr;
                ack <= !ack;
                stat_wr_count <= stat_wr_count + 32'd1;
                stat_wr_cycles <= stat_wr_cycles + {16'd0, cycles};
                if (cycles > stat_wr_max) stat_wr_max <= cycles;
            end
            if (acc_rd) begin
                req_seen <= req;
                if (hit) begin
                    ack <= !ack;
                    stat_buf_hits <= stat_buf_hits + 32'd1;
                    stat_rd_count <= stat_rd_count + 32'd1;
                    stat_rd_cycles <= stat_rd_cycles + 32'd1;
                    if (stat_rd_max == 16'd0) stat_rd_max <= 16'd1;
                end else begin
                    rd_pend <= 1'b1;
                    rd_line <= line;
                end
            end

            // ---- to the controller
            if (go_wb || go_wr) begin
                c_start <= 1'b1;
                c_we <= 1'b1;
                c_line <= go_wb ? ext(wb_line) : ext(line);
                op_we <= 1'b1;
                oc <= 8'd1;
                if (go_wb) wb_pend <= acc_wr;     // (never both: acc_wr needs the buffer free)
            end else if (go_rd) begin
                c_start <= 1'b1;
                c_we <= 1'b0;
                c_line <= rd_pend ? ext(rd_line) : ext(line);
                op_we <= 1'b0;
                oc <= 8'd1;
                rd_issued <= 1'b1;
            end

            // ---- from the controller
            if (c_done && ready) begin
                if (op_we) begin
                    dev_wr_cyc <= oc;
                    if (c_lat2x) stat_lat2x <= stat_lat2x + 16'd1;
                end else begin
                    dev_rd_cyc <= oc;
                    if (c_err) stat_touts <= stat_touts + 16'd1;
                    rd_pend <= 1'b0;
                    rd_issued <= 1'b0;
                    ack <= !ack;
                    stat_rd_count <= stat_rd_count + 32'd1;
                    stat_rd_cycles <= stat_rd_cycles + {16'd0, cycles};
                    if (cycles > stat_rd_max) stat_rd_max <= cycles;
                end
            end
        end
    end

    // ---- the lines: no reset
    always @(posedge clk) begin
        if (acc_wr) wb_data <= wdata;
        if (rd_hit) rdata <= wb_data;
        else if (rd_done) rdata <= c_rdata;
    end
endmodule
