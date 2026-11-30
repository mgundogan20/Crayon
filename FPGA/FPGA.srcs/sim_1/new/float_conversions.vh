// float32 <-> real helpers for testbenches, `include'd inside a module.
// Plain Verilog (no shortreal).

// float32 bits <-> real without SystemVerilog's shortreal: go through the
// double-precision $realtobits/$bitstoreal. Denormals become 0 (like the IP).
function real single_to_real(input [31:0] single);
    reg [63:0] double;
    begin
        if (single[30:23] == 0)
            double = {single[31], 63'd0};
        else if (single[30:23] == 8'hFF)
            double = {single[31], 11'h7FF, single[22:0], 29'd0};
        else
            double = {single[31], {3'd0, single[30:23]} - 11'd127 + 11'd1023, single[22:0], 29'd0};
        single_to_real = $bitstoreal(double);
    end
endfunction

function [31:0] real_to_single(input real value);
    reg [63:0] double;
    reg [24:0] rounded;   // 1.mantissa with one carry bit, rounded to nearest
    integer    exponent;
    begin
        double = $realtobits(value);
        if (double[62:52] == 0)
            real_to_single = {double[63], 31'd0};
        else begin
            rounded  = {2'b01, double[51:29]} + double[28];
            exponent = double[62:52] - 1023 + 127;
            if (rounded[24]) begin
                rounded  = rounded >> 1;
                exponent = exponent + 1;
            end
            if (exponent <= 0)
                real_to_single = {double[63], 31'd0};
            else if (exponent >= 255)
                real_to_single = {double[63], 8'hFF, 23'd0};
            else
                real_to_single = {double[63], exponent[7:0], rounded[22:0]};
        end
    end
endfunction

function [31:0] float_bits(input real value);
    float_bits = real_to_single(value);
endfunction

function [95:0] vector_bits(input real x, input real y, input real z);
    vector_bits = {real_to_single(z), real_to_single(y), real_to_single(x)};
endfunction
