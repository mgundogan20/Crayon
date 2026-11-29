`timescale 1ns / 1ps
// Unit test of the tagged Floating-Point IPs (*_tagged), the building blocks of
// the multithreaded stage engines. Every IP gets an operation on every clock
// (a burst, a gap, then a second burst), each with its own tag on
// s_axis_a_tuser. Each result must come back in issue order with its own tag on
// m_axis_result_tuser, the right value, and exactly its latency
// (float_latencies.vh) after it was issued.
module tagged_ip_tb #(
    parameter integer tag_bytes = 2   // must match A_TUSER_Width in create_ip.tcl
);

    `include "testbench_checks.vh"
    `include "float_latencies.vh"

    localparam integer TAG_BITS        = tag_bytes*8;
    localparam integer FIRST_BURST     = 32;   // back-to-back operations, more than any latency
    localparam integer GAP             = 3;
    localparam integer OPERATION_COUNT = 48;
    localparam integer UNIT_COUNT      = 5;
    localparam integer ADD = 0, MULTIPLY = 1, DIVIDE = 2, SQUARE_ROOT = 3, FROM_INTEGER = 4;

    reg clk = 1'b0;
    always #5 clk = ~clk;

    integer cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;

    // ---- shared stimulus: operation k uses a = k + 1, b = k + 2 -------------
    reg                valid = 1'b0;
    reg [31:0]         operand_a, operand_b;
    reg [31:0]         integer_operand;
    reg                subtract;
    reg [TAG_BITS-1:0] tag;

    // ---- the five IPs -------------------------------------------------------
    wire [UNIT_COUNT-1:0] result_valid;
    wire [31:0]           result     [0:UNIT_COUNT-1];
    wire [TAG_BITS-1:0]   result_tag [0:UNIT_COUNT-1];

    float_add_subtract_tagged adder (
        .aclk(clk),
        .s_axis_a_tvalid(valid), .s_axis_a_tdata(operand_a), .s_axis_a_tuser(tag),
        .s_axis_b_tvalid(valid), .s_axis_b_tdata(operand_b),
        .s_axis_operation_tvalid(valid), .s_axis_operation_tdata({7'd0, subtract}),
        .m_axis_result_tvalid(result_valid[ADD]), .m_axis_result_tdata(result[ADD]),
        .m_axis_result_tuser(result_tag[ADD])
    );

    float_multiply_tagged multiplier (
        .aclk(clk),
        .s_axis_a_tvalid(valid), .s_axis_a_tdata(operand_a), .s_axis_a_tuser(tag ^ 16'h1000),
        .s_axis_b_tvalid(valid), .s_axis_b_tdata(operand_b),
        .m_axis_result_tvalid(result_valid[MULTIPLY]), .m_axis_result_tdata(result[MULTIPLY]),
        .m_axis_result_tuser(result_tag[MULTIPLY])
    );

    float_divide_tagged divider (
        .aclk(clk),
        .s_axis_a_tvalid(valid), .s_axis_a_tdata(operand_a), .s_axis_a_tuser(tag ^ 16'h2000),
        .s_axis_b_tvalid(valid), .s_axis_b_tdata(operand_b),
        .m_axis_result_tvalid(result_valid[DIVIDE]), .m_axis_result_tdata(result[DIVIDE]),
        .m_axis_result_tuser(result_tag[DIVIDE])
    );

    float_square_root_tagged square_root (
        .aclk(clk),
        .s_axis_a_tvalid(valid), .s_axis_a_tdata(operand_a), .s_axis_a_tuser(tag ^ 16'h3000),
        .m_axis_result_tvalid(result_valid[SQUARE_ROOT]), .m_axis_result_tdata(result[SQUARE_ROOT]),
        .m_axis_result_tuser(result_tag[SQUARE_ROOT])
    );

    float_from_integer_tagged converter (
        .aclk(clk),
        .s_axis_a_tvalid(valid), .s_axis_a_tdata(integer_operand), .s_axis_a_tuser(tag ^ 16'h4000),
        .m_axis_result_tvalid(result_valid[FROM_INTEGER]), .m_axis_result_tdata(result[FROM_INTEGER]),
        .m_axis_result_tuser(result_tag[FROM_INTEGER])
    );

    // ---- expected results ---------------------------------------------------
    integer issue_cycle [0:OPERATION_COUNT-1];
    integer received    [0:UNIT_COUNT-1];
    integer latency     [0:UNIT_COUNT-1];
    integer tag_offset  [0:UNIT_COUNT-1];

    function real expected_value(input integer unit, input integer k);
        real a, b;
        begin
            a = k + 1;
            b = k + 2;
            case (unit)
                ADD:          expected_value = k[0] ? a - b : a + b;
                MULTIPLY:     expected_value = a * b;
                DIVIDE:       expected_value = a / b;
                SQUARE_ROOT:  expected_value = $sqrt(a);
                default:      expected_value = k - 20;   // FROM_INTEGER
            endcase
        end
    endfunction

    // Every result: in order, with its tag, its value and its latency. The
    // driver sets valid on clock edge c (issue_cycle) and the IP samples it on
    // edge c + 1; the result is seen here LATENCY edges after that.
    integer unit;
    reg [8*40-1:0] label;
    always @(posedge clk) begin
        for (unit = 0; unit < UNIT_COUNT; unit = unit + 1) begin
            if (result_valid[unit]) begin
                if (received[unit] >= OPERATION_COUNT) begin
                    $sformat(label, "unit %0d extra result", unit);
                    check_condition(label, 1'b0);
                end else begin
                    $sformat(label, "unit %0d op %0d tag", unit, received[unit]);
                    check_condition(label, result_tag[unit] === (received[unit] ^ tag_offset[unit]));
                    $sformat(label, "unit %0d op %0d latency", unit, received[unit]);
                    if (cycle - issue_cycle[received[unit]] - 1 != latency[unit])
                        $display("unit %0d op %0d: latency %0d, expected %0d", unit, received[unit],
                                 cycle - issue_cycle[received[unit]] - 1, latency[unit]);
                    check_condition(label, cycle - issue_cycle[received[unit]] - 1 == latency[unit]);
                    $sformat(label, "unit %0d op %0d value", unit, received[unit]);
                    check_float(label, expected_value(unit, received[unit]), result[unit], 1e-6);
                end
                received[unit] = received[unit] + 1;
            end
        end
    end

    integer k;
    initial begin
        latency[ADD]          = ADD_LATENCY;          tag_offset[ADD]          = 16'h0000;
        latency[MULTIPLY]     = MULTIPLY_LATENCY;     tag_offset[MULTIPLY]     = 16'h1000;
        latency[DIVIDE]       = DIVIDE_LATENCY;       tag_offset[DIVIDE]       = 16'h2000;
        latency[SQUARE_ROOT]  = SQUARE_ROOT_LATENCY;  tag_offset[SQUARE_ROOT]  = 16'h3000;
        latency[FROM_INTEGER] = FROM_INTEGER_LATENCY; tag_offset[FROM_INTEGER] = 16'h4000;
        for (unit = 0; unit < UNIT_COUNT; unit = unit + 1) received[unit] = 0;

        repeat (5) @(posedge clk);
        for (k = 0; k < OPERATION_COUNT; k = k + 1) begin
            @(posedge clk);   // the previous operation is sampled on this edge
            if (k == FIRST_BURST) begin
                valid <= 1'b0;
                repeat (GAP) @(posedge clk);
            end
            issue_cycle[k]  = cycle;
            valid           <= 1'b1;
            operand_a       <= float_bits(k + 1);
            operand_b       <= float_bits(k + 2);
            integer_operand <= k - 20;
            subtract        <= k[0];
            tag             <= k;
        end
        @(posedge clk);
        valid <= 1'b0;

        repeat (DIVIDE_LATENCY + 10) @(posedge clk);
        for (unit = 0; unit < UNIT_COUNT; unit = unit + 1) begin
            $sformat(label, "unit %0d result count", unit);
            check_condition(label, received[unit] == OPERATION_COUNT);
        end
        report_results;
        $finish;
    end

endmodule
