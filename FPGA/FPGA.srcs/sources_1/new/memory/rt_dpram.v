`timescale 1ns / 1ps
// Simple dual-port block RAM: write on port A, read on port B with two cycles of latency.
// Used for the frame buffer and the light list.
module rt_dpram #(
    parameter integer W  = 24,
    parameter integer AW = 14
)(
    input  wire          clk,
    input  wire          we,
    input  wire [AW-1:0] waddr,
    input  wire [W-1:0]  wdata,
    input  wire [AW-1:0] raddr,
    output reg  [W-1:0]  rdata
);
    (* ram_style = "block" *) reg [W-1:0] memory [0:(1<<AW)-1];
    reg [W-1:0] read_r;
    integer i;
    initial for (i = 0; i < (1<<AW); i = i + 1) memory[i] = {W{1'b0}};
    always @(posedge clk) begin
        if (we) memory[waddr] <= wdata;
        read_r <= memory[raddr];
        rdata  <= read_r;
    end
endmodule
