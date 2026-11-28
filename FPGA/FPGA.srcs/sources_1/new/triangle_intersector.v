`timescale 1ns / 1ps
// Möller–Trumbore ray/triangle test (STUB). Intended behaviour mirrors
// FakePGA.IntersectTriangle: hit with distance t and barycentrics u, v.
// The stub always reports a miss, one clock after start.
module triangle_intersector #(
    parameter integer tri_bytes    = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer float_bytes  = 4,                                      // IEEE-754 single
    parameter integer vector_bytes = 3*4                                     // float3 x, y, z (x in the low bytes)
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [vector_bytes*8-1:0] ray_origin,
    input  wire [vector_bytes*8-1:0] ray_direction,
    input  wire [tri_bytes*8-1:0]    triangle,
    output reg                       done,
    output reg                       hit,
    output reg  [float_bytes*8-1:0]  distance,
    output reg  [float_bytes*8-1:0]  barycentric_u,
    output reg  [float_bytes*8-1:0]  barycentric_v
);

    always @(posedge clk) begin
        if (rst) begin
            done          <= 1'b0;
            hit           <= 1'b0;
            distance      <= 0;
            barycentric_u <= 0;
            barycentric_v <= 0;
        end else begin
            done <= start;
            hit  <= 1'b0;
        end
    end

endmodule
