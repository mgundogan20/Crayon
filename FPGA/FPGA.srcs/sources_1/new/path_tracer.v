`timescale 1ns / 1ps
// Traces one primary ray through num_bounces bounces and returns its
// accumulated color (STUB). Intended behaviour mirrors FakePGA.BounceBVH:
// per bounce, bvh_traversal finds the closest hit, surface_shader updates the
// ray and colors, and a shadow ray (bvh_traversal with any_hit = 1) is sent
// to a random light triangle. Triangles and materials come from scene_memory.
//
// The stub instantiates those blocks with their start inputs tied low and
// returns a test pattern one clock after start: white (1,1,1) on 8x8 squares
// where ((pixel_x >> 3) ^ (pixel_y >> 3)) is odd, otherwise ray_direction.
module path_tracer #(
    parameter integer mat_bytes        = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count    = 4,
    parameter integer tri_bytes        = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count    = (2**11)-1,
    parameter integer node_bytes       = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth   = 12,
    parameter integer float_bytes      = 4,                                    // IEEE-754 single
    parameter integer vector_bytes     = 3*4,                                  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,                                    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4,                                    // u32 random seed / random value
    parameter integer pixel_bytes      = 3*4,                                  // float3 accumulated color
    parameter integer num_bounces      = 3
)(
    input  wire                             clk,
    input  wire                             rst,
    input  wire                             start,
    input  wire [resolution_bytes*8-1:0]    pixel_x,
    input  wire [resolution_bytes*8-1:0]    pixel_y,
    input  wire [vector_bytes*8-1:0]        ray_origin,
    input  wire [vector_bytes*8-1:0]        ray_direction,
    input  wire [seed_bytes*8-1:0]          random_value,
    output wire [max_tree_depth-1:0]        node_address,
    input  wire [node_bytes*8-1:0]          node_data,
    output wire [$clog2(max_tri_count)-1:0] triangle_address,
    input  wire [tri_bytes*8-1:0]           triangle_data,
    output wire [$clog2(max_mat_count)-1:0] material_address,
    input  wire [mat_bytes*8-1:0]           material_data,
    output reg                              done,
    output reg  [pixel_bytes*8-1:0]         color
);

    localparam [float_bytes*8-1:0] FLOAT_ONE         = 32'h3F800000;
    localparam [float_bytes*8-1:0] FLOAT_LARGEST     = 32'h7F7FFFFF;   // largest finite float
    localparam [pixel_bytes*8-1:0] WHITE             = {3{FLOAT_ONE}};
    localparam [pixel_bytes*8-1:0] BLACK             = 0;

    assign material_address = 0;

    // ---- closest-hit / shadow traversal -------------------------------
    wire                             traversal_done;
    wire                             traversal_hit;
    wire [$clog2(max_tri_count)-1:0] traversal_triangle_index;
    wire [float_bytes*8-1:0]         traversal_distance;
    wire [float_bytes*8-1:0]         traversal_u;
    wire [float_bytes*8-1:0]         traversal_v;

    bvh_traversal #(
        .tri_bytes(tri_bytes),
        .max_tri_count(max_tri_count),
        .node_bytes(node_bytes),
        .max_tree_depth(max_tree_depth),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes)
    ) bvh_traversal (
        .clk(clk),
        .rst(rst),
        .start(1'b0),
        .any_hit(1'b0),
        .ray_origin(ray_origin),
        .ray_direction(ray_direction),
        .max_distance(FLOAT_LARGEST),
        .node_address(node_address),
        .node_data(node_data),
        .triangle_address(triangle_address),
        .triangle_data(triangle_data),
        .done(traversal_done),
        .hit(traversal_hit),
        .triangle_index(traversal_triangle_index),
        .distance(traversal_distance),
        .barycentric_u(traversal_u),
        .barycentric_v(traversal_v)
    );

    // ---- shading ------------------------------------------------------
    wire                      shader_done;
    wire [vector_bytes*8-1:0] shader_origin;
    wire [vector_bytes*8-1:0] shader_direction;
    wire [pixel_bytes*8-1:0]  shader_ray_color;
    wire [pixel_bytes*8-1:0]  shader_accumulated_color;

    surface_shader #(
        .mat_bytes(mat_bytes),
        .tri_bytes(tri_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .pixel_bytes(pixel_bytes),
        .seed_bytes(seed_bytes)
    ) surface_shader (
        .clk(clk),
        .rst(rst),
        .start(1'b0),
        .ray_origin(ray_origin),
        .ray_direction(ray_direction),
        .ray_color(WHITE),
        .accumulated_color(BLACK),
        .hit(traversal_hit),
        .distance(traversal_distance),
        .barycentric_u(traversal_u),
        .barycentric_v(traversal_v),
        .triangle(triangle_data),
        .material(material_data),
        .random_value(random_value),
        .done(shader_done),
        .next_origin(shader_origin),
        .next_direction(shader_direction),
        .next_ray_color(shader_ray_color),
        .next_accumulated_color(shader_accumulated_color)
    );

    // ---- stub result --------------------------------------------------
    wire white_square = pixel_x[3] ^ pixel_y[3];

    always @(posedge clk) begin
        if (rst) begin
            done  <= 1'b0;
            color <= 0;
        end else begin
            done <= start;
            if (start)
                color <= white_square ? WHITE : ray_direction;
        end
    end

endmodule
