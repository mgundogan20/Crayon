`timescale 1ns / 1ps
// xorshift32 pseudo-random generator. 'load' reseeds it (a zero seed is
// replaced by 1, since zero is a fixed point of xorshift); 'advance' steps
// it once. 'value' is the current state.
// The shift constants 13/17/5 are xorshift32's: seed_bytes must stay 4.
module random_generator #(
    parameter integer seed_bytes = 4   // u32 random seed / random value
)(
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    load,
    input  wire [seed_bytes*8-1:0] seed,
    input  wire                    advance,
    output reg  [seed_bytes*8-1:0] value
);

    wire [seed_bytes*8-1:0] shifted_left_13  = value ^ (value << 13);
    wire [seed_bytes*8-1:0] shifted_right_17 = shifted_left_13 ^ (shifted_left_13 >> 17);
    wire [seed_bytes*8-1:0] next_value       = shifted_right_17 ^ (shifted_right_17 << 5);

    always @(posedge clk) begin
        if (rst)
            value <= 1;
        else if (load)
            value <= (seed == 0) ? 1 : seed;
        else if (advance)
            value <= next_value;
    end

endmodule
