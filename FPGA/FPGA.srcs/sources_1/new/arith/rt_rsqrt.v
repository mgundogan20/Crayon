`timescale 1ns / 1ps
// Block-floating-point reciprocal square root of an unsigned integer, pipelined, latency 17.
//
//   1 / sqrt(x)  ~=  m * 2^-23 * 2^-e,     m in (2^22, 2^23], e = floor(msb(x) / 2)
//
// Seed table on the normalized mantissa (in [1, 4)) plus one Newton-Raphson step:
// y1 = y0 * (3 - xn * y0^2) / 2, about 2^-19 relative error or better.
module rt_rsqrt #(
    parameter integer W    = 40,
    parameter integer TAGW = 1
)(
    input  wire             clk,
    input  wire             rst,
    input  wire             in_valid,
    input  wire [W-1:0]     x,
    input  wire [TAGW-1:0]  in_tag,
    output wire             out_valid,
    output reg  [23:0]      m,
    output reg  [5:0]       e,
    output reg              zero,
    output wire [TAGW-1:0]  out_tag
);
    localparam integer LAT = 17;

    function automatic [5:0] msbw(input [W-1:0] v);
        integer i;
        begin
            msbw = 6'd0;
            for (i = 0; i < W; i = i + 1)
                if (v[i]) msbw = i[5:0];
        end
    endfunction

    // T1
    reg [W-1:0] x1;
    reg         zero1;
    always @(posedge clk) begin
        x1    <= x;
        zero1 <= (x == {W{1'b0}});
    end

    // T2: exponent
    reg [W-1:0] x2;
    reg [5:0]   e2;
    reg         zero2;
    always @(posedge clk) begin
        x2    <= x1;
        e2    <= {1'b0, msbw(x1) >> 1};
        zero2 <= zero1;
    end

    // T3: mantissa xn = x * 2^(30 - 2e), Q2.30 in [1, 4)
    wire [W+29:0] x_wide = {x2, 30'd0} >> {e2, 1'b0};
    reg [31:0] xn3;
    reg [5:0]  e3;
    reg        zero3;
    always @(posedge clk) begin
        xn3   <= x_wide[31:0];
        e3    <= e2;
        zero3 <= zero2;
    end

    // T4: seed y0 ~ 1 / sqrt(xn), Q1.16
    wire [16:0] y0_4;
    rt_rsqrt_lut seed_lut(.clk(clk), .addr(xn3[31:22]), .data(y0_4));
    reg [31:0] xn4;
    reg [5:0]  e4;
    reg        zero4, exact4;
    always @(posedge clk) begin
        xn4    <= xn3;
        e4     <= e3;
        zero4  <= zero3;
        exact4 <= (xn3 == 32'h4000_0000);
    end

    // T4 -> T8: y0^2 (Q2.32), kept as Q0.23
    wire signed [35:0] sq8;
    rt_mul #(.WA(18), .WB(18)) mul_sq(.clk(clk), .a({1'b0, y0_4}), .b({1'b0, y0_4}), .p(sq8));
    wire signed [24:0] s25_8 = {1'b0, sq8[32:9]};

    wire [23:0] xs8;
    rt_delay #(.W(24), .N(4)) d_xs(.clk(clk), .d(xn4[31:8]), .q(xs8));

    // T8 -> T12: xn * y0^2 (Q2.22 x Q0.23 = Q.45, ~1.0)
    wire signed [49:0] t12;
    rt_mul #(.WA(25), .WB(25)) mul_t(.clk(clk), .a({1'b0, xs8}), .b(s25_8), .p(t12));

    // g = (3 - xn * y0^2) / 2 in Q1.23
    wire signed [49:0] g_full = (50'sd3 <<< 45) - t12;
    wire signed [24:0] g12 = g_full[47:23];

    wire [16:0] y0_12;
    rt_delay #(.W(17), .N(8)) d_y0(.clk(clk), .d(y0_4), .q(y0_12));

    // T12 -> T16: y1 = y0 * g (Q1.16 x Q1.23 = Q2.39)
    wire signed [42:0] y1_16;
    rt_mul #(.WA(18), .WB(25)) mul_y(.clk(clk), .a({1'b0, y0_12}), .b(g12), .p(y1_16));

    wire [5:0] e16;
    wire       zero16, exact16;
    rt_delay #(.W(8), .N(12)) d_side(.clk(clk), .d({e4, zero4, exact4}), .q({e16, zero16, exact16}));

    // T17
    always @(posedge clk) begin
        m    <= exact16 ? 24'h800000 : y1_16[39:16];
        e    <= e16;
        zero <= zero16;
    end

    rt_vdelay #(.N(LAT)) d_valid(.clk(clk), .rst(rst), .d(in_valid), .q(out_valid));
    rt_delay #(.W(TAGW), .N(LAT)) d_tag(.clk(clk), .d(in_tag), .q(out_tag));
endmodule
