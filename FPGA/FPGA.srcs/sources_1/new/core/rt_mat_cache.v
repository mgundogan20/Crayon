`timescale 1ns / 1ps
// Decoded copy of the material table in registers, written alongside mat_mem by the UART loader.
// Materials are few and read every cycle from several places, so they live in fabric with four
// independent combinational read ports instead of block RAM.
//
// Record (25 bytes, little-endian): smoothness u8, emission Q16.16 x3, diffuse Q16.16 x3.
// Read data: {emissive, smoothness[7:0], diffuse z,y,x (18-bit), emission z,y,x (25-bit)}.
// Emission saturates to +/-256 and diffuse to [-2, 2). Indices beyond the cache read as zero.
module rt_mat_cache #(
    parameter integer NM = 16
)(
    input  wire          clk,
    input  wire          we,
    input  wire [7:0]    waddr,
    input  wire [199:0]  wdata,
    input  wire [7:0]    idx_a, idx_b, idx_c, idx_d,
    output wire [137:0]  mat_a, mat_b, mat_c, mat_d
);
    function automatic signed [17:0] sat18(input signed [31:0] v);
        if (v > 32'sd131071)       sat18 = 18'sd131071;
        else if (v < -32'sd131071) sat18 = -18'sd131071;
        else                       sat18 = v[17:0];
    endfunction
    function automatic signed [24:0] sat25(input signed [31:0] v);
        if (v > 32'sd16777215)       sat25 = 25'sd16777215;
        else if (v < -32'sd16777215) sat25 = -25'sd16777215;
        else                         sat25 = v[24:0];
    endfunction

    reg [137:0] table_r [0:NM-1];
    integer i;
    initial for (i = 0; i < NM; i = i + 1) table_r[i] = 138'd0;

    wire emissive = (wdata[39:8] != 0) || (wdata[71:40] != 0) || (wdata[103:72] != 0);
    always @(posedge clk) begin
        if (we && waddr < NM)
            table_r[waddr] <= {emissive, wdata[7:0],
                               sat18(wdata[199:168]), sat18(wdata[167:136]), sat18(wdata[135:104]),
                               sat25(wdata[103:72]), sat25(wdata[71:40]), sat25(wdata[39:8])};
    end

    assign mat_a = (idx_a < NM) ? table_r[idx_a] : 138'd0;
    assign mat_b = (idx_b < NM) ? table_r[idx_b] : 138'd0;
    assign mat_c = (idx_c < NM) ? table_r[idx_c] : 138'd0;
    assign mat_d = (idx_d < NM) ? table_r[idx_d] : 138'd0;
endmodule
