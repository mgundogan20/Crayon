`timescale 1ns / 1ps
// Random direction in the cone of half-angle acos(cosine_max_angle) around a
// unit direction n, mirroring FakePGA.PerturbDirection:
// Random numbers come from a local xorshift32 seeded with random_value on start.
module direction_perturber #(
    parameter integer float_bytes  = 4,    // IEEE-754 single
    parameter integer vector_bytes = 3*4,  // float3 x, y, z (x in the low bytes)
    parameter integer seed_bytes   = 4     // u32 random seed / random value
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [vector_bytes*8-1:0] direction,          // unit length
    input  wire [float_bytes*8-1:0]  cosine_max_angle,
    input  wire [seed_bytes*8-1:0]   random_value,
    output reg                       done,
    output reg  [vector_bytes*8-1:0] result
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS = vector_bytes*8;
    localparam integer ANGLE_BITS  = 10;   // cosine_table.mem has 2^10 entries

    localparam [FLOAT_BITS-1:0] AXIS_LIMIT = 32'h3F666666;   // 0.9

    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    localparam [3:0] STEP_UNIFORM       = 4'd0;   // u = [1,2) - 1
    localparam [3:0] STEP_RANGE         = 4'd1;   // 1 - c
    localparam [3:0] STEP_COSINE        = 4'd2;   // cos(theta) = u * (1 - c) + c
    localparam [3:0] STEP_COSINE_SQUARE = 4'd3;   // cos^2
    localparam [3:0] STEP_SINE_SQUARE   = 4'd4;   // 1 - cos^2
    localparam [3:0] STEP_SINE          = 4'd5;   // sqrt
    localparam [3:0] STEP_TANGENT       = 4'd6;   // a x n
    localparam [3:0] STEP_LENGTH_SQUARE = 4'd7;   // |a x n|^2
    localparam [3:0] STEP_LENGTH        = 4'd8;   // sqrt
    localparam [3:0] STEP_INVERSE       = 4'd9;   // 1 / length
    localparam [3:0] STEP_NORMALIZE     = 4'd10;  // t
    localparam [3:0] STEP_BITANGENT     = 4'd11;  // b = n x t
    localparam [3:0] STEP_WEIGHTS       = 4'd12;  // (sin cos(phi), sin sin(phi), -)
    localparam [3:0] STEP_ALONG_T       = 4'd13;  // t * sin cos(phi)
    localparam [3:0] STEP_ALONG_N       = 4'd14;  // + n * cos(theta)
    localparam [3:0] STEP_ALONG_B       = 4'd15;  // + b * sin sin(phi)

    localparam [1:0] IDLE  = 2'd0;
    localparam [1:0] ISSUE = 2'd1;
    localparam [1:0] WAIT  = 2'd2;

    reg [1:0] state;
    reg [3:0] step;

    reg [VECTOR_BITS-1:0] normal, tangent, bitangent, partial;
    reg [FLOAT_BITS-1:0]  cosine_limit, cosine_theta, sine_theta, scratch;
    reg [FLOAT_BITS-1:0]  cosine_phi, sine_phi;
    reg [VECTOR_BITS-1:0] weights;

    // ---- random numbers -----------------------------------------------------
    reg                     random_advance;
    wire [seed_bytes*8-1:0] random;

    random_generator #(.seed_bytes(seed_bytes)) random_generator (
        .clk(clk), .rst(rst), .load(start && state == IDLE), .seed(random_value),
        .advance(random_advance), .value(random)
    );

    // ---- cos/sin of phi -----------------------------------------------------
    reg [FLOAT_BITS-1:0] cosine_table [0:(1<<ANGLE_BITS)-1];
    initial $readmemh("cosine_table.mem", cosine_table);

    reg  [ANGLE_BITS-1:0] angle_index;
    wire [ANGLE_BITS-1:0] quarter_turn = 1 << (ANGLE_BITS-2);
    wire [ANGLE_BITS-1:0] sine_index   = angle_index - quarter_turn;   // sin(x) = cos(x - pi/2), wraps
    always @(posedge clk) begin
        cosine_phi <= cosine_table[angle_index];
        sine_phi   <= cosine_table[sine_index];
    end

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
            step                <= STEP_UNIFORM;
            done                <= 1'b0;
            result              <= 0;
            normal              <= 0;
            tangent             <= 0;
            bitangent           <= 0;
            partial             <= 0;
            weights             <= 0;
            cosine_limit        <= 0;
            cosine_theta        <= 0;
            sine_theta          <= 0;
            scratch             <= 0;
            angle_index         <= 0;
            random_advance      <= 1'b0;
            vector_start        <= 1'b0;
            vector_operation    <= ADD;
            vector_a            <= 0;
            vector_b            <= 0;
            vector_c            <= 0;
            divide_start        <= 1'b0;
            divide_denominator  <= 0;
            square_root_start   <= 1'b0;
            square_root_operand <= 0;
        end else begin
            done              <= 1'b0;
            random_advance    <= 1'b0;
            vector_start      <= 1'b0;
            divide_start      <= 1'b0;
            square_root_start <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin   // random_generator loads random_value on this edge
                        normal       <= direction;
                        cosine_limit <= cosine_max_angle;
                        step         <= STEP_UNIFORM;
                        state        <= ISSUE;
                    end
                end

                ISSUE: begin
                    state <= WAIT;
                    case (step)
                        STEP_UNIFORM: begin
                            // first random number: cos(theta); 1.mantissa in [1, 2)
                            issue(SUBTRACT, broadcast({FLOAT_ONE[FLOAT_BITS-1:23], random[22:0]}),
                                  broadcast(FLOAT_ONE), 0);
                            random_advance <= 1'b1;
                        end
                        STEP_RANGE:         issue(SUBTRACT, broadcast(FLOAT_ONE), broadcast(cosine_limit), 0);
                        STEP_COSINE:        issue(MULTIPLY_ADD, broadcast(scratch), broadcast(scalar_result),
                                                  broadcast(cosine_limit));
                        STEP_COSINE_SQUARE: issue(MULTIPLY, broadcast(cosine_theta), broadcast(cosine_theta), 0);
                        STEP_SINE_SQUARE: begin
                            issue(SUBTRACT, broadcast(FLOAT_ONE), broadcast(scalar_result), 0);
                            // second random number: phi
                            angle_index    <= random[seed_bytes*8-1 -: ANGLE_BITS];
                            random_advance <= 1'b1;
                        end
                        STEP_SINE: begin
                            square_root_start <= 1'b1;
                            // rounding can make 1 - cos^2 slightly negative
                            square_root_operand <= float_is_negative(scalar_result) ? FLOAT_ZERO : scalar_result;
                        end
                        STEP_TANGENT: begin
                            if (float_less_than(AXIS_LIMIT, float_absolute(vector_x(normal))))
                                issue(CROSS, make_vector(FLOAT_ZERO, FLOAT_ONE, FLOAT_ZERO), normal, 0);
                            else
                                issue(CROSS, make_vector(FLOAT_ONE, FLOAT_ZERO, FLOAT_ZERO), normal, 0);
                        end
                        STEP_LENGTH_SQUARE: issue(DOT, tangent, tangent, 0);
                        STEP_LENGTH: begin
                            square_root_start   <= 1'b1;
                            square_root_operand <= scalar_result;
                        end
                        STEP_INVERSE: begin
                            divide_start       <= 1'b1;
                            divide_denominator <= scratch;
                        end
                        STEP_NORMALIZE:     issue(MULTIPLY, tangent, broadcast(scratch), 0);
                        STEP_BITANGENT:     issue(CROSS, normal, tangent, 0);
                        STEP_WEIGHTS:       issue(MULTIPLY, broadcast(sine_theta),
                                                  make_vector(cosine_phi, sine_phi, FLOAT_ZERO), 0);
                        STEP_ALONG_T:       issue(MULTIPLY, tangent, broadcast(vector_x(weights)), 0);
                        STEP_ALONG_N:       issue(MULTIPLY_ADD, normal, broadcast(cosine_theta), partial);
                        default:            issue(MULTIPLY_ADD, bitangent, broadcast(vector_y(weights)), partial);
                    endcase
                end

                WAIT: begin
                    if (vector_done || divide_done || square_root_done) begin
                        step  <= step + 1'b1;
                        state <= ISSUE;
                        case (step)
                            STEP_UNIFORM:       scratch      <= scalar_result;   // u
                            STEP_RANGE:         ;                                // 1 - c stays in vector_result
                            STEP_COSINE:        cosine_theta <= scalar_result;
                            STEP_COSINE_SQUARE: ;
                            STEP_SINE_SQUARE:   ;
                            STEP_SINE:          sine_theta   <= square_root_result;
                            STEP_TANGENT:       tangent      <= vector_result;
                            STEP_LENGTH_SQUARE: ;
                            STEP_LENGTH:        scratch      <= square_root_result;
                            STEP_INVERSE:       scratch      <= divide_result;
                            STEP_NORMALIZE:     tangent      <= vector_result;
                            STEP_BITANGENT:     bitangent    <= vector_result;
                            STEP_WEIGHTS:       weights      <= vector_result;
                            STEP_ALONG_T:       partial      <= vector_result;
                            STEP_ALONG_N:       partial      <= vector_result;
                            default: begin
                                result <= vector_result;
                                done   <= 1'b1;
                                state  <= IDLE;
                            end
                        endcase
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
