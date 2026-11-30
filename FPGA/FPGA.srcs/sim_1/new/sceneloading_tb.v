`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 11/26/2026 03:56:53 PM
// Design Name:
// Module Name: sceneloading_tb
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

// Loads an arbitrary full-capacity scene into `top` over its uart_rx pin and
// spot-checks the scene memories hierarchically. Then loads a small valid
// scene (a floor, a ceiling light, sky = material 0 with zero diffuse), sends
// one render command and checks the returned frame for plausibility: rays that
// look up miss everything and must return exactly the sky emission; rays that
// look down hit the lit floor and must be finite, positive and not the sky.
// Every size/width below is a parameter mirroring top.v's own parameter list
// and is passed straight through to the `top` instance.

module sceneloading_tb #(
    parameter integer mat_bytes          = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count      = 4,
    parameter integer tri_bytes          = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count      = (2**11)-1,
    parameter integer node_bytes         = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth     = 12,
    parameter integer light_bytes        = 4+(3*4),                                    // int material_id, float3 V0 of an emissive triangle
    parameter integer max_light_count    = 64,
    parameter integer float_bytes        = 4,                                    // IEEE-754 single
    parameter integer vector_bytes       = 3*4,                                  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes   = 2,                                    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes         = 4,                                    // u32 random seed / random value
    parameter integer camera_bytes       = 2+2+4+(4*3*4)+4,                      // u16 x_resolution, y_resolution, u32 seed, float3 origin, forward, right, up, float angle_step
    parameter integer color_bytes        = 3*4,                                  // float3 accumulated color
    parameter integer pixel_index_bytes  = 4,                                    // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes        = 4+(3*4),                              // u32 pixel index, float3 accumulated color
    parameter integer CLK_HZ             = 100_000_000,
    parameter integer BAUD               = 10_000_000,
    parameter integer mat_address_bytes  = 1,
    parameter integer tri_address_bytes  = 2,
    parameter integer node_address_bytes = 2,
    parameter integer light_address_bytes = 2
)(

    );

    // ------------------------------------------------------------------
    // Clock / reset
    // ------------------------------------------------------------------
    reg clk = 1'b0;
    always #5 clk = ~clk;   // 100MHz

    reg rst;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    reg  tb_tx_line;    // drives dut.uart_rx
    wire tb_rx_line;    // senses dut.uart_tx
    wire load_done_sig;
    wire frame_busy_sig;

    top #(
        .mat_bytes(mat_bytes),
        .max_mat_count(max_mat_count),
        .tri_bytes(tri_bytes),
        .max_tri_count(max_tri_count),
        .node_bytes(node_bytes),
        .max_tree_depth(max_tree_depth),
        .light_bytes(light_bytes),
        .max_light_count(max_light_count),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .resolution_bytes(resolution_bytes),
        .seed_bytes(seed_bytes),
        .camera_bytes(camera_bytes),
        .color_bytes(color_bytes),
        .pixel_index_bytes(pixel_index_bytes),
        .pixel_bytes(pixel_bytes),
        .CLK_HZ(CLK_HZ),
        .BAUD(BAUD),
        .mat_address_bytes(mat_address_bytes),
        .tri_address_bytes(tri_address_bytes),
        .node_address_bytes(node_address_bytes),
        .light_address_bytes(light_address_bytes)
    ) dut (
        .clk(clk),
        .rst(rst),
        .uart_rx(tb_tx_line),
        .uart_tx(tb_rx_line),
        .load_done(load_done_sig),
        .frame_busy(frame_busy_sig)
    );

    // ------------------------------------------------------------------
    // Protocol constants (from uart_parser.v)
    // ------------------------------------------------------------------
    localparam [7:0] SYNC       = 8'hA5;
    localparam [7:0] CMD_LOAD   = 8'h5A;
    localparam [7:0] CMD_RENDER = 8'h5E;
    localparam [7:0] CMD_UNUSED = 8'h5B;   // was "fetch node"; must now be ignored

    // Number of records this test loads: fill every memory to its actual
    // capacity. MAX_NODES mirrors bvh_mem.v's own capacity formula.
    localparam integer MAX_NODES       = (2**max_tree_depth)-1;
    localparam integer TEST_NODE_COUNT = MAX_NODES;
    localparam integer TEST_TRI_COUNT  = max_tri_count;
    localparam integer TEST_MAT_COUNT  = max_mat_count;
    localparam integer TEST_LIGHT_COUNT = max_light_count;

    // Frame this test renders
    localparam integer TEST_X_RESOLUTION = 16;
    localparam integer TEST_Y_RESOLUTION = 9;
    localparam integer TEST_PIXEL_COUNT  = TEST_X_RESOLUTION * TEST_Y_RESOLUTION;

    localparam integer CLKS_PER_BIT = CLK_HZ / BAUD;
    localparam integer BIT_TIME_NS  = CLKS_PER_BIT * 10;

    // ------------------------------------------------------------------
    // Bit-level UART tasks
    // ------------------------------------------------------------------
    task send_byte(input [7:0] data);
        integer i;
        begin
            tb_tx_line = 1'b0;              // start bit
            #BIT_TIME_NS;
            for (i = 0; i < 8; i = i + 1) begin
                tb_tx_line = data[i];        // LSB first
                #BIT_TIME_NS;
            end
            tb_tx_line = 1'b1;               // stop bit
            #BIT_TIME_NS;
        end
    endtask

    // Sends the low 8*n bits of v, LE, as n bytes.
    task send_nbytes(input integer n, input [31:0] v);
        integer k;
        begin
            for (k = 0; k < n; k = k + 1)
                send_byte(v[8*k +: 8]);
        end
    endtask

    // Background receiver: listens on tb_rx_line continuously from time 0 and
    // queues bytes as they arrive, decoupled from when the test asks for them.
    localparam integer RX_QUEUE_SIZE = 4096;
    reg [7:0] rx_queue [0:RX_QUEUE_SIZE-1];
    integer   rx_write_ptr;
    integer   rx_read_ptr;
    integer   rx_bit_index;
    reg [7:0] rx_byte_temporary;

    initial begin
        rx_write_ptr = 0;
        rx_read_ptr  = 0;
        forever begin
            @(negedge tb_rx_line);                  // start bit begins
            #(BIT_TIME_NS + BIT_TIME_NS / 2);       // move to middle of bit 0
            for (rx_bit_index = 0; rx_bit_index < 8; rx_bit_index = rx_bit_index + 1) begin
                rx_byte_temporary[rx_bit_index] = tb_rx_line;   // LSB first
                #BIT_TIME_NS;
            end
            rx_queue[rx_write_ptr] = rx_byte_temporary;
            rx_write_ptr = rx_write_ptr + 1;
        end
    end

    task recv_byte(output [7:0] b);
        begin
            rx_read_ptr = rx_read_ptr + 1;
            while (rx_write_ptr < rx_read_ptr)
                @(rx_write_ptr);
            b = rx_queue[rx_read_ptr - 1];
        end
    endtask

    // ------------------------------------------------------------------
    // Record senders (packed value -> byte stream, LSB byte first)
    // ------------------------------------------------------------------
    task send_node_record(input [node_bytes*8-1:0] value);
        integer k;
        begin
            for (k = 0; k < node_bytes; k = k + 1)
                send_byte(value[8*k +: 8]);
        end
    endtask

    task send_tri_record(input [tri_bytes*8-1:0] value);
        integer k;
        begin
            for (k = 0; k < tri_bytes; k = k + 1)
                send_byte(value[8*k +: 8]);
        end
    endtask

    task send_mat_record(input [mat_bytes*8-1:0] value);
        integer k;
        begin
            for (k = 0; k < mat_bytes; k = k + 1)
                send_byte(value[8*k +: 8]);
        end
    endtask

    task send_camera_record(input [camera_bytes*8-1:0] value);
        integer k;
        begin
            for (k = 0; k < camera_bytes; k = k + 1)
                send_byte(value[8*k +: 8]);
        end
    endtask

    task send_light_record(input [light_bytes*8-1:0] value);
        integer k;
        begin
            for (k = 0; k < light_bytes; k = k + 1)
                send_byte(value[8*k +: 8]);
        end
    endtask

    // ------------------------------------------------------------------
    // Checks
    // ------------------------------------------------------------------
    `include "float_conversions.vh"

    integer pass_count, fail_count;

    localparam integer MAX_RECORD_BYTES =
        (tri_bytes > node_bytes) ? ((tri_bytes  > mat_bytes) ? tri_bytes  : mat_bytes)
                                  : ((node_bytes > mat_bytes) ? node_bytes : mat_bytes);
    localparam integer MAX_RECORD_BITS = MAX_RECORD_BYTES*8;

    // Compares a value read straight out of the DUT against the expected one
    task check_value(input [8*24-1:0] label, input [MAX_RECORD_BITS-1:0] expected,
                     input [MAX_RECORD_BITS-1:0] actual);
        begin
            if (actual === expected) begin
                $display("%s: OK", label);
                pass_count = pass_count + 1;
            end else begin
                $display("%s: MISMATCH", label);
                $display("  expected: %h", expected);
                $display("  actual:   %h", actual);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // Receives one pixel record <I3f> from uart_tx: index first, then the color
    task receive_pixel(output [pixel_index_bytes*8-1:0] index, output [color_bytes*8-1:0] color);
        integer k;
        reg [7:0] received_byte;
        reg [pixel_bytes*8-1:0] record;
        begin
            for (k = 0; k < pixel_bytes; k = k + 1) begin
                recv_byte(received_byte);
                record[8*k +: 8] = received_byte;
            end
            index = record[0 +: pixel_index_bytes*8];
            color = record[pixel_index_bytes*8 +: color_bytes*8];
        end
    endtask

    task check_pixel_condition(input integer x, input integer y, input [8*24-1:0] what,
                               input condition, input [color_bytes*8-1:0] received);
        begin
            if (condition)
                pass_count = pass_count + 1;
            else begin
                $display("pixel(%0d,%0d): not %0s: %f %f %f", x, y, what,
                         single_to_real(received[0 +: 32]), single_to_real(received[32 +: 32]),
                         single_to_real(received[64 +: 32]));
                fail_count = fail_count + 1;
            end
        end
    endtask

    // 0 < value < 100
    function plausible(input [31:0] value);
        plausible = !value[31] && value[30:0] != 0 && single_to_real(value) < 100.0;
    endfunction

    // ------------------------------------------------------------------
    // Float32 bit patterns for 0.0 .. 9.0 (the only values this test needs)
    // ------------------------------------------------------------------
    function [31:0] f32(input integer n);
        begin
            case (n)
                0: f32 = 32'h00000000;
                1: f32 = 32'h3F800000;
                2: f32 = 32'h40000000;
                3: f32 = 32'h40400000;
                4: f32 = 32'h40800000;
                5: f32 = 32'h40A00000;
                6: f32 = 32'h40C00000;
                7: f32 = 32'h40E00000;
                8: f32 = 32'h41000000;
                9: f32 = 32'h41100000;
                default: f32 = 32'h00000000;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // Arbitrary scene and camera
    // ------------------------------------------------------------------
    reg [node_bytes*8-1:0] node_value     [0:TEST_NODE_COUNT-1];
    reg [tri_bytes*8-1:0]  triangle_value [0:TEST_TRI_COUNT-1];
    reg [mat_bytes*8-1:0]  material_value [0:TEST_MAT_COUNT-1];
    reg [light_bytes*8-1:0] light_value   [0:TEST_LIGHT_COUNT-1];

    // Valid scene for the render: floor (y = 0) and a light above it (y = 4)
    localparam integer SCENE_NODE_COUNT     = 7;
    localparam integer SCENE_TRIANGLE_COUNT = 4;
    localparam integer SCENE_MATERIAL_COUNT = 3;
    localparam integer SCENE_LIGHT_COUNT    = 2;
    reg [node_bytes*8-1:0] scene_node     [0:SCENE_NODE_COUNT-1];
    reg [tri_bytes*8-1:0]  scene_triangle [0:SCENE_TRIANGLE_COUNT-1];
    reg [mat_bytes*8-1:0]  scene_material [0:SCENE_MATERIAL_COUNT-1];
    reg [light_bytes*8-1:0] scene_light   [0:SCENE_LIGHT_COUNT-1];
    reg [color_bytes*8-1:0] sky;
    reg [color_bytes*8-1:0] received_pixel;
    reg [pixel_index_bytes*8-1:0] received_index;
    integer index_mismatches;
    integer floor_pixels, sky_pixels;

    function [node_bytes*8-1:0] make_node(input integer left, input integer right,
                                          input [vector_bytes*8-1:0] minimum,
                                          input [vector_bytes*8-1:0] maximum);
        make_node = {maximum, minimum, right[31:0], left[31:0]};
    endfunction

    function [tri_bytes*8-1:0] make_triangle(input integer material_id, input [vector_bytes*8-1:0] vertex,
                                             input [vector_bytes*8-1:0] edge1, input [vector_bytes*8-1:0] edge2,
                                             input [vector_bytes*8-1:0] normal);
        make_triangle = {normal, normal, normal, edge2, edge1, vertex, material_id[31:0]};
    endfunction

    localparam [seed_bytes*8-1:0] TEST_SEED = 32'h12345678;
    reg [vector_bytes*8-1:0]  camera_origin;
    reg [vector_bytes*8-1:0]  camera_forward;
    reg [vector_bytes*8-1:0]  camera_right;
    reg [vector_bytes*8-1:0]  camera_up;
    reg [float_bytes*8-1:0]   angle_step;
    reg [camera_bytes*8-1:0]  camera_record;

    reg [8*24-1:0] label;
    integer i, j, x, y;
    integer checks [0:2];
    integer bytes_before_wait;

    // ------------------------------------------------------------------
    // Main test
    // ------------------------------------------------------------------
    initial begin
        pass_count = 0;
        fail_count = 0;
        tb_tx_line = 1'b1;   // idle high
        rst        = 1'b1;

        repeat (5) @(posedge clk);
        rst = 1'b0;
        repeat (5) @(posedge clk);

        // node i = {left=10i, right=(odd i: -1 leaf, even i: 10i+1),
        // min=(i,2i,3i), max=(i+1,2i+1,3i+1)}
        for (i = 0; i < TEST_NODE_COUNT; i = i + 1) begin
            node_value[i] = {f32(3*i+1), f32(2*i+1), f32(1*i+1),
                             f32(3*i), f32(2*i), f32(1*i),
                             (i % 2) ? -1 : 10*i+1, 10*i};
        end

        // tri i = {material_id=i, V0=(i,2i,3i), E1=(4i,5i,6i), E2=(7i,8i,9i),
        // N1=(0,0,1), N2=(0,1,0), N3=(1,0,0)}
        for (i = 0; i < TEST_TRI_COUNT; i = i + 1) begin
            triangle_value[i] = {f32(0), f32(0), f32(1),
                                 f32(0), f32(1), f32(0),
                                 f32(1), f32(0), f32(0),
                                 f32(9*i), f32(8*i), f32(7*i),
                                 f32(6*i), f32(5*i), f32(4*i),
                                 f32(3*i), f32(2*i), f32(1*i),
                                 i};
        end

        // mat i = {diffuse=(i,i,i), emission=(2i,2i,2i), smoothness=i}
        for (i = 0; i < TEST_MAT_COUNT; i = i + 1) begin
            material_value[i] = {i[7:0],
                                 f32(2*i), f32(2*i), f32(2*i),
                                 f32(1*i), f32(1*i), f32(1*i)};
        end

        // light i = {material_id = i, V0 = (i, i+1, i+2) mod 10}
        for (i = 0; i < TEST_LIGHT_COUNT; i = i + 1)
            light_value[i] = {f32((i+2) % 10), f32((i+1) % 10), f32(i % 10), i[31:0]};

        // ---- LOAD ------------------------------------------------------
        send_byte(SYNC);
        send_byte(CMD_LOAD);
        send_nbytes(node_address_bytes, TEST_NODE_COUNT);
        send_nbytes(tri_address_bytes,  TEST_TRI_COUNT);
        send_nbytes(mat_address_bytes,  TEST_MAT_COUNT);
        send_nbytes(light_address_bytes, TEST_LIGHT_COUNT);
        for (i = 0; i < TEST_NODE_COUNT; i = i + 1) send_node_record(node_value[i]);
        for (i = 0; i < TEST_TRI_COUNT;  i = i + 1) send_tri_record(triangle_value[i]);
        for (i = 0; i < TEST_MAT_COUNT;  i = i + 1) send_mat_record(material_value[i]);
        for (i = 0; i < TEST_LIGHT_COUNT; i = i + 1) send_light_record(light_value[i]);
        repeat (10) @(posedge clk);

        // Spot-check first/middle/last of each memory, read hierarchically
        checks[0] = 0; checks[1] = TEST_NODE_COUNT/2; checks[2] = TEST_NODE_COUNT-1;
        for (j = 0; j < 3; j = j + 1) begin
            i = checks[j];
            $sformat(label, "node[%0d]", i);
            check_value(label, node_value[i], dut.scene_memory.bvh_mem.memory[i]);
        end
        checks[0] = 0; checks[1] = TEST_TRI_COUNT/2; checks[2] = TEST_TRI_COUNT-1;
        for (j = 0; j < 3; j = j + 1) begin
            i = checks[j];
            $sformat(label, "tri[%0d]", i);
            check_value(label, triangle_value[i], dut.scene_memory.tri_mem.memory[i]);
        end
        checks[0] = 0; checks[1] = TEST_MAT_COUNT/2; checks[2] = TEST_MAT_COUNT-1;
        for (j = 0; j < 3; j = j + 1) begin
            i = checks[j];
            $sformat(label, "mat[%0d]", i);
            check_value(label, material_value[i], dut.scene_memory.mat_mem.memory[i]);
        end
        checks[0] = 0; checks[1] = TEST_LIGHT_COUNT/2; checks[2] = TEST_LIGHT_COUNT-1;
        for (j = 0; j < 3; j = j + 1) begin
            i = checks[j];
            $sformat(label, "light[%0d]", i);
            check_value(label, light_value[i], dut.scene_memory.light_mem.memory[i]);
        end
        check_value("scene light count", TEST_LIGHT_COUNT, dut.uart_parser.scene_light_count);
        check_value("root node", TEST_NODE_COUNT-1, dut.root_node);

        // ---- an old fetch command must be ignored ------------------------
        send_byte(SYNC);
        send_byte(CMD_UNUSED);
        send_nbytes(2, 0);

        // ---- LOAD the valid scene ----------------------------------------
        // Triangles: 0, 1 floor x in [-20, 20], z in [0, 20]; 2, 3 light x in [-1, 1], z in [4, 6]
        scene_triangle[0] = make_triangle(1, vector_bits(-20, 0, 0), vector_bits(40, 0, 0),
                                          vector_bits(0, 0, 20), vector_bits(0, 1, 0));
        scene_triangle[1] = make_triangle(1, vector_bits(20, 0, 20), vector_bits(-40, 0, 0),
                                          vector_bits(0, 0, -20), vector_bits(0, 1, 0));
        scene_triangle[2] = make_triangle(2, vector_bits(-1, 4, 4), vector_bits(2, 0, 0),
                                          vector_bits(0, 0, 2), vector_bits(0, -1, 0));
        scene_triangle[3] = make_triangle(2, vector_bits(1, 4, 6), vector_bits(-2, 0, 0),
                                          vector_bits(0, 0, -2), vector_bits(0, -1, 0));
        // Leaves first, root last, like BVH.cs
        scene_node[0] = make_node(0, -1, vector_bits(-20, 0, 0), vector_bits(20, 0, 20));
        scene_node[1] = make_node(1, -1, vector_bits(-20, 0, 0), vector_bits(20, 0, 20));
        scene_node[2] = make_node(2, -1, vector_bits(-1, 4, 4),  vector_bits(1, 4, 6));
        scene_node[3] = make_node(3, -1, vector_bits(-1, 4, 4),  vector_bits(1, 4, 6));
        scene_node[4] = make_node(0, 1,  vector_bits(-20, 0, 0), vector_bits(20, 0, 20));
        scene_node[5] = make_node(2, 3,  vector_bits(-1, 4, 4),  vector_bits(1, 4, 6));
        scene_node[6] = make_node(4, 5,  vector_bits(-20, 0, 0), vector_bits(20, 4, 20));
        // Materials {smoothness, emission, diffuse}: 0 sky, 1 floor, 2 light
        sky = vector_bits(0.5, 0.6, 0.7);
        scene_material[0] = {8'd0,  sky,                 vector_bits(0, 0, 0)};
        scene_material[1] = {8'd0,  vector_bits(0, 0, 0), vector_bits(0.5, 0.5, 0.5)};
        scene_material[2] = {8'd0,  vector_bits(5, 5, 5), vector_bits(0, 0, 0)};
        // Lights {V0, material_id}: the two ceiling triangles 2 and 3
        scene_light[0] = {vector_bits(-1, 4, 4), 32'd2};
        scene_light[1] = {vector_bits(1, 4, 6),  32'd2};

        send_byte(SYNC);
        send_byte(CMD_LOAD);
        send_nbytes(node_address_bytes,  SCENE_NODE_COUNT);
        send_nbytes(tri_address_bytes,   SCENE_TRIANGLE_COUNT);
        send_nbytes(mat_address_bytes,   SCENE_MATERIAL_COUNT);
        send_nbytes(light_address_bytes, SCENE_LIGHT_COUNT);
        for (i = 0; i < SCENE_NODE_COUNT;     i = i + 1) send_node_record(scene_node[i]);
        for (i = 0; i < SCENE_TRIANGLE_COUNT; i = i + 1) send_tri_record(scene_triangle[i]);
        for (i = 0; i < SCENE_MATERIAL_COUNT; i = i + 1) send_mat_record(scene_material[i]);
        for (i = 0; i < SCENE_LIGHT_COUNT;    i = i + 1) send_light_record(scene_light[i]);
        repeat (10) @(posedge clk);
        check_value("valid scene root node", SCENE_NODE_COUNT-1, dut.root_node);
        check_value("valid scene light[1]", scene_light[1], dut.scene_memory.light_mem.memory[1]);

        // ---- RENDER ----------------------------------------------------
        // Camera at (0, 1, 0) looking along +z with a 60 degree vertical field of view
        camera_origin  = vector_bits(0, 1, 0);
        camera_forward = vector_bits(0, 0, 1);
        camera_right   = vector_bits(1, 0, 0);
        camera_up      = vector_bits(0, 1, 0);
        angle_step     = float_bits((3.14159265 * 60 / 180) / TEST_Y_RESOLUTION);
        camera_record  = {angle_step, camera_up, camera_right, camera_forward, camera_origin,
                          TEST_SEED, TEST_Y_RESOLUTION[resolution_bytes*8-1:0], TEST_X_RESOLUTION[resolution_bytes*8-1:0]};

        send_byte(SYNC);
        send_byte(CMD_RENDER);
        send_camera_record(camera_record);

        // Pixels arrive row-major from y = 0. Rows below the centre (y < 4) look
        // down at the floor; rows above it (y > 4) look up past the light into
        // the sky. Row 4 is horizontal and may go either way.
        floor_pixels     = 0;
        sky_pixels       = 0;
        index_mismatches = 0;
        for (y = 0; y < TEST_Y_RESOLUTION; y = y + 1) begin
            for (x = 0; x < TEST_X_RESOLUTION; x = x + 1) begin
                receive_pixel(received_index, received_pixel);
                // The old path sends pixels in order, so the index must be y * width + x
                if (received_index !== y * TEST_X_RESOLUTION + x) begin
                    $display("pixel(%0d,%0d): index %0d", x, y, received_index);
                    index_mismatches = index_mismatches + 1;
                end
                if (y > TEST_Y_RESOLUTION/2) begin
                    check_pixel_condition(x, y, "sky", received_pixel === sky, received_pixel);
                    sky_pixels = sky_pixels + 1;
                end else if (y < TEST_Y_RESOLUTION/2) begin
                    check_pixel_condition(x, y, "lit floor",
                        plausible(received_pixel[0 +: 32]) && plausible(received_pixel[32 +: 32])
                        && plausible(received_pixel[64 +: 32]) && received_pixel !== sky, received_pixel);
                    floor_pixels = floor_pixels + 1;
                end
            end
        end
        $display("frame: %0d sky and %0d floor pixels checked", sky_pixels, floor_pixels);
        $display("frame: %0d pixels received", TEST_PIXEL_COUNT);
        check_value("pixel index mismatches", 0, index_mismatches);

        // Camera fields as decoded by camera_register
        check_value("camera x_resolution", TEST_X_RESOLUTION, dut.camera_register.x_resolution);
        check_value("camera y_resolution", TEST_Y_RESOLUTION, dut.camera_register.y_resolution);
        check_value("camera seed",         TEST_SEED,         dut.camera_register.seed);
        check_value("camera origin",       camera_origin,     dut.camera_register.camera_origin);
        check_value("camera forward",      camera_forward,    dut.camera_register.camera_forward);
        check_value("camera right",        camera_right,      dut.camera_register.camera_right);
        check_value("camera up",           camera_up,         dut.camera_register.camera_up);
        check_value("camera angle_step",   angle_step,        dut.camera_register.angle_step);

        // Nothing more is sent after the frame, and the frame is over
        bytes_before_wait = rx_write_ptr;
        #(BIT_TIME_NS * 100);
        check_value("no extra bytes", bytes_before_wait, rx_write_ptr);
        check_value("frame_busy low", 0, frame_busy_sig);

        $display("");
        $display("%0d/%0d checks passed", pass_count, pass_count + fail_count);
        if (fail_count == 0)
            $display("ALL TESTS PASSED");
        else
            $display("TESTS FAILED");

        $finish;
    end

    // ------------------------------------------------------------------
    // Watchdog
    // ------------------------------------------------------------------
    initial begin
        #2_000_000_000;   // 2 s; expected runtime is ~200 ms, dominated by the full-capacity LOAD
        $display("TIMEOUT: testbench did not finish in time");
        $finish;
    end

endmodule
