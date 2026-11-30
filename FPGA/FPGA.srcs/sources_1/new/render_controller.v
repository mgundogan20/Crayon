`timescale 1ns / 1ps
// Renders one frame per camera_valid pulse. Walks the pixels row by row
// (y outer from 0, x inner from 0, matching FakePGA's decoding), and for each
// pixel runs ray_generator, then path_tracer, then hands the pixel record
// {color, pixel index = y * x_resolution + x} (index in the low bytes, so it is
// sent first) to frame_sender (pixel_valid/pixel_ready). frame_busy is high from the start
// of a frame until its last pixel has been handed over. A frame with a zero
// resolution is ignored. The random generator is reseeded with the camera's
// seed at the start of every frame and advances once per pixel.
module render_controller #(
    parameter integer mat_bytes        = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count    = 16,
    parameter integer tri_bytes        = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count    = (2**11)-1,
    parameter integer node_bytes       = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth   = 12,
    parameter integer light_bytes      = 4+(3*4),                                    // int material_id, float3 V0 of an emissive triangle
    parameter integer max_light_count  = 64,
    parameter integer light_address_bytes = 2,                                 // u16 light count
    parameter integer float_bytes      = 4,                                    // IEEE-754 single
    parameter integer vector_bytes     = 3*4,                                  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,                                    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4,                                    // u32 random seed / random value
    parameter integer color_bytes      = 3*4,                                  // float3 accumulated color
    parameter integer pixel_index_bytes = 4,                                   // u32 pixel index = y * x_resolution + x
    parameter integer pixel_bytes      = 4+(3*4)                               // u32 pixel index, float3 accumulated color
)(
    input  wire                             clk,
    input  wire                             rst,

    // Camera (from camera_register)
    input  wire                             camera_valid,
    input  wire [resolution_bytes*8-1:0]    x_resolution,
    input  wire [resolution_bytes*8-1:0]    y_resolution,
    input  wire [seed_bytes*8-1:0]          seed,
    input  wire [vector_bytes*8-1:0]        camera_origin,
    input  wire [vector_bytes*8-1:0]        camera_forward,
    input  wire [vector_bytes*8-1:0]        camera_right,
    input  wire [vector_bytes*8-1:0]        camera_up,
    input  wire [float_bytes*8-1:0]         angle_step,

    // Scene (from uart_parser)
    input  wire [max_tree_depth-1:0]        root_node,
    input  wire [light_address_bytes*8-1:0] light_count,

    // Scene memory read ports
    output wire [max_tree_depth-1:0]        node_address,
    input  wire [node_bytes*8-1:0]          node_data,
    output wire [$clog2(max_tri_count)-1:0] triangle_address,
    input  wire [tri_bytes*8-1:0]           triangle_data,
    output wire [$clog2(max_mat_count)-1:0] material_address,
    input  wire [mat_bytes*8-1:0]           material_data,
    output wire [$clog2(max_light_count)-1:0] light_address,
    input  wire [light_bytes*8-1:0]         light_data,

    // Finished pixels (to frame_sender)
    output reg  [pixel_bytes*8-1:0]         pixel_data,
    output reg                              pixel_valid,
    input  wire                             pixel_ready,

    output reg                              frame_busy
);

    localparam [2:0] IDLE       = 3'd0;
    localparam [2:0] GENERATE   = 3'd1;
    localparam [2:0] WAIT_RAY   = 3'd2;
    localparam [2:0] WAIT_COLOR = 3'd3;
    localparam [2:0] SEND       = 3'd4;

    reg [2:0]  state;
    reg [resolution_bytes*8-1:0] pixel_x;
    reg [resolution_bytes*8-1:0] pixel_y;
    reg [pixel_index_bytes*8-1:0] pixel_index;  // y * x_resolution + x, counted instead of multiplied
    reg                          ray_start;
    reg                          trace_start;
    reg                          random_advance;

    // ---- random numbers -----------------------------------------------
    wire [seed_bytes*8-1:0] random_value;

    random_generator #(.seed_bytes(seed_bytes)) random_generator(
        .clk(clk),
        .rst(rst),
        .load(state == IDLE && camera_valid),
        .seed(seed),
        .advance(random_advance),
        .value(random_value)
    );

    // ---- primary rays -------------------------------------------------
    wire                      ray_valid;
    wire [vector_bytes*8-1:0] ray_origin;
    wire [vector_bytes*8-1:0] ray_direction;

    ray_generator #(
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .resolution_bytes(resolution_bytes),
        .seed_bytes(seed_bytes)
    ) ray_generator (
        .clk(clk),
        .rst(rst),
        .start(ray_start),
        .pixel_x(pixel_x),
        .pixel_y(pixel_y),
        .x_resolution(x_resolution),
        .y_resolution(y_resolution),
        .camera_origin(camera_origin),
        .camera_forward(camera_forward),
        .camera_right(camera_right),
        .camera_up(camera_up),
        .angle_step(angle_step),
        .random_value(random_value),
        .ray_valid(ray_valid),
        .ray_origin(ray_origin),
        .ray_direction(ray_direction)
    );

    // ---- tracing ------------------------------------------------------
    wire                     trace_done;
    wire [color_bytes*8-1:0] trace_color;

    path_tracer #(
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
        .color_bytes(color_bytes)
    ) path_tracer (
        .clk(clk),
        .rst(rst),
        .start(trace_start),
        .pixel_x(pixel_x),
        .pixel_y(pixel_y),
        .ray_origin(ray_origin),
        .ray_direction(ray_direction),
        .random_value(random_value),
        .root_node(root_node),
        .light_count(light_count),
        .node_address(node_address),
        .node_data(node_data),
        .triangle_address(triangle_address),
        .triangle_data(triangle_data),
        .material_address(material_address),
        .material_data(material_data),
        .light_address(light_address),
        .light_data(light_data),
        .done(trace_done),
        .color(trace_color)
    );

    // ---- pixel loop ---------------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            state          <= IDLE;
            pixel_x        <= 0;
            pixel_y        <= 0;
            pixel_index    <= 0;
            ray_start      <= 1'b0;
            trace_start    <= 1'b0;
            random_advance <= 1'b0;
            pixel_data     <= 0;
            pixel_valid    <= 1'b0;
            frame_busy     <= 1'b0;
        end else begin
            // Start pulses default low; set for one clock below.
            ray_start      <= 1'b0;
            trace_start    <= 1'b0;
            random_advance <= 1'b0;

            case (state)

                IDLE: begin
                    if (camera_valid && x_resolution != 0 && y_resolution != 0) begin
                        pixel_x    <= 0;
                        pixel_y    <= 0;
                        pixel_index <= 0;
                        frame_busy <= 1'b1;
                        state      <= GENERATE;
                    end
                end

                GENERATE: begin
                    ray_start <= 1'b1;
                    state     <= WAIT_RAY;
                end

                WAIT_RAY: begin
                    if (ray_valid) begin
                        trace_start <= 1'b1;
                        state       <= WAIT_COLOR;
                    end
                end

                WAIT_COLOR: begin
                    if (trace_done) begin
                        pixel_data  <= {trace_color, pixel_index};
                        pixel_valid <= 1'b1;
                        state       <= SEND;
                    end
                end

                SEND: begin
                    if (pixel_ready) begin
                        // Handed over on this edge.
                        pixel_valid    <= 1'b0;
                        random_advance <= 1'b1;
                        pixel_index    <= pixel_index + 1'b1;
                        if (pixel_x == x_resolution - 1) begin
                            pixel_x <= 0;
                            if (pixel_y == y_resolution - 1) begin
                                frame_busy <= 1'b0;
                                state      <= IDLE;
                            end else begin
                                pixel_y <= pixel_y + 1'b1;
                                state   <= GENERATE;
                            end
                        end else begin
                            pixel_x <= pixel_x + 1'b1;
                            state   <= GENERATE;
                        end
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
