`timescale 1ns / 1ps
// Component-wise vector helpers, packed {z, y, x}.
// vec_mul3 also does scalar*vector: pass {s, s, s} as one operand
// (identical to Unity's float*Vector3, which is three scalar multiplies).
// vec_mul3: 8 cycles. vec_add3 / vec_sub3: 11 cycles. vec_div3: LAT of your divide IP.

module vec_mul3(input wire clk, input wire in_valid, input wire [95:0] a, input wire [95:0] b,
                output wire out_valid, output wire [95:0] c);
    wire [2:0] v;
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : g
        multiply u (.aclk(clk),
            .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(a[32*i +: 32]),
            .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(b[32*i +: 32]),
            .m_axis_result_tvalid(v[i]), .m_axis_result_tdata(c[32*i +: 32]));
    end endgenerate
    assign out_valid = v[0];
endmodule

module vec_add3(input wire clk, input wire in_valid, input wire [95:0] a, input wire [95:0] b,
                output wire out_valid, output wire [95:0] c);
    wire [2:0] v;
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : g
        add u (.aclk(clk),
            .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(a[32*i +: 32]),
            .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(b[32*i +: 32]),
            .m_axis_result_tvalid(v[i]), .m_axis_result_tdata(c[32*i +: 32]));
    end endgenerate
    assign out_valid = v[0];
endmodule

// c = a - b
module vec_sub3(input wire clk, input wire in_valid, input wire [95:0] a, input wire [95:0] b,
                output wire out_valid, output wire [95:0] c);
    wire [2:0] v;
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : g
        subtract u (.aclk(clk),
            .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(a[32*i +: 32]),
            .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(b[32*i +: 32]),
            .m_axis_result_tvalid(v[i]), .m_axis_result_tdata(c[32*i +: 32]));
    end endgenerate
    assign out_valid = v[0];
endmodule

// c = a / b (component-wise)
module vec_div3(input wire clk, input wire in_valid, input wire [95:0] a, input wire [95:0] b,
                output wire out_valid, output wire [95:0] c);
    wire [2:0] v;
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : g
        divide u (.aclk(clk),
            .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(a[32*i +: 32]),
            .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(b[32*i +: 32]),
            .m_axis_result_tvalid(v[i]), .m_axis_result_tdata(c[32*i +: 32]));
    end endgenerate
    assign out_valid = v[0];
endmodule

// [BVH] c = a + b on the 'subtract' core (1 DSP48 instead of 2 for 'add'):
// IEEE-754 defines a - b as a + (-b), so a - (-b) is bit-identical to a + b
// (signed zeros and infinities included). Negation is a sign-bit flip.
// Latency 11, same as 'add'.
module fp_add_s(input wire aclk,
                input wire s_axis_a_tvalid, input wire [31:0] s_axis_a_tdata,
                input wire s_axis_b_tvalid, input wire [31:0] s_axis_b_tdata,
                output wire m_axis_result_tvalid, output wire [31:0] m_axis_result_tdata);
    subtract u (.aclk(aclk),
        .s_axis_a_tvalid(s_axis_a_tvalid), .s_axis_a_tdata(s_axis_a_tdata),
        .s_axis_b_tvalid(s_axis_b_tvalid), .s_axis_b_tdata({~s_axis_b_tdata[31], s_axis_b_tdata[30:0]}),
        .m_axis_result_tvalid(m_axis_result_tvalid), .m_axis_result_tdata(m_axis_result_tdata));
endmodule

// [BVH] vec_add3 built from fp_add_s (3 DSP48 instead of 6), 11 cycles.
module vec_add3s(input wire clk, input wire in_valid, input wire [95:0] a, input wire [95:0] b,
                 output wire out_valid, output wire [95:0] c);
    wire [2:0] v;
    genvar i;
    generate for (i = 0; i < 3; i = i + 1) begin : g
        fp_add_s u (.aclk(clk),
            .s_axis_a_tvalid(in_valid), .s_axis_a_tdata(a[32*i +: 32]),
            .s_axis_b_tvalid(in_valid), .s_axis_b_tdata(b[32*i +: 32]),
            .m_axis_result_tvalid(v[i]), .m_axis_result_tdata(c[32*i +: 32]));
    end endgenerate
    assign out_valid = v[0];
endmodule
