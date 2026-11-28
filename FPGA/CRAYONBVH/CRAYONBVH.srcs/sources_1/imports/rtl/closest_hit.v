`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// closest_hit -- the foreach(leaf) reduction of BounceBVH().
//   best = 1e10f; take if (hit && t < best)  (strict: ties keep the earlier leaf)
//   found = best < 1e9f
//
// [BVH] Several rays are traversed at once (one per bvh_trav slot) and their
// leaf tests arrive interleaved, so the running best is kept per slot in a
// small distributed RAM instead of one register. Tests of one ray arrive in
// leaf order (= BVH.GetIntersectedLeaves order), marked first/last; tests of
// the same slot are always >= NSLOT cycles apart, so there is no
// read-after-write hazard. The barycentrics u, v of the winner are kept too.
//////////////////////////////////////////////////////////////////////////////////
module closest_hit #(
    parameter integer TRI_W  = 7,
    parameter integer RAY_W  = 12,
    parameter integer SLOT_W = 5,
    parameter integer NSLOT  = 32
)(
    input  wire              clk,
    input  wire              rst,
    input  wire              in_valid,
    input  wire              in_hit,
    input  wire [31:0]       in_t,
    input  wire [31:0]       in_u,
    input  wire [31:0]       in_v,
    input  wire [TRI_W-1:0]  in_tri,
    input  wire [RAY_W-1:0]  in_ray,
    input  wire [SLOT_W-1:0] in_slot,
    input  wire              in_first,
    input  wire              in_last,

    output reg               out_valid,
    output reg               out_found,
    output reg  [31:0]       out_t,
    output reg  [31:0]       out_u,
    output reg  [31:0]       out_v,
    output reg  [TRI_W-1:0]  out_tri,
    output reg  [RAY_W-1:0]  out_ray
);
    localparam [31:0] FP_1E9 = 32'h4E6E_6B28, FP_1E10 = 32'h5015_02F9;
    localparam integer BW = 96 + TRI_W;                 // {v, u, t, tri}

    (* ram_style = "distributed" *) reg [BW-1:0] best [0:NSLOT-1];
    wire [BW-1:0] best_q = best[in_slot];

    wire [31:0]      cur_t   = in_first ? FP_1E10       : best_q[TRI_W +: 32];
    wire [TRI_W-1:0] cur_tri = in_first ? {TRI_W{1'b0}} : best_q[TRI_W-1:0];
    wire [63:0]      cur_uv  = in_first ? 64'd0         : best_q[TRI_W+32 +: 64];
    wire t_lt;
    fp_lt c_t (.a(in_t), .b(cur_t), .y(t_lt));
    wire             take    = in_hit & t_lt;
    wire [31:0]      nxt_t   = take ? in_t          : cur_t;
    wire [TRI_W-1:0] nxt_tri = take ? in_tri        : cur_tri;
    wire [63:0]      nxt_uv  = take ? {in_v, in_u}  : cur_uv;
    wire nxt_found;
    fp_lt c_f (.a(nxt_t), .b(FP_1E9), .y(nxt_found));

    always @(posedge clk) begin
        if (in_valid) best[in_slot] <= {nxt_uv, nxt_t, nxt_tri};
        out_valid <= rst ? 1'b0 : (in_valid & in_last);
        out_found <= nxt_found;
        out_t     <= nxt_t;
        out_u     <= nxt_uv[31:0];
        out_v     <= nxt_uv[63:32];
        out_tri   <= nxt_tri;
        out_ray   <= in_ray;
    end
endmodule
