// xorshift32 step (shifts 13, 17, 5), shared by random_generator and
// random_server; `include'd inside a module body. Zero is a fixed point, so
// seeds of zero are replaced by 1 by the modules.
function [31:0] xorshift32_next(input [31:0] value);
    reg [31:0] shifted;
    begin
        shifted         = value ^ (value << 13);
        shifted         = shifted ^ (shifted >> 17);
        xorshift32_next = shifted ^ (shifted << 5);
    end
endfunction
