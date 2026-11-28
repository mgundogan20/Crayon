`timescale 1ns / 1ps
// BVH traversal (STUB). Intended behaviour mirrors BVH.ClosestHit (any_hit = 0:
// 64-entry stack, nearer child first, cull boxes beyond the closest hit) and
// BVH.Occluded (any_hit = 1: return on the first hit closer than max_distance).
// Reads nodes and triangles from scene_memory (1-cycle latency) and tests leaf
// triangles with triangle_intersector. The root is the last node.
// The stub always reports a miss, one clock after start.
module bvh_traversal #(
    parameter integer tri_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count  = (2**11)-1,
    parameter integer node_bytes     = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth = 12,
    parameter integer float_bytes    = 4,                                    // IEEE-754 single
    parameter integer vector_bytes   = 3*4                                   // float3 x, y, z (x in the low bytes)
)(
    input  wire                             clk,
    input  wire                             rst,
    input  wire                             start,
    input  wire                             any_hit,
    input  wire [vector_bytes*8-1:0]        ray_origin,
    input  wire [vector_bytes*8-1:0]        ray_direction,
    input  wire [float_bytes*8-1:0]         max_distance,
    output wire [max_tree_depth-1:0]        node_address,
    input  wire [node_bytes*8-1:0]          node_data,
    output wire [$clog2(max_tri_count)-1:0] triangle_address,
    input  wire [tri_bytes*8-1:0]           triangle_data,
    output reg                              done,
    output reg                              hit,
    output reg  [$clog2(max_tri_count)-1:0] triangle_index,
    output reg  [float_bytes*8-1:0]         distance,
    output reg  [float_bytes*8-1:0]         barycentric_u,
    output reg  [float_bytes*8-1:0]         barycentric_v
);

    assign node_address     = 0;
    assign triangle_address = 0;

    wire                     intersector_done;
    wire                     intersector_hit;
    wire [float_bytes*8-1:0] intersector_distance;
    wire [float_bytes*8-1:0] intersector_u;
    wire [float_bytes*8-1:0] intersector_v;

    triangle_intersector #(
        .tri_bytes(tri_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes)
    ) triangle_intersector (
        .clk(clk),
        .rst(rst),
        .start(1'b0),
        .ray_origin(ray_origin),
        .ray_direction(ray_direction),
        .triangle(triangle_data),
        .done(intersector_done),
        .hit(intersector_hit),
        .distance(intersector_distance),
        .barycentric_u(intersector_u),
        .barycentric_v(intersector_v)
    );

    always @(posedge clk) begin
        if (rst) begin
            done           <= 1'b0;
            hit            <= 1'b0;
            triangle_index <= 0;
            distance       <= 0;
            barycentric_u  <= 0;
            barycentric_v  <= 0;
        end else begin
            done <= start;
            hit  <= 1'b0;
        end
    end

endmodule
