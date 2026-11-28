`timescale 1ns / 1ps
// Per-bounce shading (STUB). Intended behaviour mirrors the body of
// FakePGA.BounceBVH: accumulated_color += ray_color * emission,
// ray_color *= diffuse, origin moves to the hit point (offset along the face
// normal), direction reflects about the interpolated normal and is perturbed by
// up to (pi/256)*(255 - smoothness) using random_value.
// The stub passes the ray through unchanged, one clock after start.
module surface_shader #(
    parameter integer mat_bytes    = (3*4)+(3*4)+1,                          // float3 diffuse, float3 emission, byte smoothness
    parameter integer tri_bytes    = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4),  // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer float_bytes  = 4,                                      // IEEE-754 single
    parameter integer vector_bytes = 3*4,                                    // float3 x, y, z (x in the low bytes)
    parameter integer pixel_bytes  = 3*4,                                    // float3 accumulated color
    parameter integer seed_bytes   = 4                                       // u32 random seed / random value
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [vector_bytes*8-1:0] ray_origin,
    input  wire [vector_bytes*8-1:0] ray_direction,
    input  wire [pixel_bytes*8-1:0]  ray_color,
    input  wire [pixel_bytes*8-1:0]  accumulated_color,
    input  wire                      hit,
    input  wire [float_bytes*8-1:0]  distance,
    input  wire [float_bytes*8-1:0]  barycentric_u,
    input  wire [float_bytes*8-1:0]  barycentric_v,
    input  wire [tri_bytes*8-1:0]    triangle,
    input  wire [mat_bytes*8-1:0]    material,
    input  wire [seed_bytes*8-1:0]   random_value,
    output reg                       done,
    output reg  [vector_bytes*8-1:0] next_origin,
    output reg  [vector_bytes*8-1:0] next_direction,
    output reg  [pixel_bytes*8-1:0]  next_ray_color,
    output reg  [pixel_bytes*8-1:0]  next_accumulated_color
);

    always @(posedge clk) begin
        if (rst) begin
            done                   <= 1'b0;
            next_origin            <= 0;
            next_direction         <= 0;
            next_ray_color         <= 0;
            next_accumulated_color <= 0;
        end else begin
            done <= start;
            if (start) begin
                next_origin            <= ray_origin;
                next_direction         <= ray_direction;
                next_ray_color         <= ray_color;
                next_accumulated_color <= accumulated_color;
            end
        end
    end

endmodule
