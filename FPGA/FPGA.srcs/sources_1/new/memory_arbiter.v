`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 11/28/2026 05:47:53 PM
// Design Name: 
// Module Name: memory_arbiter
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////


module memory_arbiter #(
    parameter integer mat_bytes            = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count        = 16,
    parameter integer tri_bytes            = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count        = (2**11)-1,
    parameter integer node_bytes           = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth       = 12,
    parameter integer light_bytes          = 4+(3*4),                                    // int material_id, float3 V0 of an emissive triangle
    parameter integer max_light_count      = 64,
    parameter integer loader_data_bytes    = (tri_bytes > node_bytes) ? ((tri_bytes > mat_bytes) ? tri_bytes : mat_bytes) : ((node_bytes > mat_bytes) ? node_bytes : mat_bytes),    // widest scene record
    parameter integer loader_address_bytes = 2                                     // widest record address
)(
    // Loader (uart_parser)
    input  wire                              loader_write,
    input  wire [1:0]                        loader_select,     // 0 = node, 1 = triangle, 2 = material, 3 = light
    input  wire [loader_address_bytes*8-1:0] loader_address,
    input  wire [loader_data_bytes*8-1:0]    loader_data,       // record in the low bytes

    // Tracer (render_controller), read only
    input  wire [max_tree_depth-1:0]         tracer_node_address,
    input  wire [$clog2(max_tri_count)-1:0]  tracer_triangle_address,
    input  wire [$clog2(max_mat_count)-1:0]  tracer_material_address,
    input  wire [$clog2(max_light_count)-1:0] tracer_light_address,

    // Memory ports (scene_memory)
    output wire                              node_write,
    output wire [max_tree_depth-1:0]         node_address,
    output wire [node_bytes*8-1:0]           node_write_data,
    output wire                              triangle_write,
    output wire [$clog2(max_tri_count)-1:0]  triangle_address,
    output wire [tri_bytes*8-1:0]            triangle_write_data,
    output wire                              material_write,
    output wire [$clog2(max_mat_count)-1:0]  material_address,
    output wire [mat_bytes*8-1:0]            material_write_data,
    output wire                              light_write,
    output wire [$clog2(max_light_count)-1:0] light_address,
    output wire [light_bytes*8-1:0]          light_write_data
);

    localparam [1:0] SELECT_NODE     = 2'd0;   // same encoding in uart_parser
    localparam [1:0] SELECT_TRIANGLE = 2'd1;
    localparam [1:0] SELECT_MATERIAL = 2'd2;
    localparam [1:0] SELECT_LIGHT    = 2'd3;

    // A loader write wins; otherwise the tracer reads
    assign node_write          = loader_write && loader_select == SELECT_NODE;
    assign node_address        = node_write ? loader_address[max_tree_depth-1:0] : tracer_node_address;
    assign node_write_data     = loader_data[node_bytes*8-1:0];

    assign triangle_write      = loader_write && loader_select == SELECT_TRIANGLE;
    assign triangle_address    = triangle_write ? loader_address[$clog2(max_tri_count)-1:0] : tracer_triangle_address;
    assign triangle_write_data = loader_data[tri_bytes*8-1:0];

    assign material_write      = loader_write && loader_select == SELECT_MATERIAL;
    assign material_address    = material_write ? loader_address[$clog2(max_mat_count)-1:0] : tracer_material_address;
    assign material_write_data = loader_data[mat_bytes*8-1:0];

    assign light_write         = loader_write && loader_select == SELECT_LIGHT;
    assign light_address       = light_write ? loader_address[$clog2(max_light_count)-1:0] : tracer_light_address;
    assign light_write_data    = loader_data[light_bytes*8-1:0];

endmodule
