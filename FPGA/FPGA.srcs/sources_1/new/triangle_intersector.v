`timescale 1ns / 1ps
// Möller–Trumbore ray/triangle test, mirroring FakePGA.IntersectTriangle:
//   P = d x E2, det = E1.P (|det| < 1e-7: parallel, miss), invDet = 1/det,
//   T = o - V0, u = T.P * invDet (miss outside [0,1]),
//   Q = T x E1, v = d.Q * invDet (miss if v < 0 or u + v > 1),
//   t = E2.Q * invDet.
// The caller decides whether t is in range. Inputs are latched on start;
// done pulses once, with hit/distance/barycentrics held until the next start.
// Takes roughly 250 clocks for a hit, less for an early miss.
module triangle_intersector #(
    parameter integer tri_bytes    = 4+(3*4)+(3*4)+(3*4)+(3*4)+(3*4)+(3*4), // int material_id, float3 V0, E1, E2, N1, N2, N3
    parameter integer float_bytes  = 4,                                      // IEEE-754 single
    parameter integer vector_bytes = 3*4                                     // float3 x, y, z (x in the low bytes)
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [vector_bytes*8-1:0] ray_origin,
    input  wire [vector_bytes*8-1:0] ray_direction,
    input  wire [tri_bytes*8-1:0]    triangle,
    output reg                       done,
    output reg                       hit,
    output reg  [float_bytes*8-1:0]  distance,
    output reg  [float_bytes*8-1:0]  barycentric_u,
    output reg  [float_bytes*8-1:0]  barycentric_v
);

    `include "float_functions.vh"

    localparam integer VECTOR_BITS = vector_bytes*8;
    // Triangle fields: material id first, then six float3
    localparam integer V0_OFFSET = (tri_bytes - 6*vector_bytes)*8;
    localparam integer E1_OFFSET = V0_OFFSET + VECTOR_BITS;
    localparam integer E2_OFFSET = E1_OFFSET + VECTOR_BITS;

    localparam [FLOAT_BITS-1:0] EPSILON = 32'h33D6BF95;   // 1e-7

    // vector_unit operations
    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    // Steps (each one vector_unit or divider operation)
    localparam [3:0] STEP_P             = 4'd0;   // P = d x E2
    localparam [3:0] STEP_DETERMINANT   = 4'd1;   // det = E1.P
    localparam [3:0] STEP_INVERSE       = 4'd2;   // 1/det
    localparam [3:0] STEP_T             = 4'd3;   // T = o - V0
    localparam [3:0] STEP_U_DOT         = 4'd4;   // T.P
    localparam [3:0] STEP_U             = 4'd5;   // u = T.P * invDet
    localparam [3:0] STEP_Q             = 4'd6;   // Q = T x E1
    localparam [3:0] STEP_V_DOT         = 4'd7;   // d.Q
    localparam [3:0] STEP_V             = 4'd8;   // v = d.Q * invDet
    localparam [3:0] STEP_U_PLUS_V      = 4'd9;   // u + v
    localparam [3:0] STEP_T_DOT         = 4'd10;  // E2.Q
    localparam [3:0] STEP_DISTANCE      = 4'd11;  // t = E2.Q * invDet

    localparam [1:0] IDLE  = 2'd0;
    localparam [1:0] ISSUE = 2'd1;
    localparam [1:0] WAIT  = 2'd2;

    reg [1:0] state;
    reg [3:0] step;

    reg [VECTOR_BITS-1:0] origin, direction, vertex, edge1, edge2;
    reg [VECTOR_BITS-1:0] p_vector, t_vector, q_vector;
    reg [FLOAT_BITS-1:0]  inverse_determinant;
    reg [FLOAT_BITS-1:0]  scratch;

    // ---- arithmetic -----------------------------------------------------
    reg                    vector_start;
    reg  [2:0]             vector_operation;
    reg  [VECTOR_BITS-1:0] vector_a, vector_b;
    wire                   vector_done;
    wire [VECTOR_BITS-1:0] vector_result;

    vector_unit #(.float_bytes(float_bytes), .vector_bytes(vector_bytes)) vector_unit (
        .clk(clk), .rst(rst), .start(vector_start), .operation(vector_operation),
        .operand_a(vector_a), .operand_b(vector_b), .operand_c({VECTOR_BITS{1'b0}}),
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

    wire [FLOAT_BITS-1:0] scalar_result = vector_x(vector_result);

    task issue(input [2:0] operation, input [VECTOR_BITS-1:0] first, input [VECTOR_BITS-1:0] second);
        begin
            vector_start     <= 1'b1;
            vector_operation <= operation;
            vector_a         <= first;
            vector_b         <= second;
        end
    endtask

    task finish(input is_hit);
        begin
            hit   <= is_hit;
            done  <= 1'b1;
            state <= IDLE;
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            state               <= IDLE;
            step                <= STEP_P;
            done                <= 1'b0;
            hit                 <= 1'b0;
            distance            <= 0;
            barycentric_u       <= 0;
            barycentric_v       <= 0;
            vector_start        <= 1'b0;
            vector_operation    <= ADD;
            vector_a            <= 0;
            vector_b            <= 0;
            divide_start        <= 1'b0;
            divide_denominator  <= 0;
            origin              <= 0;
            direction           <= 0;
            vertex              <= 0;
            edge1               <= 0;
            edge2               <= 0;
            p_vector            <= 0;
            t_vector            <= 0;
            q_vector            <= 0;
            inverse_determinant <= 0;
            scratch             <= 0;
        end else begin
            done         <= 1'b0;
            vector_start <= 1'b0;
            divide_start <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        origin    <= ray_origin;
                        direction <= ray_direction;
                        vertex    <= triangle[V0_OFFSET +: VECTOR_BITS];
                        edge1     <= triangle[E1_OFFSET +: VECTOR_BITS];
                        edge2     <= triangle[E2_OFFSET +: VECTOR_BITS];
                        step      <= STEP_P;
                        state     <= ISSUE;
                    end
                end

                ISSUE: begin
                    state <= WAIT;
                    case (step)
                        STEP_P:           issue(CROSS,    direction, edge2);
                        STEP_DETERMINANT: issue(DOT,      edge1, p_vector);
                        STEP_INVERSE: begin
                            divide_start       <= 1'b1;
                            divide_denominator <= scratch;
                        end
                        STEP_T:           issue(SUBTRACT, origin, vertex);
                        STEP_U_DOT:       issue(DOT,      t_vector, p_vector);
                        STEP_U:           issue(MULTIPLY, broadcast(scratch), broadcast(inverse_determinant));
                        STEP_Q:           issue(CROSS,    t_vector, edge1);
                        STEP_V_DOT:       issue(DOT,      direction, q_vector);
                        STEP_V:           issue(MULTIPLY, broadcast(scratch), broadcast(inverse_determinant));
                        STEP_U_PLUS_V:    issue(ADD,      broadcast(barycentric_u), broadcast(barycentric_v));
                        STEP_T_DOT:       issue(DOT,      edge2, q_vector);
                        default:          issue(MULTIPLY, broadcast(scratch), broadcast(inverse_determinant));
                    endcase
                end

                WAIT: begin
                    if (vector_done || divide_done) begin
                        step  <= step + 1'b1;
                        state <= ISSUE;
                        case (step)
                            STEP_P: p_vector <= vector_result;
                            STEP_DETERMINANT: begin
                                scratch <= scalar_result;
                                if (float_less_than(float_absolute(scalar_result), EPSILON))
                                    finish(1'b0);   // parallel to the plane
                            end
                            STEP_INVERSE: inverse_determinant <= divide_result;
                            STEP_T:       t_vector <= vector_result;
                            STEP_U_DOT:   scratch <= scalar_result;
                            STEP_U: begin
                                barycentric_u <= scalar_result;
                                if (float_is_negative(scalar_result) || float_less_than(FLOAT_ONE, scalar_result))
                                    finish(1'b0);
                            end
                            STEP_Q:       q_vector <= vector_result;
                            STEP_V_DOT:   scratch <= scalar_result;
                            STEP_V: begin
                                barycentric_v <= scalar_result;
                                if (float_is_negative(scalar_result))
                                    finish(1'b0);
                            end
                            STEP_U_PLUS_V: begin
                                if (float_less_than(FLOAT_ONE, scalar_result))
                                    finish(1'b0);
                            end
                            STEP_T_DOT:   scratch <= scalar_result;
                            default: begin   // STEP_DISTANCE
                                distance <= scalar_result;
                                finish(1'b1);
                            end
                        endcase
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
