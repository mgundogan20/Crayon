`timescale 1ns / 1ps
// Primary ray generation (STUB). Intended behaviour mirrors
// FakePGA.GeneratePrimaries: direction = normalize(forward
//   + (pixel_x - x_resolution/2) * angle_step * right
//   + (pixel_y - y_resolution/2) * angle_step * up),
// jittered by up to angle_step/2 using random_value.
// The stub returns origin = camera origin and direction = camera forward,
// one clock after start.
module ray_generator #(
    parameter integer float_bytes      = 4,    // IEEE-754 single
    parameter integer vector_bytes     = 3*4,  // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,    // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4     // u32 random seed / random value
)(
    input  wire                          clk,
    input  wire                          rst,
    input  wire                          start,
    input  wire [resolution_bytes*8-1:0] pixel_x,
    input  wire [resolution_bytes*8-1:0] pixel_y,
    input  wire [resolution_bytes*8-1:0] x_resolution,
    input  wire [resolution_bytes*8-1:0] y_resolution,
    input  wire [vector_bytes*8-1:0]     camera_origin,
    input  wire [vector_bytes*8-1:0]     camera_forward,
    input  wire [vector_bytes*8-1:0]     camera_right,
    input  wire [vector_bytes*8-1:0]     camera_up,
    input  wire [float_bytes*8-1:0]      angle_step,
    input  wire [seed_bytes*8-1:0]       random_value,
    output reg                           ray_valid,
    output reg  [vector_bytes*8-1:0]     ray_origin,
    output reg  [vector_bytes*8-1:0]     ray_direction
);

    always @(posedge clk) begin
        if (rst) begin
            ray_valid     <= 1'b0;
            ray_origin    <= 0;
            ray_direction <= 0;
        end else begin
            ray_valid <= 1'b0;
            if (start) begin
                ray_origin    <= camera_origin;
                ray_direction <= camera_forward;
                ray_valid     <= 1'b1;
            end
        end
    end

endmodule
