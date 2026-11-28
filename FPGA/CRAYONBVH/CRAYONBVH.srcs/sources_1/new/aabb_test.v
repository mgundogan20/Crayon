`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// aabb_test -- BVH.BoxRayIntersect(box, o, inv, tMax, out tEntry) as an II=1
// pipeline (6 subtract + 6 multiply cores = 18 DSP48; compares are fp_lt / LUTs).
//
//   t0 = (min - o) * inv ; t1 = (max - o) * inv            per axis
//   n  = t0 < t1 ? t0 : t1 ; f = t0 < t1 ? t1 : t0         per axis
//   tNear = max(max(max(xn, yn), zn), 0)   (C#: a > b ? a : b, in this order)
//   tFar  = min(min(min(xf, yf), zf), tMax)
//   hit = tNear <= tFar ; tEntry = tNear
// inv = SafeInv(d) per ray (bvh_trav): |d| < 1e-8 -> +-1e30, so no parallel-axis
// special case is needed (t0, t1 can be +-inf but never NaN).
//
// [CULL] rewritten for the culling traversal: tMax input, tEntry output,
//        parallel-axis logic removed (SafeInv). Same cores as before.
// Schedule: 11 min-o, max-o | 19 t0, t1 | 20 swap | 21, 22, 23 max/min chain | 24 out
//////////////////////////////////////////////////////////////////////////////////
module aabb_test #(
    parameter integer TAG_W = 8
)(
    input  wire             clk,
    input  wire             rst,
    input  wire             in_valid,
    input  wire [95:0]      bmin,       // {z, y, x}
    input  wire [95:0]      bmax,
    input  wire [95:0]      ray_o,
    input  wire [95:0]      inv_d,      // SafeInv(d) per axis
    input  wire [31:0]      t_max,      // closest hit so far
    input  wire [TAG_W-1:0] in_tag,

    output reg              out_valid,
    output reg              out_hit,
    output reg  [31:0]      out_tnear,  // entry distance (tEntry)
    output reg  [TAG_W-1:0] out_tag
);
    localparam integer L_MUL = 8, L_ADD = 11;
    localparam integer T_M = L_ADD + L_MUL;             // 19
    localparam integer LATENCY = T_M + 5;               // 24
    localparam [31:0] FP_ZERO = 32'h0000_0000;

    // ---- (min - o), (max - o) --------------------------------------------------
    wire [95:0] s0, s1;
    vec_sub3 u_s0 (.clk(clk), .in_valid(in_valid), .a(bmin), .b(ray_o), .out_valid(), .c(s0));
    vec_sub3 u_s1 (.clk(clk), .in_valid(in_valid), .a(bmax), .b(ray_o), .out_valid(), .c(s1));
    wire [95:0] inv_d11;
    delay #(.W(96), .N(L_ADD)) d_inv (.clk(clk), .d(inv_d), .q(inv_d11));
    wire s_v;
    valid_delay #(.N(L_ADD)) d_sv (.clk(clk), .rst(rst), .d(in_valid), .q(s_v));

    // ---- t0, t1 ------------------------------------------------------------------
    wire [95:0] t0, t1;
    vec_mul3 u_t0 (.clk(clk), .in_valid(s_v), .a(s0), .b(inv_d11), .out_valid(), .c(t0));
    vec_mul3 u_t1 (.clk(clk), .in_valid(s_v), .a(s1), .b(inv_d11), .out_valid(), .c(t1));   // @19

    // ---- @20: per-axis near / far -----------------------------------------------
    reg [95:0] nr, fr;
    genvar a;
    generate for (a = 0; a < 3; a = a + 1) begin : g_swap
        wire [31:0] a0 = t0[32*a +: 32], a1 = t1[32*a +: 32];
        wire lt;
        fp_lt c_lt (.a(a0), .b(a1), .y(lt));                // t0 < t1
        always @(posedge clk) begin
            nr[32*a +: 32] <= lt ? a0 : a1;
            fr[32*a +: 32] <= lt ? a1 : a0;
        end
    end endgenerate

    // ---- @21..@23: tNear / tFar chains in the C# order ------------------------------
    wire [31:0] tmax22;
    delay #(.W(32), .N(T_M + 3)) d_tmax (.clk(clk), .d(t_max), .q(tmax22));
    reg  [31:0] n1, f1, zn1, zf1, n2, f2, n3, f3;
    wire g1, l1, g2, l2, g3, l3;
    fp_lt c_g1 (.a(nr[63:32]), .b(nr[31:0]),  .y(g1));     // xn > yn
    fp_lt c_l1 (.a(fr[31:0]),  .b(fr[63:32]), .y(l1));     // xf < yf
    always @(posedge clk) begin                            // @21
        n1 <= g1 ? nr[31:0] : nr[63:32];
        f1 <= l1 ? fr[31:0] : fr[63:32];
        zn1 <= nr[95:64]; zf1 <= fr[95:64];
    end
    fp_lt c_g2 (.a(zn1), .b(n1), .y(g2));                  // tNear > zn
    fp_lt c_l2 (.a(f1), .b(zf1), .y(l2));                  // tFar < zf
    always @(posedge clk) begin                            // @22
        n2 <= g2 ? n1 : zn1;
        f2 <= l2 ? f1 : zf1;
    end
    fp_lt c_g3 (.a(FP_ZERO), .b(n2), .y(g3));              // tNear > 0
    fp_lt c_l3 (.a(f2), .b(tmax22), .y(l3));               // tFar < tMax
    always @(posedge clk) begin                            // @23
        n3 <= g3 ? n2 : FP_ZERO;
        f3 <= l3 ? f2 : tmax22;
    end
    wire far_lt_near;
    fp_lt c_hit (.a(f3), .b(n3), .y(far_lt_near));         // !(tNear <= tFar)

    wire v23; wire [TAG_W-1:0] tag23;
    valid_delay #(.N(LATENCY - 1)) d_v (.clk(clk), .rst(rst), .d(in_valid), .q(v23));
    delay #(.W(TAG_W), .N(LATENCY - 1)) d_tag (.clk(clk), .d(in_tag), .q(tag23));
    always @(posedge clk) begin                            // @24
        out_valid <= rst ? 1'b0 : v23;
        out_hit   <= ~far_lt_near;
        out_tnear <= n3;
        out_tag   <= tag23;
    end
endmodule
