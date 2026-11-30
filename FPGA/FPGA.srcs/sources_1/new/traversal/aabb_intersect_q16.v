`timescale 1ns / 1ps
// Pipelined Q16.16 ray/AABB slab test (AabbRayMath.Intersect), latency 10, one box per cycle.
//
// The ray's inverse direction comes precomputed per axis from rt_recip (see rt_ray_inv), as
// BvhCore computes SafeInverse once per ray: t = (bound - origin) * (1 / d) is a multiply plus a
// shift. An axis with d == 0 is parallel: it hits only if the origin lies within the slab.
// Accepts tNear == tFar so zero-thickness boxes of axis-aligned triangles still register.
module aabb_intersect_q16 #(
    parameter integer TAGW = 1
)(
    input  wire                clk,
    input  wire                rst,
    input  wire                in_valid,
    input  wire signed [31:0]  min_x, min_y, min_z,
    input  wire signed [31:0]  max_x, max_y, max_z,
    input  wire signed [31:0]  origin_x, origin_y, origin_z,
    input  wire [30:0]         inv_x, inv_y, inv_z,   // {zero, neg, p[4:0], rm[23:0]}
    input  wire signed [31:0]  t_max,
    input  wire [TAGW-1:0]     in_tag,
    output wire                out_valid,
    output reg                 hit,
    output reg  signed [31:0]  t_entry,
    output wire [TAGW-1:0]     out_tag
);
    localparam integer LAT = 10;
    localparam signed [31:0] POS_INF = 32'sh7FFFFFFF;
    localparam signed [31:0] NEG_INF = -32'sh7FFFFFFF;

    // T1: offsets from the origin and parallel-axis rejection
    reg signed [32:0] d0x, d1x, d0y, d1y, d0z, d1z;
    reg [30:0] ix1, iy1, iz1;
    reg signed [31:0] tmax1;
    reg outside1;
    always @(posedge clk) begin
        d0x <= $signed({min_x[31], min_x}) - $signed({origin_x[31], origin_x});
        d1x <= $signed({max_x[31], max_x}) - $signed({origin_x[31], origin_x});
        d0y <= $signed({min_y[31], min_y}) - $signed({origin_y[31], origin_y});
        d1y <= $signed({max_y[31], max_y}) - $signed({origin_y[31], origin_y});
        d0z <= $signed({min_z[31], min_z}) - $signed({origin_z[31], origin_z});
        d1z <= $signed({max_z[31], max_z}) - $signed({origin_z[31], origin_z});
        ix1 <= inv_x; iy1 <= inv_y; iz1 <= inv_z;
        tmax1 <= t_max;
        outside1 <= (inv_x[30] && (origin_x < min_x || origin_x > max_x)) ||
                    (inv_y[30] && (origin_y < min_y || origin_y > max_y)) ||
                    (inv_z[30] && (origin_z < min_z || origin_z > max_z));
    end

    // T1 -> T5: offset * rm
    wire signed [57:0] p0x, p1x, p0y, p1y, p0z, p1z;
    rt_mul #(.WA(33), .WB(25)) m0x(.clk(clk), .a(d0x), .b({1'b0, ix1[23:0]}), .p(p0x));
    rt_mul #(.WA(33), .WB(25)) m1x(.clk(clk), .a(d1x), .b({1'b0, ix1[23:0]}), .p(p1x));
    rt_mul #(.WA(33), .WB(25)) m0y(.clk(clk), .a(d0y), .b({1'b0, iy1[23:0]}), .p(p0y));
    rt_mul #(.WA(33), .WB(25)) m1y(.clk(clk), .a(d1y), .b({1'b0, iy1[23:0]}), .p(p1y));
    rt_mul #(.WA(33), .WB(25)) m0z(.clk(clk), .a(d0z), .b({1'b0, iz1[23:0]}), .p(p0z));
    rt_mul #(.WA(33), .WB(25)) m1z(.clk(clk), .a(d1z), .b({1'b0, iz1[23:0]}), .p(p1z));

    wire [30:0] ix5, iy5, iz5;
    wire signed [31:0] tmax5;
    wire outside5;
    rt_delay #(.W(31*3+32+1), .N(4)) d5(.clk(clk), .d({ix1, iy1, iz1, tmax1, outside1}),
        .q({ix5, iy5, iz5, tmax5, outside5}));

    // T6: scale by 2^-(p+7)
    reg signed [57:0] s0x, s1x, s0y, s1y, s0z, s1z;
    reg [30:0] ix6, iy6, iz6;
    reg signed [31:0] tmax6;
    reg outside6;
    always @(posedge clk) begin
        s0x <= p0x >>> (ix5[28:24] + 6'd7);
        s1x <= p1x >>> (ix5[28:24] + 6'd7);
        s0y <= p0y >>> (iy5[28:24] + 6'd7);
        s1y <= p1y >>> (iy5[28:24] + 6'd7);
        s0z <= p0z >>> (iz5[28:24] + 6'd7);
        s1z <= p1z >>> (iz5[28:24] + 6'd7);
        ix6 <= ix5; iy6 <= iy5; iz6 <= iz5;
        tmax6 <= tmax5;
        outside6 <= outside5;
    end

    // T7: saturate to Q16.16 and apply the direction sign
    function automatic signed [31:0] sat_neg(input signed [57:0] v, input neg);
        reg signed [31:0] s;
        begin
            if (v > 58'sd2147483647)       s = POS_INF;
            else if (v < -58'sd2147483647) s = NEG_INF;
            else                           s = v[31:0];
            sat_neg = neg ? -s : s;
        end
    endfunction

    reg signed [31:0] t0x, t1x, t0y, t1y, t0z, t1z;
    reg parx, pary, parz;
    reg signed [31:0] tmax7;
    reg outside7;
    always @(posedge clk) begin
        t0x <= sat_neg(s0x, ix6[29]); t1x <= sat_neg(s1x, ix6[29]);
        t0y <= sat_neg(s0y, iy6[29]); t1y <= sat_neg(s1y, iy6[29]);
        t0z <= sat_neg(s0z, iz6[29]); t1z <= sat_neg(s1z, iz6[29]);
        parx <= ix6[30]; pary <= iy6[30]; parz <= iz6[30];
        tmax7 <= tmax6;
        outside7 <= outside6;
    end

    // T8: per-axis entry/exit
    reg signed [31:0] nx, fx, ny, fy, nz, fz, tmax8;
    reg outside8;
    always @(posedge clk) begin
        nx <= parx ? NEG_INF : (t0x < t1x ? t0x : t1x);
        fx <= parx ? POS_INF : (t0x < t1x ? t1x : t0x);
        ny <= pary ? NEG_INF : (t0y < t1y ? t0y : t1y);
        fy <= pary ? POS_INF : (t0y < t1y ? t1y : t0y);
        nz <= parz ? NEG_INF : (t0z < t1z ? t0z : t1z);
        fz <= parz ? POS_INF : (t0z < t1z ? t1z : t0z);
        tmax8 <= tmax7;
        outside8 <= outside7;
    end

    // T9: interval
    function automatic signed [31:0] max2(input signed [31:0] a, input signed [31:0] b);
        max2 = a > b ? a : b;
    endfunction
    function automatic signed [31:0] min2(input signed [31:0] a, input signed [31:0] b);
        min2 = a < b ? a : b;
    endfunction

    reg signed [31:0] tnear9, tfar9;
    reg outside9;
    always @(posedge clk) begin
        tnear9 <= max2(max2(nx, ny), max2(nz, 32'sd0));
        tfar9  <= min2(min2(fx, fy), min2(fz, tmax8));
        outside9 <= outside8;
    end

    // T10
    always @(posedge clk) begin
        hit     <= !outside9 && (tnear9 <= tfar9);
        t_entry <= tnear9;
    end

    rt_vdelay #(.N(LAT)) d_valid(.clk(clk), .rst(rst), .d(in_valid), .q(out_valid));
    rt_delay #(.W(TAGW), .N(LAT)) d_tag(.clk(clk), .d(in_tag), .q(out_tag));
endmodule

// Per-ray inverse direction for aabb_intersect_q16: one rt_recip per axis, latency 13.
// Each axis is packed as {zero, neg, p[4:0], rm[23:0]}.
module rt_ray_inv #(
    parameter integer TAGW = 1
)(
    input  wire                clk,
    input  wire                rst,
    input  wire                in_valid,
    input  wire signed [31:0]  dir_x, dir_y, dir_z,
    input  wire [TAGW-1:0]     in_tag,
    output wire                out_valid,
    output wire [30:0]         inv_x, inv_y, inv_z,
    output wire [TAGW-1:0]     out_tag
);
    wire [23:0] rx, ry, rz;
    wire [4:0]  px, py, pz;
    wire        nx, ny, nz, zx, zy, zz;
    rt_recip #(.TAGW(TAGW)) recip_x(.clk(clk), .rst(rst), .in_valid(in_valid), .x(dir_x), .in_tag(in_tag),
        .out_valid(out_valid), .rm(rx), .p(px), .neg(nx), .zero(zx), .out_tag(out_tag));
    // y and z run with the same valid as x (their out_valid is unused), not a constant 0
    rt_recip #(.TAGW(1)) recip_y(.clk(clk), .rst(rst), .in_valid(in_valid), .x(dir_y), .in_tag(1'b0),
        .out_valid(), .rm(ry), .p(py), .neg(ny), .zero(zy), .out_tag());
    rt_recip #(.TAGW(1)) recip_z(.clk(clk), .rst(rst), .in_valid(in_valid), .x(dir_z), .in_tag(1'b0),
        .out_valid(), .rm(rz), .p(pz), .neg(nz), .zero(zz), .out_tag());
    assign inv_x = {zx, nx, px, rx};
    assign inv_y = {zy, ny, py, ry};
    assign inv_z = {zz, nz, pz, rz};
endmodule
