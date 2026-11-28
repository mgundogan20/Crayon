`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// snorm_interp -- [BVH] the un-normalized smooth-shading normal of FakePGA.CheckIntersection:
//     ((1f - u - v) * N0 + u * N1) + v * N2        (C# evaluation order)
// Lane-serial to save DSPs: x, y, z go through ONE set of 3 multiply + 2 add
// cores on three consecutive cycles (3 + 2 + 2 = 7 cores, 10 DSP48, instead of
// 9 multiply + 6 add + 2 subtract). In return a new input may arrive at most
// every 3rd cycle (rt_core issues to shade at that rate).
//
// Schedule: 11 1-u | 22 w = (1-u)-v, lane x | 23 lane y | 24 lane z
//           lane L: 8 products | 19 w*N0 + u*N1 | 30 + v*N2  -> x@52 y@53 z@54
//           LATENCY = 55 (whole vector, registered)
//////////////////////////////////////////////////////////////////////////////////
module snorm_interp(
    input  wire        clk,
    input  wire        rst,
    input  wire        in_valid,      // at most once every 3 cycles
    input  wire [31:0] u,
    input  wire [31:0] v,
    input  wire [95:0] n0,            // {z, y, x}
    input  wire [95:0] n1,
    input  wire [95:0] n2,
    output reg         out_valid,
    output reg  [95:0] out_n          // {z, y, x}
);
    localparam [31:0] FP_ONE = 32'h3F80_0000;
    localparam integer L_MUL = 8, L_ADD = 11;
    localparam integer T_W  = 2 * L_ADD;                  // 22: w ready, lane x issued
    localparam integer T_X  = T_W + L_MUL + 2 * L_ADD;    // 52: lane x result
    localparam integer LATENCY = T_X + 3;                 // 55

    // ---- w = (1 - u) - v -----------------------------------------------------
    wire [31:0] omu, w, v11;
    subtract u_omu (.aclk(clk), .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(FP_ONE),
        .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(u), .m_axis_result_tvalid(), .m_axis_result_tdata(omu));
    delay #(.W(32), .N(L_ADD)) d_v11 (.clk(clk), .d(v), .q(v11));
    wire v_11;
    valid_delay #(.N(L_ADD)) d_vv (.clk(clk), .rst(rst), .d(in_valid), .q(v_11));
    subtract u_w (.aclk(clk), .s_axis_a_tvalid(v_11), .s_axis_a_tdata(omu),
        .s_axis_b_tvalid(v_11), .s_axis_b_tdata(v11), .m_axis_result_tvalid(), .m_axis_result_tdata(w));   // @22

    // ---- operands at T_W, held for lanes y and z --------------------------------
    wire [31:0] u22, v22; wire [95:0] n0_22, n1_22, n2_22;
    delay #(.W(64 + 288), .N(T_W)) d_ops (.clk(clk), .d({u, v, n0, n1, n2}), .q({u22, v22, n0_22, n1_22, n2_22}));
    wire l0, l1, l2;                                       // lane x, y, z issue cycles
    valid_delay #(.N(T_W))     d_l0 (.clk(clk), .rst(rst), .d(in_valid), .q(l0));
    valid_delay #(.N(T_W + 1)) d_l1 (.clk(clk), .rst(rst), .d(in_valid), .q(l1));
    valid_delay #(.N(T_W + 2)) d_l2 (.clk(clk), .rst(rst), .d(in_valid), .q(l2));

    reg [31:0] h_w, h_u, h_v;
    reg [63:0] h_n0, h_n1, h_n2;                           // {z, y} of each normal
    always @(posedge clk) if (l0) begin
        h_w <= w; h_u <= u22; h_v <= v22;
        h_n0 <= n0_22[95:32]; h_n1 <= n1_22[95:32]; h_n2 <= n2_22[95:32];
    end

    reg [31:0] mw, mu, mv, a0, a1, a2;
    always @* begin
        if (l0)      begin mw = w;   mu = u22; mv = v22; a0 = n0_22[31:0];  a1 = n1_22[31:0];  a2 = n2_22[31:0];  end
        else if (l1) begin mw = h_w; mu = h_u; mv = h_v; a0 = h_n0[31:0];   a1 = h_n1[31:0];   a2 = h_n2[31:0];   end
        else         begin mw = h_w; mu = h_u; mv = h_v; a0 = h_n0[63:32];  a1 = h_n1[63:32];  a2 = h_n2[63:32];  end
    end
    wire lv = l0 | l1 | l2;

    // ---- one lane per cycle -------------------------------------------------------
    wire [31:0] p0, p1, p2, p2_d, s01, s;
    multiply u_p0 (.aclk(clk), .s_axis_a_tvalid(lv), .s_axis_a_tdata(mw), .s_axis_b_tvalid(lv), .s_axis_b_tdata(a0),
                   .m_axis_result_tvalid(), .m_axis_result_tdata(p0));
    multiply u_p1 (.aclk(clk), .s_axis_a_tvalid(lv), .s_axis_a_tdata(mu), .s_axis_b_tvalid(lv), .s_axis_b_tdata(a1),
                   .m_axis_result_tvalid(), .m_axis_result_tdata(p1));
    multiply u_p2 (.aclk(clk), .s_axis_a_tvalid(lv), .s_axis_a_tdata(mv), .s_axis_b_tvalid(lv), .s_axis_b_tdata(a2),
                   .m_axis_result_tvalid(), .m_axis_result_tdata(p2));
    wire pv;
    valid_delay #(.N(L_MUL)) d_pv (.clk(clk), .rst(rst), .d(lv), .q(pv));
    fp_add_s u_s01 (.aclk(clk), .s_axis_a_tvalid(pv), .s_axis_a_tdata(p0), .s_axis_b_tvalid(pv), .s_axis_b_tdata(p1),
                    .m_axis_result_tvalid(), .m_axis_result_tdata(s01));
    delay #(.W(32), .N(L_ADD)) d_p2 (.clk(clk), .d(p2), .q(p2_d));
    wire sv;
    valid_delay #(.N(L_ADD)) d_sv (.clk(clk), .rst(rst), .d(pv), .q(sv));
    fp_add_s u_s (.aclk(clk), .s_axis_a_tvalid(sv), .s_axis_a_tdata(s01), .s_axis_b_tvalid(sv), .s_axis_b_tdata(p2_d),
                  .m_axis_result_tvalid(), .m_axis_result_tdata(s));          // lane L @ L+30

    // ---- collect x, y, z ------------------------------------------------------------
    wire c0, c1, c2;
    valid_delay #(.N(T_X))     d_c0 (.clk(clk), .rst(rst), .d(in_valid), .q(c0));
    valid_delay #(.N(T_X + 1)) d_c1 (.clk(clk), .rst(rst), .d(in_valid), .q(c1));
    valid_delay #(.N(T_X + 2)) d_c2 (.clk(clk), .rst(rst), .d(in_valid), .q(c2));
    reg [31:0] sx, sy;
    always @(posedge clk) begin
        if (c0) sx <= s;
        if (c1) sy <= s;
        if (c2) out_n <= {s, sy, sx};
        out_valid <= rst ? 1'b0 : c2;
    end

`ifndef SYNTHESIS
    // the lane-serial schedule needs >= 3 cycles between inputs
    reg [1:0] since;
    always @(posedge clk)
        if (rst) since <= 2'd3;
        else begin
            if (in_valid && since < 2'd2) $display("ERROR snorm_interp: inputs closer than 3 cycles @%0t", $time);
            since <= in_valid ? 2'd0 : (since == 2'd3 ? 2'd3 : since + 1'b1);
        end
`endif
endmodule
