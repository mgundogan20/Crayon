`timescale 1ns / 1ps
// Traces one primary ray through num_bounces bounces and returns its
// accumulated color, mirroring one work item of 
// Per bounce:
//   - stop if ray_color is zero;
//   - bounce_ray with the hit triangle's material, or material 0 on a miss;
//   - on a hit, a shadow ray to a random light triangle: toLight = V0 - origin,
//     cosine = shading_normal . toLight/|toLight|; if cosine > 0 and any-hit
//     traversal up to 0.999 |toLight| finds nothing,
//     accumulated += ray_color * light emission * cosine.

// Random numbers: a local xorshift32 seeded from random_value;
// done pulses once; color holds until the next start.
module path_tracer #(
    parameter integer mat_bytes        = (3*4)+(3*4)+1,                        // float3 diffuse, float3 emission, byte smoothness
    parameter integer max_mat_count    = 4,
    parameter integer tri_bytes        = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer max_tri_count    = (2**11)-1,
    parameter integer node_bytes       = 4+4+(3*4)+(3*4),                      // int left, right (-1 = leaf, left = triangle index), float3 min, max
    parameter integer max_tree_depth   = 12,
    parameter integer light_bytes      = 2,                                    // u16 triangle index of an emissive triangle
    parameter integer max_light_count  = 64,
    parameter integer light_address_bytes = 2,                                 // u16 light count
    parameter integer float_bytes      = 4,                                    // IEEE-754 single
    parameter integer vector_bytes     = 3*4,                                  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,                                    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4,                                    // u32 random seed / random value
    parameter integer pixel_bytes      = 3*4,                                  // float3 accumulated color
    parameter integer num_bounces      = 3
)(
    input  wire                               clk,
    input  wire                               rst,
    input  wire                               start,
    input  wire [resolution_bytes*8-1:0]      pixel_x,        // unused; kept for debugging
    input  wire [resolution_bytes*8-1:0]      pixel_y,
    input  wire [vector_bytes*8-1:0]          ray_origin,
    input  wire [vector_bytes*8-1:0]          ray_direction,
    input  wire [seed_bytes*8-1:0]            random_value,
    input  wire [max_tree_depth-1:0]          root_node,
    input  wire [light_address_bytes*8-1:0]   light_count,
    output wire [max_tree_depth-1:0]          node_address,
    input  wire [node_bytes*8-1:0]            node_data,
    output wire [$clog2(max_tri_count)-1:0]   triangle_address,
    input  wire [tri_bytes*8-1:0]             triangle_data,
    output reg  [$clog2(max_mat_count)-1:0]   material_address,
    input  wire [mat_bytes*8-1:0]             material_data,
    output reg  [$clog2(max_light_count)-1:0] light_address,
    input  wire [light_bytes*8-1:0]           light_data,
    output reg                                done,
    output reg  [pixel_bytes*8-1:0]           color
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS   = vector_bytes*8;
    localparam integer TRIANGLE_BITS = $clog2(max_tri_count);
    localparam integer LIGHT_BITS    = light_address_bytes*8;
    // Triangle fields: int material id first, then six float3
    localparam integer MATERIAL_ID_BITS = (tri_bytes - 6*vector_bytes)*8;
    localparam integer V0_OFFSET        = MATERIAL_ID_BITS;
    // Material fields: float3 diffuse, float3 emission, byte smoothness
    localparam integer EMISSION_OFFSET  = VECTOR_BITS;

    localparam [FLOAT_BITS-1:0] FAR_DISTANCE    = 32'h501502F9;   // 1e10, first_hit.distance in BounceBVH
    localparam [FLOAT_BITS-1:0] SHADOW_FRACTION = 32'h3F7FBE77;   // 0.999
    localparam [seed_bytes*8-1:0] SEED_SALT     = 32'h9E3779B9;   // decorrelates from ray_generator's stream
    localparam [pixel_bytes*8-1:0] WHITE        = {3{FLOAT_ONE}};

    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    localparam [4:0] IDLE                  = 5'd0;
    localparam [4:0] BOUNCE                = 5'd1;
    localparam [4:0] TRACE_WAIT            = 5'd2;
    localparam [4:0] TRIANGLE_WAIT         = 5'd3;
    localparam [4:0] TRIANGLE_LATCH        = 5'd4;
    localparam [4:0] MATERIAL_WAIT         = 5'd5;
    localparam [4:0] MATERIAL_LATCH        = 5'd6;
    localparam [4:0] SHADE_WAIT            = 5'd7;
    localparam [4:0] LIGHT_WAIT            = 5'd8;
    localparam [4:0] LIGHT_LATCH           = 5'd9;
    localparam [4:0] LIGHT_TRIANGLE_WAIT   = 5'd10;
    localparam [4:0] LIGHT_TRIANGLE_LATCH  = 5'd11;
    localparam [4:0] LIGHT_MATERIAL_WAIT   = 5'd12;
    localparam [4:0] LIGHT_MATERIAL_LATCH  = 5'd13;
    localparam [4:0] SHADOW_ISSUE          = 5'd14;
    localparam [4:0] SHADOW_WAIT           = 5'd15;
    localparam [4:0] SHADOW_TRACE_WAIT     = 5'd16;
    localparam [4:0] NEXT_BOUNCE           = 5'd17;
    localparam [4:0] FINISH                = 5'd18;

    // Shadow ray steps
    localparam [2:0] STEP_TO_LIGHT       = 3'd0;   // V0 - origin
    localparam [2:0] STEP_DISTANCE_SQUARE = 3'd1;
    localparam [2:0] STEP_DISTANCE       = 3'd2;   // sqrt
    localparam [2:0] STEP_INVERSE        = 3'd3;   // 1 / distance
    localparam [2:0] STEP_DIRECTION      = 3'd4;   // toLight / distance
    localparam [2:0] STEP_COSINE         = 3'd5;   // shading normal . direction
    localparam [2:0] STEP_LIMIT          = 3'd6;   // 0.999 distance, then any-hit traversal
    localparam [2:0] STEP_LIGHT_COLOR    = 3'd7;   // ray_color * emission, then * cosine + accumulated

    reg [4:0] state;
    reg [2:0] step;
    reg       adding_light;   // second half of STEP_LIGHT_COLOR

    reg [7:0]             bounce;
    reg                   missed;
    reg [VECTOR_BITS-1:0] origin, direction, ray_color, accumulated;

    reg                     hit;
    reg [FLOAT_BITS-1:0]    hit_distance, hit_u, hit_v;
    reg [TRIANGLE_BITS-1:0] own_triangle_address;
    reg [tri_bytes*8-1:0]   hit_triangle;
    reg [mat_bytes*8-1:0]   hit_material;

    reg [VECTOR_BITS-1:0] light_vertex, light_emission, to_light, light_direction;
    reg [FLOAT_BITS-1:0]  light_distance, scratch, cosine;

    // ---- random numbers -----------------------------------------------------
    reg                     random_advance;
    wire [seed_bytes*8-1:0] random;

    random_generator #(.seed_bytes(seed_bytes)) random_generator (
        .clk(clk), .rst(rst), .load(start && state == IDLE), .seed(random_value ^ SEED_SALT),
        .advance(random_advance), .value(random)
    );

    wire [2*LIGHT_BITS-1:0] light_choice = random[LIGHT_BITS-1:0] * light_count;

    // ---- traversal (closest hit and shadow rays) ----------------------------
    reg                          traversal_start;
    reg                          traversal_any_hit;
    reg  [VECTOR_BITS-1:0]       traversal_origin, traversal_direction;
    reg  [FLOAT_BITS-1:0]        traversal_limit;
    wire                         traversal_done;
    wire                         traversal_hit;
    wire [TRIANGLE_BITS-1:0]     traversal_triangle_address;
    wire [TRIANGLE_BITS-1:0]     traversal_triangle_index;
    wire [FLOAT_BITS-1:0]        traversal_distance;
    wire [FLOAT_BITS-1:0]        traversal_u;
    wire [FLOAT_BITS-1:0]        traversal_v;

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
        .start(traversal_start),
        .any_hit(traversal_any_hit),
        .ray_origin(traversal_origin),
        .ray_direction(traversal_direction),
        .max_distance(traversal_limit),
        .root_node(root_node),
        .node_address(node_address),
        .node_data(node_data),
        .triangle_address(traversal_triangle_address),
        .triangle_data(triangle_data),
        .done(traversal_done),
        .hit(traversal_hit),
        .triangle_index(traversal_triangle_index),
        .distance(traversal_distance),
        .barycentric_u(traversal_u),
        .barycentric_v(traversal_v)
    );

    wire traversal_running = (state == TRACE_WAIT) || (state == SHADOW_TRACE_WAIT);
    assign triangle_address = traversal_running ? traversal_triangle_address : own_triangle_address;

    // ---- shading ------------------------------------------------------------
    reg                    bounce_start;
    wire                   bounce_done;
    wire [VECTOR_BITS-1:0] bounce_origin;
    wire [VECTOR_BITS-1:0] bounce_direction;
    wire [VECTOR_BITS-1:0] bounce_ray_color;
    wire [VECTOR_BITS-1:0] bounce_accumulated_color;
    wire [VECTOR_BITS-1:0] bounce_shading_normal;

    bounce_ray #(
        .mat_bytes(mat_bytes),
        .tri_bytes(tri_bytes),
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .pixel_bytes(pixel_bytes),
        .seed_bytes(seed_bytes)
    ) bounce_ray (
        .clk(clk),
        .rst(rst),
        .start(bounce_start),
        .ray_origin(origin),
        .ray_direction(direction),
        .ray_color(ray_color),
        .accumulated_color(accumulated),
        .hit(hit),
        .distance(hit_distance),
        .barycentric_u(hit_u),
        .barycentric_v(hit_v),
        .triangle(hit_triangle),
        .material(hit_material),
        .random_value(random),
        .done(bounce_done),
        .next_origin(bounce_origin),
        .next_direction(bounce_direction),
        .next_ray_color(bounce_ray_color),
        .next_accumulated_color(bounce_accumulated_color),
        .shading_normal(bounce_shading_normal)
    );

    // ---- shadow-ray arithmetic ----------------------------------------------
    reg                    vector_start;
    reg  [2:0]             vector_operation;
    reg  [VECTOR_BITS-1:0] vector_a, vector_b, vector_c;
    wire                   vector_done;
    wire [VECTOR_BITS-1:0] vector_result;

    vector_unit #(.float_bytes(float_bytes), .vector_bytes(vector_bytes)) vector_unit (
        .clk(clk), .rst(rst), .start(vector_start), .operation(vector_operation),
        .operand_a(vector_a), .operand_b(vector_b), .operand_c(vector_c),
        .done(vector_done), .result(vector_result)
    );

    reg                   divide_start;
    reg  [FLOAT_BITS-1:0] divide_denominator;
    wire                  divide_done;
    wire [FLOAT_BITS-1:0] divide_result;

    float_divide divider (
        .aclk(clk),
        .s_axis_a_tvalid(divide_start), .s_axis_a_tdata(FLOAT_ONE),
        .s_axis_b_tvalid(divide_start), .s_axis_b_tdata(divide_denominator),
        .m_axis_result_tvalid(divide_done), .m_axis_result_tdata(divide_result)
    );

    reg                   square_root_start;
    reg  [FLOAT_BITS-1:0] square_root_operand;
    wire                  square_root_done;
    wire [FLOAT_BITS-1:0] square_root_result;

    float_square_root square_root (
        .aclk(clk),
        .s_axis_a_tvalid(square_root_start), .s_axis_a_tdata(square_root_operand),
        .m_axis_result_tvalid(square_root_done), .m_axis_result_tdata(square_root_result)
    );

    wire [FLOAT_BITS-1:0] scalar_result = vector_x(vector_result);

    task issue(input [2:0] operation, input [VECTOR_BITS-1:0] first,
               input [VECTOR_BITS-1:0] second, input [VECTOR_BITS-1:0] third);
        begin
            vector_start     <= 1'b1;
            vector_operation <= operation;
            vector_a         <= first;
            vector_b         <= second;
            vector_c         <= third;
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            state                <= IDLE;
            step                 <= STEP_TO_LIGHT;
            adding_light         <= 1'b0;
            done                 <= 1'b0;
            color                <= 0;
            bounce               <= 0;
            missed               <= 1'b0;
            origin               <= 0;
            direction            <= 0;
            ray_color            <= 0;
            accumulated          <= 0;
            hit                  <= 1'b0;
            hit_distance         <= 0;
            hit_u                <= 0;
            hit_v                <= 0;
            own_triangle_address <= 0;
            hit_triangle         <= 0;
            hit_material         <= 0;
            material_address     <= 0;
            light_address        <= 0;
            light_vertex         <= 0;
            light_emission       <= 0;
            to_light             <= 0;
            light_direction      <= 0;
            light_distance       <= 0;
            scratch              <= 0;
            cosine               <= 0;
            random_advance       <= 1'b0;
            traversal_start      <= 1'b0;
            traversal_any_hit    <= 1'b0;
            traversal_origin     <= 0;
            traversal_direction  <= 0;
            traversal_limit      <= 0;
            bounce_start         <= 1'b0;
            vector_start         <= 1'b0;
            vector_operation     <= ADD;
            vector_a             <= 0;
            vector_b             <= 0;
            vector_c             <= 0;
            divide_start         <= 1'b0;
            divide_denominator   <= 0;
            square_root_start    <= 1'b0;
            square_root_operand  <= 0;
        end else begin
            done              <= 1'b0;
            random_advance    <= 1'b0;
            traversal_start   <= 1'b0;
            bounce_start      <= 1'b0;
            vector_start      <= 1'b0;
            divide_start      <= 1'b0;
            square_root_start <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin   // random_generator loads its seed on this edge
                        origin      <= ray_origin;
                        direction   <= ray_direction;
                        ray_color   <= WHITE;
                        accumulated <= 0;
                        bounce      <= 0;
                        missed      <= 1'b0;
                        state       <= BOUNCE;
                    end
                end

                // ---- closest hit ------------------------------------------------
                BOUNCE: begin
                    if (bounce == num_bounces || vector_is_zero(ray_color))
                        state <= FINISH;
                    else if (missed) begin
                        hit              <= 1'b0;
                        material_address <= 0;   // background
                        state            <= MATERIAL_WAIT;
                    end else begin
                        traversal_start     <= 1'b1;
                        traversal_any_hit   <= 1'b0;
                        traversal_origin    <= origin;
                        traversal_direction <= direction;
                        traversal_limit     <= FAR_DISTANCE;
                        state               <= TRACE_WAIT;
                    end
                end

                TRACE_WAIT: begin
                    if (traversal_done) begin
                        hit          <= traversal_hit;
                        hit_distance <= traversal_distance;
                        hit_u        <= traversal_u;
                        hit_v        <= traversal_v;
                        if (traversal_hit) begin
                            own_triangle_address <= traversal_triangle_index;
                            state                <= TRIANGLE_WAIT;
                        end else begin
                            missed           <= 1'b1;
                            material_address <= 0;   // background
                            state            <= MATERIAL_WAIT;
                        end
                    end
                end

                TRIANGLE_WAIT: state <= TRIANGLE_LATCH;

                TRIANGLE_LATCH: begin
                    hit_triangle     <= triangle_data;
                    material_address <= triangle_data[0 +: MATERIAL_ID_BITS];
                    state            <= MATERIAL_WAIT;
                end

                MATERIAL_WAIT: state <= MATERIAL_LATCH;

                MATERIAL_LATCH: begin
                    hit_material   <= material_data;
                    bounce_start   <= 1'b1;   // takes the current random value
                    random_advance <= 1'b1;
                    state          <= SHADE_WAIT;
                end

                SHADE_WAIT: begin
                    if (bounce_done) begin
                        origin      <= bounce_origin;
                        direction   <= bounce_direction;
                        ray_color   <= bounce_ray_color;
                        accumulated <= bounce_accumulated_color;
                        if (hit && light_count != 0 && !vector_is_zero(bounce_ray_color)) begin
                            light_address  <= light_choice[2*LIGHT_BITS-1 -: LIGHT_BITS];
                            random_advance <= 1'b1;
                            state          <= LIGHT_WAIT;
                        end else
                            state <= NEXT_BOUNCE;
                    end
                end

                // ---- shadow ray: fetch the light ----------------------------------
                LIGHT_WAIT: state <= LIGHT_LATCH;

                LIGHT_LATCH: begin
                    own_triangle_address <= light_data[TRIANGLE_BITS-1:0];
                    state                <= LIGHT_TRIANGLE_WAIT;
                end

                LIGHT_TRIANGLE_WAIT: state <= LIGHT_TRIANGLE_LATCH;

                LIGHT_TRIANGLE_LATCH: begin
                    light_vertex     <= triangle_data[V0_OFFSET +: VECTOR_BITS];
                    material_address <= triangle_data[0 +: MATERIAL_ID_BITS];
                    state            <= LIGHT_MATERIAL_WAIT;
                end

                LIGHT_MATERIAL_WAIT: state <= LIGHT_MATERIAL_LATCH;

                LIGHT_MATERIAL_LATCH: begin
                    light_emission <= material_data[EMISSION_OFFSET +: VECTOR_BITS];
                    step           <= STEP_TO_LIGHT;
                    adding_light   <= 1'b0;
                    state          <= SHADOW_ISSUE;
                end

                // ---- shadow ray: arithmetic ---------------------------------------
                SHADOW_ISSUE: begin
                    state <= SHADOW_WAIT;
                    case (step)
                        STEP_TO_LIGHT:        issue(SUBTRACT, light_vertex, origin, 0);
                        STEP_DISTANCE_SQUARE: issue(DOT, to_light, to_light, 0);
                        STEP_DISTANCE: begin
                            square_root_start   <= 1'b1;
                            square_root_operand <= scalar_result;
                        end
                        STEP_INVERSE: begin
                            divide_start       <= 1'b1;
                            divide_denominator <= light_distance;
                        end
                        STEP_DIRECTION:       issue(MULTIPLY, to_light, broadcast(scratch), 0);
                        STEP_COSINE:          issue(DOT, bounce_shading_normal, light_direction, 0);
                        STEP_LIMIT:           issue(MULTIPLY, broadcast(light_distance), broadcast(SHADOW_FRACTION), 0);
                        default: begin        // STEP_LIGHT_COLOR
                            if (adding_light)
                                issue(MULTIPLY_ADD, vector_result, broadcast(cosine), accumulated);
                            else
                                issue(MULTIPLY, ray_color, light_emission, 0);
                        end
                    endcase
                end

                SHADOW_WAIT: begin
                    if (vector_done || divide_done || square_root_done) begin
                        step  <= step + 1'b1;
                        state <= SHADOW_ISSUE;
                        case (step)
                            STEP_TO_LIGHT:   to_light        <= vector_result;
                            STEP_DISTANCE:   light_distance  <= square_root_result;
                            STEP_INVERSE:    scratch         <= divide_result;
                            STEP_DIRECTION:  light_direction <= vector_result;
                            STEP_COSINE: begin
                                cosine <= scalar_result;
                                if (!float_is_positive(scalar_result))
                                    state <= NEXT_BOUNCE;   // light is behind the surface
                            end
                            STEP_LIMIT: begin
                                traversal_start     <= 1'b1;
                                traversal_any_hit   <= 1'b1;
                                traversal_origin    <= origin;
                                traversal_direction <= light_direction;
                                traversal_limit     <= scalar_result;
                                state               <= SHADOW_TRACE_WAIT;
                            end
                            STEP_LIGHT_COLOR: begin
                                if (adding_light) begin
                                    accumulated <= vector_result;
                                    state       <= NEXT_BOUNCE;
                                end else begin
                                    adding_light <= 1'b1;
                                    step         <= STEP_LIGHT_COLOR;
                                end
                            end
                            default: ;   // result stays in vector_result for the next step
                        endcase
                    end
                end

                SHADOW_TRACE_WAIT: begin
                    if (traversal_done) begin
                        step  <= STEP_LIGHT_COLOR;
                        state <= traversal_hit ? NEXT_BOUNCE : SHADOW_ISSUE;   // blocked: no light
                    end
                end

                NEXT_BOUNCE: begin
                    bounce <= bounce + 1'b1;
                    state  <= BOUNCE;
                end

                FINISH: begin
                    color <= accumulated;
                    done  <= 1'b1;
                    state <= IDLE;
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
