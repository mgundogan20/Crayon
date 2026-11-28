`timescale 1ns / 1ps
// Uniform direction inside a cone around a unit axis (RtSampling.PerturbDirection), fully
// pipelined, latency 42. Inputs are presented at cycle 0; the result register is valid at 42.
//
//   h = r * (1 - cos max),  cos(theta) = 1 - h,  sin(theta) = sqrt(h (2 - h))
//   l = (sin(theta) cos(phi), cos(theta), sin(theta) sin(phi))
//   out = R(m) l, R taking +y to m (one reciprocal of 1 + m.y); m = -axis and the result negated
//   when axis.y < 0
module rt_perturb (
    input  wire               clk,
    input  wire               rst,
    input  wire signed [17:0] nx, ny, nz,     // unit axis, Q16.16
    input  wire [31:0]        omc,            // 1 - cos(max angle), unsigned Q1.31
    input  wire [15:0]        rcos,           // uniform fraction, Q0.16
    input  wire [9:0]         phi,            // azimuth index, 2*pi*phi/1024
    output reg  signed [17:0] ox, oy, oz
);
    function automatic signed [17:0] sat18(input signed [47:0] v);
        if (v > 48'sd131071)       sat18 = 18'sd131071;
        else if (v < -48'sd131071) sat18 = -18'sd131071;
        else                       sat18 = v[17:0];
    endfunction

    // ---------------------------------------------------------------- cone sample
    // 0 -> 4: h = r * omc (Q0.16 x Q1.31 = Q1.47)
    wire signed [49:0] hp4;
    rt_mul #(.WA(17), .WB(33)) mul_h(.clk(clk), .a({1'b0, rcos}), .b({1'b0, omc}), .p(hp4));

    // 5: h (Q1.31), 2 - h, cos(theta) (Q16.16)
    reg [31:0] h5;
    reg [32:0] om5;
    reg signed [17:0] cos5;
    always @(posedge clk) begin
        h5   <= hp4[47:16];
        om5  <= 33'h1_0000_0000 - {1'b0, hp4[47:16]};
        cos5 <= sat18(($signed({16'd0, 32'h8000_0000}) - $signed({16'd0, hp4[47:16]})) >>> 15);
    end

    // 5 -> 9: sin^2 = h (2 - h) (Q2.62) -> 10: Q0.32
    wire signed [66:0] s2p9;
    rt_mul #(.WA(33), .WB(34)) mul_s2(.clk(clk), .a({1'b0, h5}), .b({1'b0, om5}), .p(s2p9));
    reg [32:0] s2_10;
    always @(posedge clk) s2_10 <= s2p9[62:30];

    // 10 -> 27: rsqrt(sin^2)
    wire [23:0] rm27;
    wire [5:0]  re27;
    wire        rz27;
    rt_rsqrt #(.W(33), .TAGW(1)) rs(.clk(clk), .rst(rst), .in_valid(1'b0), .x(s2_10), .in_tag(1'b0),
        .out_valid(), .m(rm27), .e(re27), .zero(rz27), .out_tag());
    wire [32:0] s2_27;
    rt_delay #(.W(33), .N(17)) d_s2(.clk(clk), .d(s2_10), .q(s2_27));

    // 27 -> 31: sin(theta) = sin^2 * rsqrt(sin^2)
    wire signed [49:0] sp31;
    rt_mul #(.WA(25), .WB(25)) mul_sin(.clk(clk), .a({1'b0, s2_27[32:9]}), .b({1'b0, rm27}), .p(sp31));
    wire [5:0] re31;
    wire       rz31;
    rt_delay #(.W(7), .N(4)) d_re(.clk(clk), .d({re27, rz27}), .q({re31, rz31}));
    reg signed [17:0] sin32;
    always @(posedge clk) sin32 <= rz31 ? 18'sd0 : sat18(sp31 >>> (6'd14 + re31));

    // Azimuth table read at 1, aligned to 32
    wire [35:0] cs1;
    rt_phi_lut phi_lut(.clk(clk), .addr(phi), .data(cs1));
    wire [35:0] cs32;
    rt_delay #(.W(36), .N(31)) d_cs(.clk(clk), .d(cs1), .q(cs32));

    // 32 -> 36: lx, lz; 37: local direction
    wire signed [35:0] lxp36, lzp36;
    rt_mul #(.WA(18), .WB(18)) mul_lx(.clk(clk), .a(sin32), .b(cs32[35:18]), .p(lxp36));
    rt_mul #(.WA(18), .WB(18)) mul_lz(.clk(clk), .a(sin32), .b(cs32[17:0]), .p(lzp36));
    wire signed [17:0] cos36;
    rt_delay #(.W(18), .N(31)) d_cos(.clk(clk), .d(cos5), .q(cos36));
    reg signed [17:0] lx37, ly37, lz37;
    always @(posedge clk) begin
        lx37 <= sat18(lxp36 >>> 16);
        ly37 <= cos36;
        lz37 <= sat18(lzp36 >>> 16);
    end

    // ---------------------------------------------------------------- rotation
    // 1: fold the lower hemisphere onto the upper one
    reg signed [17:0] mx1, my1, mz1;
    reg flip1;
    always @(posedge clk) begin
        flip1 <= ny < 0;
        mx1 <= (ny < 0) ? -nx : nx;
        my1 <= (ny < 0) ? -ny : ny;
        mz1 <= (ny < 0) ? -nz : nz;
    end

    // 1 -> 14: k = 1 / (1 + m.y), argument in [1, 2]
    wire [23:0] krm14;
    wire [4:0]  kp14;
    rt_recip #(.TAGW(1)) recip_k(.clk(clk), .rst(rst), .in_valid(1'b0),
        .x(32'sd65536 + {{14{my1[17]}}, my1}), .in_tag(1'b0),
        .out_valid(), .rm(krm14), .p(kp14), .neg(), .zero(), .out_tag());
    // 15: k in Q16.16 = rm >> (p - 9)
    reg signed [17:0] k15;
    always @(posedge clk) k15 <= {1'b0, krm14 >> (kp14 - 5'd9)};

    // 1 -> 5: mx^2, mz^2, mx*mz; 6: Q16.16
    wire signed [35:0] xxp5, zzp5, xzp5;
    rt_mul #(.WA(18), .WB(18)) mul_xx(.clk(clk), .a(mx1), .b(mx1), .p(xxp5));
    rt_mul #(.WA(18), .WB(18)) mul_zz(.clk(clk), .a(mz1), .b(mz1), .p(zzp5));
    rt_mul #(.WA(18), .WB(18)) mul_xz(.clk(clk), .a(mx1), .b(mz1), .p(xzp5));
    reg signed [17:0] xx6, zz6, xz6;
    always @(posedge clk) begin
        xx6 <= sat18(xxp5 >>> 16);
        zz6 <= sat18(zzp5 >>> 16);
        xz6 <= sat18(xzp5 >>> 16);
    end
    wire signed [17:0] xx15, zz15, xz15;
    rt_delay #(.W(54), .N(9)) d_sq(.clk(clk), .d({xx6, zz6, xz6}), .q({xx15, zz15, xz15}));

    // 15 -> 19: a = k mx^2, b = k mz^2, c = k mx mz; 20: rotation matrix
    wire signed [35:0] ap19, bp19, cp19;
    rt_mul #(.WA(18), .WB(18)) mul_a(.clk(clk), .a(k15), .b(xx15), .p(ap19));
    rt_mul #(.WA(18), .WB(18)) mul_b(.clk(clk), .a(k15), .b(zz15), .p(bp19));
    rt_mul #(.WA(18), .WB(18)) mul_c(.clk(clk), .a(k15), .b(xz15), .p(cp19));
    wire signed [17:0] mx19, my19, mz19;
    wire flip19;
    rt_delay #(.W(55), .N(18)) d_m(.clk(clk), .d({mx1, my1, mz1, flip1}), .q({mx19, my19, mz19, flip19}));

    reg signed [17:0] r00, r01, r02, r10, r11, r12, r20, r21, r22;
    reg flip20;
    always @(posedge clk) begin
        r00 <= 18'sd65536 - sat18(ap19 >>> 16);
        r01 <= mx19;
        r02 <= -sat18(cp19 >>> 16);
        r10 <= -mx19;
        r11 <= my19;
        r12 <= -mz19;
        r20 <= -sat18(cp19 >>> 16);
        r21 <= mz19;
        r22 <= 18'sd65536 - sat18(bp19 >>> 16);
        flip20 <= flip19;
    end

    wire signed [17:0] q00, q01, q02, q10, q11, q12, q20, q21, q22;
    wire flip37;
    rt_delay #(.W(18*9+1), .N(17)) d_r(.clk(clk),
        .d({r00, r01, r02, r10, r11, r12, r20, r21, r22, flip20}),
        .q({q00, q01, q02, q10, q11, q12, q20, q21, q22, flip37}));

    // 37 -> 41: out = R l; 42: result
    wire signed [35:0] p00, p01, p02, p10, p11, p12, p20, p21, p22;
    rt_mul #(.WA(18), .WB(18)) m00(.clk(clk), .a(q00), .b(lx37), .p(p00));
    rt_mul #(.WA(18), .WB(18)) m01(.clk(clk), .a(q01), .b(ly37), .p(p01));
    rt_mul #(.WA(18), .WB(18)) m02(.clk(clk), .a(q02), .b(lz37), .p(p02));
    rt_mul #(.WA(18), .WB(18)) m10(.clk(clk), .a(q10), .b(lx37), .p(p10));
    rt_mul #(.WA(18), .WB(18)) m11(.clk(clk), .a(q11), .b(ly37), .p(p11));
    rt_mul #(.WA(18), .WB(18)) m12(.clk(clk), .a(q12), .b(lz37), .p(p12));
    rt_mul #(.WA(18), .WB(18)) m20(.clk(clk), .a(q20), .b(lx37), .p(p20));
    rt_mul #(.WA(18), .WB(18)) m21(.clk(clk), .a(q21), .b(ly37), .p(p21));
    rt_mul #(.WA(18), .WB(18)) m22(.clk(clk), .a(q22), .b(lz37), .p(p22));
    reg flip38, flip39, flip40, flip41;
    always @(posedge clk) begin
        flip38 <= flip37; flip39 <= flip38; flip40 <= flip39; flip41 <= flip40;
    end
    wire signed [37:0] sx = p00 + p01 + p02;
    wire signed [37:0] sy = p10 + p11 + p12;
    wire signed [37:0] sz = p20 + p21 + p22;
    always @(posedge clk) begin
        ox <= flip41 ? -sat18(sx >>> 16) : sat18(sx >>> 16);
        oy <= flip41 ? -sat18(sy >>> 16) : sat18(sy >>> 16);
        oz <= flip41 ? -sat18(sz >>> 16) : sat18(sz >>> 16);
    end
endmodule
