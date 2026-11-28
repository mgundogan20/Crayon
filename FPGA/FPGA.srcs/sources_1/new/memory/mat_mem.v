`timescale 1ns / 1ps
// Material memory for UART readback (the accelerator reads the decoded copy in rt_mat_cache).
// Two-cycle read latency, like the other scene memories.
//
// Record (25 bytes, little-endian): uint8 smoothness; Q16.16 emission[3], diffuse[3].
module mat_mem #(
    parameter integer mat_bytes     = 1+(3*4)+(3*4),
    parameter integer max_mat_count = 16
)(
    input  wire                             clk,
    input  wire [mat_bytes*8-1:0]           mat_in,
    input  wire                             writing,
    input  wire [$clog2(max_mat_count)-1:0] address,
    output reg  [mat_bytes*8-1:0]           mat_out
);
    reg [mat_bytes*8-1:0] memory [0:max_mat_count-1];
    reg [mat_bytes*8-1:0] read_a;

    always @(posedge clk) begin
        if (writing)
            memory[address] <= mat_in;
        read_a  <= memory[address];
        mat_out <= read_a;
    end
endmodule
