`timescale 1ns / 1ps
// float3 arithmetic on three float_add_subtract and three float_multiply IPs
// (one per component). One operation at a time: pulse start with the
// operation and operands, wait for the one-clock done pulse; result holds
// until the next start.
//   ADD           a + b
//   SUBTRACT      a - b
//   MULTIPLY      a * b               (component-wise)
//   MULTIPLY_ADD  a * b + c
//   DOT           (a.b, a.b, a.b)
//   CROSS         a x b
// Scalar arithmetic uses the x component (or broadcast operands).
module vector_unit #(
    parameter integer float_bytes  = 4,    // IEEE-754 single
    parameter integer vector_bytes = 3*4   // float3 x, y, z (x in the low bytes)
)(
    input  wire                      clk,
    input  wire                      rst,
    input  wire                      start,
    input  wire [2:0]                operation,
    input  wire [vector_bytes*8-1:0] operand_a,
    input  wire [vector_bytes*8-1:0] operand_b,
    input  wire [vector_bytes*8-1:0] operand_c,
    output reg                       done,
    output reg  [vector_bytes*8-1:0] result
);

    `include "float_functions.vh"

    localparam [2:0] ADD          = 3'd0;
    localparam [2:0] SUBTRACT     = 3'd1;
    localparam [2:0] MULTIPLY     = 3'd2;
    localparam [2:0] MULTIPLY_ADD = 3'd3;
    localparam [2:0] DOT          = 3'd4;
    localparam [2:0] CROSS        = 3'd5;

    localparam [2:0] IDLE               = 3'd0;
    localparam [2:0] WAIT_MULTIPLY      = 3'd1;
    localparam [2:0] WAIT_DOT_PARTIAL   = 3'd2;
    localparam [2:0] CROSS_SECOND       = 3'd3;
    localparam [2:0] CROSS_WAIT_FIRST   = 3'd4;
    localparam [2:0] CROSS_WAIT_SECOND  = 3'd5;
    localparam [2:0] WAIT_ADD           = 3'd6;

    reg [2:0] state;
    reg [2:0] current_operation;
    reg [vector_bytes*8-1:0] addend;          // c of MULTIPLY_ADD
    reg [vector_bytes*8-1:0] second_a;        // operands of CROSS's second product
    reg [vector_bytes*8-1:0] second_b;
    reg [vector_bytes*8-1:0] saved_product;

    // ---- arithmetic units -----------------------------------------------
    reg                       multiplier_valid;
    reg  [vector_bytes*8-1:0] multiplier_a;
    reg  [vector_bytes*8-1:0] multiplier_b;
    wire [2:0]                product_valid;
    wire [vector_bytes*8-1:0] product;

    reg                       adder_valid;
    reg                       adder_subtract;
    reg  [vector_bytes*8-1:0] adder_a;
    reg  [vector_bytes*8-1:0] adder_b;
    wire [2:0]                sum_valid;
    wire [vector_bytes*8-1:0] sum;

    genvar component;
    generate
        for (component = 0; component < 3; component = component + 1) begin : lane
            float_multiply multiplier (
                .aclk(clk),
                .s_axis_a_tvalid(multiplier_valid),
                .s_axis_a_tdata(multiplier_a[component*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_b_tvalid(multiplier_valid),
                .s_axis_b_tdata(multiplier_b[component*FLOAT_BITS +: FLOAT_BITS]),
                .m_axis_result_tvalid(product_valid[component]),
                .m_axis_result_tdata(product[component*FLOAT_BITS +: FLOAT_BITS])
            );

            float_add_subtract adder (
                .aclk(clk),
                .s_axis_a_tvalid(adder_valid),
                .s_axis_a_tdata(adder_a[component*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_b_tvalid(adder_valid),
                .s_axis_b_tdata(adder_b[component*FLOAT_BITS +: FLOAT_BITS]),
                .s_axis_operation_tvalid(adder_valid),
                .s_axis_operation_tdata({7'd0, adder_subtract}),   // 0 add, 1 subtract
                .m_axis_result_tvalid(sum_valid[component]),
                .m_axis_result_tdata(sum[component*FLOAT_BITS +: FLOAT_BITS])
            );
        end
    endgenerate

    task issue_multiply(input [vector_bytes*8-1:0] first, input [vector_bytes*8-1:0] second);
        begin
            multiplier_valid <= 1'b1;
            multiplier_a     <= first;
            multiplier_b     <= second;
        end
    endtask

    task issue_add(input [vector_bytes*8-1:0] first, input [vector_bytes*8-1:0] second,
                   input subtract);
        begin
            adder_valid    <= 1'b1;
            adder_a        <= first;
            adder_b        <= second;
            adder_subtract <= subtract;
        end
    endtask

    always @(posedge clk) begin
        if (rst) begin
            state             <= IDLE;
            current_operation <= ADD;
            done              <= 1'b0;
            result            <= 0;
            multiplier_valid  <= 1'b0;
            adder_valid       <= 1'b0;
            multiplier_a      <= 0;
            multiplier_b      <= 0;
            adder_a           <= 0;
            adder_b           <= 0;
            adder_subtract    <= 1'b0;
            addend            <= 0;
            second_a          <= 0;
            second_b          <= 0;
            saved_product     <= 0;
        end else begin
            done             <= 1'b0;
            multiplier_valid <= 1'b0;
            adder_valid      <= 1'b0;

            case (state)

                IDLE: begin
                    if (start) begin
                        current_operation <= operation;
                        addend            <= operand_c;
                        case (operation)
                            ADD, SUBTRACT: begin
                                issue_add(operand_a, operand_b, operation == SUBTRACT);
                                state <= WAIT_ADD;
                            end
                            CROSS: begin
                                issue_multiply(rotate_yzx(operand_a), rotate_zxy(operand_b));
                                second_a <= rotate_zxy(operand_a);
                                second_b <= rotate_yzx(operand_b);
                                state    <= CROSS_SECOND;
                            end
                            default: begin   // MULTIPLY, MULTIPLY_ADD, DOT
                                issue_multiply(operand_a, operand_b);
                                state <= WAIT_MULTIPLY;
                            end
                        endcase
                    end
                end

                WAIT_MULTIPLY: begin
                    if (product_valid[0]) begin
                        case (current_operation)
                            MULTIPLY_ADD: begin
                                issue_add(product, addend, 1'b0);
                                state <= WAIT_ADD;
                            end
                            DOT: begin
                                // x lane: x + y; z is added in the next step
                                saved_product <= product;
                                issue_add(product, rotate_yzx(product), 1'b0);
                                state <= WAIT_DOT_PARTIAL;
                            end
                            default: begin   // MULTIPLY
                                result <= product;
                                done   <= 1'b1;
                                state  <= IDLE;
                            end
                        endcase
                    end
                end

                WAIT_DOT_PARTIAL: begin
                    if (sum_valid[0]) begin
                        issue_add(broadcast(vector_x(sum)), broadcast(vector_z(saved_product)), 1'b0);
                        state <= WAIT_ADD;
                    end
                end

                CROSS_SECOND: begin
                    issue_multiply(second_a, second_b);
                    state <= CROSS_WAIT_FIRST;
                end

                CROSS_WAIT_FIRST: begin
                    if (product_valid[0]) begin
                        saved_product <= product;
                        state         <= CROSS_WAIT_SECOND;
                    end
                end

                CROSS_WAIT_SECOND: begin
                    if (product_valid[0]) begin
                        issue_add(saved_product, product, 1'b1);
                        state <= WAIT_ADD;
                    end
                end

                WAIT_ADD: begin
                    if (sum_valid[0]) begin
                        result <= sum;
                        done   <= 1'b1;
                        state  <= IDLE;
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
