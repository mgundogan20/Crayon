`timescale 1ns / 1ps
// Pipelined Q16.16 Moller-Trumbore ray/triangle test (MollerTrumboreMath.Intersect), latency 34,
// one triangle per cycle.
//
// p = d x e2 and q = s x e1 are kept in Q10.22 (|p|, |q| < 512): long rays against small
// triangles make det small, and truncating p to Q16.16 cost tens of LSB in t. The four dot
// products (det, u, v, t numerators, units of 2^-38) are kept at full product precision. Like the
// C# code, a single reciprocal of det is computed and multiplied into the numerators.
// |det| below 1e-7 (C# epsilon) is a miss.
// Direction components must lie in (-2, 2): rays are unit length in the accelerator.
// As in FakePGA, a hit may report a negative t; traversal rejects non-positive distances.
module moller_trumbore_q16 #(
    parameter integer TAGW = 1
)(
    input  wire                clk,
    input  wire                rst,
    input  wire                in_valid,
    input  wire signed [31:0]  v0_x, v0_y, v0_z,
    input  wire signed [31:0]  e1_x, e1_y, e1_z,
    input  wire signed [31:0]  e2_x, e2_y, e2_z,
    input  wire signed [31:0]  origin_x, origin_y, origin_z,
    input  wire signed [31:0]  direction_x, direction_y, direction_z,
    input  wire [TAGW-1:0]     in_tag,
    output wire                out_valid,
    output reg                 hit,
    output reg  signed [31:0]  t,
    output reg  signed [31:0]  u,
    output reg  signed [31:0]  v,
    output wire [TAGW-1:0]     out_tag
);
    localparam integer LAT = 34;
    // C# rejects |det| < 1e-7; det is in units of 2^-38 here
    localparam [65:0] DET_EPSILON = 66'd27488;

    function automatic signed [17:0] dir18(input signed [31:0] d);
        if (d > 32'sd131071)       dir18 = 18'sd131071;
        else if (d < -32'sd131071) dir18 = -18'sd131071;
        else                       dir18 = d[17:0];
    endfunction

    // T1
    reg signed [31:0] sx, sy, sz, a1x, a1y, a1z, b2x, b2y, b2z;
    reg signed [17:0] dx, dy, dz;
    always @(posedge clk) begin
        sx <= origin_x - v0_x;
        sy <= origin_y - v0_y;
        sz <= origin_z - v0_z;
        a1x <= e1_x; a1y <= e1_y; a1z <= e1_z;
        b2x <= e2_x; b2y <= e2_y; b2z <= e2_z;
        dx <= dir18(direction_x); dy <= dir18(direction_y); dz <= dir18(direction_z);
    end

    // T1 -> T5: cross-product terms
    wire signed [49:0] pax, pbx, pay, pby, paz, pbz;
    rt_mul #(.WA(18), .WB(32)) mpax(.clk(clk), .a(dy), .b(b2z), .p(pax));
    rt_mul #(.WA(18), .WB(32)) mpbx(.clk(clk), .a(dz), .b(b2y), .p(pbx));
    rt_mul #(.WA(18), .WB(32)) mpay(.clk(clk), .a(dz), .b(b2x), .p(pay));
    rt_mul #(.WA(18), .WB(32)) mpby(.clk(clk), .a(dx), .b(b2z), .p(pby));
    rt_mul #(.WA(18), .WB(32)) mpaz(.clk(clk), .a(dx), .b(b2y), .p(paz));
    rt_mul #(.WA(18), .WB(32)) mpbz(.clk(clk), .a(dy), .b(b2x), .p(pbz));
    wire signed [63:0] qax, qbx, qay, qby, qaz, qbz;
    rt_mul #(.WA(32), .WB(32)) mqax(.clk(clk), .a(sy), .b(a1z), .p(qax));
    rt_mul #(.WA(32), .WB(32)) mqbx(.clk(clk), .a(sz), .b(a1y), .p(qbx));
    rt_mul #(.WA(32), .WB(32)) mqay(.clk(clk), .a(sz), .b(a1x), .p(qay));
    rt_mul #(.WA(32), .WB(32)) mqby(.clk(clk), .a(sx), .b(a1z), .p(qby));
    rt_mul #(.WA(32), .WB(32)) mqaz(.clk(clk), .a(sx), .b(a1y), .p(qaz));
    rt_mul #(.WA(32), .WB(32)) mqbz(.clk(clk), .a(sy), .b(a1x), .p(qbz));

    wire signed [31:0] s6x, s6y, s6z, a6x, a6y, a6z, b6x, b6y, b6z;
    wire signed [17:0] d6x, d6y, d6z;
    rt_delay #(.W(32*9+18*3), .N(5)) d6(.clk(clk),
        .d({sx, sy, sz, a1x, a1y, a1z, b2x, b2y, b2z, dx, dy, dz}),
        .q({s6x, s6y, s6z, a6x, a6y, a6z, b6x, b6y, b6z, d6x, d6y, d6z}));

    // T6: p = d x e2, q = s x e1 (Q10.22)
    function automatic signed [31:0] sat_q22(input signed [64:0] full);   // Q.32 -> Q10.22
        reg signed [64:0] s;
        begin
            s = full >>> 10;
            if (s > 65'sd2147483647)       sat_q22 = 32'sh7FFFFFFF;
            else if (s < -65'sd2147483647) sat_q22 = -32'sh7FFFFFFF;
            else                           sat_q22 = s[31:0];
        end
    endfunction
    wire signed [50:0] pdx = pax - pbx, pdy = pay - pby, pdz = paz - pbz;
    wire signed [64:0] qdx = qax - qbx, qdy = qay - qby, qdz = qaz - qbz;
    reg signed [31:0] px, py, pz, qx, qy, qz;
    always @(posedge clk) begin
        px <= sat_q22(pdx); py <= sat_q22(pdy); pz <= sat_q22(pdz);
        qx <= sat_q22(qdx); qy <= sat_q22(qdy); qz <= sat_q22(qdz);
    end

    // T6 -> T10: dot products at full precision (units of 2^-38)
    wire signed [63:0] detx, dety, detz, unx, uny, unz, tnx, tny, tnz;
    wire signed [49:0] vnx, vny, vnz;
    rt_mul #(.WA(32), .WB(32)) mdx(.clk(clk), .a(a6x), .b(px), .p(detx));
    rt_mul #(.WA(32), .WB(32)) mdy(.clk(clk), .a(a6y), .b(py), .p(dety));
    rt_mul #(.WA(32), .WB(32)) mdz(.clk(clk), .a(a6z), .b(pz), .p(detz));
    rt_mul #(.WA(32), .WB(32)) mux(.clk(clk), .a(s6x), .b(px), .p(unx));
    rt_mul #(.WA(32), .WB(32)) muy(.clk(clk), .a(s6y), .b(py), .p(uny));
    rt_mul #(.WA(32), .WB(32)) muz(.clk(clk), .a(s6z), .b(pz), .p(unz));
    rt_mul #(.WA(18), .WB(32)) mvx(.clk(clk), .a(d6x), .b(qx), .p(vnx));
    rt_mul #(.WA(18), .WB(32)) mvy(.clk(clk), .a(d6y), .b(qy), .p(vny));
    rt_mul #(.WA(18), .WB(32)) mvz(.clk(clk), .a(d6z), .b(qz), .p(vnz));
    rt_mul #(.WA(32), .WB(32)) mtx(.clk(clk), .a(b6x), .b(qx), .p(tnx));
    rt_mul #(.WA(32), .WB(32)) mty(.clk(clk), .a(b6y), .b(qy), .p(tny));
    rt_mul #(.WA(32), .WB(32)) mtz(.clk(clk), .a(b6z), .b(qz), .p(tnz));

    // T11: sums
    reg signed [65:0] det11, un11, vn11, tn11;
    always @(posedge clk) begin
        det11 <= detx + dety + detz;
        un11  <= unx + uny + unz;
        vn11  <= vnx + vny + vnz;
        tn11  <= tnx + tny + tnz;
    end

    // T12: |det|
    reg signed [65:0] det12, un12, vn12, tn12;
    reg [65:0] adet12;
    always @(posedge clk) begin
        det12 <= det11; un12 <= un11; vn12 <= vn11; tn12 <= tn11;
        adet12 <= det11[65] ? -det11 : det11;
    end

    // T13: common shift so det fits 32 bits
    function automatic [6:0] msb66(input [65:0] x);
        integer i;
        begin
            msb66 = 7'd0;
            for (i = 0; i < 66; i = i + 1)
                if (x[i]) msb66 = i[6:0];
        end
    endfunction

    reg signed [65:0] det13, un13, vn13, tn13;
    reg [6:0] sh13;
    reg small13;
    always @(posedge clk) begin
        det13 <= det12; un13 <= un12; vn13 <= vn12; tn13 <= tn12;
        sh13 <= (msb66(adet12) > 7'd30) ? msb66(adet12) - 7'd30 : 7'd0;
        small13 <= adet12 <= DET_EPSILON;
    end

    // T14: shifted, saturated operands
    function automatic signed [33:0] sat34(input signed [65:0] x);
        if (x > 66'sd8589934591)       sat34 = 34'sd8589934591;
        else if (x < -66'sd8589934591) sat34 = -34'sd8589934591;
        else                           sat34 = x[33:0];
    endfunction
    function automatic signed [47:0] sat48(input signed [65:0] x);
        if (x > 66'sd140737488355327)       sat48 = 48'sd140737488355327;
        else if (x < -66'sd140737488355327) sat48 = -48'sd140737488355327;
        else                                sat48 = x[47:0];
    endfunction

    wire signed [65:0] dets = det13 >>> sh13;
    wire signed [65:0] uns  = un13 >>> sh13;
    wire signed [65:0] vns  = vn13 >>> sh13;
    wire signed [65:0] tns  = tn13 >>> sh13;
    reg signed [31:0] det14;
    reg signed [33:0] un14, vn14;
    reg signed [47:0] tn14;
    reg small14;
    always @(posedge clk) begin
        det14 <= dets[31:0];
        un14  <= sat34(uns);
        vn14  <= sat34(vns);
        tn14  <= sat48(tns);
        small14 <= small13;
    end

    // T14 -> T27: 1 / det
    wire [23:0] rm27;
    wire [4:0]  rp27;
    wire        rneg27, rzero27;
    rt_recip #(.TAGW(1)) recip_det(.clk(clk), .rst(rst), .in_valid(1'b1), .x(det14), .in_tag(1'b0),
        .out_valid(), .rm(rm27), .p(rp27), .neg(rneg27), .zero(rzero27), .out_tag());

    wire signed [33:0] un27, vn27;
    wire signed [47:0] tn27;
    wire small27;
    rt_delay #(.W(34+34+48+1), .N(13)) d27(.clk(clk), .d({un14, vn14, tn14, small14}),
        .q({un27, vn27, tn27, small27}));

    // T27 -> T31: numerators times the reciprocal
    wire signed [51:0] up31, vp31;
    wire signed [72:0] tp31;
    rt_mul #(.WA(34), .WB(18)) mu(.clk(clk), .a(un27), .b({1'b0, rm27[23:7]}), .p(up31));
    rt_mul #(.WA(34), .WB(18)) mv(.clk(clk), .a(vn27), .b({1'b0, rm27[23:7]}), .p(vp31));
    rt_mul #(.WA(48), .WB(25)) mt(.clk(clk), .a(tn27), .b({1'b0, rm27}), .p(tp31));

    wire [4:0] rp31;
    wire rneg31, miss31;
    rt_delay #(.W(7), .N(4)) d31(.clk(clk), .d({rp27, rneg27, small27 | rzero27}), .q({rp31, rneg31, miss31}));

    // T32: scale to Q16.16
    reg signed [51:0] us32, vs32;
    reg signed [72:0] ts32;
    reg neg32, miss32;
    always @(posedge clk) begin
        us32 <= up31 >>> rp31;
        vs32 <= vp31 >>> rp31;
        ts32 <= tp31 >>> (rp31 + 6'd7);
        neg32 <= rneg31;
        miss32 <= miss31;
    end

    // T33: saturate, apply the sign of det
    function automatic signed [31:0] sat32n(input signed [72:0] x, input neg);
        reg signed [31:0] s;
        begin
            if (x > 73'sd2147483647)       s = 32'sh7FFFFFFF;
            else if (x < -73'sd2147483647) s = -32'sh7FFFFFFF;
            else                           s = x[31:0];
            sat32n = neg ? -s : s;
        end
    endfunction

    reg signed [31:0] u33, v33, t33;
    reg miss33;
    always @(posedge clk) begin
        u33 <= sat32n({{21{us32[51]}}, us32}, neg32);
        v33 <= sat32n({{21{vs32[51]}}, vs32}, neg32);
        t33 <= sat32n(ts32, neg32);
        miss33 <= miss32;
    end

    // T34: barycentric bounds
    wire signed [32:0] uv33 = {u33[31], u33} + {v33[31], v33};
    always @(posedge clk) begin
        hit <= !miss33 && u33 >= 0 && u33 <= 32'sd65536 && v33 >= 0 && uv33 <= 33'sd65536;
        t <= t33;
        u <= u33;
        v <= v33;
    end

    rt_vdelay #(.N(LAT)) d_valid(.clk(clk), .rst(rst), .d(in_valid), .q(out_valid));
    rt_delay #(.W(TAGW), .N(LAT)) d_tag(.clk(clk), .d(in_tag), .q(out_tag));
endmodule
