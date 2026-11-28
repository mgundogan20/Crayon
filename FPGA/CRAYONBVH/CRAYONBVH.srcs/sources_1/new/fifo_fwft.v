`timescale 1ns / 1ps
// [BVH] Small first-word-fall-through FIFO in distributed RAM (dout is valid
// whenever !empty; pop consumes it). The users guarantee no overflow by
// counting what they let in (see bvh_trav / rt_core), so there is no 'full'.
module fifo_fwft #(
    parameter integer W     = 32,
    parameter integer DEPTH = 16,
    parameter integer AW    = 4        // clog2(DEPTH)
)(
    input  wire         clk,
    input  wire         rst,
    input  wire         push,
    input  wire [W-1:0] din,
    input  wire         pop,
    output wire [W-1:0] dout,
    output wire         empty
);
    (* ram_style = "distributed" *) reg [W-1:0] mem [0:DEPTH-1];
    reg [AW:0] wp, rp;
    assign empty = (wp == rp);
    assign dout  = mem[rp[AW-1:0]];
    always @(posedge clk) begin
        if (push) mem[wp[AW-1:0]] <= din;
        if (rst) begin wp <= 0; rp <= 0; end
        else begin
            if (push) wp <= wp + 1'b1;
            if (pop)  rp <= rp + 1'b1;
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst) begin
        if (push && !pop && (wp - rp) == DEPTH) $display("ERROR fifo_fwft: overflow @%0t", $time);
        if (pop && empty) $display("ERROR fifo_fwft: underflow @%0t", $time);
    end
`endif
endmodule
