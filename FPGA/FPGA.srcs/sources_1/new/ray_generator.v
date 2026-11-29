`timescale 1ns / 1ps
// Primary ray generation, mirroring FakePGA.GeneratePrimaries:
//   delta_x = (pixel_x - x_resolution/2) * angle_step   (integer division, like C#)
//   delta_y = (pixel_y - y_resolution/2) * angle_step
//   direction = normalize(delta_x right + delta_y up + forward),
// perturbed by up to angle_step/2 with direction_perturber, using
// cos(angle_step/2) ~ 1 - (angle_step/2)^2 / 2 (angle_step is tiny).
// origin = camera origin. Inputs are sampled on start; ray_valid pulses once
// and the ray holds until the next start.
module ray_generator #(
    parameter integer float_bytes      = 4,    // IEEE-754 single
    parameter integer vector_bytes     = 3*4,  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4     // u32 random seed / random value
)(
    input  wire                          clk,
    input  wire                          rst,
    input  wire                          start,
    input  wire [resolution_bytes*8-1:0] pixel_x,
    input  wire [resolution_bytes*8-1:0] pixel_y,
    input  wire [resolution_bytes*8-1:0] x_resolution,
    input  wire [resolution_bytes*8-1:0] y_resolution,
    input  wire [vector_bytes*8-1:0]     camera_origin,
    input  wire [vector_bytes*8-1:0]     camera_forward,
    input  wire [vector_bytes*8-1:0]     camera_right,
    input  wire [vector_bytes*8-1:0]     camera_up,
    input  wire [float_bytes*8-1:0]      angle_step,
    input  wire [seed_bytes*8-1:0]       random_value,
    output reg                           ray_valid,
    output reg  [vector_bytes*8-1:0]     ray_origin,
    output reg  [vector_bytes*8-1:0]     ray_direction
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS     = vector_bytes*8;
    localparam integer RESOLUTION_BITS = resolution_bytes*8;

    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    localparam [3:0] STEP_CONVERT_X   = 4'd0;   // float(pixel_x - x_resolution/2)
    localparam [3:0] STEP_CONVERT_Y   = 4'd1;
    localparam [3:0] STEP_DELTAS      = 4'd2;   // (delta_x, delta_y, angle_step/2)
    localparam [3:0] STEP_RIGHT       = 4'd3;   // forward + delta_x right
    localparam [3:0] STEP_UP          = 4'd4;   // + delta_y up
    localparam [3:0] STEP_SQUARE      = 4'd5;
    localparam [3:0] STEP_LENGTH      = 4'd6;   // sqrt
    localparam [3:0] STEP_INVERSE     = 4'd7;   // 1 / length
    localparam [3:0] STEP_NORMALIZE   = 4'd8;
    localparam [3:0] STEP_HALF_SQUARE = 4'd9;   // (angle_step/2)^2
    localparam [3:0] STEP_COSINE      = 4'd10;  // 1 - (angle_step/2)^2 / 2
    localparam [3:0] STEP_PERTURB     = 4'd11;

    localparam [1:0] IDLE  = 2'd0;
    localparam [1:0] ISSUE = 2'd1;
    localparam [1:0] WAIT  = 2'd2;

    reg [1:0] state;
    reg [3:0] step;

    reg signed [RESOLUTION_BITS:0] offset_x, offset_y;   // pixel - resolution/2
    reg [VECTOR_BITS-1:0] forward, right, up;
    reg [FLOAT_BITS-1:0]  step_angle;
    reg [seed_bytes*8-1:0] random;
    reg [FLOAT_BITS-1:0]  float_offset_x, float_offset_y, scratch, cosine_max_angle;
    reg [VECTOR_BITS-1:0] deltas, unnormalized, normalized;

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

    reg                   convert_start;
    reg  [FLOAT_BITS-1:0] convert_operand;   // signed integer
    wire                  convert_done;
    wire [FLOAT_BITS-1:0] convert_result;

    float_from_integer converter (
        .aclk(clk),
        .s_axis_a_tvalid(convert_start), .s_axis_a_tdata(convert_operand),
        .m_axis_result_tvalid(convert_done), .m_axis_result_tdata(convert_result)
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
        .direction(normalized), .cosine_max_angle(cosine_max_angle),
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
            state               <= IDLE;
            step                <= STEP_CONVERT_X;
            ray_valid           <= 1'b0;
            ray_origin          <= 0;
            ray_direction       <= 0;
            offset_x            <= 0;
            offset_y            <= 0;
            forward             <= 0;
            right               <= 0;
            up                  <= 0;
            step_angle          <= 0;
            random              <= 0;
            float_offset_x      <= 0;
            float_offset_y      <= 0;
            scratch             <= 0;
            cosine_max_angle    <= 0;
            deltas              <= 0;
            unnormalized        <= 0;
            normalized          <= 0;
            vector_start        <= 1'b0;
            vector_operation    <= ADD;
            vector_a            <= 0;
            vector_b            <= 0;
            vector_c            <= 0;
            convert_start       <= 1'b0;
            convert_operand     <= 0;
            divide_start        <= 1'b0;
            divide_denominator  <= 0;
            square_root_start   <= 1'b0;
            square_root_operand <= 0;
            perturber_start     <= 1'b0;
        end else begin
            ray_valid         <= 1'b0;
            vector_start      <= 1'b0;
            convert_start     <= 1'b0;
            divide_start      <= 1'b0;
            square_root_start <= 1'b0;
            perturber_start   <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        offset_x   <= $signed({1'b0, pixel_x}) - $signed({2'b00, x_resolution[RESOLUTION_BITS-1:1]});
                        offset_y   <= $signed({1'b0, pixel_y}) - $signed({2'b00, y_resolution[RESOLUTION_BITS-1:1]});
                        ray_origin <= camera_origin;
                        forward    <= camera_forward;
                        right      <= camera_right;
                        up         <= camera_up;
                        step_angle <= angle_step;
                        random     <= random_value;
                        step       <= STEP_CONVERT_X;
                        state      <= ISSUE;
                    end
                end

                ISSUE: begin
                    state <= WAIT;
                    case (step)
                        STEP_CONVERT_X: begin
                            convert_start   <= 1'b1;
                            convert_operand <= {{(FLOAT_BITS-RESOLUTION_BITS-1){offset_x[RESOLUTION_BITS]}}, offset_x};
                        end
                        STEP_CONVERT_Y: begin
                            convert_start   <= 1'b1;
                            convert_operand <= {{(FLOAT_BITS-RESOLUTION_BITS-1){offset_y[RESOLUTION_BITS]}}, offset_y};
                        end
                        STEP_DELTAS:      issue(MULTIPLY, make_vector(float_offset_x, float_offset_y, FLOAT_HALF),
                                                broadcast(step_angle), 0);
                        STEP_RIGHT:       issue(MULTIPLY_ADD, right, broadcast(vector_x(deltas)), forward);
                        STEP_UP:          issue(MULTIPLY_ADD, up, broadcast(vector_y(deltas)), vector_result);
                        STEP_SQUARE:      issue(DOT, unnormalized, unnormalized, 0);
                        STEP_LENGTH: begin
                            square_root_start   <= 1'b1;
                            square_root_operand <= scalar_result;
                        end
                        STEP_INVERSE: begin
                            divide_start       <= 1'b1;
                            divide_denominator <= scratch;
                        end
                        STEP_NORMALIZE:   issue(MULTIPLY, unnormalized, broadcast(scratch), 0);
                        STEP_HALF_SQUARE: issue(MULTIPLY, broadcast(vector_z(deltas)), broadcast(vector_z(deltas)), 0);
                        STEP_COSINE:      issue(MULTIPLY_ADD, vector_result, broadcast({1'b1, FLOAT_HALF[FLOAT_BITS-2:0]}),
                                                broadcast(FLOAT_ONE));   // 1 + x * (-0.5)
                        default:          perturber_start <= 1'b1;   // STEP_PERTURB
                    endcase
                end

                WAIT: begin
                    if (vector_done || convert_done || divide_done || square_root_done || perturber_done) begin
                        step  <= step + 1'b1;
                        state <= ISSUE;
                        case (step)
                            STEP_CONVERT_X: float_offset_x <= convert_result;
                            STEP_CONVERT_Y: float_offset_y <= convert_result;
                            STEP_DELTAS:    deltas         <= vector_result;
                            STEP_UP:        unnormalized   <= vector_result;
                            STEP_LENGTH:    scratch        <= square_root_result;
                            STEP_INVERSE:   scratch        <= divide_result;
                            STEP_NORMALIZE: normalized     <= vector_result;
                            STEP_COSINE:    cosine_max_angle <= scalar_result;
                            STEP_PERTURB: begin
                                ray_direction <= perturber_result;
                                ray_valid     <= 1'b1;
                                state         <= IDLE;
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
