// Combinational float32 / float3 helpers, `include'd inside a module body.
// The including module must declare float_bytes and vector_bytes.
// Floats are compared as sign-magnitude integers, which is exact for every
// finite value and for infinities; +0 and -0 compare equal. NaN is not
// handled (the tracer never produces one on purpose). A float3 holds x in
// the low float_bytes, then y, then z.

localparam integer FLOAT_BITS = float_bytes*8;

// Constants (IEEE-754 single bit patterns)
localparam [FLOAT_BITS-1:0] FLOAT_ZERO    = 32'h00000000;
localparam [FLOAT_BITS-1:0] FLOAT_HALF    = 32'h3F000000;
localparam [FLOAT_BITS-1:0] FLOAT_ONE     = 32'h3F800000;
localparam [FLOAT_BITS-1:0] FLOAT_TWO     = 32'h40000000;
localparam [FLOAT_BITS-1:0] FLOAT_LARGEST = 32'h7F7FFFFF;   // largest finite float

function float_is_zero(input [FLOAT_BITS-1:0] value);
    float_is_zero = (value[FLOAT_BITS-2:0] == 0);
endfunction

function float_is_negative(input [FLOAT_BITS-1:0] value);
    float_is_negative = value[FLOAT_BITS-1] && !float_is_zero(value);
endfunction

// value > 0
function float_is_positive(input [FLOAT_BITS-1:0] value);
    float_is_positive = !value[FLOAT_BITS-1] && !float_is_zero(value);
endfunction

// first < second
function float_less_than(input [FLOAT_BITS-1:0] first, input [FLOAT_BITS-1:0] second);
    begin
        if (float_is_zero(first) && float_is_zero(second))
            float_less_than = 1'b0;
        else if (first[FLOAT_BITS-1] != second[FLOAT_BITS-1])
            float_less_than = first[FLOAT_BITS-1];
        else if (!first[FLOAT_BITS-1])
            float_less_than = first[FLOAT_BITS-2:0] < second[FLOAT_BITS-2:0];
        else
            float_less_than = first[FLOAT_BITS-2:0] > second[FLOAT_BITS-2:0];
    end
endfunction

function [FLOAT_BITS-1:0] float_minimum(input [FLOAT_BITS-1:0] first, input [FLOAT_BITS-1:0] second);
    float_minimum = float_less_than(second, first) ? second : first;
endfunction

function [FLOAT_BITS-1:0] float_maximum(input [FLOAT_BITS-1:0] first, input [FLOAT_BITS-1:0] second);
    float_maximum = float_less_than(first, second) ? second : first;
endfunction

function [FLOAT_BITS-1:0] float_absolute(input [FLOAT_BITS-1:0] value);
    float_absolute = {1'b0, value[FLOAT_BITS-2:0]};
endfunction

// float3 helpers
function [vector_bytes*8-1:0] make_vector(input [FLOAT_BITS-1:0] x, input [FLOAT_BITS-1:0] y,
                                          input [FLOAT_BITS-1:0] z);
    make_vector = {z, y, x};
endfunction

// (value, value, value)
function [vector_bytes*8-1:0] broadcast(input [FLOAT_BITS-1:0] value);
    broadcast = {value, value, value};
endfunction

function [FLOAT_BITS-1:0] vector_x(input [vector_bytes*8-1:0] vector);
    vector_x = vector[0 +: FLOAT_BITS];
endfunction

function [FLOAT_BITS-1:0] vector_y(input [vector_bytes*8-1:0] vector);
    vector_y = vector[FLOAT_BITS +: FLOAT_BITS];
endfunction

function [FLOAT_BITS-1:0] vector_z(input [vector_bytes*8-1:0] vector);
    vector_z = vector[2*FLOAT_BITS +: FLOAT_BITS];
endfunction

// (y, z, x): with rotate_zxy, a x b = yzx(a)*zxy(b) - zxy(a)*yzx(b)
function [vector_bytes*8-1:0] rotate_yzx(input [vector_bytes*8-1:0] vector);
    rotate_yzx = make_vector(vector_y(vector), vector_z(vector), vector_x(vector));
endfunction

// (z, x, y)
function [vector_bytes*8-1:0] rotate_zxy(input [vector_bytes*8-1:0] vector);
    rotate_zxy = make_vector(vector_z(vector), vector_x(vector), vector_y(vector));
endfunction

function vector_is_zero(input [vector_bytes*8-1:0] vector);
    vector_is_zero = float_is_zero(vector_x(vector)) && float_is_zero(vector_y(vector))
                  && float_is_zero(vector_z(vector));
endfunction
