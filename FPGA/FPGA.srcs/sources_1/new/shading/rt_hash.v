`timescale 1ns / 1ps
// Bob Jenkins' lookup3 final mix, one round per cycle, latency 8. Matches RtSampling.Hash in
// Assets/Scripts/RtSampling.cs bit for bit.
module rt_hash (
    input  wire        clk,
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [31:0] c,
    output wire [31:0] h
);
    function automatic [31:0] rot(input [31:0] v, input integer k);
        rot = (v << k) | (v >> (32 - k));
    endfunction

    reg [31:0] a0, b0, c0;
    reg [31:0] a1, b1, c1, a2, b2, c2, a3, b3, c3, a4, b4, c4, a5, b5, c5, a6, b6, c6, c7;

    always @(posedge clk) begin
        // T1: initial value
        a0 <= a + 32'hDEADBEEF;
        b0 <= b + 32'hDEADBEEF;
        c0 <= c + 32'hDEADBEEF;
        // T2: c ^= b; c -= rot(b, 14)
        c1 <= (c0 ^ b0) - rot(b0, 14); a1 <= a0; b1 <= b0;
        // T3: a ^= c; a -= rot(c, 11)
        a2 <= (a1 ^ c1) - rot(c1, 11); b2 <= b1; c2 <= c1;
        // T4: b ^= a; b -= rot(a, 25)
        b3 <= (b2 ^ a2) - rot(a2, 25); a3 <= a2; c3 <= c2;
        // T5: c ^= b; c -= rot(b, 16)
        c4 <= (c3 ^ b3) - rot(b3, 16); a4 <= a3; b4 <= b3;
        // T6: a ^= c; a -= rot(c, 4)
        a5 <= (a4 ^ c4) - rot(c4, 4); b5 <= b4; c5 <= c4;
        // T7: b ^= a; b -= rot(a, 14)
        b6 <= (b5 ^ a5) - rot(a5, 14); a6 <= a5; c6 <= c5;
        // T8: c ^= b; c -= rot(b, 24)
        c7 <= (c6 ^ b6) - rot(b6, 24);
    end
    assign h = c7;
endmodule
