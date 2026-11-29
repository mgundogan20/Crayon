`timescale 1ns / 1ps
// Unit test of vector_unit: every operation once, plus back-to-back use.
module vector_unit_tb;

    `include "testbench_checks.vh"

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg         start = 1'b0;
    reg  [2:0]  operation;
    reg  [95:0] operand_a, operand_b, operand_c;
    wire        done;
    wire [95:0] result;

    vector_unit vector_unit (
        .clk(clk), .rst(rst), .start(start), .operation(operation),
        .operand_a(operand_a), .operand_b(operand_b), .operand_c(operand_c),
        .done(done), .result(result)
    );

    task run(input [2:0] selected_operation, input [95:0] first, input [95:0] second,
             input [95:0] third);
        begin
            @(posedge clk);
            operation <= selected_operation;
            operand_a <= first;
            operand_b <= second;
            operand_c <= third;
            start     <= 1'b1;
            @(posedge clk);
            start     <= 1'b0;
            @(posedge clk);
            while (!done) @(posedge clk);
        end
    endtask

    localparam [2:0] ADD = 3'd0, SUBTRACT = 3'd1, MULTIPLY = 3'd2, MULTIPLY_ADD = 3'd3,
                     DOT = 3'd4, CROSS = 3'd5;

    initial begin
        repeat (5) @(posedge clk);
        rst = 1'b0;

        run(ADD, vector_bits(1, 2, 3), vector_bits(0.5, -4, 10), 0);
        check_vector("add", 1.5, -2, 13, result, 1e-6);

        run(SUBTRACT, vector_bits(1, 2, 3), vector_bits(0.5, -4, 10), 0);
        check_vector("subtract", 0.5, 6, -7, result, 1e-6);

        run(MULTIPLY, vector_bits(1, 2, 3), vector_bits(0.5, -4, 10), 0);
        check_vector("multiply", 0.5, -8, 30, result, 1e-6);

        run(MULTIPLY_ADD, vector_bits(1, 2, 3), vector_bits(2, 2, 2), vector_bits(1, 1, -10));
        check_vector("multiply_add", 3, 5, -4, result, 1e-6);

        run(DOT, vector_bits(1, 2, 3), vector_bits(4, -5, 6), 0);
        check_vector("dot", 12, 12, 12, result, 1e-6);

        run(CROSS, vector_bits(1, 0, 0), vector_bits(0, 1, 0), 0);
        check_vector("cross x*y", 0, 0, 1, result, 1e-6);

        run(CROSS, vector_bits(1, 2, 3), vector_bits(4, 5, 6), 0);
        check_vector("cross", -3, 6, -3, result, 1e-6);

        // result holds after done
        repeat (20) @(posedge clk);
        check_vector("result held", -3, 6, -3, result, 1e-6);

        report_results;
        $finish;
    end

endmodule
