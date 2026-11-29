`timescale 1ns / 1ps
// Light list: triangle indices of the emissive triangles (FakePGA.light_triangles),
// loaded as the last section of the load command. Same 1-clock registered read
// as the other scene memories; no read in a clock that writes.
module light_mem #(
    parameter integer light_bytes     = 2,    // u16 triangle index of an emissive triangle
    parameter integer max_light_count = 64
)(
    input  wire                               clk,
    input  wire [light_bytes*8-1:0]           light_in,
    input  wire                               writing,
    input  wire [$clog2(max_light_count)-1:0] address,
    output reg  [light_bytes*8-1:0]           light_out
);

    reg [light_bytes*8-1:0] memory [0:max_light_count-1];

    always @(posedge clk) begin
        if (writing)
            memory[address] <= light_in;
        else
            light_out <= memory[address];
    end

endmodule
