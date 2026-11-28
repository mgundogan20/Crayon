`timescale 1ns / 1ps
// BVH node memory. Port A: UART loader write / readback, and the traversal engine's first child.
// Port B: read-only, the second child, so both children of a node are fetched in one cycle.
// Reads have two cycles of latency (address -> RAM register -> output register).
//
// Record (40 bytes, little-endian): int left, right, id; uint morton; Q16.16 min[3], max[3].
module bvh_mem #(
    parameter integer node_bytes     = 4+4+4+4+(3*4)+(3*4),
    parameter integer max_tree_depth = 16    // capacity is 2^max_tree_depth - 1 nodes
)(
    input  wire                      clk,
    input  wire [node_bytes*8-1:0]   node_in,
    input  wire                      writing,
    input  wire [max_tree_depth-1:0] address,
    output reg  [node_bytes*8-1:0]   node_out,
    input  wire [max_tree_depth-1:0] address_b,
    output reg  [node_bytes*8-1:0]   node_out_b
);
    localparam integer max_nodes = (2**max_tree_depth)-1;

    (* ram_style = "block" *) reg [node_bytes*8-1:0] memory [0:max_nodes-1];
    reg [node_bytes*8-1:0] read_a, read_b;

    always @(posedge clk) begin
        if (writing)
            memory[address] <= node_in;
        read_a   <= memory[address];
        node_out <= read_a;
    end

    always @(posedge clk) begin
        read_b     <= memory[address_b];
        node_out_b <= read_b;
    end
endmodule
