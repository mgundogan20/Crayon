// Shared pass/fail bookkeeping for the unit testbenches, `include'd inside a
// testbench module. Float results are compared with a tolerance because the
// hardware's operation order (and the IP's rounding) differs from a real-number
// reference: |actual - expected| <= tolerance * max(1, |expected|).

`include "float_conversions.vh"

integer pass_count = 0;
integer fail_count = 0;

function real absolute_real(input real value);
    absolute_real = (value < 0.0) ? -value : value;
endfunction

task check_condition(input [8*40-1:0] label, input condition);
    begin
        if (condition)
            pass_count = pass_count + 1;
        else begin
            $display("%0s: FAILED", label);
            fail_count = fail_count + 1;
        end
    end
endtask

task check_float(input [8*40-1:0] label, input real expected, input [31:0] actual,
                 input real tolerance);
    real actual_real;
    real scale;
    begin
        actual_real = single_to_real(actual);
        scale = (absolute_real(expected) > 1.0) ? absolute_real(expected) : 1.0;
        if (absolute_real(actual_real - expected) <= tolerance * scale)
            pass_count = pass_count + 1;
        else begin
            $display("%0s: expected %f, got %f (%h)", label, expected, actual_real, actual);
            fail_count = fail_count + 1;
        end
    end
endtask

// float3 with x in the low word
task check_vector(input [8*40-1:0] label, input real expected_x, input real expected_y,
                  input real expected_z, input [95:0] actual, input real tolerance);
    begin
        check_float(label, expected_x, actual[31:0],  tolerance);
        check_float(label, expected_y, actual[63:32], tolerance);
        check_float(label, expected_z, actual[95:64], tolerance);
    end
endtask

task report_results;
    begin
        $display("");
        $display("%0d/%0d checks passed", pass_count, pass_count + fail_count);
        if (fail_count == 0)
            $display("ALL TESTS PASSED");
        else
            $display("TESTS FAILED");
    end
endtask
