`timescale 1ns / 1ps
// Block-floating-point reciprocal of a signed integer, fully pipelined, latency 13.
//
//   1 / x  ~=  sign * rm * 2^-23 * 2^-p,     rm in (2^22, 2^23], p = index of the MSB of |x|
//
// so for any fixed-point numerator n with the same scale as x, n / x * 2^16 = (n * rm) >> (p + 7).
// A 1024-entry seed table plus one Newton-Raphson step gives about 2^-21 relative error; exact
// powers of two return rm = 2^23 exactly so that ratios such as t = 2.0 stay exact.
module rt_recip #(
    parameter integer TAGW = 1
)(
    input  wire                 clk,
    input  wire                 rst,
    input  wire                 in_valid,
    input  wire signed [31:0]   x,
    input  wire [TAGW-1:0]      in_tag,
    output wire                 out_valid,
    output reg  [23:0]          rm,
    output reg  [4:0]           p,
    output reg                  neg,
    output reg                  zero,
    output wire [TAGW-1:0]      out_tag
);
    localparam integer LAT = 13;

    function automatic [4:0] msb32(input [31:0] v);
        integer i;
        begin
            msb32 = 5'd0;
            for (i = 0; i < 32; i = i + 1)
                if (v[i]) msb32 = i[4:0];
        end
    endfunction

    // T1: magnitude
    reg [31:0] ax1;
    reg        neg1, zero1;
    always @(posedge clk) begin
        ax1   <= x[31] ? (~x + 1'b1) : x;
        neg1  <= x[31];
        zero1 <= (x == 32'sd0);
    end

    // T2: MSB position
    reg [31:0] ax2;
    reg [4:0]  p2;
    reg        neg2, zero2;
    always @(posedge clk) begin
        ax2   <= ax1;
        p2    <= msb32(ax1);
        neg2  <= neg1;
        zero2 <= zero1;
    end

    // T3: normalized mantissa xn in [2^31, 2^32)
    reg [31:0] xn3;
    reg [4:0]  p3;
    reg        neg3, zero3;
    always @(posedge clk) begin
        xn3   <= ax2 << (5'd31 - p2);
        p3    <= p2;
        neg3  <= neg2;
        zero3 <= zero2;
    end

    // T4: seed y0 ~ 1 / xn in Q1.16 (registered table read)
    wire [16:0] y0_4;
    rt_recip_lut seed_lut(.clk(clk), .addr(xn3[30:21]), .data(y0_4));
    reg [31:0] xn4;
    reg        exact4;
    always @(posedge clk) begin
        xn4    <= xn3;
        exact4 <= (xn3[30:0] == 31'd0);
    end

    // T4 -> T8: e = xn * y0 (Q1.23 x Q1.16 = Q2.39, ~1.0)
    wire signed [42:0] e8;
    rt_mul #(.WA(25), .WB(18)) mul_e(
        .clk(clk), .a({1'b0, xn4[31:8]}), .b({1'b0, y0_4}), .p(e8));

    // f = 2 - e in Q1.23
    wire signed [42:0] f_full = (43'sd1 <<< 40) - e8;
    wire signed [24:0] f8 = f_full[40:16];

    wire [16:0] y0_8;
    rt_delay #(.W(17), .N(4)) d_y0(.clk(clk), .d(y0_4), .q(y0_8));

    // T8 -> T12: y1 = y0 * f (Q1.16 x Q1.23 = Q2.39)
    wire signed [42:0] y1_12;
    rt_mul #(.WA(18), .WB(25)) mul_y(
        .clk(clk), .a({1'b0, y0_8}), .b(f8), .p(y1_12));

    reg [4:0] p3_4;
    reg       neg3_4, zero3_4;
    always @(posedge clk) begin
        p3_4    <= p3;
        neg3_4  <= neg3;
        zero3_4 <= zero3;
    end
    wire        exact12;
    wire [4:0]  p12;
    wire        neg12, zero12;
    rt_delay #(.W(8), .N(8)) d_side(.clk(clk),
        .d({exact4, p3_4, neg3_4, zero3_4}), .q({exact12, p12, neg12, zero12}));

    // T13: output
    always @(posedge clk) begin
        rm   <= exact12 ? 24'h800000 : y1_12[39:16];
        p    <= p12;
        neg  <= neg12;
        zero <= zero12;
    end

    rt_vdelay #(.N(LAT)) d_valid(.clk(clk), .rst(rst), .d(in_valid), .q(out_valid));
    rt_delay #(.W(TAGW), .N(LAT)) d_tag(.clk(clk), .d(in_tag), .q(out_tag));
endmodule
