`timescale 1ns / 1ps
// The ray-pool tracer (roadmap step 7): five microcoded stage engines linked by
// queues of ray slots, replacing render_controller's one-pixel-at-a-time path.
//   generate (generate.asm)  primary ray of a pixel
//   box      (box.asm)       BVH traversal, both modes; box_engine_count (1 or 2)
//                            identical engines share the Box queue, the stack and
//                            the node memory (port A / port B), since Box carries
//                            ~90% of the instructions on a real scene
//   triangle (triangle.asm)  leaf tests
//   shade    (shade.asm)     one bounce: MakeHit, colors, reflection
//   shadow   (shadow.asm)    shadow ray to a random light
// ray_pipeline_controller admits pixels (free list -> pixel field -> Generate
// queue) and retires finished ones (output queue -> frame_sender -> free list).
// Ray state lives in ray_slot_memory: writer and reader k = 0 controller,
// 1 generate, 2 box, 3 triangle, 4 shade, 5 shadow, 6 second box (tied off when
// box_engine_count is 1). An exit of source k with code c goes to queue
// ROUTE_QUEUE_k[c] with entry ROUTE_ENTRY_k[c] (source 6 uses Box's routes)
// (ray_pipeline_routes.vh, written by generate_pipeline_vectors.py from
// microcode_pipeline.TRACER_ROUTES); every queue has a producer port per source.
// Scene memories stay outside (top's scene_memory), with fixed owners: node A
// Box, node B second Box, triangle A Triangle, triangle B Shade, material A Shade, material B
// Shadow, light A Shadow. Each engine's LOAD kinds are routed to its memories;
// Generate and Shade hold their own angle / smoothness table ROMs. All loads
// have latency 1. The RAND ports of Generate, Shade and Shadow (0, 1, 2) go to
// the parent, which serves them (top: random_server; ray_pipeline_tb: a
// per-pixel model).
module ray_pipeline #(
    parameter integer mat_bytes          = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count      = 16,
    parameter integer tri_bytes          = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count      = (2**11)-1,
    parameter integer node_bytes         = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth     = 12,
    parameter integer light_bytes        = 4+(3*4),                              // int material_id, float3 V0 of an emissive triangle
    parameter integer max_light_count    = 64,
    parameter integer float_bytes        = 4,                                    // IEEE-754 single
    parameter integer vector_bytes       = 3*4,                                  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes   = 2,                                    // u16 pixel count / pixel coordinate
    parameter integer color_bytes        = 3*4,                                  // float3 accumulated color
    parameter integer pixel_index_bytes  = 4,                                    // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes        = 4+(3*4),                              // u32 pixel index, float3 accumulated color
    parameter integer tag_bytes          = 2,                                    // tag on the *_tagged IPs
    parameter integer ray_slot_count     = 64,                                   // rays in flight
    parameter integer slot_field_count   = 16,                                   // float3 fields per slot
    parameter integer stack_depth        = 64,                                   // traversal stack entries per slot
    parameter integer uniform_count      = 32,                                   // words on uniforms
    parameter integer generate_contexts  = 8,
    parameter integer box_contexts       = 8,
    parameter integer triangle_contexts  = 8,
    parameter integer shade_contexts     = 8,
    parameter integer shadow_contexts    = 8,
    parameter integer box_engine_count   = 2                                     // 1 or 2 Box engines on the Box queue
)(
    input  wire                                   clk,
    input  wire                                   rst,
    input  wire [uniform_count*float_bytes*8-1:0] uniforms,       // microcode_isa UNIFORM_FIELDS

    input  wire                                   camera_valid,
    input  wire [resolution_bytes*8-1:0]          x_resolution,
    input  wire [resolution_bytes*8-1:0]          y_resolution,
    output wire                                   frame_busy,
    output wire                                   random_load,    // frame start: reseed the random stream

    output wire [pixel_bytes*8-1:0]               pixel_data,
    output wire                                   pixel_valid,
    input  wire                                   pixel_ready,

    output wire [max_tree_depth-1:0]              node_address,
    input  wire [node_bytes*8-1:0]                node_data,
    output wire [max_tree_depth-1:0]              node_address_b,
    input  wire [node_bytes*8-1:0]                node_data_b,
    output wire [$clog2(max_tri_count)-1:0]       triangle_address,
    input  wire [tri_bytes*8-1:0]                 triangle_data,
    output wire [$clog2(max_tri_count)-1:0]       triangle_address_b,
    input  wire [tri_bytes*8-1:0]                 triangle_data_b,
    output wire [$clog2(max_mat_count)-1:0]       material_address,
    input  wire [mat_bytes*8-1:0]                 material_data,
    output wire [$clog2(max_mat_count)-1:0]       material_address_b,
    input  wire [mat_bytes*8-1:0]                 material_data_b,
    output wire [$clog2(max_light_count)-1:0]     light_address,
    input  wire [light_bytes*8-1:0]               light_data,

    // RAND of 0 generate, 1 shade, 2 shadow: value one clock after the request
    output wire [2:0]                             random_valid,
    input  wire [2:0]                             random_ready,
    output wire [3*$clog2(ray_slot_count)-1:0]    random_slot,
    input  wire [3*float_bytes*8-1:0]             random_value
);

    `include "microcode_isa.vh"
    `include "ray_pipeline_routes.vh"

    localparam integer FLOAT_BITS   = float_bytes*8;
    localparam integer VECTOR_BITS  = vector_bytes*8;
    localparam integer SLOT_BITS    = $clog2(ray_slot_count);
    localparam integer FIELD_BITS   = $clog2(slot_field_count);
    localparam integer ENTRY_BITS   = 8;                 // queue entries: PCs of up to 256 instructions
    localparam integer SOURCES      = 7;                 // controller + 5 engines + the second Box engine
    localparam integer QUEUE_COUNT  = 6;                 // generate, box, triangle, shade, shadow, output
    localparam integer CODE_BITS    = 3;                 // exit codes per source (the engines' queue_count = 8)
    localparam integer ANGLE_RECORD_BYTES = 2*4;         // (cos phi, sin phi)
    localparam integer SHADOW_RECORD_BYTES = (mat_bytes > light_bytes) ? mat_bytes : light_bytes;
    // Program ROM depths (power of two at least each program's length)
    localparam integer GENERATE_DEPTH = 128, BOX_DEPTH = 256, TRIANGLE_DEPTH = 64, SHADE_DEPTH = 128, SHADOW_DEPTH = 64;

    // ---- slot memory -------------------------------------------------------------------------
    wire [SOURCES-1:0]             write_valid, write_ready, exit_valid, exit_ready;
    wire [SOURCES*SLOT_BITS-1:0]   write_slot, exit_slot;
    wire [SOURCES*FIELD_BITS-1:0]  write_field;
    wire [SOURCES*VECTOR_BITS-1:0] write_data;
    wire [SOURCES*CODE_BITS-1:0]   exit_code;
    wire [SOURCES-1:0]             exit_out_valid;
    wire [SOURCES-1:0]             exit_out_ready;
    wire [SOURCES*SLOT_BITS-1:0]   exit_out_slot;
    wire [SOURCES*CODE_BITS-1:0]   exit_out_code;
    wire [SOURCES-1:0]             read_valid, read_ready;
    wire [SOURCES*SLOT_BITS-1:0]   read_slot;
    wire [SOURCES*FIELD_BITS-1:0]  read_field;
    wire [SOURCES*VECTOR_BITS-1:0] read_data;

    ray_slot_memory #(
        .vector_bytes(vector_bytes), .ray_slot_count(ray_slot_count), .slot_field_count(slot_field_count),
        .queue_count(1 << CODE_BITS), .writer_count(SOURCES), .reader_count(SOURCES), .writer_depth(4)
    ) slot_memory (
        .clk(clk), .rst(rst),
        .write_valid(write_valid), .write_ready(write_ready), .write_slot(write_slot),
        .write_field(write_field), .write_data(write_data),
        .exit_valid(exit_valid), .exit_ready(exit_ready), .exit_slot(exit_slot), .exit_queue(exit_code),
        .exit_out_valid(exit_out_valid), .exit_out_ready(exit_out_ready),
        .exit_out_slot(exit_out_slot), .exit_out_queue(exit_out_code),
        .read_valid(read_valid), .read_ready(read_ready), .read_slot(read_slot),
        .read_field(read_field), .read_data(read_data)
    );

    // ---- exit routing --------------------------------------------------------------------------
    function [2:0] route_queue(input integer source, input [CODE_BITS-1:0] code);
        case (source)
            0:       route_queue = ROUTE_QUEUE_0[code*3 +: 3];
            1:       route_queue = ROUTE_QUEUE_1[code*3 +: 3];
            2:       route_queue = ROUTE_QUEUE_2[code*3 +: 3];
            3:       route_queue = ROUTE_QUEUE_3[code*3 +: 3];
            4:       route_queue = ROUTE_QUEUE_4[code*3 +: 3];
            5:       route_queue = ROUTE_QUEUE_5[code*3 +: 3];
            default: route_queue = ROUTE_QUEUE_2[code*3 +: 3];   // 6: second Box engine
        endcase
    endfunction
    function [ENTRY_BITS-1:0] route_entry(input integer source, input [CODE_BITS-1:0] code);
        case (source)
            0:       route_entry = ROUTE_ENTRY_0[code*8 +: 8];
            1:       route_entry = ROUTE_ENTRY_1[code*8 +: 8];
            2:       route_entry = ROUTE_ENTRY_2[code*8 +: 8];
            3:       route_entry = ROUTE_ENTRY_3[code*8 +: 8];
            4:       route_entry = ROUTE_ENTRY_4[code*8 +: 8];
            5:       route_entry = ROUTE_ENTRY_5[code*8 +: 8];
            default: route_entry = ROUTE_ENTRY_2[code*8 +: 8];   // 6: second Box engine
        endcase
    endfunction

    wire [SOURCES*3-1:0]          exit_target;
    wire [SOURCES*ENTRY_BITS-1:0] exit_entry;
    wire [QUEUE_COUNT*SOURCES-1:0] producer_ready;     // [queue][source]
    genvar source, queue;
    generate
        for (source = 0; source < SOURCES; source = source + 1) begin : route
            assign exit_target[source*3 +: 3] = route_queue(source, exit_out_code[source*CODE_BITS +: CODE_BITS]);
            assign exit_entry[source*ENTRY_BITS +: ENTRY_BITS] =
                route_entry(source, exit_out_code[source*CODE_BITS +: CODE_BITS]);
            wire [QUEUE_COUNT-1:0] ready_from;
            for (queue = 0; queue < QUEUE_COUNT; queue = queue + 1) begin : ready_bit
                assign ready_from[queue] = producer_ready[queue*SOURCES + source] && exit_target[source*3 +: 3] == queue;
            end
            assign exit_out_ready[source] = |ready_from;
            // synthesis translate_off
            always @(posedge clk)
                if (!rst && exit_out_valid[source] && exit_target[source*3 +: 3] == QUEUE_NONE)
                    $display("ERROR: ray_pipeline: source %0d exit code %0d has no route at %t", source,
                             exit_out_code[source*CODE_BITS +: CODE_BITS], $time);
            // synthesis translate_on
        end
    endgenerate

    // ---- queues --------------------------------------------------------------------------------
    wire [QUEUE_COUNT-1:0]            start_valid, start_ready;
    wire [QUEUE_COUNT*SLOT_BITS-1:0]  start_slot;
    wire [QUEUE_COUNT*ENTRY_BITS-1:0] start_entry;
    generate
        for (queue = 0; queue < QUEUE_COUNT; queue = queue + 1) begin : stage_queue
            wire [SOURCES-1:0] valid_to;
            for (source = 0; source < SOURCES; source = source + 1) begin : valid_bit
                assign valid_to[source] = exit_out_valid[source] && exit_target[source*3 +: 3] == queue;
            end
            wire [SLOT_BITS:0] occupancy;
            slot_queue #(.ray_slot_count(ray_slot_count), .program_depth(1 << ENTRY_BITS), .producer_count(SOURCES)) fifo (
                .clk(clk), .rst(rst),
                .producer_valid(valid_to), .producer_ready(producer_ready[queue*SOURCES +: SOURCES]),
                .producer_slot(exit_out_slot), .producer_entry(exit_entry),
                .consumer_valid(start_valid[queue]), .consumer_ready(start_ready[queue]),
                .consumer_slot(start_slot[queue*SLOT_BITS +: SLOT_BITS]),
                .consumer_entry(start_entry[queue*ENTRY_BITS +: ENTRY_BITS]),
                .occupancy(occupancy)
            );
        end
    endgenerate

    // ---- free list and controller -----------------------------------------------------------------
    wire                 free_valid, free_ready, release_valid, release_ready;
    wire [SLOT_BITS-1:0] free_slot, release_slot;
    wire [ENTRY_BITS-1:0] free_entry;
    wire [SLOT_BITS:0]   free_occupancy;

    slot_queue #(.ray_slot_count(ray_slot_count), .program_depth(1 << ENTRY_BITS), .producer_count(1),
                 .initialize_full(1)) free_list (
        .clk(clk), .rst(rst),
        .producer_valid(release_valid), .producer_ready(release_ready), .producer_slot(release_slot),
        .producer_entry({ENTRY_BITS{1'b0}}),
        .consumer_valid(free_valid), .consumer_ready(free_ready), .consumer_slot(free_slot),
        .consumer_entry(free_entry), .occupancy(free_occupancy)
    );

    wire                    admit_fire;
    wire [SLOT_BITS-1:0]    admit_slot;
    wire [pixel_index_bytes*8-1:0] admit_index;

    ray_pipeline_controller #(
        .vector_bytes(vector_bytes), .resolution_bytes(resolution_bytes), .color_bytes(color_bytes),
        .pixel_index_bytes(pixel_index_bytes), .pixel_bytes(pixel_bytes), .ray_slot_count(ray_slot_count),
        .slot_field_count(slot_field_count), .pixel_field(7), .accumulated_field(10)
    ) controller (
        .clk(clk), .rst(rst),
        .camera_valid(camera_valid), .x_resolution(x_resolution), .y_resolution(y_resolution),
        .frame_busy(frame_busy), .random_load(random_load),
        .free_valid(free_valid), .free_ready(free_ready), .free_slot(free_slot),
        .write_valid(write_valid[0]), .write_ready(write_ready[0]), .write_slot(write_slot[0 +: SLOT_BITS]),
        .write_field(write_field[0 +: FIELD_BITS]), .write_data(write_data[0 +: VECTOR_BITS]),
        .exit_valid(exit_valid[0]), .exit_ready(exit_ready[0]), .exit_slot(exit_slot[0 +: SLOT_BITS]),
        .output_valid(start_valid[QUEUE_OUTPUT]), .output_ready(start_ready[QUEUE_OUTPUT]),
        .output_slot(start_slot[QUEUE_OUTPUT*SLOT_BITS +: SLOT_BITS]),
        .read_valid(read_valid[0]), .read_slot(read_slot[0 +: SLOT_BITS]), .read_field(read_field[0 +: FIELD_BITS]),
        .read_data(read_data[0 +: VECTOR_BITS]),
        .release_valid(release_valid), .release_ready(release_ready), .release_slot(release_slot),
        .pixel_data(pixel_data), .pixel_valid(pixel_valid), .pixel_ready(pixel_ready),
        .admit_fire(admit_fire), .admit_slot(admit_slot), .admit_index(admit_index)
    );
    assign exit_code[0 +: CODE_BITS] = 0;   // the controller's only exit: start the pixel at Generate

    // ---- tables (Generate and Shade) ---------------------------------------------------------------
    reg [ANGLE_RECORD_BYTES*8-1:0] generate_angle_table [0:1023];
    reg [ANGLE_RECORD_BYTES*8-1:0] shade_angle_table    [0:1023];
    reg [FLOAT_BITS-1:0]           smoothness_table     [0:255];
    initial begin
        $readmemh("angle_table.mem", generate_angle_table);
        $readmemh("angle_table.mem", shade_angle_table);
        $readmemh("smoothness_cosine_table.mem", smoothness_table);
    end

    // ---- stack (Box) ----------------------------------------------------------------------------------
    wire                 stack_push_valid, stack_push_reset, stack_pop_valid, stack_push_ready, stack_pop_ready;
    wire [SLOT_BITS-1:0] stack_push_slot, stack_pop_slot;
    wire [FLOAT_BITS-1:0] stack_push_node, stack_push_distance, stack_pop_node, stack_pop_distance;
    wire                 stack_pop_empty;
    wire                 stack_push_valid_b, stack_push_reset_b, stack_pop_valid_b, stack_push_ready_b, stack_pop_ready_b;
    wire [SLOT_BITS-1:0] stack_push_slot_b, stack_pop_slot_b;
    wire [FLOAT_BITS-1:0] stack_push_node_b, stack_push_distance_b, stack_pop_node_b, stack_pop_distance_b;
    wire                 stack_pop_empty_b;

    stack_memory #(.float_bytes(float_bytes), .ray_slot_count(ray_slot_count), .stack_depth(stack_depth)) stack (
        .clk(clk), .rst(rst),
        .push_valid(stack_push_valid), .push_ready(stack_push_ready), .push_slot(stack_push_slot),
        .push_node(stack_push_node), .push_distance(stack_push_distance), .push_reset(stack_push_reset),
        .pop_valid(stack_pop_valid), .pop_ready(stack_pop_ready), .pop_slot(stack_pop_slot),
        .pop_node(stack_pop_node), .pop_distance(stack_pop_distance), .pop_empty(stack_pop_empty),
        .push_valid_b(stack_push_valid_b), .push_ready_b(stack_push_ready_b), .push_slot_b(stack_push_slot_b),
        .push_node_b(stack_push_node_b), .push_distance_b(stack_push_distance_b), .push_reset_b(stack_push_reset_b),
        .pop_valid_b(stack_pop_valid_b), .pop_ready_b(stack_pop_ready_b), .pop_slot_b(stack_pop_slot_b),
        .pop_node_b(stack_pop_node_b), .pop_distance_b(stack_pop_distance_b), .pop_empty_b(stack_pop_empty_b)
    );

    // ---- Box queue -> Box engines: whichever is ready, alternating when both are --------------------
    wire [1:0] box_start_ready;
    reg        box_prefer_second;
    wire       box_pick_second = (box_engine_count > 1) && box_start_ready[1]
                              && (!box_start_ready[0] || box_prefer_second);
    wire [1:0] box_start_valid = {start_valid[QUEUE_BOX] &&  box_pick_second,
                                  start_valid[QUEUE_BOX] && !box_pick_second};
    assign start_ready[QUEUE_BOX] = box_pick_second ? box_start_ready[1] : box_start_ready[0];
    always @(posedge clk)
        if (rst)
            box_prefer_second <= 1'b0;
        else if (start_valid[QUEUE_BOX] && start_ready[QUEUE_BOX])
            box_prefer_second <= !box_pick_second;

    // ---- engines ---------------------------------------------------------------------------------------
    // Interface ports an engine does not use are tied off (ready high, data zero).
    wire [4:0]               load_valid;
    wire [5*3-1:0]           load_kind;
    wire [5*FLOAT_BITS-1:0]  load_index;
    wire [4:0]               unused_stack_push, unused_stack_reset, unused_stack_pop, unused_random;
    wire [5*SLOT_BITS-1:0]   unused_stack_push_slot, unused_stack_pop_slot, unused_random_slot;
    wire [5*FLOAT_BITS-1:0]  unused_node, unused_distance;

    // Generate: angle table
    reg [ANGLE_RECORD_BYTES*8-1:0] generate_record;
    always @(posedge clk) generate_record <= generate_angle_table[load_index[0*FLOAT_BITS +: 10]];

    stage_engine #(
        .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
        .record_bytes(ANGLE_RECORD_BYTES), .ray_slot_count(ray_slot_count), .context_count(generate_contexts),
        .program_depth(GENERATE_DEPTH), .program_file("generate_program.mem"), .constant_file("generate_constants.mem"),
        .has_divider(1), .has_square_root(1), .has_from_integer(1), .slot_field_count(slot_field_count),
        .uniform_count(uniform_count)
    ) generation_engine (
        .clk(clk), .rst(rst), .uniforms(uniforms),
        .start_valid(start_valid[QUEUE_GENERATE]), .start_ready(start_ready[QUEUE_GENERATE]),
        .start_slot(start_slot[QUEUE_GENERATE*SLOT_BITS +: SLOT_BITS]),
        .start_entry(start_entry[QUEUE_GENERATE*ENTRY_BITS +: $clog2(GENERATE_DEPTH)]),
        .exit_valid(exit_valid[1]), .exit_ready(exit_ready[1]), .exit_slot(exit_slot[1*SLOT_BITS +: SLOT_BITS]),
        .exit_queue(exit_code[1*CODE_BITS +: CODE_BITS]),
        .load_valid(load_valid[0]), .load_ready(1'b1), .load_kind(load_kind[0*3 +: 3]),
        .load_index(load_index[0*FLOAT_BITS +: FLOAT_BITS]), .load_record(generate_record),
        .slot_read_valid(read_valid[1]), .slot_read_ready(read_ready[1]), .slot_read_slot(read_slot[1*SLOT_BITS +: SLOT_BITS]),
        .slot_read_field(read_field[1*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[1*VECTOR_BITS +: VECTOR_BITS]),
        .slot_write_valid(write_valid[1]), .slot_write_ready(write_ready[1]), .slot_write_slot(write_slot[1*SLOT_BITS +: SLOT_BITS]),
        .slot_write_field(write_field[1*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[1*VECTOR_BITS +: VECTOR_BITS]),
        .stack_push_valid(unused_stack_push[0]), .stack_push_ready(1'b1), .stack_push_slot(unused_stack_push_slot[0*SLOT_BITS +: SLOT_BITS]),
        .stack_push_node(unused_node[0*FLOAT_BITS +: FLOAT_BITS]), .stack_push_distance(unused_distance[0*FLOAT_BITS +: FLOAT_BITS]),
        .stack_push_reset(unused_stack_reset[0]),
        .stack_pop_valid(unused_stack_pop[0]), .stack_pop_ready(1'b1), .stack_pop_slot(unused_stack_pop_slot[0*SLOT_BITS +: SLOT_BITS]),
        .stack_pop_node({FLOAT_BITS{1'b0}}), .stack_pop_distance({FLOAT_BITS{1'b0}}), .stack_pop_empty(1'b1),
        .random_valid(random_valid[0]), .random_ready(random_ready[0]), .random_slot(random_slot[0*SLOT_BITS +: SLOT_BITS]),
        .random_value(random_value[0*FLOAT_BITS +: FLOAT_BITS])
    );

    // Box: nodes (port A), the stack
    assign node_address = load_index[1*FLOAT_BITS +: max_tree_depth];

    stage_engine #(
        .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
        .record_bytes(node_bytes), .ray_slot_count(ray_slot_count), .context_count(box_contexts),
        .program_depth(BOX_DEPTH), .program_file("box_program.mem"), .constant_file("box_constants.mem"),
        .has_divider(1), .has_square_root(0), .has_from_integer(0), .slot_field_count(slot_field_count),
        .uniform_count(uniform_count)
    ) box_engine (
        .clk(clk), .rst(rst), .uniforms(uniforms),
        .start_valid(box_start_valid[0]), .start_ready(box_start_ready[0]),
        .start_slot(start_slot[QUEUE_BOX*SLOT_BITS +: SLOT_BITS]),
        .start_entry(start_entry[QUEUE_BOX*ENTRY_BITS +: $clog2(BOX_DEPTH)]),
        .exit_valid(exit_valid[2]), .exit_ready(exit_ready[2]), .exit_slot(exit_slot[2*SLOT_BITS +: SLOT_BITS]),
        .exit_queue(exit_code[2*CODE_BITS +: CODE_BITS]),
        .load_valid(load_valid[1]), .load_ready(1'b1), .load_kind(load_kind[1*3 +: 3]),
        .load_index(load_index[1*FLOAT_BITS +: FLOAT_BITS]), .load_record(node_data),
        .slot_read_valid(read_valid[2]), .slot_read_ready(read_ready[2]), .slot_read_slot(read_slot[2*SLOT_BITS +: SLOT_BITS]),
        .slot_read_field(read_field[2*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[2*VECTOR_BITS +: VECTOR_BITS]),
        .slot_write_valid(write_valid[2]), .slot_write_ready(write_ready[2]), .slot_write_slot(write_slot[2*SLOT_BITS +: SLOT_BITS]),
        .slot_write_field(write_field[2*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[2*VECTOR_BITS +: VECTOR_BITS]),
        .stack_push_valid(stack_push_valid), .stack_push_ready(stack_push_ready), .stack_push_slot(stack_push_slot),
        .stack_push_node(stack_push_node), .stack_push_distance(stack_push_distance), .stack_push_reset(stack_push_reset),
        .stack_pop_valid(stack_pop_valid), .stack_pop_ready(stack_pop_ready), .stack_pop_slot(stack_pop_slot),
        .stack_pop_node(stack_pop_node), .stack_pop_distance(stack_pop_distance), .stack_pop_empty(stack_pop_empty),
        .random_valid(unused_random[1]), .random_ready(1'b1), .random_slot(unused_random_slot[1*SLOT_BITS +: SLOT_BITS]),
        .random_value({FLOAT_BITS{1'b0}})
    );

    // Second Box engine: nodes (port B), stack port B, slot-memory source 6
    generate
        if (box_engine_count > 1) begin : second_box
            wire                  second_load_valid;
            wire [2:0]            second_load_kind;
            wire [FLOAT_BITS-1:0] second_load_index;
            wire                  second_unused_random;
            wire [SLOT_BITS-1:0]  second_unused_random_slot;
            assign node_address_b = second_load_index[max_tree_depth-1:0];

            stage_engine #(
                .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
                .record_bytes(node_bytes), .ray_slot_count(ray_slot_count), .context_count(box_contexts),
                .program_depth(BOX_DEPTH), .program_file("box_program.mem"), .constant_file("box_constants.mem"),
                .has_divider(1), .has_square_root(0), .has_from_integer(0), .slot_field_count(slot_field_count),
                .uniform_count(uniform_count)
            ) box_engine_second (
                .clk(clk), .rst(rst), .uniforms(uniforms),
                .start_valid(box_start_valid[1]), .start_ready(box_start_ready[1]),
                .start_slot(start_slot[QUEUE_BOX*SLOT_BITS +: SLOT_BITS]),
                .start_entry(start_entry[QUEUE_BOX*ENTRY_BITS +: $clog2(BOX_DEPTH)]),
                .exit_valid(exit_valid[6]), .exit_ready(exit_ready[6]), .exit_slot(exit_slot[6*SLOT_BITS +: SLOT_BITS]),
                .exit_queue(exit_code[6*CODE_BITS +: CODE_BITS]),
                .load_valid(second_load_valid), .load_ready(1'b1), .load_kind(second_load_kind),
                .load_index(second_load_index), .load_record(node_data_b),
                .slot_read_valid(read_valid[6]), .slot_read_ready(read_ready[6]), .slot_read_slot(read_slot[6*SLOT_BITS +: SLOT_BITS]),
                .slot_read_field(read_field[6*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[6*VECTOR_BITS +: VECTOR_BITS]),
                .slot_write_valid(write_valid[6]), .slot_write_ready(write_ready[6]), .slot_write_slot(write_slot[6*SLOT_BITS +: SLOT_BITS]),
                .slot_write_field(write_field[6*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[6*VECTOR_BITS +: VECTOR_BITS]),
                .stack_push_valid(stack_push_valid_b), .stack_push_ready(stack_push_ready_b), .stack_push_slot(stack_push_slot_b),
                .stack_push_node(stack_push_node_b), .stack_push_distance(stack_push_distance_b), .stack_push_reset(stack_push_reset_b),
                .stack_pop_valid(stack_pop_valid_b), .stack_pop_ready(stack_pop_ready_b), .stack_pop_slot(stack_pop_slot_b),
                .stack_pop_node(stack_pop_node_b), .stack_pop_distance(stack_pop_distance_b), .stack_pop_empty(stack_pop_empty_b),
                .random_valid(second_unused_random), .random_ready(1'b1), .random_slot(second_unused_random_slot),
                .random_value({FLOAT_BITS{1'b0}})
            );
        end else begin : one_box
            assign box_start_ready[1] = 1'b0;
            assign node_address_b     = 0;
            assign exit_valid[6]      = 1'b0;
            assign exit_slot[6*SLOT_BITS +: SLOT_BITS]   = 0;
            assign exit_code[6*CODE_BITS +: CODE_BITS]   = 0;
            assign read_valid[6]      = 1'b0;
            assign read_slot[6*SLOT_BITS +: SLOT_BITS]   = 0;
            assign read_field[6*FIELD_BITS +: FIELD_BITS] = 0;
            assign write_valid[6]     = 1'b0;
            assign write_slot[6*SLOT_BITS +: SLOT_BITS]   = 0;
            assign write_field[6*FIELD_BITS +: FIELD_BITS] = 0;
            assign write_data[6*VECTOR_BITS +: VECTOR_BITS] = 0;
            assign stack_push_valid_b = 1'b0;
            assign stack_push_reset_b = 1'b0;
            assign stack_push_slot_b  = 0;
            assign stack_push_node_b  = 0;
            assign stack_push_distance_b = 0;
            assign stack_pop_valid_b  = 1'b0;
            assign stack_pop_slot_b   = 0;
        end
    endgenerate

    // Triangle: triangles (port A)
    assign triangle_address = load_index[2*FLOAT_BITS +: $clog2(max_tri_count)];

    stage_engine #(
        .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
        .record_bytes(tri_bytes), .ray_slot_count(ray_slot_count), .context_count(triangle_contexts),
        .program_depth(TRIANGLE_DEPTH), .program_file("triangle_program.mem"), .constant_file("triangle_constants.mem"),
        .has_divider(1), .has_square_root(0), .has_from_integer(0), .slot_field_count(slot_field_count),
        .uniform_count(uniform_count)
    ) triangle_engine (
        .clk(clk), .rst(rst), .uniforms(uniforms),
        .start_valid(start_valid[QUEUE_TRIANGLE]), .start_ready(start_ready[QUEUE_TRIANGLE]),
        .start_slot(start_slot[QUEUE_TRIANGLE*SLOT_BITS +: SLOT_BITS]),
        .start_entry(start_entry[QUEUE_TRIANGLE*ENTRY_BITS +: $clog2(TRIANGLE_DEPTH)]),
        .exit_valid(exit_valid[3]), .exit_ready(exit_ready[3]), .exit_slot(exit_slot[3*SLOT_BITS +: SLOT_BITS]),
        .exit_queue(exit_code[3*CODE_BITS +: CODE_BITS]),
        .load_valid(load_valid[2]), .load_ready(1'b1), .load_kind(load_kind[2*3 +: 3]),
        .load_index(load_index[2*FLOAT_BITS +: FLOAT_BITS]), .load_record(triangle_data),
        .slot_read_valid(read_valid[3]), .slot_read_ready(read_ready[3]), .slot_read_slot(read_slot[3*SLOT_BITS +: SLOT_BITS]),
        .slot_read_field(read_field[3*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[3*VECTOR_BITS +: VECTOR_BITS]),
        .slot_write_valid(write_valid[3]), .slot_write_ready(write_ready[3]), .slot_write_slot(write_slot[3*SLOT_BITS +: SLOT_BITS]),
        .slot_write_field(write_field[3*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[3*VECTOR_BITS +: VECTOR_BITS]),
        .stack_push_valid(unused_stack_push[2]), .stack_push_ready(1'b1), .stack_push_slot(unused_stack_push_slot[2*SLOT_BITS +: SLOT_BITS]),
        .stack_push_node(unused_node[2*FLOAT_BITS +: FLOAT_BITS]), .stack_push_distance(unused_distance[2*FLOAT_BITS +: FLOAT_BITS]),
        .stack_push_reset(unused_stack_reset[2]),
        .stack_pop_valid(unused_stack_pop[2]), .stack_pop_ready(1'b1), .stack_pop_slot(unused_stack_pop_slot[2*SLOT_BITS +: SLOT_BITS]),
        .stack_pop_node({FLOAT_BITS{1'b0}}), .stack_pop_distance({FLOAT_BITS{1'b0}}), .stack_pop_empty(1'b1),
        .random_valid(unused_random[2]), .random_ready(1'b1), .random_slot(unused_random_slot[2*SLOT_BITS +: SLOT_BITS]),
        .random_value({FLOAT_BITS{1'b0}})
    );

    // Shade: triangle (port B), material (port A), smoothness and angle tables
    assign triangle_address_b = load_index[3*FLOAT_BITS +: $clog2(max_tri_count)];
    assign material_address   = load_index[3*FLOAT_BITS +: $clog2(max_mat_count)];
    reg [2:0]                      shade_kind;
    reg [ANGLE_RECORD_BYTES*8-1:0] shade_angle;
    reg [FLOAT_BITS-1:0]           shade_smoothness;
    always @(posedge clk) begin
        if (load_valid[3]) shade_kind <= load_kind[3*3 +: 3];
        shade_angle      <= shade_angle_table[load_index[3*FLOAT_BITS +: 10]];
        shade_smoothness <= smoothness_table[load_index[3*FLOAT_BITS +: 8]];
    end
    reg [tri_bytes*8-1:0] shade_record;
    always @* begin
        case (shade_kind)
            RECORD_TRIANGLE[2:0]: shade_record = triangle_data_b;
            RECORD_MATERIAL[2:0]: shade_record = {{(tri_bytes - mat_bytes)*8{1'b0}}, material_data};
            RECORD_ANGLE[2:0]:    shade_record = {{(tri_bytes - ANGLE_RECORD_BYTES)*8{1'b0}}, shade_angle};
            default:              shade_record = {{(tri_bytes - float_bytes)*8{1'b0}}, shade_smoothness};
        endcase
    end

    stage_engine #(
        .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
        .record_bytes(tri_bytes), .ray_slot_count(ray_slot_count), .context_count(shade_contexts),
        .program_depth(SHADE_DEPTH), .program_file("shade_program.mem"), .constant_file("shade_constants.mem"),
        .has_divider(1), .has_square_root(1), .has_from_integer(0), .slot_field_count(slot_field_count),
        .uniform_count(uniform_count)
    ) shade_engine (
        .clk(clk), .rst(rst), .uniforms(uniforms),
        .start_valid(start_valid[QUEUE_SHADE]), .start_ready(start_ready[QUEUE_SHADE]),
        .start_slot(start_slot[QUEUE_SHADE*SLOT_BITS +: SLOT_BITS]),
        .start_entry(start_entry[QUEUE_SHADE*ENTRY_BITS +: $clog2(SHADE_DEPTH)]),
        .exit_valid(exit_valid[4]), .exit_ready(exit_ready[4]), .exit_slot(exit_slot[4*SLOT_BITS +: SLOT_BITS]),
        .exit_queue(exit_code[4*CODE_BITS +: CODE_BITS]),
        .load_valid(load_valid[3]), .load_ready(1'b1), .load_kind(load_kind[3*3 +: 3]),
        .load_index(load_index[3*FLOAT_BITS +: FLOAT_BITS]), .load_record(shade_record),
        .slot_read_valid(read_valid[4]), .slot_read_ready(read_ready[4]), .slot_read_slot(read_slot[4*SLOT_BITS +: SLOT_BITS]),
        .slot_read_field(read_field[4*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[4*VECTOR_BITS +: VECTOR_BITS]),
        .slot_write_valid(write_valid[4]), .slot_write_ready(write_ready[4]), .slot_write_slot(write_slot[4*SLOT_BITS +: SLOT_BITS]),
        .slot_write_field(write_field[4*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[4*VECTOR_BITS +: VECTOR_BITS]),
        .stack_push_valid(unused_stack_push[3]), .stack_push_ready(1'b1), .stack_push_slot(unused_stack_push_slot[3*SLOT_BITS +: SLOT_BITS]),
        .stack_push_node(unused_node[3*FLOAT_BITS +: FLOAT_BITS]), .stack_push_distance(unused_distance[3*FLOAT_BITS +: FLOAT_BITS]),
        .stack_push_reset(unused_stack_reset[3]),
        .stack_pop_valid(unused_stack_pop[3]), .stack_pop_ready(1'b1), .stack_pop_slot(unused_stack_pop_slot[3*SLOT_BITS +: SLOT_BITS]),
        .stack_pop_node({FLOAT_BITS{1'b0}}), .stack_pop_distance({FLOAT_BITS{1'b0}}), .stack_pop_empty(1'b1),
        .random_valid(random_valid[1]), .random_ready(random_ready[1]), .random_slot(random_slot[1*SLOT_BITS +: SLOT_BITS]),
        .random_value(random_value[1*FLOAT_BITS +: FLOAT_BITS])
    );

    // Shadow: light (port A), material (port B)
    assign light_address      = load_index[4*FLOAT_BITS +: $clog2(max_light_count)];
    assign material_address_b = load_index[4*FLOAT_BITS +: $clog2(max_mat_count)];
    reg [2:0] shadow_kind;
    always @(posedge clk) if (load_valid[4]) shadow_kind <= load_kind[4*3 +: 3];
    wire [SHADOW_RECORD_BYTES*8-1:0] shadow_record = (shadow_kind == RECORD_LIGHT[2:0])
        ? {{(SHADOW_RECORD_BYTES - light_bytes)*8{1'b0}}, light_data}
        : {{(SHADOW_RECORD_BYTES - mat_bytes)*8{1'b0}}, material_data_b};

    stage_engine #(
        .float_bytes(float_bytes), .vector_bytes(vector_bytes), .tag_bytes(tag_bytes),
        .record_bytes(SHADOW_RECORD_BYTES), .ray_slot_count(ray_slot_count), .context_count(shadow_contexts),
        .program_depth(SHADOW_DEPTH), .program_file("shadow_program.mem"), .constant_file("shadow_constants.mem"),
        .has_divider(1), .has_square_root(1), .has_from_integer(0), .slot_field_count(slot_field_count),
        .uniform_count(uniform_count)
    ) shadow_engine (
        .clk(clk), .rst(rst), .uniforms(uniforms),
        .start_valid(start_valid[QUEUE_SHADOW]), .start_ready(start_ready[QUEUE_SHADOW]),
        .start_slot(start_slot[QUEUE_SHADOW*SLOT_BITS +: SLOT_BITS]),
        .start_entry(start_entry[QUEUE_SHADOW*ENTRY_BITS +: $clog2(SHADOW_DEPTH)]),
        .exit_valid(exit_valid[5]), .exit_ready(exit_ready[5]), .exit_slot(exit_slot[5*SLOT_BITS +: SLOT_BITS]),
        .exit_queue(exit_code[5*CODE_BITS +: CODE_BITS]),
        .load_valid(load_valid[4]), .load_ready(1'b1), .load_kind(load_kind[4*3 +: 3]),
        .load_index(load_index[4*FLOAT_BITS +: FLOAT_BITS]), .load_record(shadow_record),
        .slot_read_valid(read_valid[5]), .slot_read_ready(read_ready[5]), .slot_read_slot(read_slot[5*SLOT_BITS +: SLOT_BITS]),
        .slot_read_field(read_field[5*FIELD_BITS +: FIELD_BITS]), .slot_read_data(read_data[5*VECTOR_BITS +: VECTOR_BITS]),
        .slot_write_valid(write_valid[5]), .slot_write_ready(write_ready[5]), .slot_write_slot(write_slot[5*SLOT_BITS +: SLOT_BITS]),
        .slot_write_field(write_field[5*FIELD_BITS +: FIELD_BITS]), .slot_write_data(write_data[5*VECTOR_BITS +: VECTOR_BITS]),
        .stack_push_valid(unused_stack_push[4]), .stack_push_ready(1'b1), .stack_push_slot(unused_stack_push_slot[4*SLOT_BITS +: SLOT_BITS]),
        .stack_push_node(unused_node[4*FLOAT_BITS +: FLOAT_BITS]), .stack_push_distance(unused_distance[4*FLOAT_BITS +: FLOAT_BITS]),
        .stack_push_reset(unused_stack_reset[4]),
        .stack_pop_valid(unused_stack_pop[4]), .stack_pop_ready(1'b1), .stack_pop_slot(unused_stack_pop_slot[4*SLOT_BITS +: SLOT_BITS]),
        .stack_pop_node({FLOAT_BITS{1'b0}}), .stack_pop_distance({FLOAT_BITS{1'b0}}), .stack_pop_empty(1'b1),
        .random_valid(random_valid[2]), .random_ready(random_ready[2]), .random_slot(random_slot[2*SLOT_BITS +: SLOT_BITS]),
        .random_value(random_value[2*FLOAT_BITS +: FLOAT_BITS])
    );

    // synthesis translate_off
    always @(posedge clk)
        if (!rst && (|unused_stack_push[4:2] || unused_stack_push[0] || |unused_stack_pop[4:2] || unused_stack_pop[0]
                     || unused_random[1] || unused_random[2]))
            $display("ERROR: ray_pipeline: an engine used an interface it has no unit for at %t", $time);
    // synthesis translate_on

endmodule
