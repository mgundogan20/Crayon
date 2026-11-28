`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// shade -- the per-ray update at the end of FakePGA.BounceBVH():
//   accum   += ray_col * mat.emission ; ray_col *= mat.diffuse   (hit and miss;
//              rt_core passes material 0 = background on a miss)
//   hit : origin = (origin + t*dir) + surface_normal*1e-4f
//         sn     = ((1-u-v)*N0 + u*N1 + v*N2).normalized
//         dir   -= (sn*2) * Dot(dir, sn)
//   miss: origin, dir unchanged
// PerturbDirection is done afterwards by perturb.v.
//
// [BVH] changes vs. the flat-shaded version:
//  * colours come from the material table (rt_core), no sky constant
//  * surface_normal*1e-4f is per-triangle constant -> precomputed on the PC
//    (OFS words of the triangle packet); this removed the cross product
//  * the dot/sqrt/divide that normalized the face normal are REUSED to
//    normalize the interpolated shading normal (snorm_interp, lane-serial)
//  * Vector3.normalized semantics: |n| > 1e-5f ? n/|n| : 0
//  * new adds use fp_add_s (1 DSP48 each)
// in_valid must be at least 3 cycles apart (snorm_interp).
//
// Schedule (D = LAT_DIV, S = LAT_SQRT):
//   8 em, dif, t*dir | 19 accum, pos | 30 pos + OFS
//   55 sn_raw | 85 |sn|^2 | 85+S |sn| | T_N = 85+S+D sn | T_N+30 Dot(dir,sn)
//   T_N+38 refl | T_END = T_N+49 new dir ; latency T_END+1 = 191 with 28/28 cores
//////////////////////////////////////////////////////////////////////////////////
module shade #(
    parameter integer TAG_W    = 12,
    parameter integer LAT_DIV  = 28,
    parameter integer LAT_SQRT = 28
)(
    input  wire             clk,
    input  wire             rst,
    input  wire             in_valid,
    input  wire [TAG_W-1:0] in_tag,
    input  wire             found,
    input  wire [31:0]      t,
    input  wire [31:0]      u,          // barycentrics of the hit
    input  wire [31:0]      v,
    input  wire [95:0]      origin,
    input  wire [95:0]      dir,
    input  wire [95:0]      ray_col,
    input  wire [95:0]      accum_col,
    input  wire [95:0]      n0,         // vertex normals of the hit triangle
    input  wire [95:0]      n1,
    input  wire [95:0]      n2,
    input  wire [95:0]      ofs,        // normalize(E1 x E2) * 1e-4f of the hit triangle
    input  wire [95:0]      diffuse,    // material of the hit (material 0 on a miss)
    input  wire [95:0]      emission,

    output reg              out_valid,
    output reg  [TAG_W-1:0] out_tag,
    output reg              out_found,
    output reg  [95:0]      out_origin,
    output reg  [95:0]      out_dir,
    output reg  [95:0]      out_ray_col,
    output reg  [95:0]      out_accum_col
);
    localparam [31:0] FP_1EM5 = 32'h3727_C5AC;  // 1e-5f (Vector3.normalized threshold)
    localparam integer L_MUL = 8, L_ADD = 11;
    localparam integer T_POS = L_MUL + L_ADD;               // 19
    localparam integer T_ORG = T_POS + L_ADD;               // 30
    localparam integer T_SN  = 55;                          // snorm_interp LATENCY
    localparam integer T_MAG = T_SN + 30 + LAT_SQRT;
    localparam integer T_N   = T_MAG + LAT_DIV;
    localparam integer T_END = T_N + 49;

    // ---- colours -----------------------------------------------------------
    wire em_v; wire [95:0] em_prod, dif_prod;
    vec_mul3 u_em  (.clk(clk), .in_valid(in_valid), .a(ray_col), .b(emission), .out_valid(em_v), .c(em_prod));
    vec_mul3 u_dif (.clk(clk), .in_valid(in_valid), .a(ray_col), .b(diffuse),  .out_valid(), .c(dif_prod));
    wire [95:0] accum_d8, accum_new;
    delay #(.W(96), .N(L_MUL)) d_acc (.clk(clk), .d(accum_col), .q(accum_d8));
    vec_add3 u_acc (.clk(clk), .in_valid(em_v), .a(accum_d8), .b(em_prod), .out_valid(), .c(accum_new));   // @19

    // ---- hit position + surface offset ----------------------------------------
    wire [95:0] td, origin_d8, pos, ofs_d19, org_new;
    vec_mul3 u_td (.clk(clk), .in_valid(in_valid), .a(dir), .b({t, t, t}), .out_valid(), .c(td));
    delay #(.W(96), .N(L_MUL)) d_org (.clk(clk), .d(origin), .q(origin_d8));
    wire pos_v;
    vec_add3 u_pos (.clk(clk), .in_valid(em_v), .a(origin_d8), .b(td), .out_valid(pos_v), .c(pos));         // @19
    delay #(.W(96), .N(T_POS)) d_ofs (.clk(clk), .d(ofs), .q(ofs_d19));
    vec_add3s u_ofs (.clk(clk), .in_valid(pos_v), .a(pos), .b(ofs_d19), .out_valid(), .c(org_new));      // @30

    // ---- shading normal: interpolate, then normalize (reused dot/sqrt/div) -----
    wire n_v; wire [95:0] n;
    snorm_interp u_sn (.clk(clk), .rst(rst), .in_valid(in_valid), .u(u), .v(v),
                       .n0(n0), .n1(n1), .n2(n2), .out_valid(n_v), .out_n(n));                       // @55
    wire n2_v; wire [31:0] n2s;
    dot u_n2 (.clk(clk), .rst(rst), .a_ready(n_v), .vec_a(n), .b_ready(n_v), .vec_b(n),
              .c_ready(n2_v), .c(n2s));                                                                 // @85
    wire mag_v; wire [31:0] mag;
    sqrt u_sqrt (.aclk(clk), .s_axis_a_tvalid(n2_v), .s_axis_a_tdata(n2s),
                 .m_axis_result_tvalid(mag_v), .m_axis_result_tdata(mag));                             // @T_MAG
    wire [95:0] n_dl;
    delay #(.W(96), .N(30 + LAT_SQRT)) d_n (.clk(clk), .d(n), .q(n_dl));
    wire nh_v; wire [95:0] nhat;
    vec_div3 u_nh (.clk(clk), .in_valid(mag_v), .a(n_dl), .b({mag, mag, mag}), .out_valid(nh_v), .c(nhat)); // @T_N
    wire mag_ok, mag_ok_d;
    fp_lt c_mag (.a(FP_1EM5), .b(mag), .y(mag_ok));                                                    // |n| > 1e-5f
    delay #(.W(1), .N(LAT_DIV)) d_mok (.clk(clk), .d(mag_ok), .q(mag_ok_d));
    wire [95:0] sn = mag_ok_d ? nhat : 96'd0;

    // ---- reflection: dir - (sn*2)*Dot(dir,sn) ---------------------------------
    wire [95:0] dir_dn;
    delay #(.W(96), .N(T_N)) d_dir1 (.clk(clk), .d(dir), .q(dir_dn));
    wire dd_v; wire [31:0] dd;
    dot u_dd (.clk(clk), .rst(rst), .a_ready(nh_v), .vec_a(dir_dn), .b_ready(nh_v), .vec_b(sn),
              .c_ready(dd_v), .c(dd));                                                                  // @T_N+30
    wire [95:0] n_x2, n_x2_d;     // *2 is exact: exponent+1, identical to the core
    fp_mul2 m2x (.a(sn[31:0]),  .y(n_x2[31:0]));
    fp_mul2 m2y (.a(sn[63:32]), .y(n_x2[63:32]));
    fp_mul2 m2z (.a(sn[95:64]), .y(n_x2[95:64]));
    delay #(.W(96), .N(30)) d_nx2 (.clk(clk), .d(n_x2), .q(n_x2_d));
    wire refl_v; wire [95:0] refl;
    vec_mul3 u_refl (.clk(clk), .in_valid(dd_v), .a(n_x2_d), .b({dd, dd, dd}), .out_valid(refl_v), .c(refl)); // @T_N+38
    wire [95:0] dir_d38, new_dir;
    delay #(.W(96), .N(38)) d_dir2 (.clk(clk), .d(dir_dn), .q(dir_d38));
    vec_sub3 u_nd (.clk(clk), .in_valid(refl_v), .a(dir_d38), .b(refl), .out_valid(), .c(new_dir));       // @T_END

    // ---- align to T_END ------------------------------------------------------
    wire [95:0] accum_e, onew_e, dif_e, org_e, dir_e;
    delay #(.W(96), .N(T_END - T_POS)) d_a2 (.clk(clk), .d(accum_new), .q(accum_e));
    delay #(.W(96), .N(T_END - T_ORG)) d_p2 (.clk(clk), .d(org_new),   .q(onew_e));
    delay #(.W(96), .N(T_END - L_MUL)) d_c2 (.clk(clk), .d(dif_prod),  .q(dif_e));
    delay #(.W(96), .N(T_END))         d_o3 (.clk(clk), .d(origin),    .q(org_e));
    delay #(.W(96), .N(11))            d_d3 (.clk(clk), .d(dir_d38),   .q(dir_e));

    wire v_e, found_e; wire [TAG_W-1:0] tag_e;
    valid_delay #(.N(T_END)) d_v (.clk(clk), .rst(rst), .d(in_valid), .q(v_e));
    delay #(.W(1 + TAG_W), .N(T_END)) d_ctl (.clk(clk), .d({found, in_tag}), .q({found_e, tag_e}));

    always @(posedge clk) begin
        out_valid     <= rst ? 1'b0 : v_e;
        out_tag       <= tag_e;
        out_found     <= found_e;
        out_accum_col <= accum_e;
        out_ray_col   <= dif_e;
        out_origin    <= found_e ? onew_e  : org_e;
        out_dir       <= found_e ? new_dir : dir_e;
    end
endmodule
