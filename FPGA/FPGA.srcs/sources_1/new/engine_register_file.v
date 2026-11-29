`timescale 1ns / 1ps
// Register file of a stage_engine: register_count float3 registers per context,
// one write port (lane-masked) and two asynchronous read ports (sources A and B).
// Built as distributed RAM: one bank per lane, each duplicated for the second
// read port. Contents are not cleared; programs write a register before reading
// it (the microcode interpreter enforces this).
module engine_register_file #(
    parameter integer float_bytes    = 4,     // IEEE-754 single
    parameter integer vector_bytes   = 3*4,   // float3 x, y, z (x in the low bytes)
    parameter integer context_count  = 8,
    parameter integer register_count = 16
)(
    input  wire                                                   clk,
    input  wire [2:0]                                             write_mask,    // lane write enables, bit 0 = x
    input  wire [$clog2(context_count)+$clog2(register_count)-1:0] write_address, // {context, register}
    input  wire [vector_bytes*8-1:0]                              write_data,
    input  wire [$clog2(context_count)+$clog2(register_count)-1:0] read_address_a,
    output wire [vector_bytes*8-1:0]                              read_data_a,
    input  wire [$clog2(context_count)+$clog2(register_count)-1:0] read_address_b,
    output wire [vector_bytes*8-1:0]                              read_data_b
);

    localparam integer FLOAT_BITS = float_bytes*8;
    localparam integer DEPTH      = context_count*register_count;

    genvar lane;
    generate
        for (lane = 0; lane < 3; lane = lane + 1) begin : lane_bank
            (* ram_style = "distributed" *) reg [FLOAT_BITS-1:0] copy_a [0:DEPTH-1];
            (* ram_style = "distributed" *) reg [FLOAT_BITS-1:0] copy_b [0:DEPTH-1];
            always @(posedge clk) begin
                if (write_mask[lane]) begin
                    copy_a[write_address] <= write_data[lane*FLOAT_BITS +: FLOAT_BITS];
                    copy_b[write_address] <= write_data[lane*FLOAT_BITS +: FLOAT_BITS];
                end
            end
            assign read_data_a[lane*FLOAT_BITS +: FLOAT_BITS] = copy_a[read_address_a];
            assign read_data_b[lane*FLOAT_BITS +: FLOAT_BITS] = copy_b[read_address_b];
        end
    endgenerate

endmodule
