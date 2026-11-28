`timescale 1ns / 1ps
module scene_memory #(
    parameter integer mat_bytes      = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count  = 4,
    parameter integer tri_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count  = (2**11)-1,
    parameter integer node_bytes     = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth = 12
)(
    input  wire                             clk,

    input  wire                             node_write,
    input  wire [max_tree_depth-1:0]        node_address,
    input  wire [node_bytes*8-1:0]          node_write_data,
    output wire [node_bytes*8-1:0]          node_data,

    input  wire                             triangle_write,
    input  wire [$clog2(max_tri_count)-1:0] triangle_address,
    input  wire [tri_bytes*8-1:0]           triangle_write_data,
    output wire [tri_bytes*8-1:0]           triangle_data,

    input  wire                             material_write,
    input  wire [$clog2(max_mat_count)-1:0] material_address,
    input  wire [mat_bytes*8-1:0]           material_write_data,
    output wire [mat_bytes*8-1:0]           material_data
);

    bvh_mem #(.node_bytes(node_bytes), .max_tree_depth(max_tree_depth)) bvh_mem(
        .clk(clk),
        .node_in(node_write_data),
        .writing(node_write),
        .address(node_address),
        .node_out(node_data)
    );

    tri_mem #(.tri_bytes(tri_bytes), .max_tri_count(max_tri_count)) tri_mem(
        .clk(clk),
        .tri_in(triangle_write_data),
        .writing(triangle_write),
        .address(triangle_address),
        .tri_out(triangle_data)
    );

    mat_mem #(.mat_bytes(mat_bytes), .max_mat_count(max_mat_count)) mat_mem(
        .clk(clk),
        .mat_in(material_write_data),
        .writing(material_write),
        .address(material_address),
        .mat_out(material_data)
    );

endmodule
