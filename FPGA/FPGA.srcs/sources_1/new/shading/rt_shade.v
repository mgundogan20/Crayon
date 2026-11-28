`timescale 1ns / 1ps
// Unified ray generation / shading pipeline, one ray per clock, latency 94.
//
// mode 0 (primary, FakePGACore.GeneratePrimary): direction = normalize(fwd + dx*right + dy*up),
//   jittered inside the primary cone. The camera basis goes through the same weighted-sum and
//   normalize stages that interpolate shading normals for hits.
// mode 1 (shade, the per-hit part of FakePGACore.Bounce): emission and throughput update; on a hit
//   the geometric and shading normals, the offset origin, the shadow ray toward a random light
//   (direction, length * 1.001, cosine-weighted contribution), and the reflected direction
//   jittered by the material's smoothness. The shadow ray itself is traced by the scheduler; its
//   contribution is added only if the light turns out to be visible.
module rt_shade #(
    parameter integer SW  = 5,
    parameter integer TAW = 11,
    parameter integer LAW = 11    // light list address width
)(
    input  wire                clk,
    input  wire                rst,

    // Render-wide parameters (stable during a render)
    input  wire signed [31:0]  cam_ox, cam_oy, cam_oz,
    input  wire signed [17:0]  cam_fx, cam_fy, cam_fz,
    input  wire signed [17:0]  cam_rx, cam_ry, cam_rz,
    input  wire signed [17:0]  cam_ux, cam_uy, cam_uz,
    input  wire [31:0]         cam_delta,        // radians per pixel, Q0.32
    input  wire [8:0]          half_x, half_y,   // xRes / 2, yRes / 2
    input  wire [31:0]         seed,
    input  wire                shadows_on,
    input  wire [LAW:0]        light_count,

    // Job
    input  wire                in_valid,
    input  wire                in_mode,          // 0 primary, 1 shade
    input  wire [SW-1:0]       in_slot,
    input  wire [15:0]         in_pixel,
    input  wire [7:0]          in_px, in_py,
    input  wire [2:0]          in_bounce,
    input  wire signed [31:0]  in_ox, in_oy, in_oz,
    input  wire signed [17:0]  in_dx, in_dy, in_dz,
    input  wire signed [17:0]  in_rcx, in_rcy, in_rcz,
    input  wire signed [31:0]  in_ax, in_ay, in_az,
    input  wire                in_hit,
    input  wire signed [31:0]  in_t,
    input  wire signed [17:0]  in_u, in_v,
    input  wire [TAW-1:0]      in_tri,

    // Memories: triangle (port B, 2-cycle read), light list (2-cycle read), material cache
    output wire [TAW-1:0]      tri_addr,
    input  wire [607:0]        tri_data,
    output wire [LAW-1:0]      light_addr,
    input  wire [103:0]        light_data,       // {mat[7:0], cz, cy, cx}
    output wire [7:0]          mat_idx_a,
    input  wire [137:0]        mat_a,            // {emissive, smooth, df z y x (18), em z y x (25)}
    output wire [7:0]          mat_idx_b,
    input  wire [137:0]        mat_b,

    // Result
    output reg                 out_valid,
    output reg                 out_mode,
    output reg  [SW-1:0]       out_slot,
    output reg                 out_hit,
    output reg  signed [31:0]  out_ox, out_oy, out_oz,
    output reg  signed [17:0]  out_dx, out_dy, out_dz,
    output reg  signed [17:0]  out_rcx, out_rcy, out_rcz,
    output reg  signed [31:0]  out_ax, out_ay, out_az,
    output reg                 out_shadow,
    output reg  signed [17:0]  out_sdx, out_sdy, out_sdz,
    output reg  signed [31:0]  out_stmax,
    output reg  signed [31:0]  out_cx, out_cy, out_cz
);
    localparam integer LAT = 94;
    // 1e-4 (FakePGACore.SurfaceOffset) in Q0.32, and 1.001 (ShadowSlack) in Q16.16
    localparam signed [19:0] EPS_Q32   = 20'sd429497;
    localparam signed [17:0] SLACK_Q16 = 18'sd65602;

    function automatic signed [17:0] sat18(input signed [63:0] v);
        if (v > 64'sd131071)       sat18 = 18'sd131071;
        else if (v < -64'sd131071) sat18 = -18'sd131071;
        else                       sat18 = v[17:0];
    endfunction
    function automatic signed [24:0] sat25(input signed [63:0] v);
        if (v > 64'sd16777215)       sat25 = 25'sd16777215;
        else if (v < -64'sd16777215) sat25 = -25'sd16777215;
        else                         sat25 = v[24:0];
    endfunction
    function automatic signed [31:0] sat32(input signed [63:0] v);
        if (v > 64'sd2147483647)       sat32 = 32'sh7FFFFFFF;
        else if (v < -64'sd2147483647) sat32 = -32'sh7FFFFFFF;
        else                           sat32 = v[31:0];
    endfunction

    wire shade0 = in_mode;

    // ================================================================ fetch (T0 .. T15)
    // Triangle record: address at T0, data at T2
    assign tri_addr = in_tri;

    reg signed [31:0] e1x3, e1y3, e1z3, e2x3, e2y3, e2z3;
    reg signed [17:0] n0x3, n0y3, n0z3, n1x3, n1y3, n1z3, n2x3, n2y3, n2z3;
    reg [7:0] mat3;
    wire       shade2, hit2;
    rt_delay #(.W(2), .N(2)) d_m2(.clk(clk), .d({shade0, in_hit}), .q({shade2, hit2}));
    always @(posedge clk) begin
        e1x3 <= tri_data[159:128]; e1y3 <= tri_data[191:160]; e1z3 <= tri_data[223:192];
        e2x3 <= tri_data[255:224]; e2y3 <= tri_data[287:256]; e2z3 <= tri_data[319:288];
        n0x3 <= sat18($signed(tri_data[351:320])); n0y3 <= sat18($signed(tri_data[383:352]));
        n0z3 <= sat18($signed(tri_data[415:384]));
        n1x3 <= sat18($signed(tri_data[447:416])); n1y3 <= sat18($signed(tri_data[479:448]));
        n1z3 <= sat18($signed(tri_data[511:480]));
        n2x3 <= sat18($signed(tri_data[543:512])); n2y3 <= sat18($signed(tri_data[575:544]));
        n2z3 <= sat18($signed(tri_data[607:576]));
        // Misses (and primary jobs) use the background material 0
        mat3 <= (shade2 && hit2) ? tri_data[7:0] : 8'd0;
    end

    // Material at T4
    assign mat_idx_a = mat3;
    reg signed [24:0] emx4, emy4, emz4;
    reg signed [17:0] dfx4, dfy4, dfz4;
    reg [7:0] smooth4;
    always @(posedge clk) begin
        {smooth4, dfz4, dfy4, dfx4, emz4, emy4, emx4} <= mat_a[136:0];
    end

    // Cone of the bounce jitter (T5)
    wire [31:0] omc5;
    rt_cone_lut cone_lut(.clk(clk), .addr(smooth4), .data(omc5));
    wire [31:0] primary_omc;
    rt_primary_omc primary_omc_const(.value(primary_omc));

    // Random numbers (T8): pass 0 = primary, pass b+1 = bounce b
    wire [7:0]  pass_num = {5'd0, in_bounce} + 8'd1;
    wire [31:0] pass_key = shade0 ? {16'd0, pass_num, 8'd0} : 32'd0;
    wire [31:0] h_light8, h_cos8, h_phi8;
    rt_hash hash_light(.clk(clk), .a({16'd0, in_pixel}), .b(seed), .c(pass_key | 32'd0), .h(h_light8));
    rt_hash hash_cos  (.clk(clk), .a({16'd0, in_pixel}), .b(seed), .c(pass_key | 32'd1), .h(h_cos8));
    rt_hash hash_phi  (.clk(clk), .a({16'd0, in_pixel}), .b(seed), .c(pass_key | 32'd2), .h(h_phi8));

    // Light pick (T12 address, T14 data, T15 emission): index = (h * count) >> 32
    wire signed [45:0] lip12;
    rt_mul #(.WA(33), .WB(13)) mul_light(.clk(clk), .a({1'b0, h_light8}), .b({{(12-LAW){1'b0}}, light_count}),
        .p(lip12));
    assign light_addr = lip12[32+LAW-1:32];
    reg signed [31:0] lcx15, lcy15, lcz15;
    assign mat_idx_b = light_data[103:96];
    reg signed [24:0] lex15, ley15, lez15;
    always @(posedge clk) begin
        lcx15 <= light_data[31:0]; lcy15 <= light_data[63:32]; lcz15 <= light_data[95:64];
        {lez15, ley15, lex15} <= mat_b[74:0];
    end

    // ================================================================ T0 side data
    wire signed [31:0] ox4, oy4, oz4;
    wire signed [17:0] dx4, dy4, dz4, rcx4, rcy4, rcz4, u4, v4;
    wire signed [31:0] ax4, ay4, az4;
    wire shade4, hit4;
    rt_delay #(.W(32*6 + 18*8 + 2), .N(4)) d_t4(.clk(clk),
        .d({in_ox, in_oy, in_oz, in_ax, in_ay, in_az, in_dx, in_dy, in_dz, in_rcx, in_rcy, in_rcz,
            in_u, in_v, shade0, in_hit}),
        .q({ox4, oy4, oz4, ax4, ay4, az4, dx4, dy4, dz4, rcx4, rcy4, rcz4, u4, v4, shade4, hit4}));

    // ================================================================ G1 (T4 .. T11)
    // Primary weights: (p - res/2) * delta (T4)
    wire signed [42:0] wxp4, wyp4;
    rt_mul #(.WA(10), .WB(33)) mul_wx(.clk(clk), .a($signed({2'b00, in_px}) - $signed({1'b0, half_x})),
        .b({1'b0, cam_delta}), .p(wxp4));
    rt_mul #(.WA(10), .WB(33)) mul_wy(.clk(clk), .a($signed({2'b00, in_py}) - $signed({1'b0, half_y})),
        .b({1'b0, cam_delta}), .p(wyp4));

    // Weighted sum of three vectors: shading normal (1-u-v, u, v) . (N0, N1, N2) for hits,
    // (1, dx, dy) . (forward, right, up) for primary rays
    reg signed [17:0] n0x4, n0y4, n0z4, n1x4, n1y4, n1z4, n2x4, n2y4, n2z4;
    always @(posedge clk) begin
        n0x4 <= n0x3; n0y4 <= n0y3; n0z4 <= n0z3;
        n1x4 <= n1x3; n1y4 <= n1y3; n1z4 <= n1z3;
        n2x4 <= n2x3; n2y4 <= n2y3; n2z4 <= n2z3;
    end
    wire signed [24:0] w0 = shade4 ? (25'sd65536 - u4 - v4) : 25'sd65536;
    wire signed [24:0] w1 = shade4 ? {{7{u4[17]}}, u4} : sat25(wxp4 >>> 16);
    wire signed [24:0] w2 = shade4 ? {{7{v4[17]}}, v4} : sat25(wyp4 >>> 16);
    wire signed [17:0] ax_ = shade4 ? n0x4 : cam_fx, ay_ = shade4 ? n0y4 : cam_fy, az_ = shade4 ? n0z4 : cam_fz;
    wire signed [17:0] bx_ = shade4 ? n1x4 : cam_rx, by_ = shade4 ? n1y4 : cam_ry, bz_ = shade4 ? n1z4 : cam_rz;
    wire signed [17:0] cx_ = shade4 ? n2x4 : cam_ux, cy_ = shade4 ? n2y4 : cam_uy, cz_ = shade4 ? n2z4 : cam_uz;
    wire signed [42:0] wax, way, waz, wbx, wby, wbz, wcx, wcy, wcz;
    rt_mul #(.WA(25), .WB(18)) mwax(.clk(clk), .a(w0), .b(ax_), .p(wax));
    rt_mul #(.WA(25), .WB(18)) mway(.clk(clk), .a(w0), .b(ay_), .p(way));
    rt_mul #(.WA(25), .WB(18)) mwaz(.clk(clk), .a(w0), .b(az_), .p(waz));
    rt_mul #(.WA(25), .WB(18)) mwbx(.clk(clk), .a(w1), .b(bx_), .p(wbx));
    rt_mul #(.WA(25), .WB(18)) mwby(.clk(clk), .a(w1), .b(by_), .p(wby));
    rt_mul #(.WA(25), .WB(18)) mwbz(.clk(clk), .a(w1), .b(bz_), .p(wbz));
    rt_mul #(.WA(25), .WB(18)) mwcx(.clk(clk), .a(w2), .b(cx_), .p(wcx));
    rt_mul #(.WA(25), .WB(18)) mwcy(.clk(clk), .a(w2), .b(cy_), .p(wcy));
    rt_mul #(.WA(25), .WB(18)) mwcz(.clk(clk), .a(w2), .b(cz_), .p(wcz));
    reg signed [44:0] snx9, sny9, snz9;
    always @(posedge clk) begin
        snx9 <= wax + wbx + wcx;
        sny9 <= way + wby + wcy;
        snz9 <= waz + wbz + wcz;
    end
    wire signed [44:0] snx11, sny11, snz11;
    rt_delay #(.W(45*3), .N(2)) d_sn(.clk(clk), .d({snx9, sny9, snz9}), .q({snx11, sny11, snz11}));

    // Face normal direction: E1 x E2 on block-normalized edges (T6 mantissas, T11 cross)
    wire signed [17:0] e1mx, e1my, e1mz, e2mx, e2my, e2mz;
    rt_blocknorm3 #(.W(32)) bn_e1(.clk(clk), .x(e1x3), .y(e1y3), .z(e1z3),
        .mx(e1mx), .my(e1my), .mz(e1mz), .sh(), .zero());
    rt_blocknorm3 #(.W(32)) bn_e2(.clk(clk), .x(e2x3), .y(e2y3), .z(e2z3),
        .mx(e2mx), .my(e2my), .mz(e2mz), .sh(), .zero());
    wire signed [35:0] cxa, cxb, cya, cyb, cza, czb;
    rt_mul #(.WA(18), .WB(18)) mcxa(.clk(clk), .a(e1my), .b(e2mz), .p(cxa));
    rt_mul #(.WA(18), .WB(18)) mcxb(.clk(clk), .a(e1mz), .b(e2my), .p(cxb));
    rt_mul #(.WA(18), .WB(18)) mcya(.clk(clk), .a(e1mz), .b(e2mx), .p(cya));
    rt_mul #(.WA(18), .WB(18)) mcyb(.clk(clk), .a(e1mx), .b(e2mz), .p(cyb));
    rt_mul #(.WA(18), .WB(18)) mcza(.clk(clk), .a(e1mx), .b(e2my), .p(cza));
    rt_mul #(.WA(18), .WB(18)) mczb(.clk(clk), .a(e1my), .b(e2mx), .p(czb));
    reg signed [36:0] fcx11, fcy11, fcz11;
    always @(posedge clk) begin
        fcx11 <= cxa - cxb;
        fcy11 <= cya - cyb;
        fcz11 <= cza - czb;
    end

    // Hit position o + t d (T5)
    wire signed [49:0] tdx, tdy, tdz;
    rt_mul #(.WA(32), .WB(18)) mtdx(.clk(clk), .a(in_t), .b(in_dx), .p(tdx));
    rt_mul #(.WA(32), .WB(18)) mtdy(.clk(clk), .a(in_t), .b(in_dy), .p(tdy));
    rt_mul #(.WA(32), .WB(18)) mtdz(.clk(clk), .a(in_t), .b(in_dz), .p(tdz));
    reg signed [31:0] posx5, posy5, posz5;
    always @(posedge clk) begin
        posx5 <= ox4 + tdx[47:16];
        posy5 <= oy4 + tdy[47:16];
        posz5 <= oz4 + tdz[47:16];
    end

    // Emission and throughput (T9): accum += rc * em; rc *= diffuse
    wire signed [42:0] cex, cey, cez;
    wire signed [35:0] cdx, cdy, cdz;
    rt_mul #(.WA(18), .WB(25)) mcex(.clk(clk), .a(rcx4), .b(emx4), .p(cex));
    rt_mul #(.WA(18), .WB(25)) mcey(.clk(clk), .a(rcy4), .b(emy4), .p(cey));
    rt_mul #(.WA(18), .WB(25)) mcez(.clk(clk), .a(rcz4), .b(emz4), .p(cez));
    rt_mul #(.WA(18), .WB(18)) mcdx(.clk(clk), .a(rcx4), .b(dfx4), .p(cdx));
    rt_mul #(.WA(18), .WB(18)) mcdy(.clk(clk), .a(rcy4), .b(dfy4), .p(cdy));
    rt_mul #(.WA(18), .WB(18)) mcdz(.clk(clk), .a(rcz4), .b(dfz4), .p(cdz));
    wire signed [31:0] ax8, ay8, az8;
    wire shade8;
    rt_delay #(.W(32*3 + 1), .N(4)) d_acc(.clk(clk), .d({ax4, ay4, az4, shade4}), .q({ax8, ay8, az8, shade8}));
    reg signed [31:0] accx9, accy9, accz9;
    reg signed [17:0] rcx9, rcy9, rcz9;
    always @(posedge clk) begin
        accx9 <= shade8 ? sat32($signed({{32{ax8[31]}}, ax8}) + (cex >>> 16)) : 32'sd0;
        accy9 <= shade8 ? sat32($signed({{32{ay8[31]}}, ay8}) + (cey >>> 16)) : 32'sd0;
        accz9 <= shade8 ? sat32($signed({{32{az8[31]}}, az8}) + (cez >>> 16)) : 32'sd0;
        rcx9  <= shade8 ? sat18(cdx >>> 16) : 18'sd65536;
        rcy9  <= shade8 ? sat18(cdy >>> 16) : 18'sd65536;
        rcz9  <= shade8 ? sat18(cdz >>> 16) : 18'sd65536;
    end

    // ================================================================ normals (T11 .. T41)
    wire signed [17:0] snx41, sny41, snz41, fnx41, fny41, fnz41;
    rt_normalize3 #(.W(45)) norm_sn(.clk(clk), .rst(rst), .in_valid(1'b0),
        .x(snx11), .y(sny11), .z(snz11), .in_tag(1'b0),
        .out_valid(), .ux(snx41), .uy(sny41), .uz(snz41), .len(), .out_tag());
    rt_normalize3 #(.W(37)) norm_fn(.clk(clk), .rst(rst), .in_valid(1'b0),
        .x(fcx11), .y(fcy11), .z(fcz11), .in_tag(1'b0),
        .out_valid(), .ux(fnx41), .uy(fny41), .uz(fnz41), .len(), .out_tag());

    // ================================================================ T41 .. T51
    // Offset origin o1 = position + 1e-4 * face normal (T46), rounded
    wire signed [37:0] ofx, ofy, ofz;
    rt_mul #(.WA(18), .WB(20)) mofx(.clk(clk), .a(fnx41), .b(EPS_Q32), .p(ofx));
    rt_mul #(.WA(18), .WB(20)) mofy(.clk(clk), .a(fny41), .b(EPS_Q32), .p(ofy));
    rt_mul #(.WA(18), .WB(20)) mofz(.clk(clk), .a(fnz41), .b(EPS_Q32), .p(ofz));
    wire signed [31:0] posx45, posy45, posz45;
    rt_delay #(.W(96), .N(40)) d_pos(.clk(clk), .d({posx5, posy5, posz5}), .q({posx45, posy45, posz45}));
    reg signed [31:0] o1x46, o1y46, o1z46;
    always @(posedge clk) begin
        o1x46 <= posx45 + ((ofx + 38'sd2147483648) >>> 32);
        o1y46 <= posy45 + ((ofy + 38'sd2147483648) >>> 32);
        o1z46 <= posz45 + ((ofz + 38'sd2147483648) >>> 32);
    end

    // d . sn (T46) and the mirror direction d - 2 (d . sn) sn (T51)
    wire signed [17:0] dx41, dy41, dz41;
    rt_delay #(.W(54), .N(37)) d_d41(.clk(clk), .d({dx4, dy4, dz4}), .q({dx41, dy41, dz41}));
    wire signed [35:0] dnx, dny, dnz;
    rt_mul #(.WA(18), .WB(18)) mdnx(.clk(clk), .a(dx41), .b(snx41), .p(dnx));
    rt_mul #(.WA(18), .WB(18)) mdny(.clk(clk), .a(dy41), .b(sny41), .p(dny));
    rt_mul #(.WA(18), .WB(18)) mdnz(.clk(clk), .a(dz41), .b(snz41), .p(dnz));
    reg signed [17:0] dn46;
    always @(posedge clk) dn46 <= sat18((dnx + dny + dnz) >>> 16);
    wire signed [17:0] snx46, sny46, snz46;
    rt_delay #(.W(54), .N(5)) d_sn46(.clk(clk), .d({snx41, sny41, snz41}), .q({snx46, sny46, snz46}));
    wire signed [35:0] rfx, rfy, rfz;
    rt_mul #(.WA(18), .WB(18)) mrfx(.clk(clk), .a(dn46), .b(snx46), .p(rfx));
    rt_mul #(.WA(18), .WB(18)) mrfy(.clk(clk), .a(dn46), .b(sny46), .p(rfy));
    rt_mul #(.WA(18), .WB(18)) mrfz(.clk(clk), .a(dn46), .b(snz46), .p(rfz));
    wire signed [17:0] dx50, dy50, dz50;
    rt_delay #(.W(54), .N(9)) d_d50(.clk(clk), .d({dx41, dy41, dz41}), .q({dx50, dy50, dz50}));
    wire signed [17:0] snx50, sny50, snz50;
    rt_delay #(.W(54), .N(9)) d_sn50(.clk(clk), .d({snx41, sny41, snz41}), .q({snx50, sny50, snz50}));
    wire shade50;
    rt_delay #(.W(1), .N(46)) d_shade50(.clk(clk), .d(shade4), .q(shade50));
    reg signed [17:0] nax51, nay51, naz51;   // perturbation axis
    always @(posedge clk) begin
        nax51 <= shade50 ? sat18($signed({{46{dx50[17]}}, dx50}) - (rfx >>> 15)) : snx50;
        nay51 <= shade50 ? sat18($signed({{46{dy50[17]}}, dy50}) - (rfy >>> 15)) : sny50;
        naz51 <= shade50 ? sat18($signed({{46{dz50[17]}}, dz50}) - (rfz >>> 15)) : snz50;
    end

    // ================================================================ shadow ray (T46 .. T92)
    wire signed [31:0] lcx46, lcy46, lcz46;
    rt_delay #(.W(96), .N(31)) d_lc(.clk(clk), .d({lcx15, lcy15, lcz15}), .q({lcx46, lcy46, lcz46}));
    reg signed [32:0] lx47, ly47, lz47;
    always @(posedge clk) begin
        lx47 <= $signed({lcx46[31], lcx46}) - $signed({o1x46[31], o1x46});
        ly47 <= $signed({lcy46[31], lcy46}) - $signed({o1y46[31], o1y46});
        lz47 <= $signed({lcz46[31], lcz46}) - $signed({o1z46[31], o1z46});
    end
    wire signed [17:0] ldx77, ldy77, ldz77;
    wire signed [31:0] dist77;
    rt_normalize3 #(.W(33), .WITH_LEN(1)) norm_l(.clk(clk), .rst(rst), .in_valid(1'b0),
        .x(lx47), .y(ly47), .z(lz47), .in_tag(1'b0),
        .out_valid(), .ux(ldx77), .uy(ldy77), .uz(ldz77), .len(dist77), .out_tag());

    // cos = sn . l and shadow length * 1.001 (T82)
    wire signed [17:0] snx77, sny77, snz77;
    rt_delay #(.W(54), .N(36)) d_sn77(.clk(clk), .d({snx41, sny41, snz41}), .q({snx77, sny77, snz77}));
    wire signed [35:0] csx, csy, csz;
    rt_mul #(.WA(18), .WB(18)) mcsx(.clk(clk), .a(snx77), .b(ldx77), .p(csx));
    rt_mul #(.WA(18), .WB(18)) mcsy(.clk(clk), .a(sny77), .b(ldy77), .p(csy));
    rt_mul #(.WA(18), .WB(18)) mcsz(.clk(clk), .a(snz77), .b(ldz77), .p(csz));
    wire signed [49:0] tmp81;
    rt_mul #(.WA(32), .WB(18)) mtmax(.clk(clk), .a(dist77), .b(SLACK_Q16), .p(tmp81));
    reg signed [17:0] cos82;
    reg signed [31:0] tmax82;
    always @(posedge clk) begin
        cos82  <= sat18((csx + csy + csz) >>> 16);
        tmax82 <= sat32(tmp81 >>> 16);
    end
    wire signed [17:0] ldx82, ldy82, ldz82;
    rt_delay #(.W(54), .N(5)) d_ld(.clk(clk), .d({ldx77, ldy77, ldz77}), .q({ldx82, ldy82, ldz82}));
    wire shade82, hit82;
    rt_delay #(.W(2), .N(78)) d_sh82(.clk(clk), .d({shade4, hit4}), .q({shade82, hit82}));
    wire shadow82 = shade82 && hit82 && shadows_on && (light_count != 0) && (cos82 > 0);

    // contribution = rc' * light emission * cos (T92)
    wire signed [24:0] lex82, ley82, lez82;
    rt_delay #(.W(75), .N(67)) d_le(.clk(clk), .d({lex15, ley15, lez15}), .q({lex82, ley82, lez82}));
    wire signed [42:0] lcp_x, lcp_y, lcp_z;
    rt_mul #(.WA(25), .WB(18)) mlcx(.clk(clk), .a(lex82), .b(cos82), .p(lcp_x));
    rt_mul #(.WA(25), .WB(18)) mlcy(.clk(clk), .a(ley82), .b(cos82), .p(lcp_y));
    rt_mul #(.WA(25), .WB(18)) mlcz(.clk(clk), .a(lez82), .b(cos82), .p(lcp_z));
    reg signed [24:0] lcx87, lcy87, lcz87;
    always @(posedge clk) begin
        lcx87 <= sat25(lcp_x >>> 16);
        lcy87 <= sat25(lcp_y >>> 16);
        lcz87 <= sat25(lcp_z >>> 16);
    end
    wire signed [17:0] rcx87, rcy87, rcz87;
    rt_delay #(.W(54), .N(78)) d_rc87(.clk(clk), .d({rcx9, rcy9, rcz9}), .q({rcx87, rcy87, rcz87}));
    wire signed [42:0] ctx, cty, ctz;
    rt_mul #(.WA(18), .WB(25)) mctx(.clk(clk), .a(rcx87), .b(lcx87), .p(ctx));
    rt_mul #(.WA(18), .WB(25)) mcty(.clk(clk), .a(rcy87), .b(lcy87), .p(cty));
    rt_mul #(.WA(18), .WB(25)) mctz(.clk(clk), .a(rcz87), .b(lcz87), .p(ctz));
    reg signed [31:0] cnx92, cny92, cnz92;
    always @(posedge clk) begin
        cnx92 <= sat32(ctx >>> 16);
        cny92 <= sat32(cty >>> 16);
        cnz92 <= sat32(ctz >>> 16);
    end

    // ================================================================ jitter (T51 .. T93)
    wire [31:0] omc51;
    rt_delay #(.W(32), .N(46)) d_omc(.clk(clk), .d(omc5), .q(omc51));
    wire [31:0] hc51, hp51;
    rt_delay #(.W(64), .N(43)) d_rand(.clk(clk), .d({h_cos8, h_phi8}), .q({hc51, hp51}));
    wire shade51;
    rt_delay #(.W(1), .N(1)) d_shade51(.clk(clk), .d(shade50), .q(shade51));
    reg signed [17:0] pax, pay, paz;
    reg [31:0] pomc;
    reg [15:0] prc;
    reg [9:0]  pph;
    always @* begin
        pax = nax51; pay = nay51; paz = naz51;
        pomc = shade51 ? omc51 : primary_omc;
        prc = hc51[31:16];
        pph = hp51[31:22];
    end
    wire signed [17:0] pdx93, pdy93, pdz93;
    rt_perturb perturb(.clk(clk), .rst(rst), .nx(pax), .ny(pay), .nz(paz), .omc(pomc), .rcos(prc),
        .phi(pph), .ox(pdx93), .oy(pdy93), .oz(pdz93));

    // ================================================================ output (T94)
    wire signed [31:0] ox93, oy93, oz93;
    rt_delay #(.W(96), .N(89)) d_o93(.clk(clk), .d({ox4, oy4, oz4}), .q({ox93, oy93, oz93}));
    wire signed [17:0] dx93, dy93, dz93;
    rt_delay #(.W(54), .N(43)) d_d93(.clk(clk), .d({dx50, dy50, dz50}), .q({dx93, dy93, dz93}));
    wire signed [31:0] o1x93, o1y93, o1z93;
    rt_delay #(.W(96), .N(47)) d_o193(.clk(clk), .d({o1x46, o1y46, o1z46}), .q({o1x93, o1y93, o1z93}));
    wire signed [17:0] rcx93, rcy93, rcz93;
    wire signed [31:0] accx93, accy93, accz93;
    rt_delay #(.W(54 + 96), .N(84)) d_col93(.clk(clk), .d({rcx9, rcy9, rcz9, accx9, accy9, accz9}),
        .q({rcx93, rcy93, rcz93, accx93, accy93, accz93}));
    wire signed [17:0] ldx93, ldy93, ldz93;
    wire signed [31:0] tmax93;
    wire shadow93;
    rt_delay #(.W(54 + 32 + 1), .N(11)) d_sh93(.clk(clk), .d({ldx82, ldy82, ldz82, tmax82, shadow82}),
        .q({ldx93, ldy93, ldz93, tmax93, shadow93}));
    wire signed [31:0] cnx93, cny93, cnz93;
    rt_delay #(.W(96), .N(1)) d_cn93(.clk(clk), .d({cnx92, cny92, cnz92}), .q({cnx93, cny93, cnz93}));
    wire shade93, hit93;
    wire [SW-1:0] slot93;
    rt_delay #(.W(2 + SW), .N(93)) d_tag93(.clk(clk), .d({shade0, in_hit, in_slot}), .q({shade93, hit93, slot93}));
    wire valid93;
    rt_vdelay #(.N(93)) d_valid93(.clk(clk), .rst(rst), .d(in_valid), .q(valid93));

    always @(posedge clk) begin
        out_valid <= !rst && valid93;
        out_mode  <= shade93;
        out_slot  <= slot93;
        out_hit   <= shade93 && hit93;
        if (!shade93) begin
            out_ox <= cam_ox; out_oy <= cam_oy; out_oz <= cam_oz;
        end else if (hit93) begin
            out_ox <= o1x93; out_oy <= o1y93; out_oz <= o1z93;
        end else begin
            out_ox <= ox93; out_oy <= oy93; out_oz <= oz93;
        end
        if (shade93 && !hit93) begin
            out_dx <= dx93; out_dy <= dy93; out_dz <= dz93;
        end else begin
            out_dx <= pdx93; out_dy <= pdy93; out_dz <= pdz93;
        end
        out_rcx <= rcx93; out_rcy <= rcy93; out_rcz <= rcz93;
        out_ax <= accx93; out_ay <= accy93; out_az <= accz93;
        out_shadow <= shadow93;
        out_sdx <= ldx93; out_sdy <= ldy93; out_sdz <= ldz93;
        out_stmax <= tmax93;
        out_cx <= cnx93; out_cy <= cny93; out_cz <= cnz93;
    end
endmodule
