`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 11/24/2026 12:54:20 PM
// Design Name: 
// Module Name: top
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
module top #(
    parameter integer mat_bytes      = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count  = 4,
    parameter integer tri_bytes      = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count  = (2**11)-1,
    parameter integer node_bytes     = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth = 12,
    parameter integer light_bytes     = 4+(3*4),                             // int material_id, float3 V0 of an emissive triangle (FakePGA.light_triangles)
    parameter integer max_light_count = 64,                                  // light list capacity
    parameter integer float_bytes      = 4,                                  // IEEE-754 single
    parameter integer vector_bytes     = 3*4,                                // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,                                  // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4,                                  // u32 random seed / random value
    parameter integer camera_bytes     = 2+2+4+(4*3*4)+4,                    // u16 x_resolution, y_resolution, u32 seed, float3 origin, forward, right, up, float angle_step
    parameter integer color_bytes      = 3*4,                                // float3 accumulated color
    parameter integer pixel_index_bytes = 4,                                 // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes      = 4+(3*4),                            // u32 pixel index, float3 accumulated color (one record sent to the PC)
    parameter integer ray_slot_count   = 64,                                 // ray pipeline: rays in flight (power of two; tuned after synthesis)
    parameter integer slot_field_count = 16,                                 // ray pipeline: float3 fields per ray slot (power of two)
    parameter integer stack_depth      = 64,                                 // ray pipeline: traversal stack entries per slot (as BVH.cs)
    parameter integer tag_bytes        = 2,                                  // tag on the *_tagged Floating-Point IPs (context, register); must match A_TUSER_Width in create_ip.tcl
    parameter integer CLK_HZ             = 100_000_000, // shared by uart_rx/uart_tx
    parameter integer BAUD               = 3_000_000,
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_address_bytes  = 2,
    parameter integer node_address_bytes = 2,
    parameter integer light_address_bytes = 2,          // u16 light count / light address (not above the widest address below)
    parameter integer loader_data_bytes    = (tri_bytes > node_bytes) ? ((tri_bytes > mat_bytes) ? tri_bytes : mat_bytes) : ((node_bytes > mat_bytes) ? node_bytes : mat_bytes),    // widest scene record
    parameter integer loader_address_bytes = (tri_address_bytes > node_address_bytes) ? ((tri_address_bytes > mat_address_bytes) ? tri_address_bytes : mat_address_bytes) : ((node_address_bytes > mat_address_bytes) ? node_address_bytes : mat_address_bytes) // widest record address
)(
    input  wire clk,
    input  wire rst,
    input  wire uart_rx,
    output wire uart_tx,
    output wire load_done,
    output wire frame_busy
);

    // ------------------------------------------------------------------
    // UART
    // ------------------------------------------------------------------
    wire       rx_valid;
    wire [7:0] rx_data;

    uart_rx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_rx_inst(
        .clk(clk),
        .rst(rst),
        .uart_rx(uart_rx),
        .rx_valid(rx_valid),
        .rx_data(rx_data)
    );

    wire       tx_start;
    wire [7:0] tx_data;
    wire       tx_ready;

    uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) uart_tx_inst(
        .clk(clk),
        .rst(rst),
        .start(tx_start),
        .data(tx_data),
        .ready(tx_ready),
        .tx(uart_tx)
    );

    // ------------------------------------------------------------------
    // Protocol parser
    // ------------------------------------------------------------------
    wire                              memory_write;
    wire [1:0]                        memory_select;
    wire [loader_address_bytes*8-1:0] memory_address;
    wire [loader_data_bytes*8-1:0]    memory_data;
    wire [camera_bytes*8-1:0]       camera_record;
    wire [node_address_bytes*8-1:0]  scene_node_count;
    wire [light_address_bytes*8-1:0] scene_light_count;
    wire                            camera_write;

    uart_parser #(
        .mat_bytes(mat_bytes),
        .tri_bytes(tri_bytes),
        .node_bytes(node_bytes),
        .camera_bytes(camera_bytes),
        .mat_address_bytes(mat_address_bytes),
        .tri_address_bytes(tri_address_bytes),
        .node_address_bytes(node_address_bytes),
        .light_bytes(light_bytes),
        .light_address_bytes(light_address_bytes),
        .loader_data_bytes(loader_data_bytes),
        .loader_address_bytes(loader_address_bytes)
    ) uart_parser (
        .clk(clk),
        .rst(rst),
        .rx_valid(rx_valid),
        .rx_data(rx_data),
        .memory_write(memory_write),
        .memory_select(memory_select),
        .memory_address(memory_address),
        .memory_data(memory_data),
        .load_done(load_done),
        .scene_node_count(scene_node_count),
        .scene_light_count(scene_light_count),
        .camera_record(camera_record),
        .camera_write(camera_write)
    );

    // ------------------------------------------------------------------
    // Scene memory
    // ------------------------------------------------------------------
    wire [max_tree_depth-1:0]        tracer_node_address;
    wire [$clog2(max_tri_count)-1:0] tracer_triangle_address;
    wire [$clog2(max_mat_count)-1:0] tracer_material_address;
    wire [$clog2(max_light_count)-1:0] tracer_light_address;

    wire                             node_write;
    wire [max_tree_depth-1:0]        node_address;
    wire [node_bytes*8-1:0]          node_write_data;
    wire [node_bytes*8-1:0]          node_data;
    wire                             triangle_write;
    wire [$clog2(max_tri_count)-1:0] triangle_address;
    wire [tri_bytes*8-1:0]           triangle_write_data;
    wire [tri_bytes*8-1:0]           triangle_data;
    wire                             material_write;
    wire [$clog2(max_mat_count)-1:0] material_address;
    wire [mat_bytes*8-1:0]           material_write_data;
    wire [mat_bytes*8-1:0]           material_data;
    wire                               light_write;
    wire [$clog2(max_light_count)-1:0] light_address;
    wire [light_bytes*8-1:0]           light_write_data;
    wire [light_bytes*8-1:0]           light_data;

    memory_arbiter #(
        .mat_bytes(mat_bytes),
        .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes),
        .max_tri_count(max_tri_count),
        .node_bytes(node_bytes),
        .max_tree_depth(max_tree_depth),
        .light_bytes(light_bytes),
        .max_light_count(max_light_count),
        .loader_data_bytes(loader_data_bytes),
        .loader_address_bytes(loader_address_bytes)
    ) memory_arbiter (
        .loader_write(memory_write),
        .loader_select(memory_select),
        .loader_address(memory_address),
        .loader_data(memory_data),
        .tracer_node_address(tracer_node_address),
        .tracer_triangle_address(tracer_triangle_address),
        .tracer_material_address(tracer_material_address),
        .tracer_light_address(tracer_light_address),
        .node_write(node_write),
        .node_address(node_address),
        .node_write_data(node_write_data),
        .triangle_write(triangle_write),
        .triangle_address(triangle_address),
        .triangle_write_data(triangle_write_data),
        .material_write(material_write),
        .material_address(material_address),
        .material_write_data(material_write_data),
        .light_write(light_write),
        .light_address(light_address),
        .light_write_data(light_write_data)
    );

    scene_memory #(
        .mat_bytes(mat_bytes),
        .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes),
        .max_tri_count(max_tri_count),
        .node_bytes(node_bytes),
        .max_tree_depth(max_tree_depth),
        .light_bytes(light_bytes),
        .max_light_count(max_light_count)
    ) scene_memory (
        .clk(clk),
        .node_write(node_write),
        .node_address(node_address),
        .node_write_data(node_write_data),
        .node_data(node_data),
        .triangle_write(triangle_write),
        .triangle_address(triangle_address),
        .triangle_write_data(triangle_write_data),
        .triangle_data(triangle_data),
        .triangle_address_b({$clog2(max_tri_count){1'b0}}),   // port B: ray pipeline (roadmap step 7)
        .triangle_data_b(),
        .material_write(material_write),
        .material_address(material_address),
        .material_write_data(material_write_data),
        .material_data(material_data),
        .material_address_b({$clog2(max_mat_count){1'b0}}),   // port B: ray pipeline (roadmap step 7)
        .material_data_b(),
        .light_write(light_write),
        .light_address(light_address),
        .light_write_data(light_write_data),
        .light_data(light_data)
    );

    // ------------------------------------------------------------------
    // Camera
    // ------------------------------------------------------------------
    wire                          camera_valid;
    wire [resolution_bytes*8-1:0] x_resolution;
    wire [resolution_bytes*8-1:0] y_resolution;
    wire [seed_bytes*8-1:0]       seed;
    wire [vector_bytes*8-1:0]     camera_origin;
    wire [vector_bytes*8-1:0]     camera_forward;
    wire [vector_bytes*8-1:0]     camera_right;
    wire [vector_bytes*8-1:0]     camera_up;
    wire [float_bytes*8-1:0]      angle_step;

    camera_register #(
        .camera_bytes(camera_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .resolution_bytes(resolution_bytes),
        .seed_bytes(seed_bytes)
    ) camera_register (
        .clk(clk),
        .rst(rst),
        .camera_record(camera_record),
        .camera_write(camera_write),
        .frame_busy(frame_busy),
        .camera_valid(camera_valid),
        .x_resolution(x_resolution),
        .y_resolution(y_resolution),
        .seed(seed),
        .camera_origin(camera_origin),
        .camera_forward(camera_forward),
        .camera_right(camera_right),
        .camera_up(camera_up),
        .angle_step(angle_step)
    );

    // ------------------------------------------------------------------
    // Rendering
    // ------------------------------------------------------------------
    // The root is the last node (BVH.cs adds it last)
    wire [node_address_bytes*8-1:0] last_node = scene_node_count - 1'b1;
    wire [max_tree_depth-1:0]       root_node = last_node[max_tree_depth-1:0];

    wire [pixel_bytes*8-1:0] pixel_data;
    wire                     pixel_valid;
    wire                     pixel_ready;

    render_controller #(
        .mat_bytes(mat_bytes),
        .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes),
        .max_tri_count(max_tri_count),
        .node_bytes(node_bytes),
        .max_tree_depth(max_tree_depth),
        .light_bytes(light_bytes),
        .max_light_count(max_light_count),
        .light_address_bytes(light_address_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .resolution_bytes(resolution_bytes),
        .seed_bytes(seed_bytes),
        .color_bytes(color_bytes),
        .pixel_index_bytes(pixel_index_bytes),
        .pixel_bytes(pixel_bytes)
    ) render_controller (
        .clk(clk),
        .rst(rst),
        .camera_valid(camera_valid),
        .x_resolution(x_resolution),
        .y_resolution(y_resolution),
        .seed(seed),
        .camera_origin(camera_origin),
        .camera_forward(camera_forward),
        .camera_right(camera_right),
        .camera_up(camera_up),
        .angle_step(angle_step),
        .root_node(root_node),
        .light_count(scene_light_count),
        .node_address(tracer_node_address),
        .node_data(node_data),
        .triangle_address(tracer_triangle_address),
        .triangle_data(triangle_data),
        .material_address(tracer_material_address),
        .material_data(material_data),
        .light_address(tracer_light_address),
        .light_data(light_data),
        .pixel_data(pixel_data),
        .pixel_valid(pixel_valid),
        .pixel_ready(pixel_ready),
        .frame_busy(frame_busy)
    );

    frame_sender #(.pixel_bytes(pixel_bytes)) frame_sender(
        .clk(clk),
        .rst(rst),
        .pixel_data(pixel_data),
        .pixel_valid(pixel_valid),
        .pixel_ready(pixel_ready),
        .tx_start(tx_start),
        .tx_data(tx_data),
        .tx_ready(tx_ready)
    );

endmodule
