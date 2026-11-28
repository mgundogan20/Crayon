`timescale 1ns / 1ps
// Block normalization of a 3-vector to 18-bit mantissas, latency 3. The largest component's
// magnitude lands in [2^15, 2^17), and every component is scaled by the same power of two:
//   v ~= m * 2^sh
module rt_blocknorm3 #(
    parameter integer W = 32
)(
    input  wire                clk,
    input  wire signed [W-1:0] x,
    input  wire signed [W-1:0] y,
    input  wire signed [W-1:0] z,
    output reg  signed [17:0]  mx,
    output reg  signed [17:0]  my,
    output reg  signed [17:0]  mz,
    output reg  signed [7:0]   sh,
    output reg                 zero
);
    function automatic [7:0] msbw(input [W-1:0] v);
        integer i;
        begin
            msbw = 8'd0;
            for (i = 0; i < W; i = i + 1)
                if (v[i]) msbw = i[7:0];
        end
    endfunction

    function automatic signed [17:0] scale(input signed [W-1:0] v, input signed [7:0] s);
        reg signed [W+17:0] wide;
        begin
            wide = {{18{v[W-1]}}, v};
            if (s >= 0) wide = wide >>> s;
            else        wide = wide <<< (-s);
            scale = wide[17:0];
        end
    endfunction

    // T1: magnitude envelope
    reg signed [W-1:0] x1, y1, z1;
    reg [W-1:0] env1;
    always @(posedge clk) begin
        x1 <= x; y1 <= y; z1 <= z;
        env1 <= (x[W-1] ? ~x : x) | (y[W-1] ? ~y : y) | (z[W-1] ? ~z : z);
    end

    // T2: exponent (|v| < 2^(msb+1); ~v is |v|-1 for negatives, which only matters at powers of two)
    reg signed [W-1:0] x2, y2, z2;
    reg signed [7:0]   sh2;
    reg                zero2;
    always @(posedge clk) begin
        x2 <= x1; y2 <= y1; z2 <= z1;
        sh2   <= $signed(msbw(env1)) - 8'sd15;
        zero2 <= (env1 == {W{1'b0}}) && !x1[W-1] && !y1[W-1] && !z1[W-1];
    end

    // T3: mantissas
    always @(posedge clk) begin
        mx   <= scale(x2, sh2);
        my   <= scale(y2, sh2);
        mz   <= scale(z2, sh2);
        sh   <= sh2;
        zero <= zero2;
    end
endmodule

// Unit vector (Q16.16, 18-bit components) and optionally the length (same fixed point as the
// input, saturated to 32 bits) of a signed W-bit vector. Latency 30. A zero vector gives zeros.
module rt_normalize3 #(
    parameter integer W        = 32,
    parameter integer TAGW     = 1,
    parameter integer WITH_LEN = 0
)(
    input  wire                 clk,
    input  wire                 rst,
    input  wire                 in_valid,
    input  wire signed [W-1:0]  x,
    input  wire signed [W-1:0]  y,
    input  wire signed [W-1:0]  z,
    input  wire [TAGW-1:0]      in_tag,
    output wire                 out_valid,
    output reg  signed [17:0]   ux,
    output reg  signed [17:0]   uy,
    output reg  signed [17:0]   uz,
    output reg  signed [31:0]   len,
    output wire [TAGW-1:0]      out_tag
);
    localparam integer LAT = 30;

    wire signed [17:0] mx3, my3, mz3;
    wire signed [7:0]  sh3;
    wire               zero3;
    rt_blocknorm3 #(.W(W)) bn(.clk(clk), .x(x), .y(y), .z(z),
        .mx(mx3), .my(my3), .mz(mz3), .sh(sh3), .zero(zero3));

    // T3 -> T7: squares
    wire signed [35:0] sx7, sy7, sz7;
    rt_mul #(.WA(18), .WB(18)) mul_sx(.clk(clk), .a(mx3), .b(mx3), .p(sx7));
    rt_mul #(.WA(18), .WB(18)) mul_sy(.clk(clk), .a(my3), .b(my3), .p(sy7));
    rt_mul #(.WA(18), .WB(18)) mul_sz(.clk(clk), .a(mz3), .b(mz3), .p(sz7));

    // T8: |m|^2, below 3 * 2^34
    reg [35:0] s2_8;
    always @(posedge clk) s2_8 <= sx7[35:0] + sy7[35:0] + sz7[35:0];

    // T8 -> T25: rsqrt(|m|^2)
    wire [23:0] rm25;
    wire [5:0]  re25;
    wire        rz25;
    rt_rsqrt #(.W(36), .TAGW(1)) rs(.clk(clk), .rst(rst), .in_valid(1'b1), .x(s2_8), .in_tag(1'b0),
        .out_valid(), .m(rm25), .e(re25), .zero(rz25), .out_tag());

    wire signed [17:0] mx25, my25, mz25;
    wire signed [7:0]  sh25;
    wire               zero25;
    rt_delay #(.W(18*3+8+1), .N(22)) d_m(.clk(clk), .d({mx3, my3, mz3, sh3, zero3}),
        .q({mx25, my25, mz25, sh25, zero25}));

    // T25 -> T29: unit = m / |m|
    wire signed [42:0] px29, py29, pz29;
    wire signed [24:0] rms = {1'b0, rm25};
    rt_mul #(.WA(18), .WB(25)) mul_ux(.clk(clk), .a(mx25), .b(rms), .p(px29));
    rt_mul #(.WA(18), .WB(25)) mul_uy(.clk(clk), .a(my25), .b(rms), .p(py29));
    rt_mul #(.WA(18), .WB(25)) mul_uz(.clk(clk), .a(mz25), .b(rms), .p(pz29));

    wire [5:0] re29;
    wire       zero29;
    wire signed [7:0] sh29;
    rt_delay #(.W(6+1+8), .N(4)) d_e(.clk(clk), .d({re25, zero25 | rz25, sh25}), .q({re29, zero29, sh29}));

    // Unit components: (m * rm) >> (7 + e), clamped to [-1, 1]
    function automatic signed [17:0] unit_of(input signed [42:0] prod, input [5:0] e);
        reg signed [42:0] s;
        begin
            s = prod >>> (6'd7 + e);
            if (s > 43'sd65536)       unit_of = 18'sd65536;
            else if (s < -43'sd65536) unit_of = -18'sd65536;
            else                      unit_of = s[17:0];
        end
    endfunction

    always @(posedge clk) begin
        ux <= zero29 ? 18'sd0 : unit_of(px29, re29);
        uy <= zero29 ? 18'sd0 : unit_of(py29, re29);
        uz <= zero29 ? 18'sd0 : unit_of(pz29, re29);
    end

    generate
        if (WITH_LEN != 0) begin : g_len
            // T25 -> T29: |m| = |m|^2 * rsqrt(|m|^2); then |v| = |m| * 2^sh
            wire [35:0] s2_25;
            rt_delay #(.W(36), .N(17)) d_s2(.clk(clk), .d(s2_8), .q(s2_25));
            wire signed [49:0] pl29;
            rt_mul #(.WA(25), .WB(25)) mul_len(.clk(clk), .a({1'b0, s2_25[35:12]}), .b(rms), .p(pl29));
            // length = pl * 2^(sh - 11 - e)
            wire signed [8:0] rshift = 9'sd11 + $signed({3'b000, re29}) - $signed({sh29[7], sh29});
            reg signed [63:0] lw;
            always @* begin
                if (rshift >= 0) lw = {{14{pl29[49]}}, pl29} >>> rshift;
                else             lw = {{14{pl29[49]}}, pl29} <<< (-rshift);
            end
            always @(posedge clk) begin
                if (zero29)                         len <= 32'sd0;
                else if (lw > 64'sd2147483647)      len <= 32'sd2147483647;
                else                                len <= lw[31:0];
            end
        end else begin : g_nolen
            always @(posedge clk) len <= 32'sd0;
        end
    endgenerate

    rt_vdelay #(.N(LAT)) d_valid(.clk(clk), .rst(rst), .d(in_valid), .q(out_valid));
    rt_delay #(.W(TAGW), .N(LAT)) d_tag(.clk(clk), .d(in_tag), .q(out_tag));
endmodule
