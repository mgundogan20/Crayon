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
    parameter integer max_mat_count  = 16,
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
    parameter integer use_ray_pipeline = 1,                                  // 1: the ray-pool pipeline (ray_pipeline), 0: the FSM path (render_controller, debug); only one is built
    parameter integer num_bounces      = 3,                                  // bounces per path (the pipeline's bounce_count uniform; path_tracer's default)
    parameter integer samples_per_pixel = 1,                                 // ray pipeline: paths per pixel, averaged on chip (>= 1; each costs a full set of traversals: Box-bound on real scenes)
    parameter integer generate_contexts = 4,                                 // ray pipeline: contexts per engine (Box is the busiest)
    parameter integer box_contexts      = 8,
    parameter integer box_engine_count  = 2,                                 // ray pipeline: Box engines sharing the Box queue (1 or 2); Box carries ~90% of the work
    parameter integer vga_frame_width   = 250,                               // VGA frame buffer (block RAM, 12 bits per pixel), shown centered in 640x480
    parameter integer vga_frame_height  = 250,
    parameter integer triangle_contexts = 8,
    parameter integer shade_contexts    = 8,
    parameter integer shadow_contexts   = 4,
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
    output wire frame_busy,
    output wire [3:0] vga_red,
    output wire [3:0] vga_green,
    output wire [3:0] vga_blue,
    output wire vga_horizontal_sync,
    output wire vga_vertical_sync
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
    wire                            camera_vga_only;   // render command A5 5F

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
        .camera_write(camera_write),
        .camera_vga_only(camera_vga_only)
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
    wire [max_tree_depth-1:0]          node_address_b;       // read-only port B (ray pipeline: second Box engine)
    wire [node_bytes*8-1:0]            node_data_b;
    wire [$clog2(max_tri_count)-1:0]   triangle_address_b;   // read-only port B (ray pipeline: Shade)
    wire [tri_bytes*8-1:0]             triangle_data_b;
    wire [$clog2(max_mat_count)-1:0]   material_address_b;   // read-only port B (ray pipeline: Shadow)
    wire [mat_bytes*8-1:0]             material_data_b;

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
        .node_address_b(node_address_b),
        .node_data_b(node_data_b),
        .triangle_address_b(triangle_address_b),
        .triangle_data_b(triangle_data_b),
        .material_write(material_write),
        .material_address(material_address),
        .material_write_data(material_write_data),
        .material_data(material_data),
        .material_address_b(material_address_b),
        .material_data_b(material_data_b),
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

    generate
        if (use_ray_pipeline == 0) begin : fsm_path
            // One pixel at a time: ray_generator -> path_tracer per pixel
            assign node_address_b     = 0;
            assign triangle_address_b = 0;
            assign material_address_b = 0;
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
        end else begin : ray_pool
            // The ray-pool pipeline (roadmap step 7). Uniforms: microcode_isa.py UNIFORM_FIELDS.
            localparam integer SLOT_BITS = $clog2(ray_slot_count);
            wire [32*float_bytes*8-1:0] uniforms;
            assign uniforms[0*32 +: 32]  = {{(32 - max_tree_depth){1'b0}}, root_node};
            assign uniforms[1*32 +: 32]  = {{(32 - light_address_bytes*8){1'b0}}, scene_light_count};
            assign uniforms[2*32 +: 32]  = num_bounces;
            assign uniforms[3*32 +: 32]  = angle_step;
            assign uniforms[4*32 +: 32]  = {{(32 - resolution_bytes*8){1'b0}}, x_resolution >> 1};   // C# integer division
            assign uniforms[5*32 +: 32]  = {{(32 - resolution_bytes*8){1'b0}}, y_resolution >> 1};
            assign uniforms[6*32 +: 96]  = camera_origin;
            assign uniforms[9*32 +: 96]  = camera_forward;
            assign uniforms[12*32 +: 96] = camera_right;
            assign uniforms[15*32 +: 96] = camera_up;
            assign uniforms[18*32 +: 32] = (samples_per_pixel < 1) ? 1 : samples_per_pixel;
            assign uniforms[32*32-1:19*32] = 0;

            wire                   random_load;
            wire [2:0]             random_valid, random_ready;
            wire [3*SLOT_BITS-1:0] random_slot;     // unused: one global stream (roadmap decision 8)
            wire [3*seed_bytes*8-1:0] random_value;

            random_server #(.seed_bytes(seed_bytes), .requester_count(3)) random_server (
                .clk(clk), .rst(rst), .load(random_load), .seed(seed),
                .random_valid(random_valid), .random_ready(random_ready), .random_value(random_value)
            );

            ray_pipeline #(
                .mat_bytes(mat_bytes), .max_mat_count(max_mat_count), .tri_bytes(tri_bytes),
                .max_tri_count(max_tri_count), .node_bytes(node_bytes), .max_tree_depth(max_tree_depth),
                .light_bytes(light_bytes), .max_light_count(max_light_count), .float_bytes(float_bytes),
                .vector_bytes(vector_bytes), .resolution_bytes(resolution_bytes), .color_bytes(color_bytes),
                .pixel_index_bytes(pixel_index_bytes), .pixel_bytes(pixel_bytes), .tag_bytes(tag_bytes),
                .ray_slot_count(ray_slot_count), .slot_field_count(slot_field_count), .stack_depth(stack_depth),
                .generate_contexts(generate_contexts), .box_contexts(box_contexts),
                .triangle_contexts(triangle_contexts), .shade_contexts(shade_contexts),
                .shadow_contexts(shadow_contexts), .box_engine_count(box_engine_count)
            ) ray_pipeline (
                .clk(clk), .rst(rst), .uniforms(uniforms),
                .camera_valid(camera_valid), .x_resolution(x_resolution), .y_resolution(y_resolution),
                .frame_busy(frame_busy), .random_load(random_load),
                .pixel_data(pixel_data), .pixel_valid(pixel_valid), .pixel_ready(pixel_ready),
                .node_address(tracer_node_address), .node_data(node_data),
                .node_address_b(node_address_b), .node_data_b(node_data_b),
                .triangle_address(tracer_triangle_address), .triangle_data(triangle_data),
                .triangle_address_b(triangle_address_b), .triangle_data_b(triangle_data_b),
                .material_address(tracer_material_address), .material_data(material_data),
                .material_address_b(material_address_b), .material_data_b(material_data_b),
                .light_address(tracer_light_address), .light_data(light_data),
                .random_valid(random_valid), .random_ready(random_ready), .random_slot(random_slot),
                .random_value(random_value)
            );
        end
    endgenerate

    // ------------------------------------------------------------------
    // Pixel sinks: the VGA frame buffer always, the UART unless the frame
    // came with A5 5F (VGA only), which ends with a one-byte done reply
    // ------------------------------------------------------------------
    reg  frame_vga_only;
    reg  frame_busy_before;
    always @(posedge clk) begin
        if (rst) begin
            frame_vga_only    <= 1'b0;
            frame_busy_before <= 1'b0;
        end else begin
            if (camera_valid)
                frame_vga_only <= camera_vga_only;
            frame_busy_before <= frame_busy;
        end
    end
    wire frame_done_request = frame_vga_only && frame_busy_before && !frame_busy;

    wire vga_ready, sender_ready;
    assign pixel_ready = vga_ready && (frame_vga_only || sender_ready);

    vga_display #(
        .float_bytes(float_bytes), .color_bytes(color_bytes), .pixel_index_bytes(pixel_index_bytes),
        .pixel_bytes(pixel_bytes), .resolution_bytes(resolution_bytes),
        .frame_width(vga_frame_width), .frame_height(vga_frame_height)
    ) vga_display (
        .clk(clk), .rst(rst),
        .pixel_data(pixel_data), .pixel_valid(pixel_valid && pixel_ready), .pixel_ready(vga_ready),
        .x_resolution(x_resolution),
        .vga_red(vga_red), .vga_green(vga_green), .vga_blue(vga_blue),
        .vga_horizontal_sync(vga_horizontal_sync), .vga_vertical_sync(vga_vertical_sync)
    );

    frame_sender #(.pixel_bytes(pixel_bytes)) frame_sender(
        .clk(clk),
        .rst(rst),
        .pixel_data(pixel_data),
        .pixel_valid(pixel_valid && pixel_ready && !frame_vga_only),
        .pixel_ready(sender_ready),
        .done_request(frame_done_request),
        .tx_start(tx_start),
        .tx_data(tx_data),
        .tx_ready(tx_ready)
    );

endmodule
