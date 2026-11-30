`timescale 1ns / 1ps
// Holds the camera record of the last render command and splits it into
// named fields. A write is ignored while a frame is being rendered, so the
// camera never changes in the middle of a frame. camera_valid pulses for one
// clock in the cycle after an accepted write, when the fields are valid; it
// is the start signal for the frame.
//
// Record layout, low bytes first (little-endian, LSB byte first on UART):
//   x_resolution  resolution_bytes
//   y_resolution  resolution_bytes
//   seed          seed_bytes
//   origin        vector_bytes (x in the low bytes)
//   forward       vector_bytes
//   right         vector_bytes
//   up            vector_bytes
//   angle_step    float_bytes, radians between neighbouring pixels
// camera_bytes must equal the sum of these.
module camera_register #(
    parameter integer camera_bytes     = 2+2+4+(4*3*4)+4,  // u16 x_resolution, y_resolution, u32 seed, float3 origin, forward, right, up, float angle_step
    parameter integer float_bytes      = 4,                // IEEE-754 single
    parameter integer vector_bytes     = 3*4,              // float3 x, y, z (x in the low bytes)
    parameter integer resolution_bytes = 2,                // u16 pixel count / pixel coordinate
    parameter integer seed_bytes       = 4                 // u32 random seed / random value
)(
    input  wire                          clk,
    input  wire                          rst,
    input  wire [camera_bytes*8-1:0]     camera_record,
    input  wire                          camera_write,
    input  wire                          frame_busy,
    output reg                           camera_valid,
    output wire [resolution_bytes*8-1:0] x_resolution,
    output wire [resolution_bytes*8-1:0] y_resolution,
    output wire [seed_bytes*8-1:0]       seed,
    output wire [vector_bytes*8-1:0]     camera_origin,
    output wire [vector_bytes*8-1:0]     camera_forward,
    output wire [vector_bytes*8-1:0]     camera_right,
    output wire [vector_bytes*8-1:0]     camera_up,
    output wire [float_bytes*8-1:0]      angle_step
);

    // Bit offset of each field in the record
    localparam integer X_RESOLUTION_OFFSET = 0;
    localparam integer Y_RESOLUTION_OFFSET = X_RESOLUTION_OFFSET + resolution_bytes*8;
    localparam integer SEED_OFFSET         = Y_RESOLUTION_OFFSET + resolution_bytes*8;
    localparam integer ORIGIN_OFFSET       = SEED_OFFSET         + seed_bytes*8;
    localparam integer FORWARD_OFFSET      = ORIGIN_OFFSET       + vector_bytes*8;
    localparam integer RIGHT_OFFSET        = FORWARD_OFFSET      + vector_bytes*8;
    localparam integer UP_OFFSET           = RIGHT_OFFSET        + vector_bytes*8;
    localparam integer ANGLE_STEP_OFFSET   = UP_OFFSET           + vector_bytes*8;

    reg [camera_bytes*8-1:0] record;

    always @(posedge clk) begin
        if (rst) begin
            record       <= 0;
            camera_valid <= 1'b0;
        end else begin
            camera_valid <= 1'b0;
            if (camera_write && !frame_busy) begin
                record       <= camera_record;
                camera_valid <= 1'b1;
            end
        end
    end

    assign x_resolution   = record[X_RESOLUTION_OFFSET +: resolution_bytes*8];
    assign y_resolution   = record[Y_RESOLUTION_OFFSET +: resolution_bytes*8];
    assign seed           = record[SEED_OFFSET         +: seed_bytes*8];
    assign camera_origin  = record[ORIGIN_OFFSET       +: vector_bytes*8];
    assign camera_forward = record[FORWARD_OFFSET      +: vector_bytes*8];
    assign camera_right   = record[RIGHT_OFFSET        +: vector_bytes*8];
    assign camera_up      = record[UP_OFFSET           +: vector_bytes*8];
    assign angle_step     = record[ANGLE_STEP_OFFSET   +: float_bytes*8];

endmodule
