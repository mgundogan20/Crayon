`timescale 1ns / 1ps
//   accumulated_color += ray_color * emission;  ray_color *= diffuse
//   position       = o + t d
//   face normal    = normalize(E1 x E2)
//   shading_normal = normalize((1-u-v) N1 + u N2 + v N3)   (Unity's N0..N2)
//   next_origin    = position + face normal * 1e-4
//   next_direction = perturb(d - 2 (d.n) n, cos((pi/256)(255 - smoothness)))
// Inputs are latched on start; done pulses once and outputs hold until the
// next start.
module bounce_ray #(
    parameter integer mat_bytes    = (3*4)+(3*4)+1,                          // float3 diffuse, float3 emission, byte smoothness
    parameter integer tri_bytes    = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4),  // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer float_bytes  = 4,                                      // IEEE-754 single
    parameter integer vector_bytes = 3*4,                                    // float3 x, y, z (x in the low bytes)
    parameter integer color_bytes  = 3*4,                                    // float3 accumulated color
    parameter integer seed_bytes   = 4                                       // u32 random seed / random value
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [vector_bytes*8-1:0] ray_origin,
    input  wire [vector_bytes*8-1:0] ray_direction,
    input  wire [color_bytes*8-1:0]  ray_color,
    input  wire [color_bytes*8-1:0]  accumulated_color,
    input  wire                      hit,
    input  wire [float_bytes*8-1:0]  distance,
    input  wire [float_bytes*8-1:0]  barycentric_u,
    input  wire [float_bytes*8-1:0]  barycentric_v,
    input  wire [tri_bytes*8-1:0]    triangle,
    input  wire [mat_bytes*8-1:0]    material,
    input  wire [seed_bytes*8-1:0]   random_value,
    output reg                       done,
    output reg  [vector_bytes*8-1:0] next_origin,
    output reg  [vector_bytes*8-1:0] next_direction,
    output reg  [color_bytes*8-1:0]  next_ray_color,
    output reg  [color_bytes*8-1:0]  next_accumulated_color,
    output reg  [vector_bytes*8-1:0] shading_normal      // valid after a hit; used by the shadow ray
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS = vector_bytes*8;
    // Triangle fields: material id first, then six float3
    localparam integer V0_OFFSET = (tri_bytes - 6*vector_bytes)*8;
    localparam integer E1_OFFSET = V0_OFFSET + VECTOR_BITS;
    localparam integer E2_OFFSET = E1_OFFSET + VECTOR_BITS;
    localparam integer N1_OFFSET = E2_OFFSET + VECTOR_BITS;
    localparam integer N2_OFFSET = N1_OFFSET + VECTOR_BITS;
    localparam integer N3_OFFSET = N2_OFFSET + VECTOR_BITS;
    // Material fields: float3 diffuse, float3 emission, byte smoothness
    localparam integer DIFFUSE_OFFSET    = 0;
    localparam integer EMISSION_OFFSET   = DIFFUSE_OFFSET + VECTOR_BITS;
    localparam integer SMOOTHNESS_OFFSET = EMISSION_OFFSET + VECTOR_BITS;

    localparam [FLOAT_BITS-1:0] SURFACE_OFFSET  = 32'h38D1B717;   // 1e-4
    localparam [FLOAT_BITS-1:0] MINUS_TWO       = 32'hC0000000;   // -2

    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    localparam [4:0] STEP_POSITION        = 5'd0;   // o + t d
    localparam [4:0] STEP_FACE            = 5'd1;   // E1 x E2
    localparam [4:0] STEP_FACE_SQUARE     = 5'd2;
    localparam [4:0] STEP_FACE_LENGTH     = 5'd3;   // sqrt
    localparam [4:0] STEP_FACE_INVERSE    = 5'd4;   // 1 / length
    localparam [4:0] STEP_FACE_NORMALIZE  = 5'd5;
    localparam [4:0] STEP_WEIGHT_PARTIAL  = 5'd6;   // 1 - u
    localparam [4:0] STEP_WEIGHT          = 5'd7;   // 1 - u - v
    localparam [4:0] STEP_SHADE_N1        = 5'd8;
    localparam [4:0] STEP_SHADE_N2        = 5'd9;
    localparam [4:0] STEP_SHADE_N3        = 5'd10;
    localparam [4:0] STEP_SHADE_SQUARE    = 5'd11;
    localparam [4:0] STEP_SHADE_LENGTH    = 5'd12;
    localparam [4:0] STEP_SHADE_INVERSE   = 5'd13;
    localparam [4:0] STEP_SHADE_NORMALIZE = 5'd14;
    localparam [4:0] STEP_EMISSION        = 5'd15;  // accumulated + ray_color * emission
    localparam [4:0] STEP_DIFFUSE         = 5'd16;  // ray_color * diffuse
    localparam [4:0] STEP_OFFSET          = 5'd17;  // position + face normal * 1e-4
    localparam [4:0] STEP_REFLECT_DOT     = 5'd18;  // d.n
    localparam [4:0] STEP_REFLECT_SCALE   = 5'd19;  // -2 d.n
    localparam [4:0] STEP_REFLECT         = 5'd20;  // d - 2 (d.n) n
    localparam [4:0] STEP_PERTURB         = 5'd21;

    localparam [1:0] IDLE  = 2'd0;
    localparam [1:0] ISSUE = 2'd1;
    localparam [1:0] WAIT  = 2'd2;

    reg [1:0] state;
    reg [4:0] step;

    reg                   surface_hit;
    reg [VECTOR_BITS-1:0] origin, direction, color, accumulated;
    reg [FLOAT_BITS-1:0]  hit_distance, u, v;
    reg [VECTOR_BITS-1:0] edge1, edge2, normal1, normal2, normal3;
    reg [VECTOR_BITS-1:0] diffuse, emission;
    reg [7:0]             smoothness;
    reg [seed_bytes*8-1:0] random;

    reg [VECTOR_BITS-1:0] position, face_normal, scratch_vector;
    reg [FLOAT_BITS-1:0]  scratch, weight;

    // ---- cos of the largest perturbation angle, by smoothness ---------------
    reg [FLOAT_BITS-1:0] smoothness_cosine_table [0:255];
    initial $readmemh("smoothness_cosine_table.mem", smoothness_cosine_table);
    reg [FLOAT_BITS-1:0] cosine_max_angle;
    always @(posedge clk) cosine_max_angle <= smoothness_cosine_table[smoothness];

    // ---- arithmetic ---------------------------------------------------------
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

    reg                    perturber_start;
    wire                   perturber_done;
    wire [VECTOR_BITS-1:0] perturber_result;

    direction_perturber #(
        .float_bytes(float_bytes),
        .vector_bytes(vector_bytes),
        .seed_bytes(seed_bytes)
    ) direction_perturber (
        .clk(clk), .rst(rst), .start(perturber_start),
        .direction(scratch_vector), .cosine_max_angle(cosine_max_angle),
        .random_value(random), .done(perturber_done), .result(perturber_result)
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
            state                  <= IDLE;
            step                   <= STEP_POSITION;
            done                   <= 1'b0;
            next_origin            <= 0;
            next_direction         <= 0;
            next_ray_color         <= 0;
            next_accumulated_color <= 0;
            shading_normal         <= 0;
            surface_hit            <= 1'b0;
            origin                 <= 0;
            direction              <= 0;
            color                  <= 0;
            accumulated            <= 0;
            hit_distance           <= 0;
            u                      <= 0;
            v                      <= 0;
            edge1                  <= 0;
            edge2                  <= 0;
            normal1                <= 0;
            normal2                <= 0;
            normal3                <= 0;
            diffuse                <= 0;
            emission               <= 0;
            smoothness             <= 0;
            random                 <= 0;
            position               <= 0;
            face_normal            <= 0;
            scratch_vector         <= 0;
            scratch                <= 0;
            weight                 <= 0;
            vector_start           <= 1'b0;
            vector_operation       <= ADD;
            vector_a               <= 0;
            vector_b               <= 0;
            vector_c               <= 0;
            divide_start           <= 1'b0;
            divide_denominator     <= 0;
            square_root_start      <= 1'b0;
            square_root_operand    <= 0;
            perturber_start        <= 1'b0;
        end else begin
            done              <= 1'b0;
            vector_start      <= 1'b0;
            divide_start      <= 1'b0;
            square_root_start <= 1'b0;
            perturber_start   <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        surface_hit  <= hit;
                        origin       <= ray_origin;
                        direction    <= ray_direction;
                        color        <= ray_color;
                        accumulated  <= accumulated_color;
                        hit_distance <= distance;
                        u            <= barycentric_u;
                        v            <= barycentric_v;
                        edge1        <= triangle[E1_OFFSET +: VECTOR_BITS];
                        edge2        <= triangle[E2_OFFSET +: VECTOR_BITS];
                        normal1      <= triangle[N1_OFFSET +: VECTOR_BITS];
                        normal2      <= triangle[N2_OFFSET +: VECTOR_BITS];
                        normal3      <= triangle[N3_OFFSET +: VECTOR_BITS];
                        diffuse      <= material[DIFFUSE_OFFSET +: VECTOR_BITS];
                        emission     <= material[EMISSION_OFFSET +: VECTOR_BITS];
                        smoothness   <= material[SMOOTHNESS_OFFSET +: 8];
                        random       <= random_value;
                        step         <= hit ? STEP_POSITION : STEP_EMISSION;
                        state        <= ISSUE;
                    end
                end

                ISSUE: begin
                    state <= WAIT;
                    case (step)
                        STEP_POSITION:        issue(MULTIPLY_ADD, direction, broadcast(hit_distance), origin);
                        STEP_FACE:            issue(CROSS, edge1, edge2, 0);
                        STEP_FACE_SQUARE:     issue(DOT, scratch_vector, scratch_vector, 0);
                        STEP_FACE_LENGTH,
                        STEP_SHADE_LENGTH: begin
                            square_root_start   <= 1'b1;
                            square_root_operand <= scalar_result;
                        end
                        STEP_FACE_INVERSE,
                        STEP_SHADE_INVERSE: begin
                            divide_start       <= 1'b1;
                            divide_denominator <= scratch;
                        end
                        STEP_FACE_NORMALIZE:  issue(MULTIPLY, scratch_vector, broadcast(scratch), 0);
                        STEP_WEIGHT_PARTIAL:  issue(SUBTRACT, broadcast(FLOAT_ONE), broadcast(u), 0);
                        STEP_WEIGHT:          issue(SUBTRACT, vector_result, broadcast(v), 0);
                        STEP_SHADE_N1:        issue(MULTIPLY, normal1, broadcast(weight), 0);
                        STEP_SHADE_N2:        issue(MULTIPLY_ADD, normal2, broadcast(u), vector_result);
                        STEP_SHADE_N3:        issue(MULTIPLY_ADD, normal3, broadcast(v), vector_result);
                        STEP_SHADE_SQUARE:    issue(DOT, scratch_vector, scratch_vector, 0);
                        STEP_SHADE_NORMALIZE: issue(MULTIPLY, scratch_vector, broadcast(scratch), 0);
                        STEP_EMISSION:        issue(MULTIPLY_ADD, color, emission, accumulated);
                        STEP_DIFFUSE:         issue(MULTIPLY, color, diffuse, 0);
                        STEP_OFFSET:          issue(MULTIPLY_ADD, face_normal, broadcast(SURFACE_OFFSET), position);
                        STEP_REFLECT_DOT:     issue(DOT, direction, shading_normal, 0);
                        STEP_REFLECT_SCALE:   issue(MULTIPLY, vector_result, broadcast(MINUS_TWO), 0);
                        STEP_REFLECT:         issue(MULTIPLY_ADD, shading_normal, vector_result, direction);
                        default:              perturber_start <= 1'b1;   // STEP_PERTURB
                    endcase
                end

                WAIT: begin
                    if (vector_done || divide_done || square_root_done || perturber_done) begin
                        step  <= step + 1'b1;
                        state <= ISSUE;
                        case (step)
                            STEP_POSITION:        position       <= vector_result;
                            STEP_FACE:            scratch_vector <= vector_result;
                            STEP_FACE_LENGTH,
                            STEP_SHADE_LENGTH:    scratch        <= square_root_result;
                            STEP_FACE_INVERSE,
                            STEP_SHADE_INVERSE:   scratch        <= divide_result;
                            STEP_FACE_NORMALIZE:  face_normal    <= vector_result;
                            STEP_WEIGHT:          weight         <= scalar_result;
                            STEP_SHADE_N3:        scratch_vector <= vector_result;
                            STEP_SHADE_NORMALIZE: shading_normal <= vector_result;
                            STEP_EMISSION:        next_accumulated_color <= vector_result;
                            STEP_DIFFUSE: begin
                                next_ray_color <= vector_result;
                                if (!surface_hit) begin
                                    next_origin    <= origin;
                                    next_direction <= direction;
                                    done           <= 1'b1;
                                    state          <= IDLE;
                                end
                            end
                            STEP_OFFSET:          next_origin    <= vector_result;
                            STEP_REFLECT:         scratch_vector <= vector_result;
                            STEP_PERTURB: begin
                                next_direction <= perturber_result;
                                done           <= 1'b1;
                                state          <= IDLE;
                            end
                            default: ;   // result stays in vector_result for the next step
                        endcase
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
