`timescale 1ns / 1ps
// Triangle memory. Port A: UART loader write / readback, and the traversal engine's
// intersection fetch. Port B: read-only, for the light-list builder and the shading pipeline.
// Reads have two cycles of latency (address -> RAM register -> output register).
//
// Record (76 bytes, little-endian): int material_id; Q16.16 V0, E1, E2, N0, N1, N2.
module tri_mem #(
    parameter integer tri_bytes     = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4),
    parameter integer max_tri_count = 2048
)(
    input  wire                             clk,
    input  wire [tri_bytes*8-1:0]           tri_in,
    input  wire                             writing,
    input  wire [$clog2(max_tri_count)-1:0] address,
    output reg  [tri_bytes*8-1:0]           tri_out,
    input  wire [$clog2(max_tri_count)-1:0] address_b,
    output reg  [tri_bytes*8-1:0]           tri_out_b
);
    (* ram_style = "block" *) reg [tri_bytes*8-1:0] memory [0:max_tri_count-1];
    reg [tri_bytes*8-1:0] read_a, read_b;

    always @(posedge clk) begin
        if (writing)
            memory[address] <= tri_in;
        read_a  <= memory[address];
        tri_out <= read_a;
    end

    always @(posedge clk) begin
        read_b    <= memory[address_b];
        tri_out_b <= read_b;
    end
endmodule
